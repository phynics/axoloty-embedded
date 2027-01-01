// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire

extension Loopback {
    /// The sensor's own source identity is `1`. Its object is `2`.
    func withdraw(_ ids: [UInt8], from peer: String = source, receipt: UInt32? = nil) {
        var bytes = [0xa1] + text("objectIds") + [0x80 + UInt8(ids.count)]
        for id in ids { bytes += identifier(id) }
        inject("DAD/" + peer, bytes, receipt: receipt)
    }

    func resolve(_ id: String) { inject("RSV/" + source + "/" + id, object()) }
}

/// How a dashboard learns about losses. The script needs it to know when
/// the dashboard has seen a fault.
struct DashboardKind: Sendable {
    let name: String
    /// Sees an interruption at once instead of at its next timer.
    let hasNotices: Bool
    /// Creates the runtime. Only the reader lets Core run on the script's clock.
    let host: @Sendable (RuntimeDefinition, Loopback, ScriptedTime) -> AxolotyRuntime
    /// Checks what Core holds for an attached dashboard or for none.
    let check: @Sendable (AxolotyRuntime, _ isAttached: Bool) async -> Void
    let run: @Sendable (DashboardModel, AxolotyRuntime) async throws(ControlFailure) -> Void

    static let scopes = Self(
        name: "scopes", hasNotices: false,
        host: { definition, peer, _ in AxolotyRuntime(definition: definition, transport: peer) },
        check: { _, _ in }
    ) { model, runtime async throws(ControlFailure) in
        try await ScopeDashboard(model).run(runtime)
    }

    /// The task ends with the failure of the dashboard, if any.
    func start(_ model: DashboardModel, _ runtime: AxolotyRuntime) -> Task<ControlFailure?, Never> {
        Task {
            do throws(ControlFailure) {
                try await run(model, runtime)
                return nil
            } catch {
                return error
            }
        }
    }
}

/// One fault script for one long-lived dashboard. A second applies the
/// faults, services the timers and then delivers the sensor's traffic.
final class PersistentScript {
    struct Sample: Equatable, Sendable {
        let second: Int
        let view: SensorView
    }

    struct Outcome: Sendable {
        var samples: [Sample] = []
        /// The simulated second of each Discover that reached the carrier.
        var starts: [Int] = []
        /// Readings shown after the loss that a stalled application caused.
        var shownAfterLoss = 0
        var saturationLosses = 0
        var applicationWaits = 0
        var activity = Activity()
        var present = Duration.zero
        var fresh = Duration.zero
    }

    private let kind: DashboardKind
    private let runtime: AxolotyRuntime
    private let peer: Loopback
    private let time: ScriptedTime
    private let screen: Screen
    private var requests: AsyncStream<String>.Iterator
    private var request = ""
    private var second = 0
    private var number: UInt8 = 0
    private var isLinked = true
    private var isSending = true
    private var isAnswering = true
    private var outcome = Outcome()

    private init(_ kind: DashboardKind, _ runtime: AxolotyRuntime, _ peer: Loopback, _ time: ScriptedTime, _ screen: Screen) async {
        self.kind = kind
        self.runtime = runtime
        self.peer = peer
        self.time = time
        self.screen = screen
        requests = await peer.takeRequests().makeAsyncIterator()
    }

