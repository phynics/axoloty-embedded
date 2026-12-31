// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if ORDERED_READER
@_spi(AxolotyExperimental) import Axoloty
import AxolotyWire
import Dispatch
import Foundation

extension OrderedTrial {
    static func localLimits(_ runtime: AxolotyRuntime, _ peer: Loopback) async throws(ControlFailure) {
        do {
            let bytes = object(reading: 1).count
            let two = Reader.Limits(keys: 2, batches: 8, changes: 8, bytes: 8192)
            try await runtime.withOrderedReader(objectTypes: types, sourceID: sender, channel: readings, limits: two) { fast in
                for cause: Reader.Limit in [.keys, .bytes, .changes] {
                    let small = Reader.Limits(
                        keys: 1, batches: 8, changes: cause == .changes ? 1 : 8, bytes: cause == .bytes ? bytes * 2 - 1 : 8192
                    )
                    try await runtime.withOrderedReader(objectTypes: types, sourceID: sender, channel: readings, limits: small) { slow in
                        for n: UInt8 in [1, 2] {
                            let input = object(reading: n, id: cause == .keys && n == 2 ? 3 : 2)
                            await peer.inject("CHN:" + readings + "/" + source, input)
                            let batch = try await fast.read()
                            precondition(batch.event?.value == input)
                        }
                        try await slow.expectGap(cause)
                    }
                }
                // Two keys fit. After one more reading there is room for one
                // change but the withdrawal costs two, even as a single batch.
                let small = Reader.Limits(keys: 2, batches: 8, changes: 2, bytes: 8192)
                try await runtime.withOrderedReader(objectTypes: types, sourceID: sender, channel: readings, limits: small) { slow in
                    var keys = [Reader.Key]()
                    for id: UInt8 in [2, 3] {
                        await peer.inject("ADV:CoatyObject/" + source, object(id: id))
                        let batch = try await slow.read()
                        let check = try await fast.read()
                        guard case .announced(let key, _) = batch.change else { fatalError("announcement") }
                        precondition(check.change == batch.change)
                        keys.append(key)
                    }
                    await peer.reading(3)
                    let third = try await fast.read()
                    precondition(third.change == .reading(keys[0]))
                    await peer.withdraw([3, 2, 3])
                    let full = try await fast.read()
                    precondition(full.change == .removed([keys[1], keys[0]], .withdrawn))
                    try await slow.expectGap(.changes)
                }
            }
            // The start marker fills the only slot. A committed answer
            // must retire the request even if nobody is waiting to read.
            let one = Reader.Limits(keys: 1, batches: 1, changes: 1, bytes: 8192)
            try await runtime.withOrderedReader(
                objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: one
            ) { paused in
                try await runtime.observe(.family(.resolve), from: .peers, overflow: .lossSensitive(capacity: 1)) { replies in
                    var witness = replies.makeAsyncIterator()
                    _ = try await paused.discover(payload: discover, timeoutMS: 5_000)
                    let committed = await witness.next()
                    precondition(committed?.value == object())
                    try await paused.expectGap(.batches)
                    let stats = await runtime.diagnosticsSnapshot()
                    precondition(stats.pendingRequests == 0)
                }
            }
            print("Ordered L1 one excess byte, key, change and two-key withdrawal each yielded one gap then end.")
        } catch {
            throw ControlFailure(detail: "ordered local limits: \(error)")
        }
    }

