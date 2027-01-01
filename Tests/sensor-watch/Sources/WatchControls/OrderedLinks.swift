// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if ORDERED_READER
@_spi(AxolotyExperimental) @_spi(AxolotyRuntimeAdapter) import Axoloty
import AxolotyWire
import Foundation

/// Only the repeat and teardown tests report links. The normal loopback
/// keeps its original transport capabilities and fresh-correlation check.
actor LinkedPeer: RuntimeLinkReportingTransport {
    nonisolated let carrier = Loopback()
    nonisolated let wireProfile = WireProfile.axoloty1CBOR
    nonisolated let maximumPayloadBytes = 512
    nonisolated let capabilities: RuntimeTransportCapabilities = []
    private var report: (@Sendable (RuntimeTransportLinks) -> Void)?
    private let sends = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(3))
    private(set) var count = 0

    func start(receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
               lastWill: RuntimeTransportLastWill?) async throws(AxolotyError) {
        try await carrier.start(receive: receive, lastWill: lastWill)
    }

    func stop() async {
        report = nil
        await carrier.stop()
    }

    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async {
        await carrier.setFailureHandler(handler)
    }

    func setLinkHandler(_ handler: @escaping @Sendable (RuntimeTransportLinks) -> Void) async {
        report = handler
    }

    func addLink() { report!(.init(count: 1, hasNewLink: true)) }

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        count += 1
        guard case .enqueued = sends.continuation.yield(requestID(effect)) else { fatalError("send overflow") }
    }

    func publication() async -> String {
        var next = sends.stream.makeAsyncIterator()
        return await next.next()!
    }
}

extension OrderedTrial {
    // Use 256 out-of-filter sources to occupy the repetition cache without
    // enlarging the one-key dashboard. The public scope paces ingress and
    // proves each frame committed before the new link.
    static func repeats(_ runtime: AxolotyRuntime, _ peer: LinkedPeer, full: Bool) async throws(ControlFailure) {
        do {
            try await runtime.withOrderedReader(
                objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
            ) { reader in
                let start = try await reader.startWindow()
                let id = await peer.publication()
                let route = "RSV/" + source + "/" + id
                let carrier = peer.carrier
                try await runtime.observe(.family(.resolve), from: .peers, overflow: .lossSensitive(capacity: 8)) { replies in
                    var witness = replies.makeAsyncIterator()
                    if full {
                        for index in 0..<256 {
                            let key = String(format: "32400000-0000-4000-8000-%012x", 4096 + index)
                            await carrier.inject("RSV/" + key + "/" + id, object())
                            let observed = await witness.next()
                            precondition(observed?.context.sourceID == UUID16(parsing: key))
                        }
                    }
                    let input = full ? object() : object(type: "other")
                    await carrier.inject(route, input)
                    let observed = await witness.next()
                    precondition(observed?.value == input)
                }
                await peer.addLink()
                let repeated = await peer.publication()
                precondition(repeated == id)
                await carrier.inject(route, object())
                // A following Channel commit is a barrier for a suppressed
                // Resolve. Neither reply in L5 can supply sensor knowledge.
                await carrier.reading(4)
                if full {
                    let notice = try await reader.read()
                    precondition(notice.change == .repeatCacheFull && notice.round == start.ordinal && notice.event == nil)
                    var entries = Set<Reader.Key>()
                    for _ in 0..<2 {
                        let answer = try await reader.read()
                        guard case .answered(let key) = answer.change else { fatalError("missing uncached answer") }
                        precondition(key.sourceID == sender && key.objectID == sensor && answer.round == start.ordinal)
                        entries.insert(key)
                    }
                    precondition(entries.count == 1)
                } else {
                    let notice = try await reader.read()
                    guard case .repeatSuppressed(let key) = notice.change else { fatalError("unexpected \(notice.change)") }
                    precondition(key.sourceID == sender && key.objectID == sensor && notice.round == start.ordinal)
                }
                let barrier = try await reader.read()
                guard case .reading = barrier.change else { fatalError("suppressed answer became evidence") }
                precondition(barrier.ordinal == (full ? 5 : 3) && barrier.round == start.ordinal)
                try await reader.complete(start)
                if !full {
                    let fresh = try await reader.startWindow()
                    let newID = await peer.publication()
                    precondition(newID != id)
                    await carrier.inject("RSV/" + source + "/" + newID, object())
                    let answer = try await reader.read()
                    guard case .answered(let key) = answer.change else { fatalError("no fresh reply") }
                    precondition(answer.round == fresh.ordinal && key.sourceID == sender && key.objectID == sensor)
                    try await reader.complete(fresh)
                }
            }
            let sends = await peer.count
            let stats = await runtime.diagnosticsSnapshot()
            precondition(sends == (full ? 2 : 3) && stats.acceptedRequests == (full ? 1 : 2) && stats.pendingRequests == 0)
            print(full ? "Ordered L4 257 keys, one cache notice, two deliveries, one sensor entry, sends=2 rounds=1."
                       : "Ordered L5 suppressed valid repeat with notice, fresh answer, sends=3 rounds=2.")
        } catch {
            throw ControlFailure(detail: "ordered repeats: \(error)")
        }
    }

    // A short actual executor deadline supplements the exact synthetic
    // 4,999/5,000/5,001 ms control. Hold the answer across both boundaries.
    static func deadline(_ runtime: AxolotyRuntime, _ peer: LinkedPeer) async throws(ControlFailure) {
        do {
            try await runtime.withOrderedReader(
                objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
            ) { reader in
                let start = try await reader.startWindow(timeout: 250)
                let id = await peer.publication()
                let route = "RSV/" + source + "/" + id
                let receipt = UInt32(truncatingIfNeeded: start.commitMS)
                await peer.carrier.inject(route, object(), receipt: receipt)
                let held = try await reader.read()
                guard case .answered = held.change else { fatalError("missing timely answer") }
                let end = try await reader.read()
                precondition(held.commitMS < start.commitMS + 250 && held.round == start.ordinal)
                precondition(end.change == .ended(.deadline) && end.commitMS >= start.commitMS + 250)
                let stillValid = await reader.isCurrent(held)
                precondition(stillValid && held.event?.context.receiptTimeMS == receipt && held.event?.value == object())
                await peer.carrier.inject(route, object(), receipt: receipt)
                await peer.carrier.reading(1)
                let next = try await reader.read()
                guard case .reading = next.change else { fatalError("late reply crossed deadline") }
                await peer.carrier.interrupt()
                let reset = try await reader.read()
                precondition(reset.change == .interrupted)
                await runtime.reconnect()
                let resumed = try await reader.read()
                let stale = await reader.isCurrent(held)
                precondition(!stale && resumed.change == .resumed && resumed.generation != held.generation)
                print("Ordered W6 timely commit held past deadline, late same-receipt frame absent, reset invalidated answer.")
            }
        } catch {
            throw ControlFailure(detail: "ordered deadline: \(error)")
        }
    }
}
#endif
