// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if ORDERED_READER
@_spi(AxolotyExperimental) import Axoloty
import AxolotyWire
import Foundation

extension DashboardKind {
    static let reader = Self(name: "reader", hasNotices: true) { model, runtime async throws(ControlFailure) in
        try await ReaderDashboard(model).run(runtime)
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
            }
            request.cancel()
            _ = await request.result
            let stats = await runtime.diagnosticsSnapshot()
            precondition(stats.pendingRequests == 0)
            return held
        } catch {
            throw ControlFailure(detail: "abandoned request: \(error)")
        }
    }
}

extension OrderedTrial {
    /// Core gap. The reader cannot report the departure of a peer of which
    /// it knows nothing, so a late answer makes that peer look present.
    static func unseenDeparture(_ runtime: AxolotyRuntime, _ peer: Loopback) async throws(ControlFailure) {
        do {
            try await runtime.withOrderedReader(
                objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
            ) { reader in
                try await runtime.observeDepartures(overflow: .lossSensitive(capacity: 1)) { departures in
                    var witness = departures.makeAsyncIterator()
                    var sent = await peer.withholdReply().makeAsyncIterator()
                    let start = try await reader.startWindow()
                    guard let id = await sent.next() else { fatalError("missing Discover") }
                    await peer.withdraw([1])
                    let departure = try await witness.next()?.get()
                    precondition(departure?.objectIDs == [sender])
                    await peer.resolve(id)
                    let next = try await reader.read()
                    guard case .answered(let key) = next.change else { fatalError("unexpected \(next.change)") }
                    precondition(key.sourceID == sender && next.ordinal == start.ordinal + 1)
                    // A known key is fenced until the round ends. That also
                    // withholds readings, and no batch says so.
                    await peer.withdraw([1])
                    let removal = try await reader.read()
                    precondition(removal.change == .removed([key], .withdrawn) && removal.event?.context.sourceID == sender)
                    await peer.resolve(id)
                    await peer.reading(1)
                    try await reader.complete(start)
                }
            }
            print("Ordered W4 departure before first evidence is not reported. The late answer still counts.")
        } catch {
            throw ControlFailure(detail: "ordered unseen departure: \(error)")
        }
    }
}
#endif
