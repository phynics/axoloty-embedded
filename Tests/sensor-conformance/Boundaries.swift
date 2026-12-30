// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Compiled with the session and Discover probe to use the same publish helper and ABI spy.
private extension Array where Element == UInt8 {
    func withSlice<Result>(_ body: (ByteSlice) -> Result) -> Result {
        withUnsafeBufferPointer { body(ByteSlice(bytes: $0.baseAddress!, length: $0.count)) }
    }
}

private let peerID = UUID16(parsing: sensorNodeSlice("32400000-0000-4000-8000-0000000000f6"))!
private let correlation = UUID16(parsing: sensorNodeSlice("32400000-0000-4000-8000-000000002000"))!
private let classifier = ExactProtocolRouteClassifier(externalRoute: "")

private func inbound(_ frame: Frame, carrier: EmbeddedCarrierCapabilities,
                     runtime: inout SensorNodeRuntime, processor: inout ProtocolProcessor<2>,
                     now: UInt32) -> [String: Any] {
    frame.withSlices { topic, payload in
        publications.removeAll()
        let sent = topic.withBytes { key, length in
            payload.withBytes { data, size in
                (try? carrier.publish(topic: key.assumingMemoryBound(to: UInt8.self), topicLength: UInt32(length),
                                      payload: data.assumingMemoryBound(to: UInt8.self), payloadLength: UInt32(size))) != nil
            }
        }
        precondition(publications.count == (sent ? 1 : 0))
        let admitted = frame.admitted
        let initial = runtime.state
        var deliveries = 0
        if admitted {
            _ = runtime.receive(topic: topic, payload: payload, nowMS: now)
            runtime.drain { action in
                if case .deliver = action { deliveries += 1 }
            }
        }
        // Bypass the carrier separately. The same over-limit route has
        // distinct dispositions when parsed at 128 and processed at 128.
        let view = topic.withBytes { TopicView(topicBytes: $0.assumingMemoryBound(to: UInt8.self), length: $1) }
        let parse: String
        do throws(ProtocolError) {
            _ = try BorrowedProtocolFrame(topic: view, payload: payload, maximumTopicLength: 128)
            parse = "parsed"
        } catch { parse = String(describing: error.code) }
        let wide = try! BorrowedProtocolFrame(topic: view, payload: payload, maximumTopicLength: 256)
        // The static sender has no role/namespace preflight on the lock.
        // Observe its pending requests separately from the ABI check above.
        var sender = sensorRuntime()
        let operation: ProtocolLocalOperation
        if wide.routingKey.capability == .channel {
            operation = .channel(sourceID: peerID, payload: payload, identifier: sensorNodeSlice("x"))
        } else {
            operation = .discover(sourceID: peerID, correlationID: correlation, payload: payload, requestTimeoutMS: 5000)
        }
        let accepted = sender.send(operation, nowMS: now) == .accepted
        var generated: [String] = []
        sender.drain { action in
            guard case .publish(let pub) = action, case .profile(let filter, _) = pub.target else { preconditionFailure() }
            var bytes = [UInt8](repeating: 0, count: 256)
            let route = bytes.withUnsafeMutableBufferPointer { storage in
                var builder = TopicBuilder(buffer: storage.baseAddress!, capacity: storage.count)
                try! builder.writePrefix(sensorNodeWireProfile())
                try! builder.writeNamespace(view.namespaceLevel!)
                try! builder.writeEventType(pub.routingKey.capability.wireEventType, filter: filter, filterKind: .direct)
                try! builder.writeSourceId(pub.routingKey.sourceID)
                if let id = pub.routingKey.correlationID { try! builder.writeCorrelationId(id) }
                return String(decoding: storage.prefix(builder.position), as: UTF8.self)
            }
            generated.append(route)
        }
        let before = processor.state
        var sink = InlineProtocolActionSink<2>()
        let result = processor.processInbound(.profile(wide), nowMS: now, maximumTopicLength: 128, sink: &sink)
        let unchanged = initial == runtime.state && before == processor.state
        return ["staticAccepted": accepted, "generated": generated, "pending": sender.state.pendingCorrelations,
                "sender": sent, "admitted": admitted, "deliveries": deliveries, "parse": parse,
                "processor": result == .rejected(.capacityExceeded) ? "capacityExceeded" : String(describing: result),
                "actions": sink.count, "noRefusalEffects": admitted || unchanged]
    }
}

