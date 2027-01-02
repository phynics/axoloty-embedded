// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// One network session of the sensor node, from network bring-up to teardown.
// Protocol decisions stay in the static runtime: this file moves its publish
// actions to the carrier and its inbound frames back.

@_spi(AxolotyExperimental) import AxolotyProtocol
@_spi(AxolotyExperimental) import AxolotyStaticRuntime
import AxolotyWire

enum SensorNodeTiming {
    static let bringUpDeadlineMS: UInt32 = 30_000
    static let readingPeriodMS: UInt64 = 2_000
    static let metricsEveryReadings: UInt32 = 5
    static let idleTicks: UInt32 = 10
    static let retryBaseTicks: UInt32 = 1_000
    static let retryCeilingTicks: UInt32 = 30_000
    static let maximumFailedSessions: UInt32 = 10
    /// How long every direct send may be refused before the session ends.
    ///
    /// Longer than a stalled stream needs to drain, so congestion alone does not
    /// cost a reconnect. The platform stops its extended network retries once
    /// the bring-up deadline has passed, so a longer outage needs a new session.
    static let refusalLimitMS: UInt64 = 30_000
    static let nameCapacity = 48
}

/// The step a session had reached when it ended. The closed set of names is the
/// `stage` field of the session-ended record, so an operator can tell which
/// step of bring-up failed without a debug build.
enum SensorNodeStage {
    case network, lastWill, connect, subscribe, advertise, serving

    /// The session-ended record for this stage.
    var endedRecord: StaticString {
        switch self {
        case .network: "{\"event\":\"sensor-node-session-ended\",\"stage\":\"network\"}\n"
        case .lastWill: "{\"event\":\"sensor-node-session-ended\",\"stage\":\"last-will\"}\n"
        case .connect: "{\"event\":\"sensor-node-session-ended\",\"stage\":\"connect\"}\n"
        case .subscribe: "{\"event\":\"sensor-node-session-ended\",\"stage\":\"subscribe\"}\n"
        case .advertise: "{\"event\":\"sensor-node-session-ended\",\"stage\":\"advertise\"}\n"
        case .serving: "{\"event\":\"sensor-node-session-ended\",\"stage\":\"serving\"}\n"
        }
    }
}

extension SensorNodeCounters {
    /// Records one completed reading that started at `startUs`.
    mutating func noteReading(since startUs: UInt64, _ platform: EmbeddedPlatformCapabilities) {
        readingLastUs = sensorNodeElapsedUs(since: startUs, platform)
        readingMaxUs = max(readingMaxUs, readingLastUs)
    }

    /// Records one served frame that started at `startUs`.
    mutating func noteFrame(since startUs: UInt64, _ platform: EmbeddedPlatformCapabilities) {
        frameLastUs = sensorNodeElapsedUs(since: startUs, platform)
        frameMaxUs = max(frameMaxUs, frameLastUs)
    }
}

/// What became of the publications of one operation.
enum SensorSendResult {
    /// The carrier took every publication.
    case sent
    /// The carrier did not take a direct send. The session itself is sound.
    case skipped
    /// The runtime refused the operation, or the carrier failed.
    case failed
}

/// Decides whether a session continues after a send while it is serving.
///
/// A skipped reading is superseded by the next one, and a requester repeats a
/// Discover that got no Resolve, so neither is sent again.
struct SensorSendProgress {
    var lastSentMS: UInt64

    /// - Returns: `false` when the session has to end.
    mutating func continues(
        after result: SensorSendResult, nowMS: UInt64, counters: inout SensorNodeCounters
    ) -> Bool {
        switch result {
        case .sent:
            lastSentMS = nowMS
            return true
        case .skipped:
            counters.publishRefused &+= 1
            if nowMS &- lastSentMS < SensorNodeTiming.refusalLimitMS { return true }
        case .failed:
            break
        }
        counters.publishFailures &+= 1
        return false
    }
}

/// Writes one static line to the platform log.
func sensorNodeLog(_ platform: EmbeddedPlatformCapabilities, _ text: StaticString) {
    _ = try? platform.writeLog(text.utf8Start, length: UInt32(text.utf8CodeUnitCount))
}

