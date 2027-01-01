// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if ORDERED_READER
@_spi(AxolotyExperimental) import Axoloty
import AxolotyWire

/// Checks that need exact commit times. The script owns the executor's clock.
extension OrderedTrial {
    private static func host(_ definition: RuntimeDefinition, _ peer: Loopback, _ time: ScriptedTime) -> AxolotyRuntime {
        DashboardKind.reader.host(definition, peer, time)
    }

    /// Two leases and a Discover end in the same millisecond, 500 ms after the
    /// 32-bit clock wrapped. One sensor also returns in that millisecond, either
    /// after the executor noticed the expiry or before it.
    static func sameTick(_ definition: RuntimeDefinition) async throws(ControlFailure) {
        for isExpiryFirst in [true, false] {
            let start = UInt64(UInt32.max) - 499, end = start + 1_000
            let peer = Loopback(), time = ScriptedTime(at: start)
            let runtime = host(definition, peer, time)
            do {
                try await runtime.start()
                let two = Reader.Limits(keys: 2, batches: 8, changes: 8, bytes: 8192)
                try await runtime.withOrderedReader(objectTypes: types, objectID: sensor, channel: readings, limits: two) { reader in
                    var sent = await peer.withholdReply().makeAsyncIterator()
                    let round = try await reader.startWindow(timeout: 1_000)
                    _ = await sent.next()
                    var present = Set<Reader.Key>()
                    for name in [source, sibling] {
                        await peer.inject("ADV:CoatyObject/" + name, lease(1))
                        let batch = try await reader.read()
                        guard case .announced(let key, .leased) = batch.change else { fatalError("missing lease") }
                        precondition(batch.commitMS == start && key.sourceID == UUID16(parsing: name))
                        present.insert(key)
                    }
                    let both = present, first = both.first { $0.sourceID == sender }!
                    let waiting = Task { try await reader.next(untilMS: end) }
                    while await runtime.orderedReaderSnapshot().timedReads == 0 { await Task.yield() }
                    time.advance(to: end - 1)
                    let before = await runtime.orderedReaderSnapshot()
                    precondition(before.timedReads == 1 && before.keys == 2 && before.rounds == 1)
                    // The sweep and the read must both sleep until the end.
                    // Otherwise a sweep that is still awake runs first.
                    while time.sleepers < 2 { await Task.yield() }

                    time.advance(to: end, waking: isExpiryFirst)
                    if isExpiryFirst {
                        while await runtime.diagnosticsSnapshot().activeObjects > 0 { await Task.yield() }
                    }
                    await peer.inject("ADV:CoatyObject/" + source, lease(2))
                    if !isExpiryFirst {
                        while await runtime.orderedReaderSnapshot().changes < 2 { await Task.yield() }
                        time.advance(to: end)
                    }
                    // A commit at the limit belongs to the next read.
                    guard case .deadline = try await waiting.value else { fatalError("the read took a later commit") }
                    var expired = Set<Reader.Key>(), returned = false
                    for offset in 1...(isExpiryFirst ? 4 : 3) {
                        let batch = try await reader.read()
                        precondition(batch.commitMS == end && batch.ordinal == round.ordinal + 2 + UInt64(offset))
                        switch batch.change {
                        case .ended(.deadline):
                            precondition(offset == 1 && batch.round == round.ordinal)
                        case .removed(let keys, .expired):
                            precondition(keys.count == 1 && expired.isDisjoint(with: keys))
                            expired.formUnion(keys)
                            present.subtract(keys)
                        case .announced(let key, .leased):
                            precondition(key == first && batch.event?.value == lease(2))
                            precondition(expired.count == (isExpiryFirst ? 2 : 0))
                            returned = true
                            present.insert(key)
                        default: fatalError("unexpected \(batch.change)")
                        }
                    }
                    precondition(returned && present == [first])
                    precondition(expired == (isExpiryFirst ? both : both.subtracting([first])))
                    // The old lease cannot end the new one. That ends on its own.
                    time.advance(to: end + 950)
                    guard case .deadline = try await reader.next(untilMS: end + 950) else { fatalError("lease ended early") }
                    time.advance(to: end + 1_000)
                    let last = try await reader.read()
                    precondition(last.change == .removed([first], .expired) && last.commitMS == end + 1_000)
                }
                await runtime.orderedReaderSnapshot().expectEmpty()
                await runtime.close()
            } catch {
                throw ControlFailure(detail: "ordered same tick: \(error)")
            }
            print("Ordered W2 two leases, a round and a read ended in one tick after the wrap. expiryFirst=\(isExpiryFirst) kept the returning sensor.")
        }
    }

    /// Answers one millisecond before, at and after the end of a round. The
    /// executor has not run its timer when the answer arrives.
    static func commitTimes(_ definition: RuntimeDefinition) async throws(ControlFailure) {
        for elapsed: UInt64 in [4_999, 5_000, 5_001] {
            let peer = Loopback(), time = ScriptedTime()
            let runtime = host(definition, peer, time)
            do {
                try await runtime.start()
                try await runtime.withOrderedReader(
                    objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
                ) { reader in
                    var policy = RecoveryControl()
                    let submitted = policy.service(time.now)!
                    var sent = await peer.withholdReply().makeAsyncIterator()
                    let start = try await reader.startWindow()
                    guard let id = await sent.next() else { fatalError("missing Discover") }
                    let waiting = Task { try await reader.next(untilMS: 5_000) }
                    while await runtime.orderedReaderSnapshot().timedReads == 0 { await Task.yield() }
                    while time.sleepers < 1 { await Task.yield() }
                    time.advance(to: elapsed, waking: false)
                    await peer.resolve(id)
                    await peer.reading(1)
                    let result = try await waiting.value
                    var held: Reader.Batch
                    switch result {
                    case .batch(let answer):
                        guard elapsed == 4_999, case .answered = answer.change else { fatalError("unexpected \(answer.change)") }
                        precondition(answer.commitMS == elapsed && answer.round == start.ordinal)
                        precondition(policy.answer(submitted, at: answer.commitMS) && policy.known)
                        held = try await reader.read()
                    case .deadline:
                        precondition(elapsed >= 5_000)
                        let end = try await reader.read()
                        precondition(end.change == .ended(.deadline) && end.commitMS == elapsed && end.round == start.ordinal)
                        held = try await reader.read()
                    case .end: fatalError("a timed read ended the attachment")
                    }
                    guard case .reading = held.change, let event = held.event else { fatalError("late answer: \(held.change)") }
                    precondition(held.commitMS == elapsed && event.value == object(reading: 1))

                    // Apply that reading one full turn of a 32-bit clock later.
                    time.advance(to: elapsed + 1 << 32)
                    let age = reader.nowMS - held.commitMS
                    precondition(age == 1 << 32 && UInt32(truncatingIfNeeded: age) == 0)
                    var delayed = RecoveryControl()
                    delayed.reading(received: held.commitMS, applied: reader.nowMS)
                    precondition(delayed.stale && !delayed.fresh)
                }
                await runtime.orderedReaderSnapshot().expectEmpty()
                await runtime.close()
            } catch {
                throw ControlFailure(detail: "ordered commit times: \(error)")
            }
        }
        print("Ordered W6 commits at 4999/5000/5001 ms against a 5000 ms round and read, full wrap of a held reading passed.")
    }
}
#endif