    // The acceptance callback is synchronous. Hold only this diagnostic
    // collector while the witness drains the other copies of its replies.
    static func collector(_ runtime: AxolotyRuntime, _ peer: LinkedPeer) async throws(ControlFailure) {
        do {
            try await runtime.observe(.family(.resolve), from: .peers, overflow: .lossSensitive(capacity: 8)) { replies in
                var witness = replies.makeAsyncIterator()
                let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
                let release = DispatchSemaphore(value: 0)
                let before = await runtime.diagnosticsSnapshot()
                let task = Task.detached {
                    var pause = true
                    return try await runtime.collect(
                        .discover(payload: discover), limit: 8, accepting: { _ in
                            if pause {
                                pause = false
                                entered.continuation.yield(())
                                entered.continuation.finish()
                                precondition(release.wait(timeout: .now() + 5) == .success)
                            }
                            return true
                        }, deadline: .now + .seconds(5)
                    )
                }
                let id = await peer.publication()
                for n: UInt8 in 1...10 {
                    let payload = versioned(1, extra: n)
                    await peer.carrier.inject("RSV/" + source + "/" + id, payload)
                    let received = await witness.next()
                    precondition(received?.value == payload)
                    if n == 1 {
                        var gate = entered.stream.makeAsyncIterator()
                        guard await gate.next() != nil else { fatalError("collector did not pause") }
                    }
                }
                let full = await runtime.diagnosticsSnapshot()
                release.signal()
                let result = try await task.value
                precondition(full.dispatchSaturation == before.dispatchSaturation + 1)
                precondition(result.completion == .limitReached && result.droppedReplies == 1)
                precondition(result.replies.map { SourceEvidence($0).extensionValue } == Array(1...8))
                print("Ordered L2 local scope limitReached replies=8 dropped=1 despite full sample.")
            }
        } catch {
            throw ControlFailure(detail: "collector saturation: \(error)")
        }
    }

    // Unread batches of a reader no longer use the values that all scopes
    // share. Six registrations still bound the runtime.
    static func reclaim(_ runtime: AxolotyRuntime, _ peer: Loopback) async throws(ControlFailure) {
        do {
            let before = await runtime.diagnosticsSnapshot()
            try await runtime.withOrderedReader(
                objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
            ) { reader in
                var sent = await peer.withholdReply().makeAsyncIterator()
                let start = try await reader.startWindow()
                guard let first = await sent.next() else { fatalError("missing request at capacity") }
                do {
                    try await runtime.withOrderedReader(objectTypes: types, limits: limits) { _ in
                        fatalError("admitted a seventh registration")
                    }
                } catch Reader.Failure.capacityExceeded {}
                let full = await runtime.diagnosticsSnapshot()
                precondition(full.pendingRequests == 1 && full.acceptedRequests == before.acceptedRequests + 1)

                // Cancelling just next() must detach, even before scope exit.
                // This is why racing next() against a clock loses the watch.
                let read = Task { try await reader.next() }
                read.cancel()
                let end = try await read.value
                let current = await reader.isCurrent(start)
                let released = await runtime.diagnosticsSnapshot()
                precondition(end == nil && !current && released.lifecycleState == .running)
                precondition(released.pendingRequests == 0 && released.cancelledRequests == before.cancelledRequests + 1)

                // Reuse the registration while the original scope is open.
                // No filler has drained and no other input has arrived.
                try await runtime.withOrderedReader(
                    objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
                ) { replacement in
                    var retry = await peer.withholdReply().makeAsyncIterator()
                    let next = try await replacement.startWindow()
                    guard let second = await retry.next(), first != second, let id = UUID16(parsing: second) else {
                        fatalError("registration was not reusable")
                    }
                    let cancelled = await runtime.cancel(correlationID: id)
                    let again = await runtime.cancel(correlationID: id)
                    let marker = try await replacement.read()
                    precondition(cancelled && !again && marker.change == .ended(.cancelled) && marker.round == next.ordinal)
                }
            }
            let after = await runtime.diagnosticsSnapshot()
            precondition(after.pendingRequests == 0 && after.cancelledRequests == before.cancelledRequests + 2)
            print("Ordered L2/L3 full scope pool, sixth registration reused, read=end explicit=cancelled.")
        } catch {
            throw ControlFailure(detail: "ordered registration reuse: \(error)")
        }
    }