@inline(__always)
private func sensorNodeNowUS(_ platform: EmbeddedPlatformCapabilities) -> UInt64 {
    (try? platform.nowMicroseconds()) ?? 0
}

/// Microseconds since `startUs`, saturating at `UInt32.max`.
@inline(__always)
private func sensorNodeElapsedUs(since startUs: UInt64, _ platform: EmbeddedPlatformCapabilities) -> UInt32 {
    let elapsed = sensorNodeNowUS(platform) &- startUs
    return elapsed > UInt64(UInt32.max) ? UInt32.max : UInt32(elapsed)
}

@inline(__always)
private func sensorNodeNowMS(_ platform: EmbeddedPlatformCapabilities) -> UInt64 {
    ((try? platform.nowMicroseconds()) ?? 0) / 1_000
}

/// Reports the node's footprint and work counters as one JSON line.
private func logSensorNodeMetrics(
    _ platform: EmbeddedPlatformCapabilities, carrier: EmbeddedCarrierCapabilities, counters: SensorNodeCounters
) {
    var metrics = axoloty_platform_metrics_v1()
    guard (try? platform.readMetrics(into: &metrics)) != nil else { return }
    #if AXOLOTY_SENSOR_PROBES
    sensor_probe_sample(counters.readings, metrics.free_internal_heap, metrics.minimum_free_internal_heap,
                        metrics.largest_internal_block, metrics.main_stack_high_water)
    #endif
    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: sensorNodeMetricsLineCapacity) { storage in
        // A carrier without both counters reports neither.
        var carrierCounters: SensorNodeCarrierCounters?
        if let dropped = carrier.readMetric(.framesDropped), let oversized = carrier.readMetric(.framesOversized) {
            carrierCounters = SensorNodeCarrierCounters(framesDropped: dropped, framesOversized: oversized)
        }
        let count = writeSensorNodeMetrics(into: storage, counters: counters, metrics: metrics,
                                           carrier: carrierCounters)
        _ = try? platform.writeLog(UnsafePointer(storage.baseAddress!), length: UInt32(count))
    }
}

/// Publishes one drained runtime action on its profile route.
///
/// - Parameter direct: Offers the bytes once without waiting for the network.
///   The caller must have checked that the carrier supports it.
private func publishSensorAction(
    _ publication: BorrowedProtocolPublication,
    carrier: EmbeddedCarrierCapabilities,
    topic: UnsafeMutablePointer<UInt8>, topicCapacity: Int,
    direct: Bool = false
) -> SensorSendResult {
    guard case .profile(let filter, let filterKind) = publication.target,
          let length = writeSensorRoute(
            into: topic, capacity: topicCapacity,
            event: publication.routingKey.capability.wireEventType,
            filter: filter, filterKind: filterKind,
            source: publication.routingKey.sourceID,
            correlation: publication.routingKey.correlationID
          ) else { return .failed }
    return publication.payload.withBytes { bytes, count in
        let payload = bytes.assumingMemoryBound(to: UInt8.self)
        if direct {
            guard let offered = try? carrier.offer(
                topic: UnsafePointer(topic), topicLength: UInt32(length),
                payload: payload, payloadLength: UInt32(count), using: .direct
            ) else { return .failed }
            // The peer may have an indeterminate send already. Sending it again
            // could duplicate it, so treat it like a refusal.
            return offered == .accepted ? .sent : .skipped
        }
        #if AXOLOTY_SENSOR_PROBES
        // Engineering image only: time the one synchronous carrier call.
        sensor_probe_publish_begin(UInt32(length), UInt32(count))
        let sent = (try? carrier.publish(
            topic: UnsafePointer(topic), topicLength: UInt32(length),
            payload: payload, payloadLength: UInt32(count)
        )) != nil
        sensor_probe_publish_end(sent ? 1 : 0)
        return sent ? .sent : .failed
        #else
        return (try? carrier.publish(
            topic: UnsafePointer(topic), topicLength: UInt32(length),
            payload: payload, payloadLength: UInt32(count)
        )) != nil ? .sent : .failed
        #endif
    }
}

