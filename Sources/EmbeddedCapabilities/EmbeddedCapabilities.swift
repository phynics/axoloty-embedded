// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// Failure returned when a platform or carrier operation cannot complete.
public enum EmbeddedCapabilityError: Error {
    /// A table has an unsupported version, size, capability set, or function.
    case invalidABI
    /// The operation rejected an argument or its caller-owned buffer.
    case invalidArgument
    /// The operation needs a larger caller-owned buffer.
    case insufficientCapacity
    /// The carrier has closed.
    case closed
    /// The requested operation is unavailable or failed.
    case operationFailed
    /// The selected application did not declare this operation.
    case capabilityUnavailable
}

/// Failure while starting or completing a platform heap trace.
public enum EmbeddedHeapTraceError: Error, Equatable {
    /// The application did not declare heap tracing as a capability.
    case capabilityUnavailable
    /// The validated platform table is missing the required function.
    case invalidABI
    /// The platform could not initialize or start heap tracing.
    case startFailed
    /// The platform could not stop tracing or produce a valid summary.
    case stopFailed
    /// The trace buffer overflowed, so its allocation count is incomplete.
    case overflow
}

/// Typed access to the immutable platform and carrier tables supplied at entry.
///
/// The tables and their contexts must remain alive for the synchronous
/// application entry call. Methods do not retain or return their pointers.
public struct EmbeddedCapabilities {
    /// Platform operations supplied by the selected board integration.
    public let platform: EmbeddedPlatformCapabilities
    /// Carrier operations supplied by the selected transport.
    public let carrier: EmbeddedCarrierCapabilities

    /// Validates both version 1 tables before constructing typed capabilities.
    public init?(
        validatingPlatform platform: UnsafePointer<axoloty_platform_v1>?,
        carrier: UnsafePointer<axoloty_carrier_v1>?,
        requirements: EmbeddedRequirements
    ) {
        guard let platform, let carrier,
              axoloty_platform_v1_validate_requirements(
                platform, requirements.platformCapabilities, requirements.platformFunctions
              ) != 0,
              axoloty_carrier_v1_validate_requirements(
                carrier, requirements.carrierCapabilities, requirements.carrierFunctions
              ) != 0 else {
            return nil
        }
        self.platform = EmbeddedPlatformCapabilities(table: platform, requirements: requirements)
        self.carrier = EmbeddedCarrierCapabilities(table: carrier, requirements: requirements)
    }
}

/// Typed platform operations backed by `axoloty_platform_v1`.
public struct EmbeddedPlatformCapabilities {
    private let table: UnsafePointer<axoloty_platform_v1>
    private let requirements: EmbeddedRequirements

    fileprivate init(table: UnsafePointer<axoloty_platform_v1>, requirements: EmbeddedRequirements) {
        self.table = table
        self.requirements = requirements
    }

    /// Returns monotonic microseconds since platform startup.
    public func nowMicroseconds() throws(EmbeddedCapabilityError) -> UInt64 {
        var value: UInt64 = 0
        guard requirements.requiresPlatformFunction(0) else { throw .capabilityUnavailable }
        guard let call = table.pointee.clock_now_microseconds else { throw .invalidABI }
        try checked(call(table.pointee.context, &value))
        return value
    }

    /// Delays for the requested scheduler ticks.
    public func delay(ticks: UInt32) throws(EmbeddedCapabilityError) {
        guard requirements.requiresPlatformFunction(1) else { throw .capabilityUnavailable }
        guard let call = table.pointee.delay_ticks else { throw .invalidABI }
        try checked(call(table.pointee.context, ticks))
    }

    /// Restarts the device. A successful platform implementation does not return.
    public func restart() throws(EmbeddedCapabilityError) {
        guard requirements.requiresPlatformFunction(2) else { throw .capabilityUnavailable }
        guard let call = table.pointee.restart else { throw .invalidABI }
        try checked(call(table.pointee.context))
    }

    /// Writes a borrowed byte sequence to the platform log synchronously.
    public func writeLog(_ bytes: UnsafePointer<UInt8>, length: UInt32) throws(EmbeddedCapabilityError) {
        guard requirements.requiresPlatformFunction(3) else { throw .capabilityUnavailable }
        guard let call = table.pointee.write_log else { throw .invalidABI }
        try checked(call(table.pointee.context, bytes, length))
    }

