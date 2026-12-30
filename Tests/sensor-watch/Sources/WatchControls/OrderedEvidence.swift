// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if ORDERED_READER
@_spi(AxolotyExperimental) import Axoloty
import AxolotyWire
import Dispatch
import Foundation

extension Reader {
    func startWindow(timeout: UInt32 = 5_000) async throws(Failure) -> Batch {
        let round = try await discover(payload: OrderedTrial.query, timeoutMS: timeout)
        let start = try await read()
        precondition(start.ordinal == round && start.round == round)
        precondition(start.change == .started(deadlineMS: start.commitMS + UInt64(timeout)))
        return start
    }

    func complete(_ start: Batch) async throws(Failure) {
        await finish(round: start.ordinal)
        let end = try await read()
        precondition(end.change == .ended(.completed) && end.round == start.ordinal)
    }
}

extension Loopback {
    func withdraw(_ ids: [UInt8], receipt: UInt32? = nil) {
        var bytes = [0xa1] + text("objectIds") + [0x80 + UInt8(ids.count)]
        for id in ids { bytes += identifier(id) }
        inject("DAD/" + source, bytes, receipt: receipt)
    }
}

extension OrderedTrial {
    // W1/W8 deliberately remove the provisioned-source filter and allow a
    // second key. Both versions must survive even when projection fails.
    static func immediate(_ runtime: AxolotyRuntime, _ peer: Loopback, first: Bool) async throws(ControlFailure) {
        do {
            let two = Reader.Limits(keys: 2, batches: 8, changes: 8, bytes: 8192)
            try await runtime.withOrderedReader(objectTypes: types, objectID: sensor, channel: readings, limits: two) { reader in
                await peer.planConflict(announceFirst: first)
                let begin = ContinuousClock.now
                let start = try await reader.startWindow()
                precondition(start.ordinal == 1)
                var entries = [Reader.Key: SourceEvidence]()
                var seen = [Int]()
                var firstProjection: Duration?
                for index in 0..<4 {
                    let batch = try await reader.read()
                    precondition(batch.ordinal == start.ordinal + UInt64(index + 1))
                    precondition(batch.generation == start.generation && batch.round == start.ordinal)
                    guard let event = batch.event else { fatalError("missing envelope") }
                    if index == (first ? 0 : 3) {
                        guard case .announced(let key, .tracked) = batch.change else { fatalError("missing announcement") }
                        precondition(key.sourceID == sender && key.objectID == sensor && event.value == object())
                        continue
                    }
                    guard case .answered(let key) = batch.change else { fatalError("missing answer") }
                    let evidence = SourceEvidence(event.value, sourceID: event.context.sourceID)
                    precondition(key.objectID == sensor && key.sourceID == event.context.sourceID)
                    precondition(evidence.key.object == UUID(uuid: sensor.bytes) && event.context.isTracked == nil)
                    entries[key] = evidence
                    seen.append(evidence.extensionValue)
                    if seen.count == 1 {
                        precondition(evidence.project() == evidence.key && key.sourceID == sender)
                        firstProjection = begin.duration(to: .now)
                    }
                    if seen.count == 3 {
                        precondition(entries.count == 2 && seen == [1, 2, 3])
                        let own = entries.first { $0.key.sourceID == sender }!.value
                        let other = entries.first { $0.key.sourceID == UUID16(parsing: sibling) }!.value
                        precondition(own.payload == versioned(1, extra: 2) && own.project() == own.key)
                        precondition(other.payload == versioned(9, extra: 3) && other.project() == nil)
                        let elapsed = begin.duration(to: .now)
                        print("Ordered W1 first=\(first) firstUsable=\(firstProjection!)")
                        print("Ordered W8 first=\(first) replyBytes=\(own.payload.count + other.payload.count) bothChecked=\(elapsed)")
                    }
                }
                try await reader.complete(start)
            }
            let sends = await peer.sendCount
            precondition(sends == 1)
        } catch {
            throw ControlFailure(detail: "ordered immediate: \(error)")
        }
    }

