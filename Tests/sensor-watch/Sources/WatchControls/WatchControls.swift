// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire
import Dispatch
import Foundation
import Synchronization

let host = "32400000-0000-4000-8000-000000000003"
let source = "32400000-0000-4000-8000-000000000101"
let sibling = "32400000-0000-4000-8000-000000000103"
private let root = "axoloty/1/axoloty-embedded/"
private let channel = RuntimeEventSelector.channel(identifier: "sensor-readings")

// Small definite-length CBOR test vectors. All map keys and strings are
// shorter than 24 bytes. The object ID is tag 37 followed by 16 bytes.
func text(_ string: String) -> [UInt8] {
    precondition(string.utf8.count < 24)
    return [0x60 + UInt8(string.utf8.count)] + string.utf8
}

let discover = [0xa1] + text("objectTypes") + [0x81] + text("axoloty.sensor.Node")

func identifier(_ id: UInt8) -> [UInt8] {
    [0xd8, 37, 0x50, 0x32, 0x40, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 1, id]
}

func object(reading: UInt8? = nil, id: UInt8 = 2, type: String = "axoloty.sensor.Node") -> [UInt8] {
    var bytes = [0xa1] + text("object") + [reading == nil ? 0xa4 : 0xa6]
    bytes += text("objectId") + identifier(id)
    bytes += text("coreType") + text("CoatyObject")
    bytes += text("objectType") + text(type)
    bytes += text("name") + text("sensor")
    if let reading {
        precondition(reading < 24)
        bytes += text("sequence") + [reading] + text("value") + [reading]
    }
    return bytes
}

func versioned(_ version: UInt8, extra: UInt8) -> [UInt8] {
    // Two additional integer fields on the four-field object.
    var bytes = object()
    precondition(version < 24 && extra < 24)
    let map = 1 + text("object").count
    precondition(bytes[map] == 0xa4)
    bytes[map] = 0xa6
    bytes += text("schemaVersion") + [version]
    bytes += text("extra") + [extra]
    return bytes
}

func requestID(_ effect: RuntimeTransportEffect) -> String {
    guard case .publish(let message) = effect else { fatalError("unexpected route effect") }
    let prefix = root + "DSC/" + host + "/"
    precondition(message.route.hasPrefix(prefix) && message.route.utf8.count <= 128 && message.payload == discover)
    let id = String(message.route.dropFirst(prefix.count))
    precondition(UUID16(parsing: id) != nil)
    return id
}

