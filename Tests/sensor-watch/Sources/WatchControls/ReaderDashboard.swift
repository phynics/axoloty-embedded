// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if ORDERED_READER
@_spi(AxolotyExperimental) import Axoloty
import AxolotyWire

/// One long-lived dashboard on the experimental ordered reader. One task reads
/// all inputs and services the policy whenever a read reaches its time limit.
/// The policy and the runtime must use the same clock.
actor ReaderDashboard {
    private var model: DashboardModel
    /// A round must start after this ordinal to confirm the sensor.
    private var cut: UInt64 = 0

    init(_ model: DashboardModel) { self.model = model }

    func run(_ runtime: AxolotyRuntime) async throws(ControlFailure) {
        do {
            // A gap ends the reader, not the dashboard.
            while try await runtime.withOrderedReader(
                objectTypes: ["axoloty.sensor.Node"], sourceID: sensorSource, objectID: sensorID,
                channel: "sensor-readings", limits: .init(keys: 1, batches: 8, changes: 8, bytes: 8192), { reader in
                    try await self.follow(reader)
                }
            ) { model.lost() }
        } catch is CancellationError {
        } catch {
            throw ControlFailure(detail: "reader dashboard: \(error)")
        }
    }

    /// Services the policy once per second between the batches. Returns whether
    /// the reader lost input.
    private func follow(_ reader: Reader) async throws(Reader.Failure) -> Bool {
        cut = 0
        var due = reader.nowMS, open: UInt64 = 0
        while true {
            let batch: Reader.Batch
            switch try await reader.next(untilMS: due) {
            case .batch(let next): batch = next
            case .end: return false
            case .deadline:
                due += 1_000
                guard model.service() != nil else { continue }
                // Core starts its window after the policy does, so the last
                // round can still be open. A refused round counts as an
                // attempt. The next one is due later.
                await reader.finish(round: open)
                open = (try? await reader.discover(payload: discover, timeoutMS: 5_000)) ?? 0
                continue
            }
            switch batch.change {
            case .reading:
                if let event = batch.event, model.reading(event.value, event.context) { cut = batch.ordinal }
            case .announced: model.announced()
            case .answered:
                guard let round = batch.round else { continue }
                if model.answered(round > cut ? model.active : nil) { await reader.finish(round: round) }
            case .removed: model.departed()
            case .interrupted:
                model.isConnected = false
                model.interrupted()
            case .resumed: model.isConnected = true
            case .gap: return true
            case .failed, .stopped: return false
            case .started: model.started()
            case .ended, .renewed, .displaced, .repeatCacheFull, .repeatSuppressed: continue
            }
        }
    }
}
#endif
