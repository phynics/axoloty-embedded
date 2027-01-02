// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

private var outcome = AXOLOTY_PUBLISH_ACCEPTED
private var called = 0

private func withCarrier(
    _ publisher: UnsafePointer<axoloty_publisher_v1>?, declared: Bool = true,
    legacy: Bool = false, length: Int? = nil,
    tail: (inout axoloty_carrier_v1) -> Void = { _ in },
    check: (EmbeddedCarrierCapabilities) -> Void
) {
    var platform = axoloty_platform_v1()
    platform.abi_version = AXOLOTY_PLATFORM_ABI_V1
    platform.struct_size = UInt32(MemoryLayout<axoloty_platform_v1>.size)
    var table = axoloty_carrier_v1()
    table.abi_version = AXOLOTY_CARRIER_ABI_V1
    table.struct_size = UInt32(MemoryLayout<axoloty_carrier_v1>.size)
    // A v1 table from before the publisher ends where the publisher starts.
    if legacy { table.struct_size = UInt32(MemoryLayout<axoloty_carrier_v1>.offset(of: \.publisher)!) }
    if let length { table.struct_size = UInt32(length) }
    table.capabilities = 0x10
    table.publish = { _, _, _, _, _ in fatalError("unexpected synchronous fallback") }
    table.publisher = publisher
    table.wait_for_reconnect = { _, _ in fatalError("unexpected legacy wait") }
    tail(&table)
    let requirements = EmbeddedRequirements(
        platformCapabilities: 0, carrierCapabilities: declared ? 0x10 : 0,
        platformFunctions: 0, carrierFunctions: declared ? (1 << 5) | (1 << 7) : 0,
        maxTopicLength: 1, maxPayloadSize: 2, applicationStateBytes: 0
    )
    withUnsafePointer(to: &platform) { platformPointer in
        withUnsafePointer(to: &table) { carrierPointer in
            let api = EmbeddedCapabilities(validatingPlatform: platformPointer,
                                           carrier: carrierPointer, requirements: requirements)!
            check(api.carrier)
        }
    }
}

private func offer(
    _ carrier: EmbeddedCarrierCapabilities, _ mode: EmbeddedPublishMode, length: UInt32 = 1,
    payloadLength: UInt32 = 0
) -> Result<EmbeddedPublishResult, EmbeddedCapabilityError> {
    var topic: UInt8 = 97
    do {
        return .success(try carrier.offer(topic: &topic, topicLength: length,
                                          payload: nil, payloadLength: payloadLength, using: mode))
    } catch { return .failure(error) }
}

private func unavailable(_ carrier: EmbeddedCarrierCapabilities) {
    precondition(!carrier.supportsPublishing(.direct) && !carrier.supportsPublishing(.background))
    precondition(offer(carrier, .direct) == .failure(.capabilityUnavailable))
    precondition(offer(carrier, .background) == .failure(.capabilityUnavailable))
    do {
        _ = try carrier.takePublishCompletion()
        fatalError("unexpected completion support")
    } catch { precondition(error == .capabilityUnavailable) }
}

private var linkStatus = AXOLOTY_ABI_STATUS_OK
private var linkValue = axoloty_link_state_v1(state: AXOLOTY_LINK_CONNECTED, generation: 7)
private var nextStatus = AXOLOTY_ABI_STATUS_OK
private var nextGeneration: UInt32 = 8
private var reportStatus = AXOLOTY_ABI_STATUS_OK
private var reportValue = axoloty_publish_result_v1(outcome: AXOLOTY_PUBLISH_ACCEPTED,
                                                    reason: AXOLOTY_PUBLISH_REASON_NONE)
private var reports = 0

private func fullTail(_ table: inout axoloty_carrier_v1) {
    table.link_state = { _, out in
        if linkStatus == AXOLOTY_ABI_STATUS_OK { out?.pointee = linkValue }
        return linkStatus
    }
    table.wait_for_next_reconnect = { _, observed, _, out in
        precondition(observed == 7)
        if nextStatus == AXOLOTY_ABI_STATUS_OK { out?.pointee = nextGeneration }
        return nextStatus
    }
    table.read_metric = { _, metric, out in
        guard metric == AXOLOTY_CARRIER_METRIC_FRAMES_DROPPED else { return AXOLOTY_ABI_STATUS_FAILED }
        out?.pointee = 42
        return AXOLOTY_ABI_STATUS_OK
    }
}