/// The runtime owns the scopes, matching, correlations, ingress and reset.
/// Only the carrier, announcements and replies are scripted.
actor Loopback: AxolotyRuntimeTransport {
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
        if isCut { await withCheckedContinuation { connecting = $0 } }
        self.receive = receive
    }

    private var isCut = false
    private var connecting: CheckedContinuation<Void, Never>?

    /// Loses the connection and holds every attempt to replace it. Returns
    /// once the runtime has noticed the loss.
    func cut(_ runtime: AxolotyRuntime) async {
        isCut = true
        interrupt()
        while await runtime.state() == .running { await Task.yield() }
    }

    /// Returns once the runtime uses the new connection.
    func restore(_ runtime: AxolotyRuntime) async {
        isCut = false
        connecting?.resume()
        connecting = nil
        while await runtime.state() != .running { await Task.yield() }
    }

    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async {
        fail = handler
    }

    func stop() async {
        receive = nil
        fail = nil
    }

    private var held: AsyncStream<String>.Continuation?

    func withholdReply() -> AsyncStream<String> {
        precondition(held == nil)
        let sent = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(1))
        held = sent.continuation
        return sent.stream
    }

    private var manual: AsyncStream<String>.Continuation?

    /// From now on the script answers every Discover itself.
    func takeRequests() -> AsyncStream<String> {
        let sent = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(8))
        manual = sent.continuation
        return sent.stream
    }

    /// The check for repeated IDs must not grow in a resource count.
    func forgetRequests() { correlations.removeAll() }

    private var conflict: Bool?

    func planConflict(announceFirst: Bool) {
        precondition(conflict == nil && correlations.isEmpty)
        conflict = announceFirst
    }

    var sendCount: Int { correlations.count }

    func interrupt() {
        precondition(fail != nil)
        fail?(.init(code: .brokerUnavailable, detail: "W3"))
    }

    // Test barrier only. Keep the dashboard paused until withRunning
    // restores the connection. No reader has to poll or drive reconnect.
    func interruptAndWaitForRecovery(_ runtime: AxolotyRuntime) async {
        let diagnostics = await runtime.diagnostics()
        interrupt()
        let resumed = await diagnostics.first { $0.kind == .reconnected }
        precondition(resumed != nil)
    }

    func inject(_ suffix: String, _ payload: [UInt8], receipt: UInt32? = nil) {
        let route = root + suffix
        precondition(receive != nil && route.utf8.count <= 128 && payload.count <= maximumPayloadBytes)
        let now = UInt32(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds / 1_000_000)
        receive?(.profile(route: route, payload: payload, nowMS: receipt ?? now))
    }

    func reading(_ sequence: UInt8, channel: String = "sensor-readings") {
        inject("CHN:" + channel + "/" + source, object(reading: sequence))
    }

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        let id = requestID(effect)
        precondition(correlations.insert(id).inserted)
        if let signal = held {
            held = nil
            signal.yield(id)
            signal.finish()
            return
        }
        if let manual {
            guard case .enqueued = manual.yield(id) else { fatalError("unexpected Discover") }
            return
        }
        if let announceFirst = conflict {
            conflict = nil
            if announceFirst { inject("ADV:CoatyObject/" + source, object()) }
            inject("RSV/" + source + "/" + id, versioned(1, extra: 1))
            inject("RSV/" + source + "/" + id, versioned(1, extra: 2))
            inject("RSV/" + sibling + "/" + id, versioned(9, extra: 3))
            if !announceFirst { inject("ADV:CoatyObject/" + source, object()) }
            return
        }
        if correlations.count == 1 {
            inject("ADV:CoatyObject/" + source, object())
        }
        inject("RSV/" + source + "/" + id, object())
    }
}

