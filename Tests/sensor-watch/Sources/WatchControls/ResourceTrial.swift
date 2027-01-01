// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AllocationCounter
import Axoloty
import AxolotyWire
import Synchronization

/// The heap of this process. The counter sees Core, the Swift runtime and
/// the fixture alike, so anything that a dashboard leaves behind shows up.
struct LiveMemory: CustomStringConvertible {
    var blocks: Int
    var bytes: Int
    var description: String { "\(blocks) blocks/\(bytes) bytes" }

    static var now: Self {
        let live = live_memory_now()
        return Self(blocks: live.blocks, bytes: live.bytes)
    }

    static func - (left: Self, right: Self) -> Self {
        Self(blocks: left.blocks - right.blocks, bytes: left.bytes - right.bytes)
    }

    /// Waits for work that a finished task still had on an executor. The
    /// lowest of several samples excludes frames in flight.
    static func settled() async -> Self {
        var lowest = now
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(10))
            let sample = now
            if sample.blocks < lowest.blocks { lowest = sample }
        }
        return lowest
    }
}

enum ResourceTrial {
    static let cycles = 200
    /// A cancelled request leaves its timer until the limit of five seconds.
    /// The timer wakes a worker thread of libdispatch, which caches finished
    /// work items and ends after five more idle seconds.
    static let quiet = Duration.seconds(11)

    /// Create, discover, lose the connection, discover again and cancel with
    /// that request open, many times on one runtime that keeps running.
    static func runCycles(_ kind: DashboardKind, _ definition: RuntimeDefinition) async throws(ControlFailure) {
        let peer = Loopback(), time = ScriptedTime()
        let runtime = kind.host(definition, peer, time)
        do {
            try await runtime.withRunning(
                reconnect: .backoff(initial: .milliseconds(1), maximum: .milliseconds(1))
            ) { runtime in
                var requests = await peer.takeRequests().makeAsyncIterator()
                for _ in 0..<cycles / 2 { try await cycle(kind, runtime, peer, time, &requests) }
                try await Task.sleep(for: quiet)
                let baseline = await LiveMemory.settled()
                let attached = try await cycle(kind, runtime, peer, time, &requests, measures: true) - baseline
                await checkCounter()
                for _ in 1..<cycles { try await cycle(kind, runtime, peer, time, &requests) }
                let cancelled = await LiveMemory.settled() - baseline
                try await Task.sleep(for: quiet)
                let final = await LiveMemory.settled() - baseline
                let room = await Room.measure(runtime, peer, &requests)
                let stats = await runtime.diagnosticsSnapshot()
                print("Resources \(kind.name) attached=\(attached) cycles=\(cycles) afterCancel=\(cancelled) afterQuiet=\(final) room=\(room)")
                precondition(stats.pendingRequests == 0 && stats.lifecycleState == .running)
                // One block that stays per cycle would add at least 200.
                precondition(final.blocks < cycles / 10, "\(kind.name) keeps \(final)")
                precondition(room == Room(observations: 8, values: 32, requests: 2))
            }
        } catch {
            throw ControlFailure(detail: "resources \(kind.name): \(error)")
        }
    }

    /// Returns the heap while the dashboard shows a present, fresh sensor.
    @discardableResult
    private static func cycle(
        _ kind: DashboardKind, _ runtime: AxolotyRuntime, _ peer: Loopback, _ time: ScriptedTime,
        _ requests: inout AsyncStream<String>.Iterator, measures: Bool = false, stops: Bool = false
    ) async throws(ControlFailure) -> LiveMemory {
        let screen = Screen()
        let dashboard = kind.start(DashboardModel(clock: time.clock, screen: screen), runtime)
        guard let first = await requests.next() else { fatalError("missing Discover") }
        await peer.resolve(first)
        await screen.until { $1.answers == 1 }
        await peer.reading(1)
        await screen.until { view, _ in view.isFresh }
        let attached = measures ? await LiveMemory.settled() : .now
        await peer.cut(runtime)
        await peer.restore(runtime)
        if kind.hasNotices { await screen.until { $1.interruptions == 1 && $1.isConnected } }
        time.advance(to: time.now + 5_000)
        guard await requests.next() != nil else { fatalError("missing second Discover") }
        if stops { await runtime.stop() } else { dashboard.cancel() }
        if let failure = await dashboard.value { throw failure }
        await peer.forgetRequests()
        let stats = await runtime.diagnosticsSnapshot()
        precondition(stats.pendingRequests == 0)
        await kind.check(runtime, false)
        return attached
    }