    // Four scopes hold all 32 values that the scopes of a runtime share. The
    // same frames also fill one reader. A second reader has its own room.
    static func pressure(_ runtime: AxolotyRuntime, _ peer: Loopback, held: Int = 0) async throws(ControlFailure) {
        do {
            if held < 4 {
                try await runtime.observe(
                    .channel(identifier: "fill"), from: .peers, overflow: .lossSensitive(capacity: 8)
                ) { stream in
                    try await pressure(runtime, peer, held: held + 1)
                    var filler = stream.makeAsyncIterator()
                    for n: UInt8 in 1...8 {
                        let value = await filler.next()
                        precondition(value?.value == object(reading: n))
                    }
                }
                return
            }
            try await runtime.withOrderedReader(
                objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
            ) { reader in
                // The runtime takes eight unprocessed frames, so pace them.
                for n: UInt8 in 1...8 {
                    await peer.reading(n, channel: "fill")
                    await peer.reading(n)
                    let barrier = try await reader.read()
                    precondition(barrier.event?.value == object(reading: n))
                }
                try await reclaim(runtime, peer)
                // Leave six batches unread. A scoped collector then loses its
                // only reply. The reader keeps all of its own batches.
                for n: UInt8 in 1...6 { await peer.reading(n) }
                let dropped = try await runtime.collect(
                    .discover(payload: discover), limit: 1, deadline: .now + .milliseconds(250)
                )
                precondition(dropped.completion == .deadlineExpired && dropped.replies.isEmpty && dropped.droppedReplies == 1)
                let start = try await reader.discover(payload: discover, timeoutMS: 5_000)
                for n: UInt8 in 1...6 {
                    let value = try await reader.read()
                    precondition(value.event?.value == object(reading: n))
                }
                let started = try await reader.read()
                let answer = try await reader.read()
                guard case .answered = answer.change else { fatalError("reader lost its answer") }
                precondition(started.ordinal == start && answer.round == start)
                try await reader.complete(started)
            }
            let stats = await runtime.diagnosticsSnapshot()
            precondition(stats.pendingRequests == 0 && stats.dispatchSaturation == 1 && stats.ingressSaturation == 0)
            print("Ordered L2 scopes hold 32 of 32. Collector drops=1. Reader kept 6 readings and its answer, gaps=0.")
        } catch {
            throw ControlFailure(detail: "ordered shared pressure: \(error)")
        }
    }

    // The remaining shared limit counts keys, changes and bytes of readers
    // alone. Eight one-sensor dashboards cannot reach it, so use wide ones.
    static func sharedKeys(_ runtime: AxolotyRuntime, _ peer: Loopback) async throws(ControlFailure) {
        do {
            let wide = Reader.Limits(keys: 512, batches: 8, changes: 8, bytes: 8192)
            try await runtime.withOrderedReader(objectTypes: types, limits: wide) { one in
                try await runtime.withOrderedReader(objectTypes: types, limits: wide) { two in
                    var last = ""
                    for index in 0..<512 {
                        last = String(format: "32400000-0000-4000-8000-%012x", 4096 + index)
                        await peer.inject("ADV:CoatyObject/" + last, object())
                        for reader in [one, two] {
                            let batch = try await reader.read()
                            guard case .announced(let key, _) = batch.change else { fatalError("announcement") }
                            precondition(key.sourceID == UUID16(parsing: last))
                        }
                    }
                    try await runtime.withOrderedReader(objectTypes: types, channel: readings, limits: limits) { late in
                        await peer.reading(1)
                        try await late.expectGap(.shared)
                    }
                    // The full readers keep their keys and still hear them.
                    await peer.withdraw([2], from: last)
                    for reader in [one, two] {
                        let batch = try await reader.read()
                        guard case .removed(let keys, .withdrawn) = batch.change else { fatalError("withdrawal") }
                        precondition(keys.map(\.sourceID) == [UUID16(parsing: last)!])
                    }
                }
            }
            print("Ordered L2 1,024 keys in two readers. A third got one shared gap, the others continued.")
        } catch {
            throw ControlFailure(detail: "ordered shared keys: \(error)")
        }
    }
}
#endif