    /// Reads bounded platform diagnostics into caller-owned storage.
    public func readMetrics(into output: UnsafeMutablePointer<axoloty_platform_metrics_v1>) throws(EmbeddedCapabilityError) {
        guard requirements.requiresPlatformFunction(6) else { throw .capabilityUnavailable }
        guard let call = table.pointee.read_metrics else { throw .invalidABI }
        try checked(call(table.pointee.context, output))
    }

    /// Starts a bounded platform heap trace.
    public func beginHeapTrace() throws(EmbeddedHeapTraceError) {
        guard requirements.requiresPlatformFunction(4) else { throw .capabilityUnavailable }
        guard let call = table.pointee.heap_trace_begin else { throw .invalidABI }
        guard call(table.pointee.context) == AXOLOTY_ABI_STATUS_OK else { throw .startFailed }
    }

    /// Ends the active heap trace and returns a complete allocation count.
    public func endHeapTrace() throws(EmbeddedHeapTraceError) -> UInt32 {
        guard requirements.requiresPlatformFunction(5) else { throw .capabilityUnavailable }
        var count: UInt32 = 0
        guard let call = table.pointee.heap_trace_end else { throw .invalidABI }
        switch call(table.pointee.context, &count) {
        case AXOLOTY_ABI_STATUS_OK: return count
        case AXOLOTY_ABI_STATUS_TRACE_OVERFLOW: throw .overflow
        default: throw .stopFailed
        }
    }

    /// Returns whether operator network configuration is present.
    public func isNetworkConfigured() throws(EmbeddedCapabilityError) -> Bool {
        guard requirements.requiresPlatformFunction(7) else { throw .capabilityUnavailable }
        var value: UInt32 = 0
        guard let call = table.pointee.network_configured else { throw .invalidABI }
        try checked(call(table.pointee.context, &value))
        return value != 0
    }

    /// Returns the selected network role.
    public func networkRole() throws(EmbeddedCapabilityError) -> UInt32 {
        guard requirements.requiresPlatformFunction(8) else { throw .capabilityUnavailable }
        var value: UInt32 = 0
        guard let call = table.pointee.network_role else { throw .invalidABI }
        try checked(call(table.pointee.context, &value))
        return value
    }

    /// Returns the selected network scenario.
    public func networkScenario() throws(EmbeddedCapabilityError) -> UInt32 {
        guard requirements.requiresPlatformFunction(9) else { throw .capabilityUnavailable }
        var value: UInt32 = 0
        guard let call = table.pointee.network_scenario else { throw .invalidABI }
        try checked(call(table.pointee.context, &value))
        return value
    }

    /// Prepares platform networking before the supplied deadline.
    public func prepareNetwork(deadlineMilliseconds: UInt32) throws(EmbeddedCapabilityError) -> UInt32 {
        guard requirements.requiresPlatformFunction(10) else { throw .capabilityUnavailable }
        var result: UInt32 = 0
        guard let call = table.pointee.network_prepare else { throw .invalidABI }
        try checked(call(table.pointee.context, deadlineMilliseconds, &result))
        return result
    }

    /// Reconnects platform networking before the supplied deadline.
    public func reconnectNetwork(deadlineMilliseconds: UInt32) throws(EmbeddedCapabilityError) -> UInt32 {
        guard requirements.requiresPlatformFunction(12) else { throw .capabilityUnavailable }
        var result: UInt32 = 0
        guard let call = table.pointee.network_reconnect else { throw .invalidABI }
        try checked(call(table.pointee.context, deadlineMilliseconds, &result))
        return result
    }

    /// Copies the configured display name into caller-owned storage.
    public func copyDeviceDisplayName(
        into buffer: UnsafeMutablePointer<UInt8>, capacity: UInt32
    ) throws(EmbeddedCapabilityError) -> UInt32 {
        guard requirements.requiresPlatformFunction(13) else { throw .capabilityUnavailable }
        var length: UInt32 = 0
        guard let call = table.pointee.device_display_name else { throw .invalidABI }
        try checked(call(table.pointee.context, buffer, capacity, &length))
        guard length <= capacity else { throw .invalidABI }
        return length
    }

