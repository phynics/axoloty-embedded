// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Reuse the independent two-pass fixture writer in Boundaries.swift. The
// sensor can change its workspace and field order without changing the oracle.
private func checkEncodingBounds() {
    let bound = SensorNodeTiming.nameCapacity
    let names: [[UInt8]] = [
        [], Array("probe".utf8), Array("é🙂一".utf8), [0x20, 0x22, 0x5c, 10, 13, 8, 12],
        Array(repeating: 0, count: bound), Array(repeating: 0x61, count: bound),
        Array(repeating: 0x1b, count: bound), [0xc3, 0xa9] + Array(repeating: 0x7f, count: bound - 2)
    ]
    let malformed: [[UInt8]] = [[0x80], [0xc0, 0x80], [0xff, 0x41], [0xed, 0xa0, 0x80], [0xf4, 0x90, 0x80, 0x80]]
    // Keep sequences representable on both supported integer widths (#222).
    let readings: [(sequence: UInt32, value: Int)?] = [
        nil, (0, 0), (23, -24), (24, 24), (1234, 99), (65_536, Int(Int32.min)),
        (UInt32(Int32.max), Int.min), (UInt32(Int32.max), Int.max)
    ]
    let limit = Int(EmbeddedApplicationRequirements.current.maxPayloadSize)
    var trials = 0
    for (index, bytes) in (names + malformed).enumerated() {
        for reading in readings {
            let expected = index < names.count
                ? objectPayload(id: SensorNodeIdentity.object, type: "axoloty.sensor.Node", name: bytes, reading: reading)
                : nil
            bytes.withSlice { name in
                for capacity in 0...limit {
                    var output = [UInt8](repeating: 0xa5, count: limit + 2)
                    let count = output.withUnsafeMutableBufferPointer { storage in
                        encodeSensorObjectPayload(into: storage.baseAddress! + 1, capacity: capacity,
                                                  name: name, reading: reading)
                    }
                    precondition(output[0] == 0xa5 && output[(capacity + 1)...].allSatisfy { $0 == 0xa5 })
                    if let expected, capacity >= expected.count {
                        precondition(count == expected.count && output[1...expected.count].elementsEqual(expected))
                    } else {
                        precondition(count == nil)
                    }
                    trials += 1
                }
            }
        }
    }
    print("\(sensorNodeWireProfile()) passed \(trials) encoder capacity and byte checks")
}

// Drive the same send and receive helpers as the firmware. Keep a pending
// Discover alive while two failed encodes reuse the incoming request buffer.
func runEncoding(_ capabilities: EmbeddedCapabilities) {
    checkEncodingBounds()
    var runtime = sensorRuntime()
    var counters = SensorNodeCounters()
    var topic = [UInt8](repeating: 0, count: 128)
    var payload = [UInt8](repeating: 0, count: 512)
    let name = sensorNodeSlice("probe")
    let expected = objectPayload(id: SensorNodeIdentity.object, type: "axoloty.sensor.Node")
    publications.removeAll()
    let advertised = sensorPayload()
    advertised.withSlice { object in
        let operation = ProtocolLocalOperation.advertise(sourceID: SensorNodeIdentity.agent, payload: object)
        precondition(sendSensorOperation(operation, runtime: &runtime, carrier: capabilities.carrier,
                                         topic: &topic, topicCapacity: 128, nowMS: 1) == .sent)
    }
    precondition(publications.map(\.payload) == [expected, expected])
    publications.removeAll()

    #if canImport(_JSONCore)
    let query = Array(#"{"objectTypes":["axoloty.sensor.Node"]}"#.utf8)
    #else
    let query: [UInt8] = [0xa1, 0x6b] + Array("objectTypes".utf8) + [0x81, 0x73] + Array("axoloty.sensor.Node".utf8)
    #endif
    precondition(open(&runtime, query, id: peerID, now: 2))
    let pending = runtime.state.pendingCorrelations
    precondition(pending == 1)
    let recovery = "32400000-0000-4000-8000-000000002001"
    func resolve(_ displayName: ByteSlice, capacity: Int, now: UInt32, correlation: String = request) -> Bool {
        let route = peerFrame("DSC", query, "/" + correlation).topic
        topic.replaceSubrange(0..<route.utf8.count, with: route.utf8)
        payload.replaceSubrange(0..<query.count, with: query)
        return serveSensorFrame(
            topic: &topic, topicLength: route.utf8.count, topicCapacity: 128,
            payload: &payload, payloadLength: query.count, payloadCapacity: capacity,
            name: displayName, platform: capabilities.platform, carrier: capabilities.carrier,
            runtime: &runtime, counters: &counters, nowMS: now
        ) == .sent
    }
    precondition(!resolve(name, capacity: expected.count - 1, now: 3))
    precondition(publications.isEmpty && runtime.actionCount == 0 && runtime.state.pendingCorrelations == pending)
    precondition([UInt8(0x80)].withSlice { !resolve($0, capacity: 512, now: 4) })
    precondition(publications.isEmpty && runtime.actionCount == 0 && runtime.state.pendingCorrelations == pending)
    precondition(resolve(name, capacity: expected.count, now: 5, correlation: recovery))
    let agent = "32400000-0000-4000-8000-000000000101"
    precondition(publications.map(\.topic) == ["\(prefix)/axoloty-embedded/RSV/\(agent)/\(recovery)"])
    precondition(publications.map(\.payload) == [expected] && counters.resolves == 1)
    precondition(runtime.cancel(correlationID: peerID))
    publications.removeAll()

    let reading = (sequence: UInt32(42), value: -7)
    let count = encodeSensorObjectPayload(into: &payload, capacity: 512, name: name, reading: reading)!
    Array(payload.prefix(count)).withSlice { object in
        let operation = ProtocolLocalOperation.channel(sourceID: SensorNodeIdentity.agent, payload: object,
                                                       identifier: sensorNodeSlice(SensorNodeIdentity.channel))
        precondition(sendSensorOperation(operation, runtime: &runtime, carrier: capabilities.carrier,
                                         topic: &topic, topicCapacity: 128, nowMS: 6) == .sent)
    }
    let channel = objectPayload(id: SensorNodeIdentity.object, type: "axoloty.sensor.Node", reading: reading)
    precondition(publications.map(\.payload) == [channel] && runtime.actionCount == 0)
    print("\(sensorNodeWireProfile()) passed Advertise, failed Resolve, recovery and Channel byte checks")
}
