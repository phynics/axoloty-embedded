// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Runs the firmware's own session loop against a scripted carrier. Time moves
// only when the loop sleeps, so an outage of a minute costs no real time.

/// The scripted peer. The C tables take no context, so there is one per process.
private struct Peer {
    var nowUS: UInt64 = 5_000_000
    var waits = 0
    var offers = 0
    var accepted = 0
    var lastOfferMS: UInt64 = 0
    var pendingDiscovers = 0
    var log = ""
    /// The status of one direct offer at this time.
    var direct: (UInt64) -> Int32 = { _ in AXOLOTY_PUBLISH_ACCEPTED }
    var waiting: (UInt64) -> Int32 = { _ in AXOLOTY_ABI_STATUS_OK }
    /// The carrier reports a closed session from here on.
    var closesAtMS: UInt64 = 0
    var nowMS: UInt64 { nowUS / 1_000 }
}

private var peer = Peer()
private var directOnly = axoloty_publisher_v1(
    direct: { _, _, _, _, _ in
        peer.offers += 1
        peer.lastOfferMS = peer.nowMS
        let status = peer.direct(peer.nowMS)
        if status == AXOLOTY_PUBLISH_ACCEPTED { peer.accepted += 1 }
        return status
    },
    background: nil, take_completion: nil
)