    /// Create and release whole runtimes. Every second dashboard ends because
    /// its runtime stops under it.
    static func runLifetimes(_ kind: DashboardKind, _ definition: RuntimeDefinition) async throws(ControlFailure) {
        for index in 0..<cycles / 4 { try await lifetime(kind, definition, stops: index % 2 == 0) }
        try? await Task.sleep(for: quiet)
        let baseline = await LiveMemory.settled()
        await checkCounter()
        for index in 0..<cycles { try await lifetime(kind, definition, stops: index % 2 == 0) }
        let closed = await LiveMemory.settled() - baseline
        try? await Task.sleep(for: quiet)
        let final = await LiveMemory.settled() - baseline
        print("Resources \(kind.name) runtimes=\(cycles) afterClose=\(closed) afterQuiet=\(final)")
        precondition(final.blocks < cycles / 10, "\(kind.name) runtimes keep \(final)")
    }

    private static func lifetime(
        _ kind: DashboardKind, _ definition: RuntimeDefinition, stops: Bool
    ) async throws(ControlFailure) {
        let peer = Loopback(), time = ScriptedTime()
        let runtime = kind.host(definition, peer, time)
        do {
            try await runtime.withRunning(
                reconnect: .backoff(initial: .milliseconds(1), maximum: .milliseconds(1))
            ) { runtime in
                var requests = await peer.takeRequests().makeAsyncIterator()
                _ = try await cycle(kind, runtime, peer, time, &requests, stops: stops)
            }
        } catch {
            throw ControlFailure(detail: "lifetime \(kind.name): \(error)")
        }
    }

    /// The counter must see timers that nobody cancels. The last sample of
    /// the caller then proves that it also sees them go.
    private static func checkCounter() async {
        let before = await LiveMemory.settled()
        let timers = (0..<cycles).map { _ in Task { try? await Task.sleep(for: .seconds(1)) } }
        let held = await LiveMemory.settled() - before
        for timer in timers { await timer.value }
        precondition(held.blocks >= cycles, "counter saw \(held)")
        print("Resources counter saw \(cycles) running timers as \(held).")
    }
}

/// How much a runtime still admits. A reservation that never came back would
/// lower one of these numbers.
struct Room: Equatable {
    var observations = 0
    var values = 0
    var requests = 0

    static func measure(
        _ runtime: AxolotyRuntime, _ peer: Loopback, _ sent: inout AsyncStream<String>.Iterator
    ) async -> Self {
        var room = Self()
        await room.attach(runtime)
        await room.fill(runtime, peer, scopes: 5)
        let refused = Mutex(0)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    // A refused request throws at once. An admitted one waits
                    // and keeps its place until all eight have asked.
                    do {
                        _ = try await runtime.collect(
                            .discover(payload: discover), limit: 1, deadline: .now + .seconds(30)
                        )
                    } catch { refused.withLock { $0 += 1 } }
                }
            }
            repeat {
                await Task.yield()
                room.requests = await runtime.diagnosticsSnapshot().pendingRequests
            } while room.requests + refused.withLock({ $0 }) < 8
            // Nobody listens for a Discover that leaves after the script.
            for _ in 0..<room.requests { _ = await sent.next() }
            group.cancelAll()
        }
        return room
    }

    private mutating func attach(_ runtime: AxolotyRuntime) async {
        try? await runtime.observe(
            .channel(identifier: "room"), from: .peers, overflow: .lossSensitive(capacity: 8)
        ) { _ in
            observations += 1
            await attach(runtime)
        }
    }

    /// Five scopes with eight places each compete for the shared values.
    private mutating func fill(_ runtime: AxolotyRuntime, _ peer: Loopback, scopes: Int) async {
        guard scopes > 0 else {
            let before = await runtime.diagnosticsSnapshot().dispatchSaturation
            for n: UInt8 in 1...8 { await peer.reading(n, channel: "room") }
            while await runtime.diagnosticsSnapshot().dispatchSaturation < before + 5 { await Task.yield() }
            return
        }
        try? await runtime.observe(
            .channel(identifier: "room"), from: .peers, overflow: .lossSensitive(capacity: 8)
        ) { stream in
            await fill(runtime, peer, scopes: scopes - 1)
            for await _ in stream { values += 1 }
        }
    }
}