    /// Cleans up platform networking and returns its platform result bits.
    public func cleanupNetwork() throws(EmbeddedCapabilityError) -> UInt32 {
        guard requirements.requiresPlatformFunction(11) else { throw .capabilityUnavailable }
        var result: UInt32 = 0
        guard let call = table.pointee.network_cleanup else { throw .invalidABI }
        try checked(call(table.pointee.context, &result))
        return result
    }

}

/// Opt-in alternatives to the existing synchronous publish operation.
@_spi(AxolotyExperimental)
public enum EmbeddedPublishMode {
    /// Attempt transmission in the caller. The carrier can refuse immediately.
    case direct
    /// Give an owned copy to a worker without waiting for network progress.
    case background
}

/// Local outcomes only. None acknowledges delivery to a peer.
public enum EmbeddedPublishResult: Equatable {
    /// The transport accepted the complete publication locally.
    case accepted
    /// A copy occupies the background slot until its completion is consumed.
    case queued
    /// No submission occurred. The application decides whether to retry.
    case refused
    /// Bytes may have escaped. Repeating the operation could duplicate effects.
    case indeterminate
}

/// Why a publish was not accepted. A reason states only what that call
/// established.
public enum EmbeddedPublishReason: Equatable {
    /// The publish was accepted or queued.
    case none
    /// The carrier was occupied. The link can be sound.
    case busy
    /// The carrier has no usable link now.
    case offline
    /// The carrier refused the key.
    case invalidKey
    /// The key or the payload is over the carrier's bounds.
    case tooLarge
    /// The carrier cannot publish in its present phase.
    case wrongPhase
    /// The carrier could not allocate what the publish needs.
    case resourceExhaustion
    /// The transport failed.
    case transportFailure
    /// The carrier named no cause.
    case unknown
}

/// The outcome of one synchronous publish with its reason.
public struct EmbeddedPublishReport: Equatable {
    /// `.refused` submitted nothing. Never repeat `.indeterminate` automatically.
    public let result: EmbeddedPublishResult
    public let reason: EmbeddedPublishReason
}

/// The state of the carrier's link, apart from its subscriptions.
public enum EmbeddedLinkState: Equatable {
    /// The link is open and every declaration is replayed.
    case connected
    /// The session is open. The link is down or a replay is running.
    case recovering
    /// The carrier has no live session.
    case closed
}

/// One observation of the link.
public struct EmbeddedLinkObservation: Equatable {
    public let state: EmbeddedLinkState
    /// Changes only when a reconnect finished its declaration replay. Compare
    /// for inequality, because the value can wrap.
    public let generation: UInt32
}

/// A carrier counter that `readMetric` can read.
public enum EmbeddedCarrierMetric: UInt32 {
    case publishAttempts = 0
    case publishFailures
    case framesReceived
    case framesDropped
    case framesOversized
    case framesDamaged
    case pollErrors
    case sessionOpens
    case sessionCloses
    case sessionFailures
    case reconnectsObserved
    case conversionFailures
    case deferredReleases
    case activeSubscriptions
    case activeSubscriptionsPeak
}

/// Typed carrier operations backed by `axoloty_carrier_v1`.
public struct EmbeddedCarrierCapabilities {
    private let table: UnsafePointer<axoloty_carrier_v1>
    private let requirements: EmbeddedRequirements

    fileprivate init(table: UnsafePointer<axoloty_carrier_v1>, requirements: EmbeddedRequirements) {
        self.table = table
        self.requirements = requirements
    }

    /// Reports whether the carrier supports last-will configuration.
    public func supportsLastWill() throws(EmbeddedCapabilityError) -> Bool {
        guard requirements.requiresCarrierFunction(0) else { throw .capabilityUnavailable }
        var supported: UInt32 = 0
        guard let call = table.pointee.supports_last_will else { throw .invalidABI }
        try checked(call(table.pointee.context, &supported))
        return supported != 0
    }