    // Receipt timestamps can tie and wrap independently of executor ordinals.
    // The unleased trial sensor never generates a managed lease expiry.
    static func membership(_ runtime: AxolotyRuntime, _ peer: Loopback, replaced: Bool) async throws(ControlFailure) {
        do {
            let two = Reader.Limits(keys: 2, batches: 8, changes: 8, bytes: 8192)
            try await runtime.withOrderedReader(objectTypes: types, objectID: sensor, channel: readings, limits: two) { reader in
                await peer.withdraw([2], receipt: .max)
                let route = "ADV:CoatyObject/" + source
                await peer.inject(route, replaced ? lease(1) : object(), receipt: .max)
                let announcement = try await reader.read()
                guard case .announced(let key, _) = announcement.change else { fatalError("boot withdrawal") }
                precondition(announcement.ordinal == 1 && announcement.event?.context.receiptTimeMS == .max)
                var publication = await peer.withholdReply().makeAsyncIterator()
                let old = try await reader.startWindow()
                let id = await publication.next()!
                if replaced {
                    await peer.inject(route, lease(2, type: "other"), receipt: .max)
                } else {
                    // The unleased duplicate never becomes a replacement.
                    await peer.inject(route, object(type: "other"), receipt: .max)
                    await peer.withdraw([2], receipt: .max)
                }
                let removal = try await reader.read()
                precondition(removal.change == .removed([key], replaced ? .replaced : .withdrawn),
                             "replaced=\(replaced) received \(removal.change)")
                await peer.inject("RSV/" + source + "/" + id, object(), receipt: 0)
                await peer.inject("RSV/" + sibling + "/" + id, object(), receipt: 0)
                let other = try await reader.read()
                guard case .answered(let siblingKey) = other.change else { fatalError("lost sibling") }
                precondition(siblingKey.sourceID == UUID16(parsing: sibling) && siblingKey.objectID == sensor)
                precondition(other.round == old.ordinal && other.event?.context.receiptTimeMS == 0)
                precondition(other.ordinal == removal.ordinal + 1 && other.commitMS >= removal.commitMS)
                try await reader.complete(old)
                let current = try await reader.startWindow()
                let answer = try await reader.read()
                precondition(answer.change == .answered(key) && answer.round == current.ordinal)
                try await reader.complete(current)
            }
            print("Ordered W2/W4 receipt tie and wrap, boot withdrawal, replaced=\(replaced), sibling and next round passed.")
        } catch {
            throw ControlFailure(detail: "ordered membership: \(error)")
        }
    }

    // The physical sensor is unleased. Exercise managed presence only on
    // a separate runtime, using a 1,000 ms lease and a one-byte owner epoch.
    static func lease(_ epoch: UInt8, type: String = "axoloty.sensor.Node") -> [UInt8] {
        var bytes = object(type: type)
        bytes[0] = 0xa3
        bytes += text("leaseMs") + [0x19, 0x03, 0xe8]
        bytes += text("ownerEpoch") + [epoch]
        return bytes
    }

    static func renew(_ runtime: AxolotyRuntime, _ peer: Loopback) async throws(ControlFailure) {
        do {
            try await runtime.withOrderedReader(
                objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
            ) { reader in
                let route = "ADV:CoatyObject/" + source
                await peer.inject(route, lease(3))
                let first = try await reader.read()
                guard case .announced(let key, .leased) = first.change else { fatalError("missing lease") }
                await peer.interrupt()
                let reset = try await reader.read()
                precondition(reset.change == .interrupted)
                await runtime.reconnect()
                let resumed = try await reader.read()
                precondition(resumed.change == .resumed)
                try await runtime.withOrderedReader(
                    objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
                ) { fresh in
                    await peer.inject(route, lease(3), receipt: 42)
                    let renewal = try await reader.read()
                    precondition(renewal.change == .renewed(key, receiptMS: 42, leaseMS: 1_000, ownerEpoch: 3))
                    precondition(renewal.event == nil && renewal.generation == reset.generation)
                    await peer.inject(route, lease(4))
                    let new = try await fresh.read()
                    let update = try await reader.read()
                    precondition(new.ordinal == 1 && new.change == .announced(key, .leased) && update.change == new.change)
                    precondition(new.lifetime != first.lifetime && new.event?.value == lease(4))
                }
                let ended = try await reader.read()
                precondition(ended.change == .removed([key], .expired))
                await peer.inject(route, lease(5))
                let returned = try await reader.read()
                precondition(returned.change == .announced(key, .leased) && returned.ordinal > ended.ordinal)
                print("Ordered W2/W3 managed renewal only on continuing reader, expiry then later announcement.")
            }
        } catch {
            throw ControlFailure(detail: "ordered renewal: \(error)")
        }
    }