/// Replay both carrier orders with a fresh dashboard for each. The
/// transport answers inside perform. Core owns the actual scope and the
/// correlation. A separate key from another source must survive decoding.
private func immediateReplies(_ runtime: AxolotyRuntime, _ transport: Loopback,
                              announceFirst: Bool) async throws(ControlFailure) {
    do {
        try await runtime.observe(
            .advertise(objectType: "axoloty.sensor.Node"), from: .peers, overflow: .lossSensitive(capacity: 8)
        ) { announcements in
            var stream = announcements.makeAsyncIterator()
            await transport.planConflict(announceFirst: announceFirst)
            var seen = [Int]()
            var firstProjection: Duration?
            let start = ContinuousClock.now
            let result = try await runtime.collect(
                .discover(payload: discover), limit: 2, by: { event in
                    let reply = SourceEvidence(event)
                    if seen.isEmpty {
                        precondition(reply.project() == reply.key && reply.key.source == UUID(uuidString: source))
                        firstProjection = start.duration(to: .now)
                    }
                    seen.append(reply.extensionValue)
                    return reply.key
                },
                deadline: start + .seconds(5)
            )
            precondition(result.completion == .limitReached && result.droppedReplies == 0)
            precondition(seen == [1, 2, 3])
            let evidence = result.replies.map(SourceEvidence.init)
            let first = evidence[0], other = evidence[1]
            precondition(first.key.source == UUID(uuidString: source))
            precondition(other.key.source == UUID(uuidString: sibling))
            precondition(first.key.object == UUID(uuidString: "32400000-0000-4000-8000-000000000102"))
            precondition(first.key.object == other.key.object)
            precondition(first.payload == versioned(1, extra: 2) && first.project() == first.key)
            precondition(other.payload == versioned(9, extra: 3) && other.project() == nil)
            precondition(first.extensionValue == 2 && other.extensionValue == 3)
            let bytes = first.payload.count + other.payload.count
            precondition(bytes <= 8192)
            let elapsed = start.duration(to: .now)
            print("Scope W1 first=\(announceFirst) firstUsable=\(firstProjection!)")
            if announceFirst { MembershipControl.check(primary: first.key, sibling: other.key) }
            let announcement = await stream.next()
            precondition(announcement?.context.sourceID == UUID16(parsing: source))
            precondition(announcement?.value == object())
            print("W1/W8 announceFirst=\(announceFirst) keys=2 replyBytes=\(bytes) collectionToProjection=\(elapsed)")
        }
        let sends = await transport.sendCount
        let stats = await runtime.diagnosticsSnapshot()
        precondition(sends == 1 && stats.pendingRequests == 0 && stats.dispatchSaturation == 0)
    } catch {
        throw ControlFailure(detail: "immediate replies: \(error)")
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
            await transport.interruptAndWaitForRecovery(runtime)
            generation += 1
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

/// Decode the one provisioned sensor on the Channel scope. The sequence is
/// used to identify the test frame, never to infer its age.
func sequence(_ payload: [UInt8], from sender: UUID16?) -> UInt32? {
    guard sender == UUID16(parsing: source), !payload.isEmpty, payload.count <= 512 else { return nil }
    let codec = WireCodec(profile: .axoloty1CBOR)
    return payload.withUnsafeBufferPointer { buffer in
        let reader = codec.reader(bytes: buffer.baseAddress!, length: buffer.count)
        guard let body = (try? ChannelWireData(from: reader))?.object else { return nil }
        return body.withBytes { bytes, count in
            let fields = codec.reader(bytes: bytes.assumingMemoryBound(to: UInt8.self), length: count)
            guard fields.readUUID("objectId") == UUID16(parsing: "32400000-0000-4000-8000-000000000102"),
                  let type = fields.readString("objectType"),
                  type.equals("axoloty.sensor.Node"),
                  let number = fields.readInt("sequence"), fields.readInt("value") == number % 100 else { return nil }
            return UInt32(exactly: number)
        }
    }
}

private func silentLoss(_ runtime: AxolotyRuntime, _ transport: Loopback) async throws(ControlFailure) {
    let sender = UUID16(parsing: source)!
    precondition(sequence(object(reading: 1), from: UUID16(parsing: host)) == nil)
    precondition(sequence(object(reading: 1, id: 3), from: sender) == nil)
    precondition(sequence(object(reading: 1, type: "other"), from: sender) == nil)
    precondition(sequence(object(), from: sender) == nil)
    precondition(sequence(object(reading: 1).dropLast() + [2], from: sender) == nil)
    precondition(sequence(Array(object(reading: 1).dropLast()), from: sender) == nil)
    do {
        let before = await transport.sendCount
        try await runtime.observe(channel, from: .peers, overflow: .lossSensitive(capacity: 8)) { readings in
            var stream = readings.makeAsyncIterator()
            var policy = RecoveryControl()
            for tick in 0...11 {
                let now = UInt64(tick) * 1_000
                if tick == 0 || tick == 7 {
                    await transport.reading(UInt8(tick))
                    guard let sample = await stream.next() else { fatalError("reader ended") }
                    precondition(sequence(sample.value, from: sample.context.sourceID) == UInt32(tick))
                    policy.reading(received: now, applied: now)
                }
                let round = policy.service(now)
                precondition((round != nil) == [0, 6, 11].contains(tick))
                if tick == 6 { precondition(policy.stale && !policy.fresh) }
                if let round {
                    let result = try await runtime.collect(
                        .discover(payload: discover), limit: 1, deadline: .now + .seconds(5)
                    )
                    precondition(result.completion == .limitReached && result.droppedReplies == 0)
                    let value = try result.replies[0].get()
                    precondition(result.replies[0].context.sourceID == sender && value == object())
                    precondition(policy.answer(round, at: now))
                    precondition(policy.fresh == (tick != 6))
                }
            }
            precondition(policy.fresh && policy.known && policy.active == nil)
        }
        let sent = await transport.sendCount
        precondition(sent - before == 3)
        print("W5/W7 one live Channel scope, no link event, three Discover sends at fixture times 0/6000/11000 ms.")
        print("Recovery fixed policy stride in bytes: \(MemoryLayout<RecoveryControl>.stride).")
    } catch {
        throw ControlFailure(detail: "silent loss: \(error)")
    }
}

/// Four paused scopes take 8 reservations each for the same eight frames.
/// Draining one leaves 31. Both target scopes still have eight local slots.
private func sharedOverflow(_ runtime: AxolotyRuntime, _ transport: Loopback) async throws(ControlFailure) {
    let filler = RuntimeEventSelector.channel(identifier: "fill")
    let policy = RuntimeObservationOverflow.lossSensitive(capacity: 8)
    do {
        try await runtime.observe(filler, from: .peers, overflow: policy) { a in
            try await runtime.observe(filler, from: .peers, overflow: policy) { b in
                try await runtime.observe(filler, from: .peers, overflow: policy) { c in
                    try await runtime.observe(filler, from: .peers, overflow: policy) { d in
                        for n: UInt8 in 1...8 { await transport.reading(n, channel: "fill") }
                        var first = a.makeAsyncIterator()
                        let drained = await first.next()
                        precondition(drained?.value == object(reading: 1))
                        try await runtime.observe(channel, from: .peers, overflow: policy) { older in
                            var gaps = 0
                            do {
                                try await runtime.observe(channel, from: .peers, overflow: policy) { newer in
                                    await transport.reading(9)
                                    for await _ in newer { fatalError("newer scope acquired the last reservation") }
                                }
                            } catch RuntimeObservationError.overflowed(capacity: 8) {
                                gaps += 1
                            }
                            precondition(gaps == 1)
                            var receiver = older.makeAsyncIterator()
                            let value = await receiver.next()
                            precondition(value?.value == object(reading: 9))
                            await transport.reading(10)
                            let next = await receiver.next()
                            precondition(next?.value == object(reading: 10))
                        }
                        // A shared drop cannot silently evict the filler scopes.
                        for n: UInt8 in 2...8 {
                            let value = await first.next()
                            precondition(value?.value == object(reading: n))
                        }
                        for stream in [b, c, d] {
                            var reader = stream.makeAsyncIterator()
                            for n: UInt8 in 1...8 {
                                let value = await reader.next()
                                precondition(value?.value == object(reading: n))
                            }
                        }
                    }
                }
            }
        }
        let stats = await runtime.diagnosticsSnapshot()
        precondition(stats.dispatchSaturation == 1 && stats.pendingRequests == 0)
        print("L2 last shared reservation went to the older reader. Newer overflowed once with local room.")
    } catch {
        throw ControlFailure(detail: "shared overflow: \(error)")
    }
}

/// Cancel only once the transport has seen the request. No reply, repeat
/// or follow-up request can be responsible for releasing the correlation.
private func cancelOpenRequest(_ runtime: AxolotyRuntime, _ transport: Loopback) async throws(ControlFailure) {
    var sent = await transport.withholdReply().makeAsyncIterator()
    let task = Task {
        try await runtime.collect(
            .discover(payload: discover), limit: 1, deadline: .now + .seconds(5)
        )
    }
    guard await sent.next() != nil else { fatalError("missing Discover") }
    let open = await runtime.diagnosticsSnapshot()
    precondition(open.pendingRequests == 1)
    task.cancel()
    do {
        let result = try await task.value
        precondition(result.completion == .cancelled && result.replies.isEmpty && result.droppedReplies == 0)
    } catch {
        throw ControlFailure(detail: "cancelled collection: \(error)")
    }
    let closed = await runtime.diagnosticsSnapshot()
    precondition(closed.pendingRequests == 0)
    print("L3 cancelled after send. Pending requests returned to zero without a reply. Retained bytes unavailable.")
}

struct ControlFailure: Error {
    let detail: String
}

/// Each part is a process of its own. They share nothing, so the wrapper
/// runs them side by side, and a heap count sees only its own work.
enum Part: String, CaseIterable {
    case controls, persistent
    case scopeCycles = "scope-cycles", scopeRuntimes = "scope-runtimes"
    #if ORDERED_READER
    case ordered, readerClock = "reader-clock"
    case readerCycles = "reader-cycles", readerRuntimes = "reader-runtimes"
    case readerCache = "reader-cache", scopeCache = "scope-cache"
    #endif
}

@main
enum WatchControls {
    /// Where a script is, for the message of the watchdog.
    static let progress = Mutex("start")

    static func main() async {
        let watchdog = Task.detached {
            try? await Task.sleep(for: .seconds(60))
            if !Task.isCancelled { fatalError("deadline exceeded at \(progress.withLock { $0 })") }
        }
        defer { watchdog.cancel() }
        guard CommandLine.arguments.count == 2 else {
            print(Part.allCases.map(\.rawValue).joined(separator: "\n"))
            return
        }
        guard let part = Part(rawValue: CommandLine.arguments[1]) else { fatalError("unknown part") }
        do {
            switch part {
            case .controls: try await controls()
            case .persistent: try await PersistentTrial.run()
            case .scopeCycles: try await ResourceTrial.runCycles(.scopes, try PersistentTrial.definition())
            case .scopeRuntimes: try await ResourceTrial.runLifetimes(.scopes, try PersistentTrial.definition())
            #if ORDERED_READER
            case .ordered: try await OrderedTrial.run(builder: builder(), shared: hosted(streams: 6))
            case .readerClock: try await PersistentTrial.runRealTime()
            case .readerCycles: try await ResourceTrial.runCycles(.reader, try PersistentTrial.definition())
            case .readerRuntimes: try await ResourceTrial.runLifetimes(.reader, try PersistentTrial.definition())
            case .readerCache: try await ResourceTrial.runCache(byReader: true)
            case .scopeCache: try await ResourceTrial.runCache(byReader: false)
            #endif
            }
        } catch {
            fatalError("watch controls failed: \(error)")
        }
    }

    /// The limits of the trial: two objects, two requests, four streams.
    private static func builder() throws(ControlFailure) -> RuntimeBuilder {
        do {
            return try RuntimeBuilder(
                sourceID: UUID16(parsing: host)!, namespace: "axoloty-embedded", capacities: limits(streams: 4)
            )
        } catch { throw ControlFailure(detail: "builder: \(error)") }
    }

    /// The same limits with the 32 values that all scopes share. More
    /// streams let a test fill them within the limit of eight for each scope.
    static func hosted(streams: Int) throws(ControlFailure) -> RuntimeBuilder {
        do {
            return try RuntimeBuilder(
                sourceID: UUID16(parsing: host)!, namespace: "axoloty-embedded",
                capacities: RuntimeCapacities(hosted: RuntimeHostedLimits(maximumPayloadBytes: 512), base: limits(streams: streams))
            )
        } catch { throw ControlFailure(detail: "hosted builder: \(error)") }
    }

    private static func limits(streams: Int) throws(ControlFailure) -> RuntimeCapacities {
        do {
            return try RuntimeCapacities(
                ingress: 8, dispatch: 8, stream: 8, eventStreams: streams,
                protocolMaximumPayloadBytes: 512, protocolMaximumTopicBytes: 128,
                protocolMaximumObjects: 2, protocolMaximumPendingCorrelations: 2
            )
        } catch { throw ControlFailure(detail: "limits: \(error)") }
    }

    private static func controls() async throws(ControlFailure) {
        do {
            for first in [false, true] {
                let peer = Loopback()
                let dashboard = AxolotyRuntime(definition: try builder().finish(), transport: peer)
                try await dashboard.start()
                try await immediateReplies(dashboard, peer, announceFirst: first)
                await dashboard.close()
            }
            let carrier = Loopback()
            let overloaded = AxolotyRuntime(definition: try hosted(streams: 6).finish(), transport: carrier)
            try await overloaded.start()
            try await sharedOverflow(overloaded, carrier)
            await overloaded.close()
            let transport = Loopback()
            let runtime = AxolotyRuntime(definition: try builder().finish(), transport: transport)
            try await runtime.withRunning { runtime in
                try await w3(runtime, transport)
                try await l1(runtime, transport)
                PausedReader.checkBoundaries()
                RecoveryControl.checkTimers()
                try await silentLoss(runtime, transport)
                try await cancelOpenRequest(runtime, transport)
                let stats = await runtime.diagnosticsSnapshot()
                precondition(stats.pendingRequests == 0 && stats.transportFailures == 1 && stats.dispatchSaturation == 1)
            }
        } catch {
            throw ControlFailure(detail: "controls: \(error)")
        }
    }
}