    /// Configures a borrowed last-will topic and payload synchronously.
    public func configureLastWill(
        topic: UnsafePointer<UInt8>, topicLength: UInt32,
        payload: UnsafePointer<UInt8>, payloadLength: UInt32
    ) throws(EmbeddedCapabilityError) {
        guard requirements.requiresCarrierFunction(1) else { throw .capabilityUnavailable }
        guard topicLength <= requirements.maxTopicLength else { throw .invalidArgument }
        guard payloadLength <= requirements.maxPayloadSize else { throw .invalidArgument }
        guard let call = table.pointee.configure_last_will else { throw .invalidABI }
        try checked(call(table.pointee.context, topic, topicLength, payload, payloadLength))
    }

    /// Connects before the supplied deadline.
    public func connect(deadlineMilliseconds: UInt32) throws(EmbeddedCapabilityError) {
        guard requirements.requiresCarrierFunction(2) else { throw .capabilityUnavailable }
        guard let call = table.pointee.connect else { throw .invalidABI }
        try checked(call(table.pointee.context, deadlineMilliseconds))
    }

    /// Subscribes to a borrowed topic before the supplied deadline.
    public func subscribe(
        topic: UnsafePointer<UInt8>, length: UInt32, deadlineMilliseconds: UInt32
    ) throws(EmbeddedCapabilityError) {
        guard requirements.requiresCarrierFunction(3) else { throw .capabilityUnavailable }
        guard length <= requirements.maxTopicLength else { throw .invalidArgument }
        guard let call = table.pointee.subscribe else { throw .invalidABI }
        try checked(call(table.pointee.context, topic, length, deadlineMilliseconds))
    }

    /// Removes a subscription before the supplied deadline.
    public func unsubscribe(
        topic: UnsafePointer<UInt8>, length: UInt32, deadlineMilliseconds: UInt32
    ) throws(EmbeddedCapabilityError) {
        guard requirements.requiresCarrierFunction(4) else { throw .capabilityUnavailable }
        guard length <= requirements.maxTopicLength else { throw .invalidArgument }
        guard let call = table.pointee.unsubscribe else { throw .invalidABI }
        try checked(call(table.pointee.context, topic, length, deadlineMilliseconds))
    }

    /// Publishes borrowed topic and payload bytes synchronously.
    public func publish(
        topic: UnsafePointer<UInt8>, topicLength: UInt32,
        payload: UnsafePointer<UInt8>, payloadLength: UInt32
    ) throws(EmbeddedCapabilityError) {
        guard requirements.requiresCarrierFunction(5) else { throw .capabilityUnavailable }
        guard topicLength <= requirements.maxTopicLength else { throw .invalidArgument }
        guard payloadLength <= requirements.maxPayloadSize else { throw .invalidArgument }
        guard let call = table.pointee.publish else { throw .invalidABI }
        try checked(call(table.pointee.context, topic, topicLength, payload, payloadLength))
    }

    private var publisher: UnsafePointer<axoloty_publisher_v1>? {
        guard requirements.requiresCarrierFunction(5) else { return nil }
        return axoloty_carrier_publisher_v1(table)
    }

    /// Checks compiled support and the application's publish permission.
    @_spi(AxolotyExperimental)
    public func supportsPublishing(_ mode: EmbeddedPublishMode) -> Bool {
        guard let publisher else { return false }
        switch mode {
        case .direct: return publisher.pointee.direct != nil
        case .background:
            return publisher.pointee.background != nil && publisher.pointee.take_completion != nil
        }
    }