    // Use the control's fixture clock for the retry schedule. Real executor
    // windows remain five seconds and are completed after a matching answer.
    static func recovery(_ runtime: AxolotyRuntime, _ peer: Loopback) async throws(ControlFailure) {
        do {
            let before = await peer.sendCount
            try await runtime.withOrderedReader(
                objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
            ) { reader in
                var policy = RecoveryControl()
                let route = "CHN:" + readings + "/"
                await peer.inject(route + sibling, object(reading: 1))
                await peer.inject(route + source, object(reading: 1, id: 3))
                await peer.inject(route + source, object(reading: 1, type: "other"))
                await peer.inject(route + source, object())
                let invalid = try await reader.read()
                precondition(invalid.ordinal == 1 && invalid.event?.value == object())
                precondition(sequence(invalid.event!.value, from: sender) == nil)
                // An old receipt cannot be fresh at commit. This sample is
                // independent of the simulated retry clock below.
                let nowMS = DispatchTime.now().uptimeNanoseconds / 1_000_000
                let old = UInt32(truncatingIfNeeded: nowMS &- 8_000)
                await peer.inject(route + source, object(reading: 2), receipt: old)
                let delayed = try await reader.read()
                let age = UInt32(truncatingIfNeeded: delayed.commitMS) &- delayed.event!.context.receiptTimeMS
                precondition(delayed.event?.value == object(reading: 2) && age >= 8_000)
                var late = RecoveryControl()
                late.reading(received: 0, applied: UInt64(age))
                precondition(late.stale && !late.fresh)
                for tick in 0...11 {
                    let now = UInt64(tick) * 1_000
                    if tick == 0 || tick == 7 {
                        await peer.reading(UInt8(tick))
                        let batch = try await reader.read()
                        guard case .reading(let key) = batch.change, let event = batch.event else { fatalError("reading") }
                        precondition(key.objectID == sensor && key.sourceID == sender)
                        precondition(sequence(event.value, from: event.context.sourceID) == UInt32(tick))
                        policy.reading(received: now, applied: now)
                    }
                    let round = policy.service(now)
                    precondition((round != nil) == [0, 6, 11].contains(tick))
                    if let round {
                        let start = try await reader.startWindow()
                        let answer = try await reader.read()
                        guard case .answered(let key) = answer.change else { fatalError("recovery reply") }
                        precondition(key.sourceID == sender && key.objectID == sensor && answer.event?.value == object())
                        precondition(answer.round == start.ordinal && answer.commitMS < start.commitMS + 5_000)
                        precondition(policy.answer(round, at: now) && policy.fresh == (tick != 6))
                        try await reader.complete(start)
                    }
                }
                precondition(policy.fresh && policy.known && policy.active == nil)
            }
            let sends = await peer.sendCount
            precondition(sends - before == 3)
            print("Ordered W5/W7 no link event, fixture starts=0,6000,11000 stale after second Resolve.")
        } catch {
            throw ControlFailure(detail: "ordered recovery: \(error)")
        }
    }

    // The executor must wake the reader on a completely silent window.
    // Only executor markers use the real monotonic clock.
    static func silentDeadline(_ runtime: AxolotyRuntime, _ peer: Loopback) async throws(ControlFailure) {
        do {
            let before = await runtime.diagnosticsSnapshot()
            try await runtime.withOrderedReader(
                objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
            ) { reader in
                var policy = RecoveryControl()
                let first = policy.service(0)!
                var sent = await peer.withholdReply().makeAsyncIterator()
                let start = try await reader.startWindow()
                guard let id = await sent.next() else { fatalError("missing silent Discover") }
                for tick in 1...4 {
                    precondition(policy.service(UInt64(tick) * 1_000) == nil)
                }
                let end = try await reader.read()
                precondition(end.change == .ended(.deadline) && end.round == start.ordinal)
                precondition(end.commitMS >= start.commitMS + 5_000 && end.generation == start.generation)
                let expired = await runtime.diagnosticsSnapshot()
                precondition(expired.pendingRequests == 0 && expired.expiredRequests == before.expiredRequests + 1)

                let retry = policy.service(5_000)!
                var retried = await peer.withholdReply().makeAsyncIterator()
                let next = try await reader.startWindow()
                guard let retryID = await retried.next(), retryID != id,
                      let correlation = UUID16(parsing: retryID) else { fatalError("missing fresh Discover") }
                await reader.finish(round: start.ordinal)
                // A queued answer could hide a finish that ended the wrong round.
                let pending = await runtime.diagnosticsSnapshot()
                precondition(pending.pendingRequests == 1)
                await peer.inject("RSV/" + source + "/" + retryID, object())
                let answer = try await reader.read()
                guard case .answered = answer.change, let event = answer.event else { fatalError("missing retry answer") }
                precondition(answer.round == next.ordinal && event.context.correlationID == correlation)
                precondition(event.value == object())
                precondition(!policy.answer(first, at: 5_000) && policy.answer(retry, at: 5_000))
                try await reader.complete(next)
                precondition(policy.service(6_000) == nil && policy.stale && policy.known && !policy.fresh)
            }
            let after = await runtime.diagnosticsSnapshot()
            precondition(after.pendingRequests == 0 && after.acceptedRequests == before.acceptedRequests + 2)
            print("Ordered W5/W7 silent deadline, fresh retry, missing first reading stale despite Resolve.")
        } catch {
            throw ControlFailure(detail: "ordered silent deadline: \(error)")
        }
    }
}
#endif