private func report(_ carrier: EmbeddedCarrierCapabilities, length: UInt32 = 1)
    -> Result<EmbeddedPublishReport, EmbeddedCapabilityError> {
    var topic: UInt8 = 97
    do {
        return .success(try carrier.publishReporting(topic: &topic, topicLength: length,
                                                     payload: nil, payloadLength: 0))
    } catch { return .failure(error) }
}

private func link(_ carrier: EmbeddedCarrierCapabilities) -> Result<EmbeddedLinkObservation, EmbeddedCapabilityError> {
    do { return .success(try carrier.linkState()) } catch { return .failure(error) }
}

private func next(_ carrier: EmbeddedCarrierCapabilities) -> Result<UInt32?, EmbeddedCapabilityError> {
    do { return .success(try carrier.waitForNextReconnect(after: 7, deadlineMilliseconds: 0)) }
    catch { return .failure(error) }
}

private func noTail(_ carrier: EmbeddedCarrierCapabilities) {
    precondition(!carrier.supportsPublishReports && !carrier.supportsLinkState)
    precondition(report(carrier) == .failure(.capabilityUnavailable))
    precondition(link(carrier) == .failure(.capabilityUnavailable))
    precondition(next(carrier) == .failure(.capabilityUnavailable))
    precondition(carrier.readMetric(.framesDropped) == nil)
}