    /// Offers borrowed bytes once. An unavailable mode never falls back to publish.
    /// Select a mode explicitly. Neither mode promises a wall-clock deadline.
    @_spi(AxolotyExperimental)
    public func offer(
        topic: UnsafePointer<UInt8>, topicLength: UInt32,
        payload: UnsafePointer<UInt8>?, payloadLength: UInt32,
        using mode: EmbeddedPublishMode
    ) throws(EmbeddedCapabilityError) -> EmbeddedPublishResult {
        guard let publisher, supportsPublishing(mode) else { throw .capabilityUnavailable }
        guard topicLength > 0, topicLength <= requirements.maxTopicLength,
              payloadLength <= requirements.maxPayloadSize,
              payloadLength == 0 || payload != nil else { throw .invalidArgument }
        let call = mode == .direct ? publisher.pointee.direct : publisher.pointee.background
        guard let call else { throw .invalidABI }
        let status = call(table.pointee.context, topic, topicLength, payload, payloadLength)
        if mode == .background && status == AXOLOTY_PUBLISH_QUEUED { return .queued }
        if status == AXOLOTY_PUBLISH_REFUSED { return .refused }
        if mode == .background && (status == AXOLOTY_PUBLISH_ACCEPTED ||
                                   status == AXOLOTY_PUBLISH_INDETERMINATE) { throw .invalidABI }
        return try publishResult(status)
    }

    /// Consume the single outstanding background result before another offer
    /// or a session change. Returns nil when no result is ready.
    @_spi(AxolotyExperimental)
    public func takePublishCompletion() throws(EmbeddedCapabilityError) -> EmbeddedPublishResult? {
        guard supportsPublishing(.background), let call = publisher?.pointee.take_completion else {
            throw .capabilityUnavailable
        }
        let status = call(table.pointee.context)
        if status == AXOLOTY_ABI_STATUS_NO_EVENT { return nil }
        return try publishResult(status)
    }

    private func publishResult(_ status: Int32) throws(EmbeddedCapabilityError) -> EmbeddedPublishResult {
        switch status {
        case AXOLOTY_PUBLISH_ACCEPTED: return .accepted
        case AXOLOTY_PUBLISH_REFUSED: return .refused
        case AXOLOTY_PUBLISH_INDETERMINATE: return .indeterminate
        case AXOLOTY_ABI_STATUS_INVALID_ARGUMENT: throw .invalidArgument
        case AXOLOTY_ABI_STATUS_CLOSED: throw .closed
        case AXOLOTY_ABI_STATUS_FAILED: throw .operationFailed
        default: throw .invalidABI
        }
    }

    /// Whether the carrier reports the outcome and reason of a synchronous
    /// publish. A short table, a missing publisher and an application that did
    /// not declare publishing all report false.
    public var supportsPublishReports: Bool {
        requirements.requiresCarrierFunction(5) && axoloty_carrier_publisher_v2(table) != nil
    }

    /// Publishes as `publish` does and returns the outcome with its reason.
    ///
    /// A carrier without the sized publisher throws `.capabilityUnavailable`.
    /// The call never falls back to `publish`, because a fallback has no reason
    /// to report.
    public func publishReporting(
        topic: UnsafePointer<UInt8>, topicLength: UInt32,
        payload: UnsafePointer<UInt8>?, payloadLength: UInt32
    ) throws(EmbeddedCapabilityError) -> EmbeddedPublishReport {
        guard requirements.requiresCarrierFunction(5),
              let publisher = axoloty_carrier_publisher_v2(table),
              let call = publisher.pointee.publish else { throw .capabilityUnavailable }
        guard topicLength <= requirements.maxTopicLength,
              payloadLength <= requirements.maxPayloadSize,
              payloadLength == 0 || payload != nil else { throw .invalidArgument }
        var result = axoloty_publish_result_v1(outcome: AXOLOTY_ABI_STATUS_FAILED, reason: UInt32.max)
        let status = call(table.pointee.context, topic, topicLength, payload, payloadLength, &result)
        if status == AXOLOTY_ABI_STATUS_INVALID_ARGUMENT { throw .invalidArgument }
        let outcome: EmbeddedPublishResult
        switch result.outcome {
        case AXOLOTY_PUBLISH_ACCEPTED: outcome = .accepted
        case AXOLOTY_PUBLISH_QUEUED: outcome = .queued
        case AXOLOTY_PUBLISH_REFUSED: outcome = .refused
        case AXOLOTY_PUBLISH_INDETERMINATE: outcome = .indeterminate
        default: throw .invalidABI
        }
        // The status and the outcome must agree about success.
        guard (status == AXOLOTY_ABI_STATUS_OK) == (outcome == .accepted || outcome == .queued) else {
            throw .invalidABI
        }
        let reason: EmbeddedPublishReason
        switch result.reason {
        case AXOLOTY_PUBLISH_REASON_NONE: reason = .none
        case AXOLOTY_PUBLISH_REASON_BUSY: reason = .busy
        case AXOLOTY_PUBLISH_REASON_OFFLINE: reason = .offline
        case AXOLOTY_PUBLISH_REASON_INVALID_KEY: reason = .invalidKey
        case AXOLOTY_PUBLISH_REASON_TOO_LARGE: reason = .tooLarge
        case AXOLOTY_PUBLISH_REASON_WRONG_PHASE: reason = .wrongPhase
        case AXOLOTY_PUBLISH_REASON_RESOURCE_EXHAUSTION: reason = .resourceExhaustion
        case AXOLOTY_PUBLISH_REASON_TRANSPORT_FAILURE: reason = .transportFailure
        default: reason = .unknown
        }
        // An accepted or queued publish has no reason. Every other outcome has one.
        guard (reason == .none) == (outcome == .accepted || outcome == .queued) else { throw .invalidABI }
        return EmbeddedPublishReport(result: outcome, reason: reason)
    }