    /// `unseen` replaces the long script with a peer that leaves before the
    /// dashboard has heard from it.
    static func run(
        _ kind: DashboardKind, _ definition: RuntimeDefinition, unseen: Bool = false
    ) async throws(ControlFailure) -> Outcome {
        let peer = Loopback(), time = ScriptedTime()
        let runtime = kind.host(definition, peer, time)
        do {
            return try await runtime.withRunning(
                reconnect: .backoff(initial: .milliseconds(1), maximum: .milliseconds(5))
            ) { runtime in
                let screen = Screen()
                let script = await PersistentScript(kind, runtime, peer, time, screen)
                let begin = ContinuousClock.now
                let dashboard = kind.start(DashboardModel(clock: time.clock, screen: screen), runtime)
                if unseen { await script.unseenDeparture() } else { try await script.play(since: begin) }
                script.outcome.applicationWaits = time.applicationWaits
                dashboard.cancel()
                if let failure = await dashboard.value { throw failure }
                await kind.check(runtime, false)
                let stats = await runtime.diagnosticsSnapshot()
                precondition(stats.pendingRequests == 0 && stats.lifecycleState == .running)
                precondition(stats.acceptedRequests == UInt64(script.outcome.starts.count) && stats.ingressSaturation == 0)
                return script.outcome
            }
        } catch {
            throw ControlFailure(detail: "persistent \(kind.name): \(error)")
        }
    }

    // MARK: - Script

    private func play(since begin: ContinuousClock.Instant) async throws(ControlFailure) {
        await screen.until { $1.services == 1 }
        await serve()
        outcome.present = begin.duration(to: .now)
        precondition(screen.view.presence == .present && !screen.view.isFresh)
        await announce()
        await run(until: 1)
        outcome.fresh = begin.duration(to: .now)
        await run(until: 52)
        await outages()
        await silence()
        await departure()
        await stall()
        await run(until: 350)
        try await saturate(holding: 4) { () async throws(ControlFailure) in
            let losses = screen.activity.losses
            await run(until: 360, isHeard: kind.hasNotices)
            outcome.saturationLosses = screen.activity.losses - losses
        }
        await run(until: 371)
        // A short interruption between two timers, then a reading at once.
        await cut()
        await restore()
        await reading()
        await run(until: 380)
        outcome.activity = screen.activity
    }

    /// The last will arrives during the third round, then an answer from
    /// before it. Nothing else has named the sensor.
    private func unseenDeparture() async {
        await screen.until { $1.services == 1 }
        isSending = false
        isAnswering = false
        await run(until: 11)
        precondition(screen.view == SensorView())
        await withdraw()
        if kind.hasNotices { await peer.resolve(request) } else { await answer() }
        // A stale reading follows the answer and changes nothing.
        await reading(age: 8_000)
        precondition(screen.view.presence == .gone && !screen.view.isFresh)
        await run(until: 15)
        precondition(screen.view.presence == .gone)
        isAnswering = true
        await run(until: 17)
        precondition(screen.view.presence == .present && !screen.view.isFresh)
        outcome.activity = screen.activity
    }

    /// Four reported interruptions. The third one cuts an open request.
    private func outages() async {
        await cut()
        await run(until: 60)
        await restore()
        await run(until: 70)
        await cut()
        await run(until: 73)
        await restore()
        await run(until: 90)
        await cut()
        await run(until: 92)
        await restore()
        isAnswering = false
        await run(until: 93)
        await cut()
        await run(until: 95)
        await restore()
        await peer.resolve(request)
        isAnswering = true
        await run(until: 110)
    }

    /// The carrier stays up and reports nothing.
    private func silence() async {
        isSending = false
        isAnswering = false
        await run(until: 121)
        // An eight-second-old reading arrives. It changes nothing.
        let before = screen.view
        await reading(age: 8_000)
        precondition(screen.view == before && !before.isFresh)
        await run(until: 126)
        isSending = true
        await run(until: 127)
        // The round started before the sensor returned.
        await answer()
        isAnswering = true
        await run(until: 140)
        // The sensor answers but its readings do not arrive.
        isSending = false
        await run(until: 150)
        precondition(screen.view.presence == .present && !screen.view.isFresh)
        isSending = true
        await run(until: 160)
        // Twenty rounds without an answer, then none.
        isSending = false
        isAnswering = false
        await run(until: 290)
        precondition(screen.activity.exhausted == 1 && screen.view.presence == .unknown)
        isSending = true
        isAnswering = true
        await run(until: 300)
    }