/// Sends one local operation and publishes what the runtime produced.
private func sendSensorOperation(
    _ operation: ProtocolLocalOperation,
    runtime: inout SensorNodeRuntime,
    carrier: EmbeddedCarrierCapabilities,
    topic: UnsafeMutablePointer<UInt8>, topicCapacity: Int,
    nowMS: UInt32,
    direct: Bool = false
) -> SensorSendResult {
    guard runtime.send(operation, nowMS: nowMS) == .accepted else { return .failed }
    var result = SensorSendResult.sent
    runtime.drain { action in
        guard case .publish(let publication) = action else { return }
        switch publishSensorAction(
            publication, carrier: carrier, topic: topic, topicCapacity: topicCapacity, direct: direct
        ) {
        case .sent: break
        case .skipped: if result == .sent { result = .skipped }
        case .failed: result = .failed
        }
    }
    return result
}

/// Configures the Deadvertise a carrier with a last will publishes for us.
private func configureSensorLastWill(
    carrier: EmbeddedCarrierCapabilities,
    topic: UnsafeMutablePointer<UInt8>, topicCapacity: Int,
    payload: UnsafeMutablePointer<UInt8>, payloadCapacity: Int
) -> Bool {
    guard (try? carrier.supportsLastWill()) == true else { return true }
    guard let topicLength = writeSensorRoute(
            into: topic, capacity: topicCapacity, event: .deadvertise,
            filter: nil, filterKind: .direct, source: SensorNodeIdentity.agent, correlation: nil
          ),
          let payloadLength = encodeSensorDeadvertisePayload(into: payload, capacity: payloadCapacity) else {
        return false
    }
    return (try? carrier.configureLastWill(
        topic: UnsafePointer(topic), topicLength: UInt32(topicLength),
        payload: UnsafePointer(payload), payloadLength: UInt32(payloadLength)
    )) != nil
}

