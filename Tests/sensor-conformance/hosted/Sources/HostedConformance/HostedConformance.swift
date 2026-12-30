// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if AXOLOTY_HOSTED_PUBLICATION_LIMITS
@_spi(AxolotyExperimental) import Axoloty
#else
import Axoloty
#endif
import AxolotyProtocol
import AxolotyWire
import Foundation

private let agent = UUID16(parsing: "32400000-0000-4000-8000-000000000101")!
private let objectID = UUID16(parsing: "32400000-0000-4000-8000-000000000102")!
private let peerID = UUID16(parsing: "32400000-0000-4000-8000-0000000000f6")!
private let correlation = UUID16(parsing: "32400000-0000-4000-8000-000000002000")!
private let defaultNamespace = "axoloty-embedded"

private func routePrefix(for profile: WireProfile) -> String {
    profile == .axoloty1CBOR ? "axoloty/1" : "coaty/3"
}

private func literal(_ text: StaticString) -> ByteSlice {
    ByteSlice(bytes: text.utf8Start, length: text.utf8CodeUnitCount)
}

private func formatReceipt(_ receipt: RuntimeReceipt) -> String {
    switch receipt {
    case .accepted:
        return "accepted"
    case .ignored:
        return "ignored"
    case .rejected(.malformedPayload):
        return "malformedPayload"
    case .rejected(.capacityExceeded):
        return "capacityExceeded"
    case .rejected(.protocol(.malformedPayload)):
        return "malformedPayload"
    case .rejected(.protocol(.malformedFrame)):
        return "malformedFrame"
    case .rejected(.protocol(.duplicate)):
        return "duplicate"
    case .rejected(.protocol(.correlationMismatch)):
        return "correlationMismatch"
    case .rejected(.protocol(.capacityExceeded)):
        return "capacityExceeded"
    default:
        return String(describing: receipt)
    }
}

private func encodeObjectPayload(
    profile: WireProfile,
    id: UUID16,
    objectType: String,
    managed: Bool = false
) -> [UInt8] {
    let codec = WireCodec(profile: profile)
    var object = [UInt8](repeating: 0, count: 512)
    let objectLength = object.withUnsafeMutableBufferPointer { storage in
        var writer = codec.writer(buffer: storage.baseAddress!, capacity: storage.count)
        try! writer.beginObject()
        try! writer.writeStringField("coreType", literal("CoatyObject"))
        try! writer.writeComma()
        try! writer.writeUUIDField("objectId", id)
        try! writer.writeComma()
        Array(objectType.utf8).withUnsafeBufferPointer { bytes in
            try! writer.writeStringField("objectType", ByteSlice(bytes: bytes.baseAddress!, length: bytes.count))
        }
        try! writer.writeComma()
        try! writer.writeStringField("name", literal("probe"))
        try! writer.endObject()
        return writer.position
    }
    var envelope = [UInt8](repeating: 0, count: 512)
    let envelopeLength = envelope.withUnsafeMutableBufferPointer { storage in
        var writer = codec.writer(buffer: storage.baseAddress!, capacity: storage.count)
        try! writer.beginObject()
        object.withUnsafeBufferPointer { bytes in
            try! writer.writeRawField("object", ByteSlice(bytes: bytes.baseAddress!, length: objectLength))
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
    return Array(envelope.prefix(envelopeLength))
}

private let sensorCodec = RuntimeValueCodec<UUID16>.object(encode: { id, writer in
    try writer.beginObject()
    try writer.writeStringField("coreType", literal("CoatyObject"))
    try writer.writeComma()
    try writer.writeUUIDField("objectId", id)
    try writer.writeComma()
    try writer.writeStringField("objectType", literal("axoloty.sensor.Node"))
    try writer.writeComma()
    try writer.writeStringField("name", literal("probe"))
    try writer.endObject()
}, decode: { reader, _ in reader.readUUID("objectId")! })

private extension UUID16 {
    var uuidString: String {
        UUID(uuid: bytes).uuidString.lowercased()
    }
}

private struct DiscoverReply {
    let topic: String
    let object: String

    init(_ message: RuntimeOutboundMessage, profile: WireProfile) {
        topic = message.route
        let codec = WireCodec(profile: profile)
        object = message.payload.withUnsafeBufferPointer { bytes in
            let reader = codec.reader(bytes: bytes.baseAddress!, length: bytes.count)
            let resolve = try! ResolveWireData(from: reader)
            return resolve.object.withBytes { ptr, size in
                let value = codec.reader(bytes: ptr.assumingMemoryBound(to: UInt8.self), length: size)
                return UUID(uuid: value.readUUID("objectId")!.bytes).uuidString.lowercased()
            }
        }
    }
}

// No fixture answers enter the executable.
private struct Input: Decodable {
    let name: String
    let phase: String
    let topic: String?
    let type: String?
    let payload: Data?

    var namespace: String { String(topic!.split(separator: "/")[2]) }

    func bytes(_ profile: WireProfile) -> [UInt8] {
        // The Channel control uses the same sensor envelope as the static driver.
        payload.map(Array.init) ?? sensorPayload(profile)
    }
}

private func sensorPayload(_ profile: WireProfile) -> [UInt8] {
    encodeObjectPayload(profile: profile, id: objectID, objectType: "axoloty.sensor.Node")
}

private func emit(_ input: Input, _ fields: [String: Any]) {
    let row: [String: Any] = ["phase": input.phase, "name": input.name, "observed": fields]
    print(String(decoding: try! JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), as: UTF8.self))
}

private actor Loopback: AxolotyRuntimeTransport {
    nonisolated let capabilities: RuntimeTransportCapabilities = []
    nonisolated let wireProfile: WireProfile
    nonisolated let maximumPayloadBytes = 512
    private(set) var touched = false
    private var receive: (@Sendable (RuntimeInboundFrame) -> Void)?
    nonisolated let output = AsyncStream<RuntimeOutboundMessage>.makeStream()

    init(_ profile: WireProfile) { wireProfile = profile }

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        touched = true
        precondition(self.receive == nil)
        self.receive = receive
    }

    func setRecoveryHandler(_ handler: @escaping @Sendable () -> Void) async { touched = true }
    func setDiagnostics(_ diagnostics: RuntimeTransportDiagnostics) async { touched = true }
    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async {
        touched = true
    }

    func stop() async { receive = nil }

    func inject(_ topic: String, _ payload: [UInt8], now: UInt32) {
        // B4 deliberately passes oversized samples to Core, bypassing the carrier.
        receive!(.profile(route: topic, payload: payload, nowMS: now))
    }

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        guard case .publish(let message) = effect else { fatalError("unexpected transport effect") }
        touched = true
        output.continuation.yield(message)
    }
}