/// The optional tail through the typed wrappers: a short table, a missing
/// function, an undeclared operation and a carrier whose status and result
/// disagree.
private func tailTests() {
    let offsets = [
        MemoryLayout<axoloty_carrier_v1>.offset(of: \.link_state)!,
        MemoryLayout<axoloty_carrier_v1>.offset(of: \.wait_for_next_reconnect)!,
        MemoryLayout<axoloty_carrier_v1>.offset(of: \.read_metric)!,
        MemoryLayout<axoloty_carrier_v1>.offset(of: \.reporting_publisher)!,
    ]
    var sized = axoloty_publisher_v2()
    sized.abi_version = AXOLOTY_PUBLISHER_ABI_V2
    sized.struct_size = UInt32(MemoryLayout<axoloty_publisher_v2>.size)
    sized.publish = { _, key, n, _, _, out in
        precondition(key?.pointee == 97 && n == 1)
        reports += 1
        out?.pointee = reportValue
        return reportStatus
    }
    withUnsafePointer(to: &sized) { publisher in
        let full: (inout axoloty_carrier_v1) -> Void = { table in
            fullTail(&table)
            table.reporting_publisher = publisher
        }
        // A table that ends before the tail, and one with every tail function null.
        withCarrier(nil, length: offsets[0], tail: full, check: noTail)
        withCarrier(nil, check: noTail)
        // An application that did not declare publishing gets no publish
        // report. The link state, the wait and the counters need no declaration.
        withCarrier(nil, declared: false, tail: full) { carrier in
            precondition(!carrier.supportsPublishReports && carrier.supportsLinkState)
            precondition(report(carrier) == .failure(.capabilityUnavailable))
            precondition(link(carrier) == .success(.init(state: .connected, generation: 7)))
            precondition(next(carrier) == .success(8))
            precondition(carrier.readMetric(.framesDropped) == 42)
        }
        // Each cut keeps the fields before it and drops the rest.
        withCarrier(nil, length: offsets[1], tail: full) { carrier in
            precondition(!carrier.supportsLinkState && link(carrier) == .success(.init(state: .connected, generation: 7)))
            precondition(next(carrier) == .failure(.capabilityUnavailable))
            precondition(carrier.readMetric(.framesDropped) == nil && !carrier.supportsPublishReports)
        }
        withCarrier(nil, length: offsets[2], tail: full) { carrier in
            precondition(carrier.supportsLinkState && next(carrier) == .success(8))
            precondition(carrier.readMetric(.framesDropped) == nil && !carrier.supportsPublishReports)
        }
        withCarrier(nil, length: offsets[3], tail: full) { carrier in
            precondition(carrier.readMetric(.framesDropped) == 42 && !carrier.supportsPublishReports)
            precondition(report(carrier) == .failure(.capabilityUnavailable))
        }
        // One missing function does not hide the others.
        withCarrier(nil, tail: { full(&$0); $0.link_state = nil }) { carrier in
            precondition(!carrier.supportsLinkState && link(carrier) == .failure(.capabilityUnavailable))
            precondition(next(carrier) == .success(8) && carrier.supportsPublishReports)
        }
        withCarrier(nil, tail: { full(&$0); $0.read_metric = nil }) { carrier in
            precondition(carrier.readMetric(.framesDropped) == nil && carrier.supportsLinkState)
        }
        withCarrier(nil, tail: full) { carrier in
            precondition(carrier.supportsPublishReports && carrier.supportsLinkState)
            precondition(carrier.readMetric(.framesDropped) == 42 && carrier.readMetric(.pollErrors) == nil)

            precondition(link(carrier) == .success(.init(state: .connected, generation: 7)))
            linkValue.state = AXOLOTY_LINK_RECOVERING
            precondition(link(carrier) == .success(.init(state: .recovering, generation: 7)))
            linkValue.state = AXOLOTY_LINK_CLOSED
            precondition(link(carrier) == .success(.init(state: .closed, generation: 7)))
            linkValue.state = 0
            precondition(link(carrier) == .failure(.invalidABI))
            linkStatus = AXOLOTY_ABI_STATUS_FAILED
            precondition(link(carrier) == .failure(.operationFailed))

            precondition(next(carrier) == .success(8))
            nextGeneration = 7
            precondition(next(carrier) == .failure(.invalidABI))
            nextStatus = AXOLOTY_ABI_STATUS_NO_EVENT
            precondition(next(carrier) == .success(nil))
            nextStatus = AXOLOTY_ABI_STATUS_CLOSED
            precondition(next(carrier) == .failure(.closed))

            precondition(report(carrier, length: 2) == .failure(.invalidArgument) && reports == 0)
            precondition(report(carrier) == .success(.init(result: .accepted, reason: .none)))
            reportStatus = AXOLOTY_ABI_STATUS_FAILED
            reportValue = .init(outcome: AXOLOTY_PUBLISH_REFUSED, reason: AXOLOTY_PUBLISH_REASON_BUSY)
            precondition(report(carrier) == .success(.init(result: .refused, reason: .busy)))
            reportValue = .init(outcome: AXOLOTY_PUBLISH_INDETERMINATE,
                                reason: AXOLOTY_PUBLISH_REASON_TRANSPORT_FAILURE)
            precondition(report(carrier) == .success(.init(result: .indeterminate, reason: .transportFailure)))
            // A reason from a later carrier reads as unknown.
            reportValue.reason = 99
            precondition(report(carrier) == .success(.init(result: .indeterminate, reason: .unknown)))
            // The status and the outcome must agree about success.
            reportValue = .init(outcome: AXOLOTY_PUBLISH_ACCEPTED, reason: AXOLOTY_PUBLISH_REASON_NONE)
            precondition(report(carrier) == .failure(.invalidABI))
            // The outcome and the reason must agree too.
            reportValue = .init(outcome: AXOLOTY_PUBLISH_REFUSED, reason: AXOLOTY_PUBLISH_REASON_NONE)
            precondition(report(carrier) == .failure(.invalidABI))
            reportValue = .init(outcome: AXOLOTY_PUBLISH_INDETERMINATE, reason: AXOLOTY_PUBLISH_REASON_NONE)
            precondition(report(carrier) == .failure(.invalidABI))
            reportStatus = AXOLOTY_ABI_STATUS_OK
            reportValue = .init(outcome: AXOLOTY_PUBLISH_ACCEPTED, reason: AXOLOTY_PUBLISH_REASON_BUSY)
            precondition(report(carrier) == .failure(.invalidABI))
            reportValue = .init(outcome: AXOLOTY_PUBLISH_QUEUED, reason: AXOLOTY_PUBLISH_REASON_NONE)
            precondition(report(carrier) == .success(.init(result: .queued, reason: .none)))
            reportValue.outcome = AXOLOTY_PUBLISH_REFUSED
            precondition(report(carrier) == .failure(.invalidABI))
            reportValue.outcome = AXOLOTY_ABI_STATUS_FAILED
            precondition(report(carrier) == .failure(.invalidABI))
            reportStatus = AXOLOTY_ABI_STATUS_INVALID_ARGUMENT
            precondition(report(carrier) == .failure(.invalidArgument))
            precondition(reports == 12)
        }
    }
    // A sized publisher with the wrong version, a short length or no function is absent.
    for damage in 0..<3 {
        var damaged = sized
        if damage == 0 { damaged.abi_version = 1 }
        if damage == 1 { damaged.struct_size -= 1 }
        if damage == 2 { damaged.publish = nil }
        withUnsafePointer(to: &damaged) { publisher in
            withCarrier(nil, tail: { $0.reporting_publisher = publisher }) { carrier in
                precondition(!carrier.supportsPublishReports)
                precondition(report(carrier) == .failure(.capabilityUnavailable))
            }
        }
    }
    print("PASS Swift optional tail: short tables, missing functions, declarations and status agreement")
}