    /// The Deadvertise names only the peer, as a last will does.
    private func departure() async {
        isSending = false
        isAnswering = false
        await run(until: 305)
        await withdraw()
        // An answer from before the departure arrives after it.
        if kind.hasNotices { await peer.resolve(request) } else { await answer() }
        await run(until: 320)
        precondition(screen.view.presence == .gone)
        isSending = true
        isAnswering = true
        await announce()
        await run(until: 330)
        // The last will of the earlier start arrives late. The sensor lives.
        await withdraw()
        await run(until: 340)
        precondition(screen.view.presence == .present && screen.view.isFresh)
    }

    /// The application stalls during twelve more readings.
    private func stall() async {
        await run(until: 341)
        let before = screen.activity
        let gate = screen.holdNext()
        await reading()
        do {
            try await runtime.observe(
                .channel(identifier: "sensor-readings"), from: .peers, overflow: .lossSensitive(capacity: 8)
            ) { readings in
                var witness = readings.makeAsyncIterator()
                for _ in 0..<12 {
                    await peer.reading(next())
                    _ = await witness.next()
                }
            }
        } catch { fatalError("witness: \(error)") }
        gate.signal()
        await reattached(after: before)
        outcome.shownAfterLoss = screen.activity.readings - before.readings - 1
    }

    /// Other scopes hold all 32 values that the scopes of a runtime share.
    private func saturate(
        holding count: Int, _ body: () async throws(ControlFailure) -> Void
    ) async throws(ControlFailure) {
        do {
            guard count > 0 else {
                // The runtime takes eight unprocessed frames, so pace them.
                try await runtime.observe(
                    .channel(identifier: "fill"), from: .peers, overflow: .lossSensitive(capacity: 1)
                ) { stream in
                    var witness = stream.makeAsyncIterator()
                    for n: UInt8 in 1...7 {
                        await peer.reading(n, channel: "fill")
                        _ = await witness.next()
                    }
                }
                await peer.reading(8, channel: "fill")
                return try await body()
            }
            try await runtime.observe(
                .channel(identifier: "fill"), from: .peers, overflow: .lossSensitive(capacity: 8)
            ) { filler in
                try await saturate(holding: count - 1, body)
                var held = filler.makeAsyncIterator()
                for n: UInt8 in 1...8 {
                    let value = await held.next()
                    precondition(value?.value == object(reading: n))
                }
            }
        } catch {
            throw ControlFailure(detail: "fillers: \(error)")
        }
    }

    // MARK: - Steps

    /// `isHeard` is false while a full pool ends the dashboard's scopes on
    /// every reading and drops every answer.
    private func run(until end: Int, isHeard: Bool = true) async {
        while second < end {
            WatchControls.progress.withLock { $0 = "\(kind.name) second \(second)" }
            let now = UInt64(second) * 1_000, faults = screen.activity.interruptions
            time.advance(to: now)
            await screen.until { $1.servicedMS == now }
            // The scopes refuse receipts of the millisecond of a fault.
            if screen.activity.interruptions != faults { await nextMillisecond() }
            await serve(isHeard: isHeard)
            if isLinked && isSending && second % 2 == 0 {
                if isHeard {
                    await reading()
                } else {
                    let before = screen.activity
                    await peer.reading(next())
                    await reattached(after: before, isHeard: false)
                }
            }
            outcome.samples.append(.init(second: second, view: screen.view))
            await kind.check(runtime, true)
            second += 1
        }
    }

    /// Takes the request of a round that the policy just started.
    private func serve(isHeard: Bool = true) async {
        guard screen.activity.rounds > outcome.starts.count else { return }
        guard let id = await requests.next() else { fatalError("missing Discover") }
        request = id
        outcome.starts.append(Int(screen.activity.servicedMS! / 1_000))
        precondition(outcome.starts.count == screen.activity.rounds)
        // Simulated time must not outrun the reader. Four rounds without an
        // answer fill its eight batches, which ends it with a gap.
        if kind.hasNotices { await screen.until { $1.markers == $1.rounds } }
        guard isAnswering else { return }
        if isHeard { await answer() } else { await peer.resolve(id) }
    }