    /// Whether the carrier has a link state query and a wait for the next
    /// reconnect. Neither has a place in the function mask of the application
    /// manifest, so the presence of the function decides alone. An application
    /// that does not declare `reconnect` can still observe the link.
    public var supportsLinkState: Bool {
        axoloty_carrier_link_state_v1(table) != nil &&
            axoloty_carrier_wait_for_next_reconnect_v1(table) != nil
    }

    /// Observes the link once. A failed observation throws `.operationFailed`
    /// and says nothing about the state.
    public func linkState() throws(EmbeddedCapabilityError) -> EmbeddedLinkObservation {
        guard let call = axoloty_carrier_link_state_v1(table) else { throw .capabilityUnavailable }
        var observed = axoloty_link_state_v1()
        try checked(call(table.pointee.context, &observed))
        switch observed.state {
        case AXOLOTY_LINK_CONNECTED: return EmbeddedLinkObservation(state: .connected, generation: observed.generation)
        case AXOLOTY_LINK_RECOVERING: return EmbeddedLinkObservation(state: .recovering, generation: observed.generation)
        case AXOLOTY_LINK_CLOSED: return EmbeddedLinkObservation(state: .closed, generation: observed.generation)
        default: throw .invalidABI
        }
    }

    /// Waits for a reconnect after the observed generation.
    ///
    /// - Returns: The new generation, or nil when none came before the
    ///   deadline. A link that is sound with the observed generation returns nil.
    /// - Throws: `.closed` when the carrier has no live session.
    public func waitForNextReconnect(
        after generation: UInt32, deadlineMilliseconds: UInt32
    ) throws(EmbeddedCapabilityError) -> UInt32? {
        guard let call = axoloty_carrier_wait_for_next_reconnect_v1(table) else { throw .capabilityUnavailable }
        var next = generation
        let status = call(table.pointee.context, generation, deadlineMilliseconds, &next)
        if status == AXOLOTY_ABI_STATUS_NO_EVENT { return nil }
        try checked(status)
        guard next != generation else { throw .invalidABI }
        return next
    }

    /// Reads one carrier counter.
    ///
    /// - Returns: The count, or nil when the carrier has no counters or does not
    ///   keep this one.
    public func readMetric(_ metric: EmbeddedCarrierMetric) -> UInt32? {
        guard let call = axoloty_carrier_read_metric_v1(table) else { return nil }
        var value: UInt32 = 0
        guard call(table.pointee.context, metric.rawValue, &value) == AXOLOTY_ABI_STATUS_OK else { return nil }
        return value
    }

