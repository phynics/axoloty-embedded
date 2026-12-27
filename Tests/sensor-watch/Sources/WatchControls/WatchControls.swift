// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire
import Dispatch
import Foundation

private let host = "32400000-0000-4000-8000-000000000003"
private let source = "32400000-0000-4000-8000-000000000101"
private let root = "axoloty/1/axoloty-embedded/"
private let channel = RuntimeEventSelector.channel(identifier: "sensor-readings")

// Small definite-length CBOR test vectors. All map keys and strings are
// shorter than 24 bytes. The object ID is tag 37 followed by 16 bytes.
private func text(_ string: String) -> [UInt8] {
    precondition(string.utf8.count < 24)
    return [0x60 + UInt8(string.utf8.count)] + string.utf8
}

private let discover = [0xa1] + text("objectTypes") + [0x81] + text("axoloty.sensor.Node")

private func object(reading: UInt8? = nil) -> [UInt8] {
    var bytes = [0xa1] + text("object") + [reading == nil ? 0xa4 : 0xa6]
    bytes += text("objectId") + [0xd8, 37, 0x50]
    bytes += [0x32, 0x40, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 1, 2]
    bytes += text("coreType") + text("CoatyObject")
    bytes += text("objectType") + text("axoloty.sensor.Node")
    bytes += text("name") + text("sensor")
    if let reading {
        precondition(reading < 24)
        bytes += text("sequence") + [reading] + text("value") + [reading]
    }
    return bytes
}

/// The runtime owns the scopes, matching, correlations, ingress and reset.
/// Only the carrier and the two replies are scripted.
private actor Loopback: AxolotyRuntimeTransport {
    nonisolated let capabilities: RuntimeTransportCapabilities = []
    nonisolated let wireProfile = WireProfile.axoloty1CBOR
    nonisolated let maximumPayloadBytes = 512
    private var receive: (@Sendable (RuntimeInboundFrame) -> Void)?
    private var fail: (@Sendable (RuntimeTransportFailure) -> Void)?
    private var correlations = Set<String>()

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        self.receive = receive
    }

    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async {
        fail = handler
    }

    func stop() async {
        receive = nil
        fail = nil
    }

    func interrupt() {
        precondition(fail != nil)
        fail?(.init(code: .brokerUnavailable, detail: "W3"))
    }

    private func inject(_ suffix: String, _ payload: [UInt8]) {
        let route = root + suffix
        precondition(receive != nil && route.utf8.count <= 128 && payload.count <= maximumPayloadBytes)
        let now = UInt32(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds / 1_000_000)
        receive?(.profile(route: route, payload: payload, nowMS: now))
    }

    func reading(_ sequence: UInt8) {
        inject("CHN:sensor-readings/" + source, object(reading: sequence))
    }

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        guard case .publish(let message) = effect else { fatalError("unexpected route effect") }
        let prefix = root + "DSC/" + host + "/"
        precondition(message.route.hasPrefix(prefix) && message.route.utf8.count <= 128 && message.payload == discover)
        let id = String(message.route.dropFirst(prefix.count))
        precondition(UUID16(parsing: id) != nil && correlations.insert(id).inserted)
        if correlations.count == 1 {
            inject("ADV:CoatyObject/" + source, object())
        }
        inject("RSV/" + source + "/" + id, object())
    }
}