/// Runs one session: bring-up, the serve loop, and teardown.
///
/// - Returns: `true` when the session got as far as advertising.
func runSensorNodeSession(
    _ capabilities: EmbeddedCapabilities,
    runtime: inout SensorNodeRuntime,
    counters: inout SensorNodeCounters
) -> Bool {
    let platform = capabilities.platform
    let carrier = capabilities.carrier
    let topicCapacity = Int(EmbeddedApplicationRequirements.current.maxTopicLength)
    let payloadCapacity = Int(EmbeddedApplicationRequirements.current.maxPayloadSize)
    runtime.resetTransport()
    return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: topicCapacity) { topic in
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: payloadCapacity) { payload in
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: SensorNodeTiming.nameCapacity) { name in
                let topicBase = topic.baseAddress!
                let payloadBase = payload.baseAddress!
                let nameLength = (try? platform.copyDeviceDisplayName(
                    into: name.baseAddress!, capacity: UInt32(name.count)
                )) ?? 0
                let nameSlice = ByteSlice(bytes: UnsafePointer(name.baseAddress!), length: Int(nameLength))

                // Validate the actual object before connecting. Last-will setup reuses
                // this buffer, so encode again for the eventual publication.
                let budget = sensorRouteBudget()
                guard let startupLength = encodeSensorObjectPayload(into: payloadBase, capacity: payload.count, name: nameSlice),
                      (try? budget.checkAdvertisement(
                          ByteSlice(bytes: UnsafePointer(payloadBase), length: startupLength), codec: sensorCodec()
                      )) == 2,
                      (try? budget.check(.channel, profile: sensorNodeWireProfile(),
                                         filterBytes: SensorNodeIdentity.channel.utf8CodeUnitCount)) != nil
                else { return false }

                var connected = false
                var reachedNetwork = false
                var stage = SensorNodeStage.network
                #if AXOLOTY_SENSOR_PROBES
                sensor_probe_begin(counters.sessions)
                #endif
                defer {
                    #if AXOLOTY_SENSOR_PROBES
                    sensor_probe_exit()
                    #endif
                    if connected { _ = try? carrier.disconnect() }
                    _ = try? platform.cleanupNetwork()
                    #if AXOLOTY_SENSOR_PROBES
                    sensor_probe_end(counters.readings)
                    #endif
                    sensorNodeLog(platform, stage.endedRecord)
                }

                guard let network = try? platform.prepareNetwork(deadlineMilliseconds: SensorNodeTiming.bringUpDeadlineMS),
                      network & 3 == 3 else {
                    return false
                }
                stage = .lastWill
                guard configureSensorLastWill(
                    carrier: carrier, topic: topicBase, topicCapacity: topic.count,
                    payload: payloadBase, payloadCapacity: payload.count
                ) else {
                    return false
                }
                stage = .connect
                guard (try? carrier.connect(deadlineMilliseconds: SensorNodeTiming.bringUpDeadlineMS)) != nil else {
                    return false
                }
                connected = true

                stage = .subscribe
                guard let length = writeSensorDiscoverInterest(into: topicBase, capacity: topic.count),
                      (try? carrier.subscribe(
                          topic: topicBase, length: UInt32(length),
                          deadlineMilliseconds: SensorNodeTiming.bringUpDeadlineMS
                      )) != nil else {
                    return false
                }
                stage = .advertise
                guard let advertiseLength = encodeSensorObjectPayload(
                        into: payloadBase, capacity: payload.count, name: nameSlice
                      ),
                      sendSensorOperation(
                        .advertise(
                            sourceID: SensorNodeIdentity.agent,
                            payload: ByteSlice(bytes: UnsafePointer(payloadBase), length: advertiseLength)
                        ),
                        runtime: &runtime, carrier: carrier,
                        topic: topicBase, topicCapacity: topic.count,
                        nowMS: UInt32(truncatingIfNeeded: sensorNodeNowMS(platform))
                      ) == .sent else {
                    return false
                }
                stage = .serving
                reachedNetwork = true
                #if AXOLOTY_SENSOR_PROBES
                // The probe writes this record itself, with the session and the time.
                sensor_probe_serving()
                #else
                sensorNodeLog(platform, "{\"event\":\"sensor-node-advertised\"}\n")
                #endif

                // The Advertise above waits for the carrier: the runtime counts the
                // object as announced once it accepts the operation. While serving,
                // a carrier that can refuse must not hold up the loop.
                let direct = carrier.supportsPublishing(.direct)
                var nextReadingMS = sensorNodeNowMS(platform)
                var progress = SensorSendProgress(lastSentMS: nextReadingMS)
                while true {
                    #if AXOLOTY_SENSOR_PROBES
                    sensor_probe_sync()
                    #endif
                    let nowMS = sensorNodeNowMS(platform)
                    if nowMS >= nextReadingMS {
                        nextReadingMS = nowMS + SensorNodeTiming.readingPeriodMS
                        counters.readings &+= 1
                        #if AXOLOTY_SENSOR_PROBES
                        sensor_probe_reading_begin()
                        #endif
                        let readingStartUs = sensorNodeNowUS(platform)
                        var result = SensorSendResult.failed
                        if let length = encodeSensorObjectPayload(
                            into: payloadBase, capacity: payload.count, name: nameSlice,
                            reading: (sequence: counters.readings, value: Int(counters.readings % 100))
                        ) {
                            result = sendSensorOperation(
                                .channel(
                                    sourceID: SensorNodeIdentity.agent,
                                    payload: ByteSlice(bytes: UnsafePointer(payloadBase), length: length),
                                    identifier: sensorNodeSlice(SensorNodeIdentity.channel)
                                ),
                                runtime: &runtime, carrier: carrier,
                                topic: topicBase, topicCapacity: topic.count,
                                nowMS: UInt32(truncatingIfNeeded: nowMS), direct: direct
                            )
                        }
                        #if AXOLOTY_SENSOR_PROBES
                        // The probe line is slow serial output. Note the reading
                        // first, so that the line does not count as reading time.
                        if result == .sent { counters.noteReading(since: readingStartUs, platform) }
                        sensor_probe_reading_end(counters.readings, counters.readings % 100, readingStartUs,
                                                 result == .sent ? 1 : 0)
                        #endif
                        guard progress.continues(after: result, nowMS: nowMS, counters: &counters) else {
                            return reachedNetwork
                        }
                        #if !AXOLOTY_SENSOR_PROBES
                        if result == .sent { counters.noteReading(since: readingStartUs, platform) }
                        #endif
                        if counters.readings % SensorNodeTiming.metricsEveryReadings == 0 {
                            logSensorNodeMetrics(platform, carrier: carrier, counters: counters)
                        }
                    }

                    var topicLength: UInt32 = 0
                    var payloadLength: UInt32 = 0
                    // A frame larger than these buffers stays queued in the
                    // carrier, so `insufficientCapacity` ends the session; the
                    // reconnect discards it.
                    #if AXOLOTY_SENSOR_PROBES
                    sensor_probe_poll()
                    #endif
                    guard let polled = try? carrier.pollOneEvent(
                        topic: topicBase, topicCapacity: UInt32(topic.count), topicLength: &topicLength,
                        payload: payloadBase, payloadCapacity: UInt32(payload.count), payloadLength: &payloadLength
                    ) else {
                        return reachedNetwork
                    }
                    switch polled {
                    case .closed:
                        return reachedNetwork
                    case .noEvent:
                        _ = try? platform.delay(ticks: SensorNodeTiming.idleTicks)
                        #if AXOLOTY_SENSOR_PROBES
                        sensor_probe_delay_return()
                        #endif
                    case .event:
                        if let result = serveSensorFrame(
                            topic: topicBase, topicLength: Int(topicLength), topicCapacity: topic.count,
                            payload: payloadBase, payloadLength: Int(payloadLength), payloadCapacity: payload.count,
                            name: nameSlice, platform: platform, carrier: carrier, runtime: &runtime, counters: &counters,
                            nowMS: UInt32(truncatingIfNeeded: nowMS), direct: direct
                        ), !progress.continues(after: result, nowMS: nowMS, counters: &counters) {
                            return reachedNetwork
                        }
                    }
                }
            }
        }
    }
}