private let sensor = try! RuntimeObjectContract(objectType: "axoloty.sensor.Node", object: sensorCodec)

// One reader per stream. Wait for the transition belonging to each operation.
// A closed registration still contains every buffered delivery, including any
// unexpected duplicates. Its receipt time identifies the exact input frame.
private struct Session {
    let runtime: AxolotyRuntime
    let transport: Loopback
    let deliveries: [RuntimeEventStream]
    private var events: AsyncStream<RuntimeEvent>.Iterator
    private var messages: AsyncStream<RuntimeOutboundMessage>.Iterator
    private var answers: AsyncStream<Bool>.Iterator

    init(
        _ profile: WireProfile, source: UUID16 = agent, namespace: String = defaultNamespace,
        roles: ProtocolCapabilities = .coatyCore3, selectors: [RuntimeEventSelector] = [],
        responder: Bool = false, managed: Bool = false
    ) async {
        do {
            var limits = try RuntimeCapacities(
                ingress: 4, dispatch: 8, stream: 64, eventStreams: max(1, selectors.count),
                protocolMaximumPayloadBytes: 512, protocolMaximumTopicBytes: 128,
                protocolMaximumObjects: 2, protocolMaximumPendingCorrelations: 1,
                protocolCapabilities: roles
            )
            #if AXOLOTY_HOSTED_PUBLICATION_LIMITS
            limits = limits.enforcingPublicationLimits()
            #endif
            var builder = managed
                ? try RuntimeBuilder(sourceID: source, namespace: namespace, capacities: limits,
                                     presence: RuntimePresenceConfiguration(leaseMS: 45_000))
                : try RuntimeBuilder(sourceID: source, namespace: namespace, capacities: limits)
            deliveries = try selectors.map { try builder.events(matching: $0) }
            let decisions = AsyncStream<Bool>.makeStream()
            if responder {
                try builder.respondToDiscovery(of: sensor) { request in
                    // This sensor offers discovery by type only.
                    let answer = request.objectID == nil
                    decisions.continuation.yield(answer)
                    return answer ? objectID : nil
                }
            }
            answers = decisions.stream.makeAsyncIterator()
            transport = Loopback(profile)
            runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            events = await runtime.events().makeAsyncIterator()
            messages = transport.output.stream.makeAsyncIterator()
        } catch { fatalError("invalid hosted fixture: \(error)") }
    }

