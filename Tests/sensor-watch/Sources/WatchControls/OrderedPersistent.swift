// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if ORDERED_READER
@_spi(AxolotyExperimental) import Axoloty
import AxolotyWire
import Dispatch
import Foundation

extension DashboardKind {
    static let reader = Self(
        name: "reader", hasNotices: true,
        host: { definition, peer, time in
            AxolotyRuntime(
                definition: definition, transport: peer,
                nowMS: { time.now }, sleepUntilMS: { await time.sleepRuntime(until: $0) }
            )
        },
        check: { runtime, isAttached in
            let held = await runtime.orderedReaderSnapshot()
            if isAttached {
                precondition(held.registrations == 1 && held.rounds <= 1 && held.timedReads <= 1 && held.keys <= 1, "\(held)")
            } else {
                held.expectEmpty()
            }
        }
    ) { model, runtime async throws(ControlFailure) in
        try await ReaderDashboard(model).run(runtime)
    }
}

extension Reader.Snapshot {
    /// No reader, queue, round or timer is left.
    func expectEmpty() {
        precondition(registrations == 0 && keys == 0 && batches == 0 && changes == 0 && bytes == 0, "\(self)")
        precondition(rounds == 0 && timedReads == 0 && !hasDeadlineTask && repeatEntries == 0, "\(self)")
    }
}

extension PersistentTrial {
    /// The same script, limits, clock and faults for the ordered reader.
    static func compare(
        _ scopes: PersistentScript.Outcome, _ definition: RuntimeDefinition
    ) async throws(ControlFailure) {
        let reader = try await PersistentScript.run(.reader, definition)
        report("reader", reader)
        precondition(reader.starts == common + [340, 345, 371], "\(reader.starts)")
        precondition(reader.shownAfterLoss == 0 && reader.saturationLosses == 0)
        // Every wake-up came from a read of Core, none from a timer of its own.
        precondition(reader.applicationWaits == 0 && reader.activity.services >= reader.samples.count)
        precondition(reader.samples.count == scopes.samples.count)
        for (one, other) in zip(scopes.samples, reader.samples) {
            switch one.second {
            // The stalled scopes showed old readings until the next one.
            case 341: precondition(one.view.sequence != other.view.sequence)
            // Only the scopes compete for the full pool, then recover.
            case 350..<360: precondition(!one.view.isFresh && other.view.isFresh && other.view.presence == .present)
            // The scopes discard the reading that came before their timer.
            case 371: precondition(!one.view.isFresh && other.view.isFresh)
            default: precondition(one == other, "scopes \(one) reader \(other)")
            }
        }
        let unlike = zip(scopes.samples, reader.samples).filter { $0 != $1 }.map(\.0.second)
        print("Persistent views differ at \(unlike.count) of \(reader.samples.count) seconds: \(unlike)")
        try await unseen(.reader)
    }

    /// The reader on the runtime's own clock in real time. Timers now fire
    /// late, and a round of Core ends after the same round of the policy.
    static func runRealTime() async throws(ControlFailure) {
        let peer = Loopback(), screen = Screen()
        let clock = DashboardClock(
            now: { DispatchTime.now().uptimeNanoseconds / 1_000_000 },
            wait: { _ in fatalError("the reader dashboard used a timer of its own") }
        )
        do {
            let runtime = AxolotyRuntime(definition: try definition(), transport: peer)
            try await runtime.withRunning { runtime in
                var requests = await peer.takeRequests().makeAsyncIterator()
                let dashboard = DashboardKind.reader.start(DashboardModel(clock: clock, screen: screen), runtime)
                var starts = [UInt64](), id = ""
                for _ in 0..<3 {
                    guard let next = await requests.next() else { fatalError("missing Discover") }
                    precondition(next != id)
                    id = next
                    starts.append(clock.now())
                }
                precondition(screen.view == SensorView())
                await peer.resolve(id)
                await peer.reading(1)
                await screen.until { view, _ in view.presence == .present && view.isFresh }
                dashboard.cancel()
                if let failure = await dashboard.value { throw failure }
                await DashboardKind.reader.check(runtime, false)
                let stats = await runtime.diagnosticsSnapshot()
                precondition(stats.acceptedRequests == 3 && stats.pendingRequests == 0)
                print("Persistent reader in real time asked after \(starts.map { $0 - starts[0] }) ms and recovered.")
            }
        } catch {
            throw ControlFailure(detail: "real time: \(error)")
        }
    }
}

extension ResourceTrial {
    /// On a transport that reports links the runtime remembers who answered
    /// an open Discover. Cancel a request with 256 answers and count what
    /// stays, with no further traffic.
    static func runCache(byReader: Bool) async throws(ControlFailure) {
        let peer = LinkedPeer()
        do {
            let runtime = AxolotyRuntime(definition: try PersistentTrial.definition(), transport: peer)
            try await runtime.start()
            // The first use of each path fills caches of the Swift runtime.
            for _ in 0..<2 {
                try await cancelAnswered(runtime, peer, byReader: byReader)
                try await dropCache(runtime, peer)
            }
            try await Task.sleep(for: quiet)
            let before = await LiveMemory.settled()
            let held = try await cancelAnswered(runtime, peer, byReader: byReader)
            try await Task.sleep(for: quiet)
            let left = await LiveMemory.settled() - before
            let name = byReader ? "reader" : "scopes"
            print("Resources \(name) cache of 256 answers: \(held) after cancel: \(left)")
            // A set of 256 pairs of identifiers needs at least 8 KiB. Only a
            // cache that was there before the cancel can prove its release.
            precondition(held.bytes >= 8_192, "\(name) request held \(held)")
            precondition(byReader ? left.bytes < 4_096 : left.bytes >= 8_192, "\(name) keep \(left)")
            await runtime.close()
        } catch {
            throw ControlFailure(detail: "cache: \(error)")
        }
    }