/// Processes one inbound frame and answers a matching Discover.
///
/// The request is copied out of the receive buffers before the same buffers
/// carry the response.
///
/// A frame that earns a Resolve is timed from `runtime.receive` through the
/// Resolve publish returning, which includes the carrier's call into the network
/// stack.
///
/// - Returns: `nil` when the frame needs no answer.
private func serveSensorFrame(
    topic: UnsafeMutablePointer<UInt8>, topicLength: Int, topicCapacity: Int,
    payload: UnsafeMutablePointer<UInt8>, payloadLength: Int, payloadCapacity: Int,
    name: ByteSlice,
    platform: EmbeddedPlatformCapabilities,
    carrier: EmbeddedCarrierCapabilities,
    runtime: inout SensorNodeRuntime,
    counters: inout SensorNodeCounters,
    nowMS: UInt32,
    direct: Bool = false
) -> SensorSendResult? {
    let frameStartUs = sensorNodeNowUS(platform)
    let outcome = runtime.receive(
        topic: ByteSlice(bytes: UnsafePointer(topic), length: topicLength),
        payload: ByteSlice(bytes: UnsafePointer(payload), length: payloadLength),
        nowMS: nowMS
    )
    if case .rejected = outcome { counters.rejected &+= 1 }
    var request: UUID16?
    runtime.drain { action in
        if case .deliver(let delivery) = action,
           delivery.routingKey.capability == .discover,
           sensorDiscoverMatches(delivery.payload) {
            request = delivery.routingKey.correlationID
        }
    }
    guard let request else { return nil }
    guard let length = encodeSensorObjectPayload(into: payload, capacity: payloadCapacity, name: name) else {
        return .failed
    }
    counters.resolves &+= 1
    let sent = sendSensorOperation(
        .resolve(
            sourceID: SensorNodeIdentity.agent,
            correlationID: request,
            payload: ByteSlice(bytes: UnsafePointer(payload), length: length)
        ),
        runtime: &runtime, carrier: carrier,
        topic: topic, topicCapacity: topicCapacity,
        nowMS: nowMS, direct: direct
    )
    if sent == .sent { counters.noteFrame(since: frameStartUs, platform) }
    return sent
}