    // A send-time rejection or a failed transport open cannot satisfy B2.
    @discardableResult
    func start(checkOversizedRole: Bool = false) async -> Bool {
        do {
            try await runtime.start()
            #if AXOLOTY_HOSTED_PUBLICATION_LIMITS
            precondition(!checkOversizedRole, "B2.over started a transport for an unsendable Discover role")
            #endif
            return true
        } catch AxolotyError.invalidConfiguration(let option, let reason) {
            let touched = await transport.touched
            precondition(checkOversizedRole && !touched && option == "protocolMaximumTopicBytes"
                         && reason == "discover requires 129 route bytes, local limit 128",
                         "unexpected startup refusal: \(option) \(reason), transport touched: \(touched)")
            return false
        } catch { fatalError("runtime startup failed: \(error)") }
    }

    mutating func transition() async -> RuntimeReceipt {
        guard case .transition(let receipt) = await events.next() else { fatalError("missing transition") }
        return receipt
    }

    mutating func publish(_ operation: RuntimeOperation) async -> RuntimeReceipt {
        let receipt = await runtime.publish(operation, nowMS: 0)
        let event = await transition()
        precondition(receipt == event, "publication transition out of order")
        return receipt
    }

    mutating func receive(_ topic: String, _ payload: [UInt8], at tick: Int) async -> RuntimeReceipt {
        await transport.inject(topic, payload, now: UInt32(tick))
        return await transition()
    }

    mutating func message() async -> RuntimeOutboundMessage {
        guard let message = await messages.next() else { fatalError("missing publication") }
        return message
    }

    mutating func discover(_ input: Input, at tick: Int) async -> [String: Any] {
        let payload = Array(input.payload!)
        // Match the sensor's bounded carrier here. B1.over separately bypasses it.
        guard payload.count <= transport.maximumPayloadBytes else {
            return ["admitted": false, "outcome": "carrierRefused", "replies": []]
        }
        await transport.inject(input.topic!, payload, now: UInt32(tick))
        var event = await events.next()
        var replies: [[String: String]] = []
        if case .invocation = event {
            event = await events.next()
            if await answers.next() == true {
                let sent = await transition()
                precondition(sent == .accepted, "Resolve refused")
                let reply = DiscoverReply(await message(), profile: transport.wireProfile)
                replies.append(["topic": reply.topic, "object": reply.object])
            }
        }
        guard case .transition(let receipt) = event else { fatalError("missing Discover transition") }
        return ["admitted": true, "outcome": formatReceipt(receipt), "replies": replies]
    }

    mutating func close(frames: Int = 0) async -> [Int] {
        let stats = await runtime.diagnosticsSnapshot()
        precondition(stats.handlerSaturation == 0 && stats.dispatchSaturation == 0 && stats.ingressSaturation == 0
                     && stats.transportFailures == 0 && stats.reconnects == 0)
        await runtime.close()
        transport.output.continuation.finish()
        let extra = await messages.next()
        precondition(extra == nil, "unexpected trailing publication")
        let event = await events.next()
        precondition(event == nil, "unexpected trailing transition")
        var counts = Array(repeating: 0, count: frames)
        for stream in deliveries {
            for await delivery in stream {
                precondition(delivery.context.provenance == .transport)
                counts[Int(delivery.context.receiptTimeMS)] += 1
            }
        }
        return counts
    }
}

private func discover(_ inputs: [Input], _ profile: WireProfile) async {
    var session = await Session(profile, selectors: [.family(.discover)], responder: true)
    await session.start()
    var rows = [[String: Any]]()
    var advertised = false
    for (tick, input) in inputs.enumerated() {
        if input.phase == "after" && !advertised {
            do { try await session.runtime.publish(sensor.advertisement(objectID)) }
            catch { fatalError("Advertise failed: \(error)") }
            let receipt = await session.transition()
            precondition(receipt == .accepted)
            for filter in [":CoatyObject", "::axoloty.sensor.Node"] {
                let message = await session.message()
                precondition(message.route == "\(routePrefix(for: profile))/\(defaultNamespace)/ADV\(filter)/\(agent.uuidString)")
            }
            advertised = true
        }
        rows.append(await session.discover(input, at: tick))
    }
    let counts = await session.close(frames: inputs.count)
    for i in inputs.indices {
        rows[i]["deliveries"] = counts[i]
        emit(inputs[i], rows[i])
    }
}

private func request(_ bytes: [UInt8], source: UUID16 = agent, id: UUID16 = correlation) -> RuntimeOperation {
    .discover(sourceID: source, correlationID: id, payload: bytes, timeoutMS: 5_000)
}