/// Hold a completed collection and an unread announcement across a real
/// runtime interruption. The experiment knows which side sent the only
/// Advertise. The public stream gives the consumer no matching epoch token.
private func w3(_ runtime: AxolotyRuntime, _ transport: Loopback) async throws(ControlFailure) {
    do {
        try await runtime.observe(
            .advertise(objectType: "axoloty.sensor.Node"), from: .peers, overflow: .lossSensitive(capacity: 8)
        ) { announcements in
            var generation = 0
            var applied = 0
            let old = generation
            let first = try await runtime.collect(
                .discover(payload: discover), limit: 1, deadline: .now + .seconds(5)
            )
            precondition(first.completion == .limitReached && first.droppedReplies == 0)
            await transport.interrupt()
            while await runtime.state() != .reconnecting { try await Task.sleep(for: .milliseconds(1)) }
            generation += 1
            await runtime.reconnect()
            let state = await runtime.state()
            precondition(state == .running)
            let current = generation
            let second = try await runtime.collect(
                .discover(payload: discover), limit: 1, deadline: .now + .seconds(5)
            )
            precondition(second.completion == .limitReached && second.droppedReplies == 0)
            var paused = announcements.makeAsyncIterator()
            let advertisement = await paused.next()
            precondition(advertisement?.value == object() && advertisement?.context.sourceID == UUID16(parsing: source))
            for (round, sample) in [(old, first), (current, second)] {
                let value = try sample.replies[0].get()
                precondition(value == object() && sample.replies[0].context.sourceID == UUID16(parsing: source))
                if round == generation { applied += 1 }
                if round == old { precondition(applied == 0) }
            }
            precondition(applied == 1 && generation == 1)
            print("W3 interrupted once. Old Advertise drained after reconnect, epoch unavailable.")
            print("W3 collect limitReached twice. Application round fence discarded old Resolve, applied new Resolve.")
        }
    } catch {
        throw ControlFailure(detail: "W3: \(error)")
    }
}

/// Delivery to the independent scope may resume its reader before the
/// paused scope overflows. Wait for the executor to record saturation.
private func l1(_ runtime: AxolotyRuntime, _ transport: Loopback) async throws(ControlFailure) {
    do {
        try await runtime.observe(channel, from: .peers, overflow: .lossSensitive(capacity: 8)) { independent in
            var fast = independent.makeAsyncIterator()
            var consumer = PausedReader(slots: 1)
            var unread = 0
            var gaps = 0
            do {
                try await runtime.observe(channel, from: .peers, overflow: .lossSensitive(capacity: 1)) { paused in
                    let before = await runtime.diagnosticsSnapshot()
                    for sequence: UInt8 in [1, 2] {
                        await transport.reading(sequence)
                        let received = await fast.next()
                        precondition(received?.value == object(reading: sequence))
                        if let received {
                            consumer.commit([.init(key: 1, bytes: received.value)])
                        }
                    }
                    let after = await runtime.diagnosticsSnapshot()
                    precondition(after.dispatchSaturation == before.dispatchSaturation + 1)
                    for await _ in paused { unread += 1 }
                }
            } catch RuntimeObservationError.overflowed(capacity: 1) {
                gaps += 1
            }
            precondition(gaps == 1)
            precondition(consumer.next() == .gap && consumer.next() == nil)
            print("L1 paused scope yielded \(unread) buffered value(s) before one overflow error. Independent scope received both.")
            // Never forward the partial result. A live reader cannot rely on
            // observing this error before it reads the buffered value.
            await transport.reading(3)
            let next = await fast.next()
            precondition(next?.value == object(reading: 3))
            print("L1 independent scope still receives after the failed scope ended.")
        }
    } catch {
        throw ControlFailure(detail: "L1: \(error)")
    }
}

private struct ControlFailure: Error {
    let detail: String
}

@main
enum WatchControls {
    static func main() async {
        let watchdog = Task.detached {
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { fatalError("watch control deadline exceeded") }
        }
        defer { watchdog.cancel() }
        do {
            let limits = try RuntimeCapacities(
                ingress: 8, dispatch: 8, stream: 8, eventStreams: 4,
                protocolMaximumPayloadBytes: 512, protocolMaximumTopicBytes: 128,
                protocolMaximumObjects: 2, protocolMaximumPendingCorrelations: 2
            )
            let builder = try RuntimeBuilder(
                sourceID: UUID16(parsing: host)!, namespace: "axoloty-embedded", capacities: limits
            )
            let transport = Loopback()
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            try await w3(runtime, transport)
            try await l1(runtime, transport)
            PausedReader.checkBoundaries()
            let stats = await runtime.diagnosticsSnapshot()
            precondition(stats.pendingRequests == 0 && stats.transportFailures == 1 && stats.dispatchSaturation == 1)
            await runtime.close()
        } catch {
            fatalError("watch controls failed: \(error)")
        }
    }
}