private func objectPayload(
    id: UUID16, type: String, managed: Bool = false, name: [UInt8] = Array("probe".utf8),
    reading: (sequence: UInt32, value: Int)? = nil
) -> [UInt8] {
    let codec = WireCodec(profile: sensorNodeWireProfile())
    var object = [UInt8](repeating: 0, count: 512)
    let length = object.withUnsafeMutableBufferPointer { storage in
        var writer = codec.writer(buffer: storage.baseAddress!, capacity: storage.count)
        try! writer.beginObject()
        try! writer.writeStringField("coreType", sensorNodeSlice("CoatyObject"))
        try! writer.writeComma()
        try! writer.writeUUIDField("objectId", id)
        try! writer.writeComma()
        Array(type.utf8).withUnsafeBufferPointer { bytes in
            try! writer.writeStringField("objectType", ByteSlice(bytes: bytes.baseAddress!, length: bytes.count))
        }
        try! writer.writeComma()
        name.withSlice { try! writer.writeEscapedStringField("name", $0) }
        if let reading {
            try! writer.writeComma()
            try! writer.writeIntField("sequence", Int(reading.sequence))
            try! writer.writeComma()
            try! writer.writeIntField("value", reading.value)
        }
        try! writer.endObject()
        return writer.position
    }
    var envelope = [UInt8](repeating: 0, count: 512)
    let count = envelope.withUnsafeMutableBufferPointer { storage in
        var writer = codec.writer(buffer: storage.baseAddress!, capacity: storage.count)
        try! writer.beginObject()
        object.withUnsafeBufferPointer { bytes in
            try! writer.writeRawField("object", ByteSlice(bytes: bytes.baseAddress!, length: length))
        }
        if managed {
            try! writer.writeComma()
            try! writer.writeIntField("leaseMs", 45_000)
            try! writer.writeComma()
            try! writer.writeIntField("ownerEpoch", 17)
        }
        try! writer.endObject()
        return writer.position
    }
    return Array(envelope.prefix(count))
}

private var prefix: String { sensorNodeWireProfile() == .axoloty1CBOR ? "axoloty/1" : "coaty/3" }
private let source = "32400000-0000-4000-8000-0000000000f6"
private let request = "32400000-0000-4000-8000-000000002000"

private func peerFrame(_ event: String, _ payload: [UInt8], _ suffix: String = "") -> Frame {
    Frame(topic: "\(prefix)/axoloty-embedded/\(event)/\(source)\(suffix)", payload: payload)
}

private func observe(_ frame: Frame, _ runtime: inout SensorNodeRuntime, now: UInt32) -> (String, Int) {
    frame.withSlices { topic, payload in
        let outcome = runtime.receive(topic: topic, payload: payload, nowMS: now)
        var count = 0
        runtime.drain { action in
            if case .deliver = action { count += 1 }
        }
        switch outcome {
        case .rejected(.duplicate): return ("duplicate", count)
        case .rejected(.correlationMismatch): return ("correlationMismatch", count)
        default: return (String(describing: outcome), count)
        }
    }
}

private func duplicates(managed: Bool) -> [String: Any] {
    let definition = try! StaticRuntimeDefinition<512>(
        registryID: ObjectID(uuid: SensorNodeIdentity.agent), maximumObjects: 2,
        wireCodec: WireCodec(profile: sensorNodeWireProfile()), presencePolicy: managed ? .enabled : .disabled
    )
    var runtime = SensorNodeRuntime(definition: definition, routeClassifier: classifier)
    let body = objectPayload(id: peerID, type: "axoloty.sensor.Node", managed: managed)
    let secondary = peerFrame("ADV::axoloty.sensor.Node", body)
    let primary = peerFrame("ADV:CoatyObject", body)
    let observations = [observe(secondary, &runtime, now: 0), observe(primary, &runtime, now: 1),
                        observe(primary, &runtime, now: 2)]
    return ["outcomes": observations.map(\.0), "deliveries": observations.map(\.1),
            "objects": runtime.state.activeObjects]
}

private func open(_ runtime: inout SensorNodeRuntime, _ payload: [UInt8], id: UUID16, now: UInt32) -> Bool {
    payload.withSlice { data in
        let operation = ProtocolLocalOperation.discover(sourceID: SensorNodeIdentity.agent,
                                                    correlationID: id, payload: data, requestTimeoutMS: 5_000)
        let outcome = runtime.send(operation, nowMS: now)
        let count = runtime.actionCount
        runtime.drain { _ in }
        return outcome == .accepted && count == 1
    }
}

private func correlations(_ payload: [UInt8]) -> [String: Any] {
    var runtime = try! SensorNodeRuntime(registryID: ObjectID(uuid: SensorNodeIdentity.agent),
                                         maximumPendingCorrelations: 1, wireCodec: WireCodec(profile: sensorNodeWireProfile()))
    precondition(open(&runtime, payload, id: correlation, now: 0))
    let reply = sensorPayload()
    let valid = peerFrame("RSV", reply, "/" + request)
    let wrongFamily = peerFrame("CPL", reply, "/" + request)
    let wrongID = peerFrame("RSV", reply, "/" + source)
    var observations = [observe(wrongFamily, &runtime, now: 1), observe(wrongID, &runtime, now: 2),
                        observe(valid, &runtime, now: 3)]
    precondition(runtime.cancel(correlationID: correlation))
    observations.append(observe(valid, &runtime, now: 4))
    let reused = open(&runtime, payload, id: peerID, now: 5)
    return ["outcomes": observations.map(\.0), "deliveries": observations.map(\.1), "reused": reused]
}