// Each call keeps one receiver. Each inner group uses one sender, so the
// payload overflow and its retry share a correlation and a single pending slot.
private func routes(_ groups: [[Input]], _ profile: WireProfile) async {
    let inputs = groups.flatMap { $0 }
    let namespace = inputs[0].namespace
    let channel = inputs[0].name == "B2.over"
    // Registering Discover here would require the very role B2.over
    // rejects at startup. Count only the supported Channel family.
    var receiver = await Session(profile, namespace: namespace,
                                 roles: channel ? .init(.channel) : .init(.discover),
                                 selectors: channel ? [.family(.channel)] : [.family(.discover)])
    await receiver.start()
    var rows = [[String: Any]]()
    for group in groups {
        let isChannel = group[0].name == "B4.channel"
        let oversizedRole = group[0].name == "B2.over"
        var sender = await Session(profile, source: peerID, namespace: namespace,
                                   roles: isChannel ? .init(.channel) : .init(.discover))
        let started = await sender.start(checkOversizedRole: oversizedRole)
        for input in group {
            precondition(input.namespace == namespace)
            let bytes = input.bytes(profile)
            var accepted = false
            var generated = [String]()
            if started {
                let operation = isChannel ? RuntimeOperation.channel(sourceID: peerID, identifier: "x", payload: bytes)
                    : request(bytes, source: peerID)
                let receipt = await sender.publish(operation)
                accepted = receipt == .accepted
                if accepted {
                    let message = await sender.message()
                    precondition(message.payload == bytes)
                    generated.append(message.route)
                } else {
                    precondition(receipt == .rejected(.capacityExceeded), "unexpected send refusal: \(receipt)")
                }
            }
            let pending = await sender.runtime.diagnosticsSnapshot().pendingRequests
            let before = await receiver.runtime.diagnosticsSnapshot()
            let receipt = await receiver.receive(input.topic!, bytes, at: rows.count)
            let after = await receiver.runtime.diagnosticsSnapshot()
            var row: [String: Any] = [
                "outboundAccepted": accepted, "generated": generated, "pending": pending,
                "inbound": formatReceipt(receipt),
                "noRefusalEffects": receipt == .accepted || (before.activeObjects == after.activeObjects
                    && before.pendingRequests == after.pendingRequests && before.presenceGeneration == after.presenceGeneration),
            ]
            if oversizedRole { row["startupRefusedBeforeTransport"] = !started }
            rows.append(row)
        }
        _ = await sender.close()
    }
    let counts = await receiver.close(frames: inputs.count)
    for i in inputs.indices {
        rows[i][inputs[i].name == "B2.over" ? "channelDeliveries" : "deliveries"] = counts[i]
        emit(inputs[i], rows[i])
    }
}

private func peerRoute(_ profile: WireProfile, _ event: String, id: UUID16? = nil) -> String {
    "\(routePrefix(for: profile))/\(defaultNamespace)/\(event)/\(peerID.uuidString)" + (id.map { "/" + $0.uuidString } ?? "")
}

private func open(_ session: inout Session, _ input: Input) async {
    let receipt = await session.publish(request(Array(input.payload!)))
    precondition(receipt == .accepted)
    let message = await session.message()
    precondition(message.route.hasSuffix("/DSC/\(agent.uuidString)/\(correlation.uuidString)"))
}

