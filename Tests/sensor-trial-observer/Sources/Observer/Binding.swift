// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import Axoloty
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire
@_spi(AxolotyRuntimeAdapter) import AxolotyZenoh
import Foundation
import Synchronization

// Pass the original callbacks and effects to Core's stock binding. There is
// one reader, no identity publication and no other caller of Discover.
final class Binding: RuntimePacedTransport, RuntimeLinkReportingTransport, RuntimeLivelinessReportingTransport {
    private let zenoh: ZenohBinding
    private let prefix: String
    private struct Counts {
        var last: String?
        var outstanding: String?
        var armed = false
        var publications = 0, repetitions = 0, failures = 0
        var maxRoute = 0, maxPayload = 0
    }
    private let counts = Mutex(Counts())
    var capabilities: RuntimeTransportCapabilities { zenoh.capabilities }
    var wireProfile: WireProfile { zenoh.wireProfile }
    var maximumPayloadBytes: Int { zenoh.maximumPayloadBytes }

    init(_ endpoint: String, source: String) throws(AxolotyError) {
        prefix = "axoloty/1/axoloty-embedded/DSC/" + source + "/"
        precondition(prefix.utf8.count + 36 <= 128 && query.count <= 512)
        zenoh = ZenohBinding(configuration: try ZenohBindingConfiguration(
            mode: .client, connectEndpoints: [endpoint], multicastScoutingEnabled: false,
            gossipScoutingEnabled: false, maximumPayloadBytes: 512))
    }

    func arm() {
        counts.withLock {
            guard !$0.armed, $0.outstanding == nil else { fail("overlapping requests") }
            $0.armed = true
        }
    }

    func refused() {
        counts.withLock {
            guard $0.armed && $0.outstanding == nil else { fail("effect on refused request") }
            $0.armed = false
        }
    }

    func takeID() -> String? {
        counts.withLock {
            guard let id = $0.outstanding else { return nil }
            $0.outstanding = nil
            $0.armed = false
            return id
        }
    }

    func counters() -> [String: Int] {
        counts.withLock {
            ["transportAttempts": $0.publications, "repetitions": $0.repetitions,
             "effectFailures": $0.failures, "peakOutboundRouteBytes": $0.maxRoute,
             "peakOutboundPayloadBytes": $0.maxPayload]
        }
    }

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        guard case .publish(let message) = effect, message.route.hasPrefix(prefix),
              message.route.utf8.count <= 128, message.payload == query else {
            fail("unexpected outbound effect or incorrect route, payload or limit")
        }
        let id = String(message.route.dropFirst(prefix.count))
        guard let parsed = UUID16(parsing: id), uuid(parsed) == id else { fail("bad correlation") }
        counts.withLock {
            $0.publications += 1
            $0.maxRoute = max($0.maxRoute, message.route.utf8.count)
            $0.maxPayload = max($0.maxPayload, message.payload.count)
            if $0.last == id {
                $0.repetitions += 1
            } else {
                guard $0.armed, $0.outstanding == nil else { fail("unmatched Discover publish") }
                $0.outstanding = id
                $0.last = id
            }
        }
        do { try await zenoh.perform(effect) }
        catch {
            counts.withLock { $0.failures += 1 }
            diagnostic("effect \(id) failed \(error)")
            throw error
        }
    }

    func start(receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
               lastWill: RuntimeTransportLastWill?) async throws(AxolotyError) {
        guard lastWill == nil else { fail("unexpected host last will") }
        try await zenoh.start(receive: { frame in
            // Core ignores ADV::objectType. Reject any unexpected direct
            // sensor route so an ordered .announced proves the primary.
            if case let .profile(route, _, _) = frame, route.hasPrefix("axoloty/1/axoloty-embedded/ADV"),
               route.hasSuffix("/" + sensorSource),
               route != "axoloty/1/axoloty-embedded/ADV:CoatyObject/" + sensorSource,
               route != "axoloty/1/axoloty-embedded/ADV::axoloty.sensor.Node/" + sensorSource {
                fail("unexpected Advertise route from sensor")
            }
            receive(frame)
        }, lastWill: lastWill)
    }

    func stop() async { await zenoh.stop() }
    func classifyRoute(_ route: ByteSlice) -> ProtocolRouteClassification { zenoh.classifyRoute(route) }
    func setDiagnostics(_ sink: RuntimeTransportDiagnostics) async { await zenoh.setDiagnostics(sink) }
    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async {
        await zenoh.setFailureHandler(handler)
    }
    func setRecoveryHandler(_ handler: @escaping @Sendable () -> Void) async {
        await zenoh.setRecoveryHandler(handler)
    }
    func activateProfileInterest(namespace: String) async throws(AxolotyError) {
        try await zenoh.activateProfileInterest(namespace: namespace)
    }
    func deactivateProfileInterest(namespace: String) async throws(AxolotyError) {
        try await zenoh.deactivateProfileInterest(namespace: namespace)
    }
    func setReceiveRoom(_ room: @escaping @Sendable () -> Int) async { await zenoh.setReceiveRoom(room) }
    func setLinkHandler(_ handler: @escaping @Sendable (RuntimeTransportLinks) -> Void) async {
        await zenoh.setLinkHandler(handler)
    }
    func setLiveliness(of host: RuntimeHostStart, handler: @escaping @Sendable (RuntimeLivelinessChange) -> Void) async {
        await zenoh.setLiveliness(of: host, handler: handler)
    }
}