@main
private enum PublishPolicyTest {
    static func main() {
        withCarrier(nil, check: unavailable)
        var ops = axoloty_publisher_v1()
        ops.direct = { _, key, n, payload, len in
            precondition(key?.pointee == 97 && n == 1 && payload == nil && len == 0)
            called += 1
            return outcome
        }
        ops.background = { _, _, _, _, _ in called += 10; return outcome }
        withUnsafePointer(to: &ops) { publisher in
            withCarrier(publisher, declared: false, check: unavailable)
            withCarrier(publisher, legacy: true, check: unavailable)
            withCarrier(publisher) { carrier in
                precondition(carrier.supportsPublishing(.direct) && !carrier.supportsPublishing(.background))
                precondition(offer(carrier, .background) == .failure(.capabilityUnavailable))
                precondition(offer(carrier, .direct, length: 2) == .failure(.invalidArgument))
                precondition(offer(carrier, .direct, length: 0) == .failure(.invalidArgument))
                precondition(offer(carrier, .direct, payloadLength: 1) == .failure(.invalidArgument))
                precondition(called == 0)
                precondition(offer(carrier, .direct) == .success(.accepted))
                outcome = AXOLOTY_PUBLISH_REFUSED
                precondition(offer(carrier, .direct) == .success(.refused))
                outcome = AXOLOTY_PUBLISH_INDETERMINATE
                precondition(offer(carrier, .direct) == .success(.indeterminate))
                outcome = AXOLOTY_PUBLISH_QUEUED
                precondition(offer(carrier, .direct) == .failure(.invalidABI))
                outcome = AXOLOTY_ABI_STATUS_CLOSED
                precondition(offer(carrier, .direct) == .failure(.closed))
                precondition(called == 5)
            }
        }
        ops.take_completion = { _ in outcome }
        withUnsafePointer(to: &ops) { publisher in
            withCarrier(publisher) { carrier in
                precondition(carrier.supportsPublishing(.background))
                outcome = AXOLOTY_PUBLISH_ACCEPTED
                precondition(offer(carrier, .background) == .failure(.invalidABI))
                outcome = AXOLOTY_PUBLISH_QUEUED
                precondition(offer(carrier, .background) == .success(.queued) && called == 25)
                do {
                    _ = try carrier.takePublishCompletion()
                    fatalError("queued is not a terminal result")
                } catch EmbeddedCapabilityError.invalidABI {
                    // Expected rejection of a malformed completion.
                } catch { fatalError("wrong completion error") }
                outcome = AXOLOTY_ABI_STATUS_NO_EVENT
                let pending = try! carrier.takePublishCompletion()
                precondition(pending == nil)
                outcome = AXOLOTY_PUBLISH_INDETERMINATE
                let completion = try! carrier.takePublishCompletion()
                precondition(completion == .indeterminate)
            }
        }
        tailTests()
        print("PASS Swift publish policy, prefix compatibility, bounds, outcomes and no fallback")
    }
}