private func advertise(_ input: Input, _ profile: WireProfile) async {
    var session = await Session(profile, roles: .init(.advertise, .discover, .resolve),
                                selectors: [.correlatedResponse(capability: .resolve, correlationID: correlation)])
    await session.start()
    let local = encodeObjectPayload(profile: profile, id: agent, objectType: "test.Local")
    let localReceipt = await session.publish(.advertise(sourceID: agent, payload: local))
    precondition(localReceipt == .accepted)
    for _ in 0..<2 {
        let publication = await session.message()
        precondition(publication.route.contains("/ADV:"))
    }
    let peer = encodeObjectPayload(profile: profile, id: peerID, objectType: "test.Peer")
    let inbound = await session.receive(peerRoute(profile, "ADV:CoatyObject"), peer, at: 0)
    precondition(inbound == .accepted)
    await open(&session, input)
    let before = await session.runtime.diagnosticsSnapshot()
    precondition(before.activeObjects == 2 && before.pendingRequests == 1)
    #if AXOLOTY_HOSTED_PUBLICATION_LIMITS
    let original = await session.runtime.peerTrackingSnapshot()!
    precondition(original.objects.count == 1 && original.objects[0].sourceID == peerID
                 && original.objects[0].objectID == peerID)
    #endif

    let target = encodeObjectPayload(profile: profile, id: objectID, objectType: input.type!)
    let receipt = await session.publish(.advertise(sourceID: agent, payload: target))
    let after = await session.runtime.diagnosticsSnapshot()
    precondition(receipt == .accepted || receipt == .rejected(.capacityExceeded))
    precondition(after.activeObjects == 2)
    var publications = [String]()
    if receipt == .accepted {
        for _ in 0..<2 { publications.append(await session.message().route) }
    }
    var row: [String: Any] = ["accepted": receipt == .accepted, "publications": publications]
    #if AXOLOTY_HOSTED_PUBLICATION_LIMITS
    let current = await session.runtime.peerTrackingSnapshot()!
    precondition(current.transportEpoch == original.transportEpoch)
    row["peerRetained"] = current.objects == original.objects
    #endif
    let reply = await session.receive(peerRoute(profile, "RSV", id: correlation), sensorPayload(profile), at: 1)
    let counts = await session.close(frames: 2)
    row["pendingPreserved"] = after.pendingRequests == 1 && reply == .accepted && counts == [0, 1]
    emit(input, row)
}

private func duplicates(_ input: Input, _ profile: WireProfile) async {
    let managed = input.name == "P6.managed"
    var session = await Session(profile, selectors: [.family(.advertise)], managed: managed)
    await session.start()
    let body = encodeObjectPayload(profile: profile, id: peerID, objectType: "axoloty.sensor.Node", managed: managed)
    let primary = peerRoute(profile, "ADV:CoatyObject")
    let routes = [peerRoute(profile, "ADV::axoloty.sensor.Node"), primary, primary]
    var outcomes = [String]()
    for (tick, route) in routes.enumerated() {
        outcomes.append(formatReceipt(await session.receive(route, body, at: tick)))
    }
    let objects = await session.runtime.diagnosticsSnapshot().activeObjects
    let deliveries = await session.close(frames: routes.count)
    emit(input, ["outcomes": outcomes, "deliveries": deliveries, "objects": objects])
}

private func correlations(_ input: Input, _ profile: WireProfile) async {
    // Count an unexpected Complete even if the rejection receipt was correct.
    var session = await Session(profile, selectors: [.family(.resolve), .family(.complete)])
    await session.start()
    await open(&session, input)
    let valid = peerRoute(profile, "RSV", id: correlation)
    let routes = [peerRoute(profile, "CPL", id: correlation), peerRoute(profile, "RSV", id: peerID), valid, valid]
    var outcomes = [String]()
    for (tick, route) in routes.enumerated() {
        if tick == 3 {
            let cancelled = await session.runtime.cancel(correlationID: correlation)
            precondition(cancelled)
        }
        outcomes.append(formatReceipt(await session.receive(route, sensorPayload(profile), at: tick)))
    }
    let receipt = await session.publish(request(Array(input.payload!), id: peerID))
    var reused = false
    if receipt == .accepted {
        let sent = await session.message()
        reused = sent.route.hasSuffix("/DSC/\(agent.uuidString)/\(peerID.uuidString)")
    }
    let deliveries = await session.close(frames: routes.count)
    emit(input, ["outcomes": outcomes, "deliveries": deliveries, "reused": reused])
}

@main
enum HostedConformance {
    static func main() async {
        let profile: WireProfile
        switch CommandLine.arguments[1] {
        case "zenoh": profile = .axoloty1CBOR
        case "mqtt": profile = .coaty3JSON
        default: fatalError("unknown transport")
        }
        let inputs = AnyIterator { readLine() }.map { try! JSONDecoder().decode(Input.self, from: Data($0.utf8)) }
        await discover(inputs.filter { $0.phase != "synthetic" }, profile)
        let controls = inputs.filter { $0.phase == "synthetic" }
        precondition(controls.prefix(6).map(\.name) == ["B2.fit", "B2.over", "B4.channel", "B1.fit", "B1.over", "B4.next"])
        await routes([[controls[0]]], profile)
        await routes([[controls[1]], [controls[2]]], profile)
        await routes([[controls[3]], [controls[4], controls[5]]], profile)
        for input in controls.dropFirst(6) {
            switch input.name {
            case "B3.128.2", "B3.129.2": await advertise(input, profile)
            case "P6.unleased", "P6.managed": await duplicates(input, profile)
            case "P7.correlation": await correlations(input, profile)
            default: fatalError("unexpected control: \(input.name)")
            }
        }
    }
}