    private func reattached(after before: Activity, isHeard: Bool = true) async {
        await screen.until { $1.losses == before.losses + 1 && $1.services > before.services }
        await serve(isHeard: isHeard)
    }

    private func answer() async {
        let count = screen.activity.answers
        await peer.resolve(request)
        await screen.until { $1.answers == count + 1 }
    }

    private func nextMillisecond() async {
        let now = uptimeMS()
        while uptimeMS() == now { await Task.yield() }
    }

    private func next() -> UInt8 {
        number = (number + 1) % 24
        return number
    }

    private func reading(age: UInt32 = 0) async {
        let count = screen.activity.readings
        await peer.inject("CHN:sensor-readings/" + source, object(reading: next()), receipt: uptimeMS() &- age)
        await screen.until { $1.readings == count + 1 }
    }

    private func announce() async {
        let count = screen.activity.announcements
        await peer.inject("ADV:CoatyObject/" + source, object())
        await screen.until { $1.announcements == count + 1 }
    }

    private func withdraw() async {
        let count = screen.activity.departures
        await peer.withdraw([1])
        await screen.until { $1.departures == count + 1 }
        precondition(screen.view.presence == .gone)
    }

    private func cut() async {
        let count = screen.activity.interruptions
        await peer.cut(runtime)
        isLinked = false
        if kind.hasNotices { await screen.until { $1.interruptions == count + 1 } }
    }

    private func restore() async {
        await peer.restore(runtime)
        isLinked = true
        if kind.hasNotices { await screen.until { $1.isConnected } }
    }
}

enum PersistentTrial {
    /// Seconds at which any dashboard with this policy must ask, until its
    /// application stalls. The last silence takes all twenty attempts.
    static let common = [0, 45, 60, 65, 73, 78, 92, 97, 114, 119, 124, 129, 144, 151]
        + Array(stride(from: 164, through: 259, by: 5)) + [291, 304, 309, 314, 319, 324, 330]

    /// Three scopes, four fillers and a witness need eight streams.
    static func definition() throws(ControlFailure) -> RuntimeDefinition {
        do {
            return try WatchControls.hosted(streams: 8).finish()
        } catch { throw ControlFailure(detail: "definition: \(error)") }
    }

    static func run() async throws(ControlFailure) {
        DashboardModel.checkFences()
        let scopes = try await PersistentScript.run(.scopes, definition())
        report("scopes", scopes)
        // The stall, five failed seconds under pressure and the short
        // interruption each cost extra rounds.
        precondition(scopes.starts == common + [340, 345, 350, 355, 360, 365, 371, 376], "\(scopes.starts)")
        precondition(scopes.shownAfterLoss == 4 && scopes.saturationLosses == 5)
        precondition(scopes.applicationWaits >= scopes.samples.count)
        try await unseen(.scopes)
        #if ORDERED_READER
        try await compare(scopes, definition())
        #endif
    }

    static func unseen(_ kind: DashboardKind) async throws(ControlFailure) {
        let outcome = try await PersistentScript.run(kind, definition(), unseen: true)
        precondition(outcome.starts == [0, 5, 10, 15] && outcome.activity.departures == 1, "\(outcome.starts)")
        print("Persistent \(kind.name) never-seen peer left, late answer refused, the round at 15 confirms it.")
    }

    static func report(_ name: String, _ outcome: PersistentScript.Outcome) {
        let activity = outcome.activity
        print("Persistent \(name) seconds=\(outcome.samples.count) rounds=\(activity.rounds) exhausted=\(activity.exhausted) "
            + "interruptions=\(activity.interruptions) losses=\(activity.losses) underPressure=\(outcome.saturationLosses) "
            + "shownAfterLoss=\(outcome.shownAfterLoss) ownTimerWaits=\(outcome.applicationWaits) present=\(outcome.present) fresh=\(outcome.fresh)")
    }
}
