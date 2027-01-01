// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire
import Dispatch
import Synchronization

/// The time source of a dashboard. A script advances it in the fixture.
struct DashboardClock: Sendable {
    /// Extended monotonic milliseconds.
    let now: @Sendable () -> UInt64
    /// Waits for an absolute time. False after cancellation.
    let wait: @Sendable (UInt64) async -> Bool
}

/// The runtime stamps receipts with this clock.
func uptimeMS() -> UInt32 {
    UInt32(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds / 1_000_000)
}

/// What the dashboard shows. The identity is provisioned and never changes.
struct SensorView: Equatable, Sendable {
    enum Presence: Sendable { case unknown, present, gone }
    var presence = Presence.unknown
    var isFresh = false
    var sequence: UInt32?
}

/// Diagnostics for the script. No dashboard decision reads them.
struct Activity: Equatable, Sendable {
    var servicedMS: UInt64?
    var services = 0, rounds = 0, exhausted = 0
    /// Rounds whose start marker the reader has taken.
    var markers = 0
    var readings = 0, announcements = 0, answers = 0, departures = 0
    var interruptions = 0, losses = 0
    var isConnected = true
}

/// The application state that both dashboards share: decoding, the retry
/// policy and the view. What differs between them is coordination.
struct DashboardModel {
    let clock: DashboardClock
    let screen: Screen
    var isConnected = true {
        didSet {
            activity.isConnected = isConnected
            show()
        }
    }
    private var control = RecoveryControl()
    private var hasLeft = false
    private var sequenceShown: UInt32?
    private var activity = Activity()

    init(clock: DashboardClock, screen: Screen) {
        self.clock = clock
        self.screen = screen
    }

    private func show() {
        screen.show(.init(
            presence: control.known ? .present : hasLeft ? .gone : .unknown,
            isFresh: control.fresh, sequence: sequenceShown
        ), activity)
    }

    /// Returns whether this reading ended a stale interval. Only an answer to
    /// a round that starts later can then confirm the sensor.
    mutating func reading(_ payload: [UInt8], _ context: RuntimeEventContext) -> Bool {
        activity.readings += 1
        defer { show() }
        guard let number = sequence(payload, from: context.sourceID) else { return false }
        let now = clock.now(), age = UInt64(uptimeMS() &- context.receiptTimeMS)
        let wasStale = control.stale
        control.reading(received: now - min(now, age), applied: now)
        guard control.fresh else { return false }
        sequenceShown = number
        return wasStale
    }

    /// Counts a reading that the dashboard had to refuse.
    mutating func refusedReading() {
        activity.readings += 1
        show()
    }

    mutating func announced() {
        activity.announcements += 1
        hasLeft = false
        control.announced(at: clock.now())
        show()
    }

    mutating func started() {
        activity.markers += 1
        show()
    }

    /// `nil` stands for an answer that the dashboard had to refuse.
    @discardableResult
    mutating func answered(_ round: RecoveryControl.Round?) -> Bool {
        activity.answers += 1
        let qualifies = round.map { control.answer($0, at: clock.now()) } ?? false
        if qualifies { hasLeft = false }
        show()
        return qualifies
    }

    mutating func departed() {
        activity.departures += 1
        hasLeft = true
        control.departed()
        show()
    }

    /// A reset of the connection or lost input. Nothing older counts.
    mutating func interrupted() {
        activity.interruptions += 1
        control.reset()
        show()
    }

    mutating func lost() {
        activity.losses += 1
        control.reset()
        show()
    }

    /// Runs the due timers. Returns a round that the caller must start now.
    mutating func service() -> RecoveryControl.Round? {
        let now = clock.now(), round = control.service(now, canSend: isConnected)
        activity.servicedMS = now
        activity.services += 1
        activity.exhausted = control.exhausted
        if round != nil { activity.rounds += 1 }
        show()
        return round
    }

    var active: RecoveryControl.Round? { control.active }
}

extension DashboardModel {
    /// Evidence rules that the fault script cannot time exactly.
    static func checkFences() {
        let time = ScriptedTime(), screen = Screen()
        var model = Self(clock: time.clock, screen: screen)
        let old = RuntimeEventContext(
            sourceID: sensorSource, namespace: "axoloty-embedded", receiptTimeMS: uptimeMS() &- 8_000
        )
        time.advance(to: 10_000)
        precondition(!model.reading(object(reading: 1), old) && !screen.view.isFresh && screen.view.sequence == nil)
        let first = model.service()!
        model.interrupted()
        precondition(!model.answered(first) && screen.view.presence == .unknown)
        time.advance(to: 15_000)
        let second = model.service()!
        model.departed()
        precondition(screen.view.presence == .gone)
        precondition(!model.answered(nil) && screen.view.presence == .gone)
        precondition(model.answered(second) && screen.view.presence == .present)
        precondition(isSensor(object()) && !isSensor(object(id: 3)) && !isSensor(object(type: "other")))
    }
}