// One resident local object and one replaceable foreign peer occupy both
// rows. Sending a third object needs two publish actions and a replacement.
private func advertise(_ type: String, slots: Int, requestPayload: [UInt8], carrier: EmbeddedCarrierCapabilities) -> [String: Any] {
    var processor = ProtocolProcessor<2>(wireCodec: WireCodec(profile: sensorNodeWireProfile()),
                                          maximumPayloadBytes: 512)
    var sink = InlineProtocolActionSink<2>()
    let local = SensorNodeIdentity.agent
    let held = objectPayload(id: local, type: "test.Local")
    let peer = peerFrame("ADV:CoatyObject", objectPayload(id: peerID, type: "test.Peer"))
    held.withSlice { body in
        let op = ProtocolLocalOperation.advertise(sourceID: local, payload: body)
        precondition(processor.processOutbound(op, nowMS: 0, sink: &sink) == .accepted)
        sink.removeAll()
    }
    peer.withSlices { topic, body in
        let view = topic.withBytes { TopicView(topicBytes: $0.assumingMemoryBound(to: UInt8.self), length: $1) }
        let frame = try! BorrowedProtocolFrame(topic: view, payload: body, maximumTopicLength: 128)
        precondition(processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink) == .accepted)
        sink.removeAll()
    }
    requestPayload.withSlice { body in
        let op = ProtocolLocalOperation.discover(sourceID: local, correlationID: correlation,
                                             payload: body, requestTimeoutMS: 5000)
        precondition(processor.processOutbound(op, nowMS: 2, sink: &sink) == .accepted)
        sink.removeAll()
    }
    var before = ProtocolFixedStateSnapshot<2>()
    processor.copyState(into: &before)
    precondition(before.activeObjectCount == 2 && before.activeObjectIDs[1] == peerID)
    precondition(before.pendingCorrelationCount == 1 && before.pendingCorrelationIDs[0] == correlation)
    let state = processor.state
    let target = objectPayload(id: SensorNodeIdentity.object, type: type)
    publications.removeAll()
    var actions = 0
    func route(_ publication: BorrowedProtocolPublication) {
        actions += 1
        var topic = [UInt8](repeating: 0, count: 128)
        _ = publishSensorAction(publication, carrier: carrier, topic: &topic, topicCapacity: 128)
    }
    let accepted = target.withSlice { body in
        let op = ProtocolLocalOperation.advertise(sourceID: local, payload: body)
        if slots == 1 {
            var small = InlineProtocolActionSink<1>()
            let outcome = processor.processOutbound(op, nowMS: 3, sink: &small)
            if case .publish(let publication) = small[0] { route(publication) }
            return outcome == .accepted
        }
        let outcome = processor.processOutbound(op, nowMS: 3, sink: &sink)
        defer { sink.removeAll() }
        for index in 0..<sink.count {
            if case .publish(let publication) = sink[index] { route(publication) }
        }
        return outcome == .accepted
    }
    var after = ProtocolFixedStateSnapshot<2>()
    processor.copyState(into: &after)
    let peerRetained = after.activeObjectCount == 2 && after.activeObjectIDs[0] == local && after.activeObjectIDs[1] == peerID
    let replaced = after.activeObjectCount == 2 && after.activeObjectIDs[0] == local
        && after.activeObjectIDs[1] == SensorNodeIdentity.object
    let pending = after.pendingCorrelationCount == 1 && after.pendingCorrelationIDs[0] == correlation
    return ["accepted": accepted, "publications": publications.map(\.topic), "peerRetained": peerRetained,
            "pendingPreserved": pending, "actions": actions,
            "stateValid": accepted ? replaced : processor.state == state]
}

func runBoundaries(_ capabilities: EmbeddedCapabilities) {
    var receiver = sensorRuntime()
    let codec = WireCodec(profile: sensorNodeWireProfile())
    var processor = ProtocolProcessor<2>(wireCodec: codec, maximumPayloadBytes: 512)
    var now: UInt32 = 0
    while let line = readLine() {
        let input = try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
        let name = input["name"] as! String
        let payload = (input["payload"] as? String).map { Array(Data(base64Encoded: $0)!) } ?? sensorPayload()
        now += 1
        if name.hasPrefix("B3.") {
            report(advertise(input["type"] as! String, slots: input["slots"] as! Int,
                             requestPayload: payload, carrier: capabilities.carrier))
        } else if name.hasPrefix("P6.") {
            report(duplicates(managed: name == "P6.managed"))
        } else if name.hasPrefix("P7.") {
            report(correlations(payload))
        } else {
            if name == "B2.over" {
                receiver = try! SensorNodeRuntime(registryID: ObjectID(uuid: SensorNodeIdentity.agent),
                                                  capabilities: ProtocolCapabilities(.channel), wireCodec: codec)
            }
            if name == "B1.fit" { receiver = sensorRuntime() }
            let frame = Frame(topic: input["topic"] as! String, payload: payload)
            report(inbound(frame, carrier: capabilities.carrier, runtime: &receiver, processor: &processor, now: now))
        }
    }
}