    /// Any new Discover drops the cache of an abandoned one. The round of a
    /// reader then removes its own.
    private static func dropCache(_ runtime: AxolotyRuntime, _ peer: LinkedPeer) async throws(ControlFailure) {
        do {
            try await runtime.withOrderedReader(objectTypes: OrderedTrial.types) { reader in
                let round = try await reader.discover(payload: discover, timeoutMS: 5_000)
                _ = await peer.publication()
                await reader.finish(round: round)
            }
        } catch {
            throw ControlFailure(detail: "drop earlier request: \(error)")
        }
    }

    /// A finished task keeps its own memory until its handle is gone. This
    /// function returns first, so the caller counts only what Core keeps.
    /// Returns what the answers added while the request was open.
    @discardableResult
    private static func cancelAnswered(
        _ runtime: AxolotyRuntime, _ peer: LinkedPeer, byReader: Bool
    ) async throws(ControlFailure) -> LiveMemory {
        do {
            let request = Task {
                if byReader {
                    try await runtime.withOrderedReader(objectTypes: OrderedTrial.types, sourceID: sensorSource) { reader in
                        _ = try await reader.discover(payload: discover, timeoutMS: 5_000)
                        while try await reader.next() != nil {}
                    }
                } else {
                    _ = try await runtime.collect(
                        .discover(payload: discover), limit: 1, accepting: { _ in false }, deadline: .now + .seconds(5)
                    )
                }
            }
            let id = await peer.publication()
            var held = LiveMemory.now
            try await runtime.observe(.family(.resolve), from: .peers, overflow: .lossSensitive(capacity: 8)) { replies in
                var witness = replies.makeAsyncIterator()
                let open = await LiveMemory.settled()
                for index in 0..<256 {
                    let other = String(format: "32400000-0000-4000-8000-%012x", 4096 + index)
                    await peer.carrier.inject("RSV/" + other + "/" + id, object())
                    _ = await witness.next()
                }
                held = await LiveMemory.settled() - open
                let entries = await runtime.orderedReaderSnapshot().repeatEntries
                precondition(entries == (byReader ? 256 : 0))
            }
            request.cancel()
            _ = await request.result
            let stats = await runtime.diagnosticsSnapshot()
            precondition(stats.pendingRequests == 0)
            await runtime.orderedReaderSnapshot().expectEmpty()
            return held
        } catch {
            throw ControlFailure(detail: "abandoned request: \(error)")
        }
    }
}

extension OrderedTrial {
    /// The last will of a peer of which the reader knows nothing. It names the
    /// peer or the object. An answer from before it must not bring it back.
    static func unseenDeparture(_ runtime: AxolotyRuntime, _ peer: Loopback, naming id: UInt8) async throws(ControlFailure) {
        do {
            try await runtime.withOrderedReader(
                objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
            ) { reader in
                var sent = await peer.withholdReply().makeAsyncIterator()
                let start = try await reader.startWindow()
                guard let request = await sent.next() else { fatalError("missing Discover") }
                let before = await runtime.orderedReaderSnapshot()
                precondition(before.keys == 0)
                // Another peer and another object of this peer change nothing.
                await peer.withdraw([id], from: sibling)
                await peer.withdraw([3])
                await peer.withdraw([id])
                let removal = try await reader.read()
                guard case .removed(let keys, .withdrawn) = removal.change, let key = keys.first else {
                    fatalError("unexpected \(removal.change)")
                }
                precondition(keys.count == 1 && key.sourceID == sender && key.objectID == sensor)
                precondition(removal.ordinal == start.ordinal + 1 && removal.round == start.ordinal)
                precondition(removal.event?.context.sourceID == sender)
                // The key stays closed for answers until the round ends. A new
                // reading still arrives and does not open it for them.
                await peer.resolve(request)
                await peer.reading(1)
                await peer.resolve(request)
                let reading = try await reader.read()
                precondition(reading.change == .reading(key) && reading.ordinal == removal.ordinal + 1)
                try await reader.complete(start)
                var next = await peer.withholdReply().makeAsyncIterator()
                let fresh = try await reader.startWindow()
                guard let second = await next.next() else { fatalError("missing second Discover") }
                await peer.resolve(second)
                let answer = try await reader.read()
                precondition(answer.change == .answered(key) && answer.round == fresh.ordinal)
                try await reader.complete(fresh)
            }
            await runtime.orderedReaderSnapshot().expectEmpty()
            print("Ordered W4 departure before first evidence naming \(id) reported once. The late answer was refused.")
        } catch {
            throw ControlFailure(detail: "ordered unseen departure: \(error)")
        }
    }
}
#endif
