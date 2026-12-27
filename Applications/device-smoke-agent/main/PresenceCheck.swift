// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if AXOLOTY_PRESENCE_CHECK
import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyWire

private func nowMS(_ seam: DeviceSmokeSeam) -> UInt64 {
    UInt64(seam.nowMicroseconds()) / 1_000
}

/// Log a complete observation with one console write. This also bounds the
/// time between sampling the observer clock and returning to its expiry pass.
private func report(_ event: StaticString, _ session: borrowing PresenceSession, _ seam: DeviceSmokeSeam,
                    _ gaps: UInt32, _ now: UInt64) {
    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 320) { line in
        var offset = 0
        func append(_ text: StaticString) {
            for index in 0..<text.utf8CodeUnitCount {
                line[offset] = text.utf8Start[index]
                offset += 1
            }
        }
        func field(_ key: StaticString, _ value: UInt32) {
            append(key)
            var divisor: UInt32 = 1
            while value / divisor >= 10 { divisor *= 10 }
            while divisor != 0 {
                line[offset] = 48 + UInt8(value / divisor % 10)
                offset += 1
                divisor /= 10
            }
        }
        append("{\"presence\":\"")
        append(event)
        field("\",\"ms\":", UInt32(truncatingIfNeeded: now))
        field(",\"epoch\":", session.epoch)
        field(",\"peer\":", session.peerEpoch)
        field(",\"lease\":", PresenceSchedule.leaseMS)
        field(",\"interval\":", PresenceSchedule.intervalMS)
        field(",\"next\":", UInt32(truncatingIfNeeded: session.schedule.nextMS))
        field(",\"slots\":", session.slots)
        field(",\"rows\":", UInt32(session.runtime.state.activeAssociations))
        field(",\"queueGaps\":", gaps)
        field(",\"heapMin\":", seam.minFreeInternalHeap())
        field(",\"stackMin\":", seam.mainStackHighWater())
        append("}\n")
        line[offset] = 0
        seam.print(UnsafeRawPointer(line.baseAddress!).assumingMemoryBound(to: CChar.self))
    }
}

/// The owner advertises on each new connection, then returns to its original
/// phase. The observer must remain continuously connected to judge silence.
func runPresenceCheck(_ seam: DeviceSmokeSeam, queueGaps: () -> UInt32) {
    let owner = seam.networkRole() == 1
    guard seam.networkPrepare(30_000) & 3 == 3 else { return }
    defer { _ = seam.networkCleanup() }
    // The duration of network bring-up supplies a per-boot incarnation for
    // this fixture. The runner rejects a collision between successive boots.
    let epoch = UInt32(seam.nowMicroseconds() % 2_147_483_647) + 1
    var session = PresenceSession(owner: owner, epoch: epoch, startMS: nowMS(seam))
    report("boot", session, seam, queueGaps(), nowMS(seam))
    while true {
        if seam.carrier.connect(10_000) != 0 {
            servePresence(owner, &session, seam, queueGaps)
            report("offline", session, seam, queueGaps(), nowMS(seam))
            session.runtime.suspendPresence()
            _ = seam.carrier.disconnect()
            if !owner { return }
        }
        seam.delay(500)
    }
}

@inline(never)
private func servePresence(_ owner: Bool, _ session: inout PresenceSession, _ seam: DeviceSmokeSeam,
                           _ queueGaps: () -> UInt32) {
    let interest: StaticString = owner ? "axoloty/1/presence/ADV:IoActor/*" : "axoloty/1/presence/ADV:IoSource/*"
    guard seam.carrier.subscribe(interest.utf8Start, Int32(interest.utf8CodeUnitCount), 10_000) != 0 else { return }
    let publish: PresencePublish = { seam.carrier.publish($0, $1, $2, $3) != 0 }
    let start = nowMS(seam)
    let time = UInt32(truncatingIfNeeded: start)
    session.runtime.resumePresence(nowMS: time)
    guard session.advertise(owner ? .control : .actor, now: time, publish: publish) else { return }
    if owner {
        _ = session.schedule.due(at: start)
        guard session.advertise(.leased, now: time, publish: publish) else { return }
    }
    report("online", session, seam, queueGaps(), start)
    var nextProbe = start + 500
    var associated = false
    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: WireBufferConfig.maxTopicLength) { topic in
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: WireBufferConfig.maxPayloadSize) { payload in
            while true {
                let now = nowMS(seam)
                let tick = UInt32(truncatingIfNeeded: now)
                while let expired = session.runtime.expirePresence(nowMS: tick) {
                    guard expired.sourceID == PresenceObject.leased.owner, expired.objectID == PresenceObject.leased.id else { return }
                    report("expired", session, seam, queueGaps(), now)
                }
                if owner && session.schedule.due(at: now) {
                    guard session.advertise(.leased, now: tick, publish: publish) else { return }
                    report("sent", session, seam, queueGaps(), now)
                }
                if now >= nextProbe {
                    guard seam.carrier.waitForReconnect(10) != 0 else { return }
                    nextProbe = now + 500
                }
                var length: Int32 = 0
                var count: Int32 = 0
                let result = seam.carrier.pollOneEvent(topic.baseAddress!, Int32(topic.count), &length,
                                                       payload.baseAddress!, Int32(payload.count), &count)
                if result == 0 { seam.delay(5); continue }
                guard result == 1 else { return }
                if owner { continue }
                guard let receipt = session.receive(topic: topic.baseAddress!, length: Int(length),
                    payload: payload.baseAddress!, count: Int(count), now: tick) else { return }
                switch receipt {
                case .control: report("control", session, seam, queueGaps(), now)
                case .renewed: report("renewed", session, seam, queueGaps(), now)
                case .released: report("released", session, seam, queueGaps(), now)
                case .announced:
                    report("announced", session, seam, queueGaps(), now)
                    if !associated {
                        guard session.associate(now: tick, publish: publish) else { return }
                        associated = true
                        report("associated", session, seam, queueGaps(), now)
                    }
                }
            }
        }
    }
}
#endif