private func discoverFrame(_ topic: UnsafeMutablePointer<UInt8>, _ topicLength: UnsafeMutablePointer<UInt32>,
                           _ payload: UnsafeMutablePointer<UInt8>, _ payloadLength: UnsafeMutablePointer<UInt32>) {
    #if canImport(_JSONCore)
    let query = Array(#"{"objectTypes":["axoloty.sensor.Node"]}"#.utf8), prefix = "coaty/3"
    #else
    let query: [UInt8] = [0xa1, 0x6b] + Array("objectTypes".utf8) + [0x81, 0x73] + Array("axoloty.sensor.Node".utf8)
    let prefix = "axoloty/1"
    #endif
    let tail = String(peer.pendingDiscovers, radix: 16)
    let correlation = "32400000-0000-4000-8000-" + String(repeating: "0", count: 12 - tail.count) + tail
    let route = Array("\(prefix)/axoloty-embedded/DSC/32400000-0000-4000-8000-0000000000f6/\(correlation)".utf8)
    for (index, byte) in route.enumerated() { topic[index] = byte }
    for (index, byte) in query.enumerated() { payload[index] = byte }
    topicLength.pointee = UInt32(route.count)
    payloadLength.pointee = UInt32(query.count)
}

/// Runs one session to its end and returns its counters.
private func session(direct: Bool, _ script: Peer) -> SensorNodeCounters {
    peer = script
    var platform = axoloty_platform_v1()
    platform.abi_version = AXOLOTY_PLATFORM_ABI_V1
    platform.struct_size = UInt32(MemoryLayout<axoloty_platform_v1>.size)
    platform.clock_now_microseconds = { _, time in time!.pointee = peer.nowUS; return AXOLOTY_ABI_STATUS_OK }
    platform.delay_ticks = { _, ticks in peer.nowUS += UInt64(ticks) * 1_000; return AXOLOTY_ABI_STATUS_OK }
    platform.write_log = { _, bytes, length in
        peer.log += String(decoding: UnsafeBufferPointer(start: bytes, count: Int(length)), as: UTF8.self)
        return AXOLOTY_ABI_STATUS_OK
    }
    platform.read_metrics = { _, metrics in metrics!.pointee = axoloty_platform_metrics_v1(); return AXOLOTY_ABI_STATUS_OK }
    platform.network_prepare = { _, _, result in result!.pointee = 3; return AXOLOTY_ABI_STATUS_OK }
    platform.network_cleanup = { _, result in result!.pointee = 0; return AXOLOTY_ABI_STATUS_OK }
    platform.device_display_name = { _, _, _, length in length!.pointee = 0; return AXOLOTY_ABI_STATUS_OK }

    var carrier = axoloty_carrier_v1()
    carrier.abi_version = AXOLOTY_CARRIER_ABI_V1
    carrier.struct_size = UInt32(MemoryLayout<axoloty_carrier_v1>.size)
    carrier.capabilities = 0x10 // AXOLOTY_CARRIER_CAP_PUBLISH, a cast macro Swift does not import
    carrier.supports_last_will = { _, supported in supported!.pointee = 0; return AXOLOTY_ABI_STATUS_OK }
    carrier.connect = { _, _ in AXOLOTY_ABI_STATUS_OK }
    carrier.subscribe = { _, _, _, _ in AXOLOTY_ABI_STATUS_OK }
    carrier.disconnect = { _ in AXOLOTY_ABI_STATUS_OK }
    carrier.publish = { _, _, _, _, _ in peer.waits += 1; return peer.waiting(peer.nowMS) }
    carrier.poll_one_event = { _, topic, _, topicLength, payload, _, payloadLength in
        if peer.nowMS >= peer.closesAtMS { return AXOLOTY_ABI_STATUS_CLOSED }
        guard peer.pendingDiscovers > 0 else { return AXOLOTY_ABI_STATUS_NO_EVENT }
        discoverFrame(topic!, topicLength!, payload!, payloadLength!)
        peer.pendingDiscovers -= 1
        return AXOLOTY_ABI_STATUS_OK
    }

    let bounds = EmbeddedApplicationRequirements.current
    let requirements = EmbeddedRequirements(
        platformCapabilities: 0, carrierCapabilities: 0,
        platformFunctions: 1 << 0 | 1 << 1 | 1 << 3 | 1 << 6 | 1 << 10 | 1 << 11 | 1 << 13,
        carrierFunctions: 1 << 0 | 1 << 2 | 1 << 3 | 1 << 5 | 1 << 6 | 1 << 8,
        maxTopicLength: bounds.maxTopicLength, maxPayloadSize: bounds.maxPayloadSize,
        applicationStateBytes: bounds.applicationStateBytes
    )
    var counters = SensorNodeCounters()
    var runtime = try! SensorNodeRuntime(
        registryID: ObjectID(uuid: SensorNodeIdentity.agent), wireCodec: WireCodec(profile: sensorNodeWireProfile())
    )
    withUnsafePointer(to: &directOnly) { publisher in
        if direct { carrier.publisher = publisher }
        withUnsafePointer(to: &platform) { platform in
            withUnsafePointer(to: &carrier) { carrier in
                let capabilities = EmbeddedCapabilities(
                    validatingPlatform: platform, carrier: carrier, requirements: requirements
                )!
                precondition(runSensorNodeSession(capabilities, runtime: &runtime, counters: &counters))
            }
        }
    }
    precondition(runtime.actionCount == 0)
    return counters
}

func runPublishing() {
    let start = Peer().nowMS
    let refuseFrom = { (from: UInt64, to: UInt64, status: Int32) in
        { (now: UInt64) in now >= from && now < to ? status : AXOLOTY_PUBLISH_ACCEPTED }
    }

    // Without the optional table every send waits, and one failure ends the session.
    var script = Peer()
    script.closesAtMS = start + 120_000
    script.waiting = { $0 >= start + 10_000 ? AXOLOTY_ABI_STATUS_FAILED : AXOLOTY_ABI_STATUS_OK }
    var counters = session(direct: false, script)
    precondition(peer.offers == 0 && counters.publishFailures == 1 && counters.publishRefused == 0)
    precondition(peer.nowMS < start + 10_100)

    // Healthy: only the startup Advertise waits. The record keeps its old shape.
    script = Peer()
    script.closesAtMS = start + 60_000
    script.pendingDiscovers = 3
    counters = session(direct: true, script)
    precondition(peer.waits == 2 && peer.accepted == Int(counters.readings) + 3 && counters.resolves == 3)
    precondition(counters.readings >= 29 && counters.publishRefused == 0 && counters.publishFailures == 0)
    precondition(peer.log.contains("sensor-node-metrics") && !peer.log.contains("publishRefused"))

    // Congestion for 18 s, as a drained 9 s pause can take: the session goes on.
    for status in [AXOLOTY_PUBLISH_REFUSED, AXOLOTY_PUBLISH_INDETERMINATE] {
        script = Peer()
        script.closesAtMS = start + 60_000
        script.direct = refuseFrom(start + 10_000, start + 28_000, status)
        counters = session(direct: true, script)
        precondition(peer.waits == 2 && counters.publishRefused >= 8 && counters.publishFailures == 0)
        precondition(counters.readings >= 29 && peer.accepted == Int(counters.readings - counters.publishRefused))
        precondition(peer.nowMS >= start + 60_000 && peer.log.contains("\"publishRefused\":\(counters.publishRefused)"))
    }

    // A refused reply is dropped, and answered again on the next request.
    script = Peer()
    script.closesAtMS = start + 1_000
    script.pendingDiscovers = 2
    script.direct = { _ in peer.offers == 2 ? AXOLOTY_PUBLISH_REFUSED : AXOLOTY_PUBLISH_ACCEPTED }
    counters = session(direct: true, script)
    precondition(peer.offers == 3 && peer.accepted == 2 && counters.resolves == 2 && counters.publishRefused == 1)

    // A lasting outage ends the session once, just past the limit.
    script = Peer()
    script.closesAtMS = start + 120_000
    script.direct = refuseFrom(start + 10_000, .max, AXOLOTY_PUBLISH_REFUSED)
    counters = session(direct: true, script)
    let silence = peer.nowMS - (start + 10_000)
    precondition(counters.publishFailures == 1 && silence >= 28_000 && silence <= 33_000)

    // A carrier failure is not a refusal.
    script = Peer()
    script.closesAtMS = start + 120_000
    script.direct = refuseFrom(start + 10_000, .max, AXOLOTY_ABI_STATUS_FAILED)
    counters = session(direct: true, script)
    precondition(counters.publishFailures == 1 && counters.publishRefused == 0 && peer.nowMS < start + 12_100)
    print("\(sensorNodeWireProfile()) passed waiting, direct, congested, refused reply and outage sessions")
}
