// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire

/// One long-lived dashboard on the public 1.x scopes. It joins three
/// observations, a request per round, a timer and a connection counter.
actor ScopeDashboard {
    private var model: DashboardModel
    private var failures = 0
    /// Receipts up to this time belong to an earlier connection.
    private var floor: UInt32?
    private var departures = 0

    init(_ model: DashboardModel) { self.model = model }

    func run(_ runtime: AxolotyRuntime) async throws(ControlFailure) {
        // An overflow ends the scopes, not the dashboard.
        while try await watch(runtime) { model.lost() }
    }

    /// Returns whether an observation lost input.
    private func watch(_ runtime: AxolotyRuntime) async throws(ControlFailure) -> Bool {
        failures = await runtime.diagnosticsSnapshot().transportFailures
        do {
            // All three must be attached before the first request. Together
            // they hold eight unread values.
            try await runtime.observe(
                .channel(identifier: "sensor-readings"), from: .peers, overflow: .lossSensitive(capacity: 4)
            ) { readings in
                try await runtime.observe(
                    .advertise(objectType: "axoloty.sensor.Node"), from: .peers, overflow: .lossSensitive(capacity: 2)
                ) { announcements in
                    try await runtime.observeDepartures(overflow: .lossSensitive(capacity: 2)) { departures in
                        await withTaskGroup(of: Void.self) { group in
                            group.addTask { for await event in readings { await self.reading(event) } }
                            group.addTask { for await event in announcements { await self.announced(event) } }
                            group.addTask { for await event in departures { await self.departed(event) } }
                            group.addTask { await self.recover(runtime) }
                            // An overflow or the end of the runtime ends one.
                            _ = await group.next()
                            group.cancelAll()
                        }
                    }
                }
            }
            return false
        } catch RuntimeObservationError.overflowed {
            return true
        } catch is CancellationError {
            return false
        } catch {
            throw ControlFailure(detail: "scope dashboard: \(error)")
        }
    }

    private func isCurrent(_ context: RuntimeEventContext) -> Bool {
        floor.map { Int32(bitPattern: context.receiptTimeMS &- $0) > 0 } ?? true
    }

    private func reading(_ event: RuntimeEventValue) {
        guard event.context.sourceID == sensorSource else { return }
        guard isCurrent(event.context) else { return model.refusedReading() }
        _ = model.reading(event.value, event.context)
    }

    private func announced(_ event: RuntimeEventValue) {
        guard event.context.sourceID == sensorSource, isCurrent(event.context), isSensor(event.value) else { return }
        model.announced()
    }

    private func departed(_ event: RuntimeTypedEvent<RuntimeDeparture>) {
        let peer = event.context.sourceID
        guard peer == sensorSource, isCurrent(event.context), let departure = try? event.get(),
              departure.objectIDs.contains(peer) || departure.objectIDs.contains(sensorID) else { return }
        departures += 1
        model.departed()
    }

    /// Services the policy once per second and owns the open request.
    private func recover(_ runtime: AxolotyRuntime) async {
        var due = model.clock.now()
        var request: Task<Void, Never>?
        while await model.clock.wait(due) {
            due += 1_000
            // No scope reports an interruption. Compare a counter instead.
            let stats = await runtime.diagnosticsSnapshot()
            if stats.transportFailures != failures {
                failures = stats.transportFailures
                floor = uptimeMS()
                model.interrupted()
            }
            model.isConnected = stats.lifecycleState == .running
            guard let round = model.service() else { continue }
            // The two clocks differ, so the last request can still be open.
            request?.cancel()
            await request?.value
            let seen = departures
            request = Task { await self.ask(runtime, round, seen) }
        }
        request?.cancel()
        await request?.value
    }

    private func ask(_ runtime: AxolotyRuntime, _ round: RecoveryControl.Round, _ seen: Int) async {
        let result = try? await runtime.collect(
            .discover(payload: discover), limit: 1, accepting: { reply in
                reply.context.sourceID == sensorSource && (try? reply.get()).map(isSensor) == true
            }, deadline: .now + .seconds(5)
        )
        guard result?.replies.isEmpty == false else { return }
        // The answer and a departure have no common order. Refuse the round.
        model.answered(seen == departures ? round : nil)
    }
}