/// Whether an announcement or answer names the provisioned object and type.
/// Both envelopes carry it in the same field.
func isSensor(_ payload: [UInt8]) -> Bool {
    let codec = WireCodec(profile: .axoloty1CBOR)
    return payload.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress,
              let body = try? ResolveWireData(from: codec.reader(bytes: base, length: buffer.count)) else { return false }
        return body.object.withBytes { bytes, count in
            let object = codec.reader(bytes: bytes.assumingMemoryBound(to: UInt8.self), length: count)
            return object.readUUID("objectId") == sensorID && object.readString("objectType")?.equals("axoloty.sensor.Node") == true
        }
    }
}

let sensorSource = UUID16(parsing: source)!
let sensorID = UUID16(parsing: "32400000-0000-4000-8000-000000000102")!

/// Stands in for the user interface. A script can wait for a state and can
/// hold the application inside a redraw.
final class Screen: Sendable {
    typealias Condition = @Sendable (SensorView, Activity) -> Bool

    private struct State {
        var view = SensorView()
        var activity = Activity()
        var waiting: (Condition, CheckedContinuation<Void, Never>)?
        var gate: DispatchSemaphore?
    }

    private let state = Mutex(State())
    var view: SensorView { state.withLock { $0.view } }
    var activity: Activity { state.withLock { $0.activity } }

    func show(_ view: SensorView, _ activity: Activity) {
        let (ready, gate) = state.withLock { state in
            state.view = view
            state.activity = activity
            defer { state.gate = nil }
            guard let (condition, continuation) = state.waiting, condition(view, activity) else {
                return (nil as CheckedContinuation<Void, Never>?, state.gate)
            }
            state.waiting = nil
            return (continuation, state.gate)
        }
        ready?.resume()
        if let gate { precondition(gate.wait(timeout: .now() + 10) == .success) }
    }

    /// One script waits at a time.
    func until(_ condition: @escaping Condition) async {
        await withCheckedContinuation { continuation in
            let isReady = state.withLock { state in
                precondition(state.waiting == nil)
                guard !condition(state.view, state.activity) else { return true }
                state.waiting = (condition, continuation)
                return false
            }
            if isReady { continuation.resume() }
        }
    }

    /// Blocks the application in its next redraw until the gate opens.
    func holdNext() -> DispatchSemaphore {
        let gate = DispatchSemaphore(value: 0)
        state.withLock { $0.gate = gate }
        return gate
    }
}

/// Simulated time for one dashboard, and for its runtime if that accepts a clock.
final class ScriptedTime: Sendable {
    private struct State {
        var now: UInt64
        var nextID = 0
        var applicationWaits = 0
        var sleepers: [Int: (due: UInt64, continuation: CheckedContinuation<Bool, Never>)] = [:]
    }

    private let state: Mutex<State>
    init(at now: UInt64 = 0) { state = Mutex(State(now: now)) }

    var now: UInt64 { state.withLock { $0.now } }
    /// How often a dashboard waited on a timer of its own.
    var applicationWaits: Int { state.withLock { $0.applicationWaits } }
    /// Timers that run now, of the dashboard and its runtime.
    var sleepers: Int { state.withLock { $0.sleepers.count } }
    var clock: DashboardClock {
        DashboardClock(now: { self.now }, wait: {
            self.state.withLock { $0.applicationWaits += 1 }
            return await self.wait(until: $0)
        })
    }

    /// Waits for Core. The system timer changes nothing in the script. It
    /// leaves the same trace on the heap as the runtime's own clock.
    func sleepRuntime(until due: UInt64) async {
        let now = self.now
        guard now < due else { return }
        let timer = Task { try? await Task.sleep(for: .milliseconds(due - now), clock: SuspendingClock()) }
        _ = await wait(until: due)
        timer.cancel()
    }

    /// Without `waking` the new time is visible before any timer runs, so a
    /// script can commit input first.
    func advance(to now: UInt64, waking: Bool = true) {
        let due = state.withLock { state in
            precondition(now >= state.now)
            state.now = now
            guard waking else { return [CheckedContinuation<Bool, Never>]() }
            let due = state.sleepers.filter { $0.value.due <= now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values.map(\.continuation)
        }
        for sleeper in due { sleeper.resume(returning: true) }
    }

    private func wait(until due: UInt64) async -> Bool {
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let result: Bool? = state.withLock { state in
                    if Task.isCancelled { return false }
                    if state.now >= due { return true }
                    state.sleepers[id] = (due, continuation)
                    return nil
                }
                if let result { continuation.resume(returning: result) }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.continuation.resume(returning: false)
        }
    }
}