    /// Polls into caller-owned buffers without retaining either pointer.
    public func pollOneEvent(
        topic: UnsafeMutablePointer<UInt8>, topicCapacity: UInt32, topicLength: UnsafeMutablePointer<UInt32>,
        payload: UnsafeMutablePointer<UInt8>, payloadCapacity: UInt32, payloadLength: UnsafeMutablePointer<UInt32>
    ) throws(EmbeddedCapabilityError) -> EmbeddedCarrierPollResult {
        guard requirements.requiresCarrierFunction(6) else { throw .capabilityUnavailable }
        guard let call = table.pointee.poll_one_event else { throw .invalidABI }
        let boundedTopicCapacity = min(topicCapacity, requirements.maxTopicLength)
        let boundedPayloadCapacity = min(payloadCapacity, requirements.maxPayloadSize)
        let status = call(table.pointee.context, topic, boundedTopicCapacity, topicLength,
                          payload, boundedPayloadCapacity, payloadLength)
        switch status {
        case AXOLOTY_ABI_STATUS_OK:
            guard topicLength.pointee <= boundedTopicCapacity,
                  topicLength.pointee <= requirements.maxTopicLength,
                  payloadLength.pointee <= boundedPayloadCapacity,
                  payloadLength.pointee <= requirements.maxPayloadSize else {
                throw .invalidABI
            }
            return .event
        case AXOLOTY_ABI_STATUS_NO_EVENT: return .noEvent
        case AXOLOTY_ABI_STATUS_CLOSED: return .closed
        case AXOLOTY_ABI_STATUS_BUFFER_TOO_SMALL: throw .insufficientCapacity
        default: try checked(status); return .noEvent
        }
    }

    /// Waits for a transport reconnect before the supplied deadline.
    public func waitForReconnect(deadlineMilliseconds: UInt32) throws(EmbeddedCapabilityError) {
        guard requirements.requiresCarrierFunction(7) else { throw .capabilityUnavailable }
        guard let call = table.pointee.wait_for_reconnect else { throw .invalidABI }
        try checked(call(table.pointee.context, deadlineMilliseconds))
    }

    /// Disconnects the carrier.
    public func disconnect() throws(EmbeddedCapabilityError) {
        guard requirements.requiresCarrierFunction(8) else { throw .capabilityUnavailable }
        guard let call = table.pointee.disconnect else { throw .invalidABI }
        try checked(call(table.pointee.context))
    }

    /// Copies the carrier-selected probe topic into caller-owned storage.
    public func copyProbeTopic(
        into buffer: UnsafeMutablePointer<UInt8>, capacity: UInt32
    ) throws(EmbeddedCapabilityError) -> UInt32 {
        guard requirements.requiresCarrierFunction(9) else { throw .capabilityUnavailable }
        var length: UInt32 = 0
        guard let call = table.pointee.copy_probe_topic else { throw .invalidABI }
        let boundedCapacity = min(capacity, requirements.maxTopicLength)
        try checked(call(table.pointee.context, buffer, boundedCapacity, &length))
        guard length <= boundedCapacity, length <= requirements.maxTopicLength else { throw .invalidABI }
        return length
    }

    /// Copies the carrier-selected probe payload into caller-owned storage.
    public func copyProbePayload(
        into buffer: UnsafeMutablePointer<UInt8>, capacity: UInt32
    ) throws(EmbeddedCapabilityError) -> UInt32 {
        guard requirements.requiresCarrierFunction(10) else { throw .capabilityUnavailable }
        var length: UInt32 = 0
        guard let call = table.pointee.copy_probe_payload else { throw .invalidABI }
        let boundedCapacity = min(capacity, requirements.maxPayloadSize)
        try checked(call(table.pointee.context, buffer, boundedCapacity, &length))
        guard length <= boundedCapacity, length <= requirements.maxPayloadSize else { throw .invalidABI }
        return length
    }
}

/// Outcome of one bounded carrier poll.
public enum EmbeddedCarrierPollResult {
    /// One complete frame was copied into the caller's buffers.
    case event
    /// No complete frame is ready.
    case noEvent
    /// The carrier is closed.
    case closed
}

@inline(__always)
private func checked(_ status: Int32) throws(EmbeddedCapabilityError) {
    switch status {
    case AXOLOTY_ABI_STATUS_OK: return
    case AXOLOTY_ABI_STATUS_INVALID_ARGUMENT: throw .invalidArgument
    case AXOLOTY_ABI_STATUS_BUFFER_TOO_SMALL: throw .insufficientCapacity
    case AXOLOTY_ABI_STATUS_CLOSED: throw .closed
    default: throw .operationFailed
    }
}
