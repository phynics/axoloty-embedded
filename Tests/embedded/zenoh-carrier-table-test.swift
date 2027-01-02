// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

// The link state, the wait for the next reconnect, the publish outcome and
// reason, and the carrier counters (#239). Every call enters through the
// production carrier table, over the real carrier and the host fake facade.
// The stream retirement needs the real backend and is checked in
// Tests/zenoh-contract/stream-retirement.c.

private func expect(_ condition: Bool, _ message: String) {
    if !condition {
        print("embedded Zenoh carrier table test failed: \(message)")
        host_test_fail("carrier table contract")
    }
}

private let anyKey = Array("table/topic".utf8)

private func publish(
    _ table: UnsafePointer<axoloty_carrier_v1>, key: [UInt8] = anyKey, payload: [UInt8] = [1, 2, 3]
) -> (status: Int32, outcome: Int32, reason: UInt32) {
    let publisher = axoloty_carrier_publisher_v2(table)!
    var result = axoloty_publish_result_v1(outcome: -1, reason: 99)
    let status = key.withUnsafeBufferPointer { keyBytes in
        payload.withUnsafeBufferPointer { payloadBytes in
            publisher.pointee.publish!(table.pointee.context, keyBytes.baseAddress, UInt32(key.count),
                                       payloadBytes.baseAddress, UInt32(payload.count), &result)
        }
    }
    return (status, result.outcome, result.reason)
}

private func linkState(_ table: UnsafePointer<axoloty_carrier_v1>) -> (status: Int32, state: UInt32, generation: UInt32) {
    var state = axoloty_link_state_v1(state: 77, generation: 88)
    let status = axoloty_carrier_link_state_v1(table)!(table.pointee.context, &state)
    return (status, state.state, state.generation)
}

private func waitNext(
    _ table: UnsafePointer<axoloty_carrier_v1>, after observed: UInt32, deadline: UInt32
) -> (status: Int32, generation: UInt32) {
    var generation: UInt32 = 0xDEAD
    let status = axoloty_carrier_wait_for_next_reconnect_v1(table)!(
        table.pointee.context, observed, deadline, &generation)
    return (status, generation)
}

func carrierTableContract() {
    guard let table = axoloty_carrier_get_v1() else { preconditionFailure("Zenoh carrier table missing") }
    let context = table.pointee.context
    expect(host_carrier_tail_tests(table, 1) != 0,
           "short tables and missing functions read as not provided")
    expect(axoloty_carrier_publisher_v1(table) == nil,
           "the default image keeps the unsized v1 publisher absent")

    // --- No session: closed, and nothing is submitted -------------------------
    host_zenoh_reset()
    var observed = linkState(table)
    expect(observed.status == AXOLOTY_ABI_STATUS_OK && observed.state == AXOLOTY_LINK_CLOSED,
           "a carrier without a session reports closed")
    expect(host_zenoh_router_total_queries() == 0, "a closed carrier does not touch the link for its state")
    expect(waitNext(table, after: observed.generation, deadline: 50).status == AXOLOTY_ABI_STATUS_CLOSED &&
           host_zenoh_fake_time_us() == 0, "a wait without a session returns closed at once")
    var refused = publish(table)
    expect(refused.status == AXOLOTY_ABI_STATUS_FAILED && refused.outcome == AXOLOTY_PUBLISH_REFUSED &&
           refused.reason == AXOLOTY_PUBLISH_REASON_WRONG_PHASE && host_zenoh_call_count(2) == 0,
           "a publish without a session is refused for its phase and reaches no backend")
    expect(axoloty_carrier_link_state_v1(table)!(context, nil) == AXOLOTY_ABI_STATUS_INVALID_ARGUMENT &&
           axoloty_carrier_wait_for_next_reconnect_v1(table)!(context, 0, 0, nil) == AXOLOTY_ABI_STATUS_INVALID_ARGUMENT,
           "a missing output pointer is an argument error")

    // --- The link state is separate from the subscription phase ----------------
    expect(table.pointee.connect!(context, 5_000) == AXOLOTY_ABI_STATUS_OK, "connect for the table contract")
    observed = linkState(table)
    expect(observed.status == AXOLOTY_ABI_STATUS_OK && observed.state == AXOLOTY_LINK_CONNECTED &&
           observed.generation == 0, "a connected carrier without a subscription reports connected")
    refused = publish(table)
    expect(refused.status == AXOLOTY_ABI_STATUS_FAILED && refused.outcome == AXOLOTY_PUBLISH_REFUSED &&
           refused.reason == AXOLOTY_PUBLISH_REASON_WRONG_PHASE && host_zenoh_call_count(2) == 0,
           "a publish before the first subscription is refused for its phase")
    let subscribed = anyKey.withUnsafeBufferPointer {
        table.pointee.subscribe!(context, $0.baseAddress, UInt32($0.count), 1_000)
    }
    expect(subscribed == AXOLOTY_ABI_STATUS_OK, "subscribe for the table contract")

    // --- Publish outcome and reason ---------------------------------------------
    let accepted = publish(table)
    expect(accepted.status == AXOLOTY_ABI_STATUS_OK && accepted.outcome == AXOLOTY_PUBLISH_ACCEPTED &&
           accepted.reason == AXOLOTY_PUBLISH_REASON_NONE && host_zenoh_call_count(2) == 1,
           "an accepted publish has no reason")
    let emptyPayload = publish(table, payload: [])
    expect(emptyPayload.status == AXOLOTY_ABI_STATUS_OK && emptyPayload.outcome == AXOLOTY_PUBLISH_ACCEPTED &&
           host_zenoh_publish_payload_length() == 0, "an empty payload is accepted")

    var calls = host_zenoh_call_count(2)
    for (key, reason, what) in [
        (Array("table/*".utf8), AXOLOTY_PUBLISH_REASON_INVALID_KEY, "a wildcard"),
        (Array("table//topic".utf8), AXOLOTY_PUBLISH_REASON_INVALID_KEY, "an empty chunk"),
        ([UInt8](), AXOLOTY_PUBLISH_REASON_INVALID_KEY, "an empty key"),
        ([UInt8](repeating: 97, count: EmbeddedCarrierBounds.maxTopicLength + 1),
         AXOLOTY_PUBLISH_REASON_TOO_LARGE, "a key over the bound"),
    ] {
        let result = publish(table, key: key)
        expect(result.status == AXOLOTY_ABI_STATUS_FAILED && result.outcome == AXOLOTY_PUBLISH_REFUSED &&
               result.reason == reason && host_zenoh_call_count(2) == calls,
               "\(what) is refused with its reason before the backend")
    }
    let tooLarge = publish(table, payload: [UInt8](repeating: 0, count: EmbeddedCarrierBounds.maxPayloadSize + 1))
    expect(tooLarge.status == AXOLOTY_ABI_STATUS_FAILED && tooLarge.outcome == AXOLOTY_PUBLISH_REFUSED &&
           tooLarge.reason == AXOLOTY_PUBLISH_REASON_TOO_LARGE && host_zenoh_call_count(2) == calls,
           "a payload over the bound is refused as too large")

    let publisher = axoloty_carrier_publisher_v2(table)!
    var result = axoloty_publish_result_v1(outcome: -1, reason: 99)
    anyKey.withUnsafeBufferPointer { key in
        expect(publisher.pointee.publish!(context, key.baseAddress, UInt32(key.count), nil, 0, nil)
               == AXOLOTY_ABI_STATUS_INVALID_ARGUMENT && host_zenoh_call_count(2) == calls,
               "a publish without a result pointer submits nothing")
        expect(publisher.pointee.publish!(context, nil, UInt32(key.count), nil, 0, &result)
               == AXOLOTY_ABI_STATUS_INVALID_ARGUMENT && result.outcome == AXOLOTY_PUBLISH_REFUSED,
               "a missing key is an argument error and a refusal")
        result = axoloty_publish_result_v1(outcome: -1, reason: 99)
        expect(publisher.pointee.publish!(context, key.baseAddress, UInt32(key.count), nil, 4, &result)
               == AXOLOTY_ABI_STATUS_INVALID_ARGUMENT && result.outcome == AXOLOTY_PUBLISH_REFUSED &&
               host_zenoh_call_count(2) == calls,
               "a missing payload with a length is an argument error and a refusal")
    }

    // What the backend established, from the C facade to the caller.
    let failuresBefore = carrier_diagnostics_get_metric(CARRIER_METRIC_PUBLISH_FAILURES)
    host_zenoh_set_failures(UInt32(HOST_ZENOH_FAIL_PUBLISH))
    for (cause, maybe, outcome, reason, what) in [
        (ZENOH_PUBLISH_BUSY, false, AXOLOTY_PUBLISH_REFUSED, AXOLOTY_PUBLISH_REASON_BUSY, "a busy lock"),
        (ZENOH_PUBLISH_OFFLINE, false, AXOLOTY_PUBLISH_REFUSED, AXOLOTY_PUBLISH_REASON_OFFLINE, "a link that is down"),
        (ZENOH_PUBLISH_INVALID_KEY, false, AXOLOTY_PUBLISH_REFUSED, AXOLOTY_PUBLISH_REASON_INVALID_KEY,
         "a key the backend refuses"),
        (ZENOH_PUBLISH_RESOURCES, false, AXOLOTY_PUBLISH_REFUSED, AXOLOTY_PUBLISH_REASON_RESOURCE_EXHAUSTION,
         "a failed allocation"),
        (ZENOH_PUBLISH_TRANSPORT, false, AXOLOTY_PUBLISH_REFUSED, AXOLOTY_PUBLISH_REASON_TRANSPORT_FAILURE,
         "a write that accepted no byte"),
        (ZENOH_PUBLISH_TRANSPORT, true, AXOLOTY_PUBLISH_INDETERMINATE, AXOLOTY_PUBLISH_REASON_TRANSPORT_FAILURE,
         "a write that may be partial"),
        (ZENOH_PUBLISH_UNKNOWN, true, AXOLOTY_PUBLISH_INDETERMINATE, AXOLOTY_PUBLISH_REASON_UNKNOWN,
         "a failure after whole batches"),
        (ZENOH_PUBLISH_UNKNOWN, false, AXOLOTY_PUBLISH_REFUSED, AXOLOTY_PUBLISH_REASON_UNKNOWN,
         "a failure without a cause before any write"),
    ] {
        host_zenoh_set_publish_cause(Int32(cause.rawValue), maybe ? 1 : 0)
        calls = host_zenoh_call_count(2)
        let failed = publish(table)
        expect(failed.status == AXOLOTY_ABI_STATUS_FAILED && failed.outcome == outcome && failed.reason == reason,
               "\(what) reaches the caller as its outcome and reason")
        expect(host_zenoh_call_count(2) == calls + 1, "\(what) is submitted once and never replayed")
    }
    // A backend that names no cause cannot rule out a submission, and the cause
    // of an earlier call must not stand in for it.
    host_zenoh_set_publish_cause(Int32(ZENOH_PUBLISH_BUSY.rawValue), 0)
    _ = publish(table)
    host_zenoh_set_publish_cause(-1, 0)
    let unnamed = publish(table)
    expect(unnamed.status == AXOLOTY_ABI_STATUS_FAILED && unnamed.outcome == AXOLOTY_PUBLISH_INDETERMINATE &&
           unnamed.reason == AXOLOTY_PUBLISH_REASON_UNKNOWN,
           "a failure without a noted cause is indeterminate, not the earlier cause")
    expect(carrier_diagnostics_get_metric(CARRIER_METRIC_PUBLISH_FAILURES) == failuresBefore + 10,
           "each failed publish counts once, as for the v1 publish")
    // The v1 publish keeps its one status for every failure.
    host_zenoh_set_publish_cause(Int32(ZENOH_PUBLISH_TRANSPORT.rawValue), 1)
    let legacy = anyKey.withUnsafeBufferPointer {
        table.pointee.publish!(context, $0.baseAddress, UInt32($0.count), nil, 0)
    }
    expect(legacy == AXOLOTY_ABI_STATUS_FAILED, "the v1 publish still reports FAILED alone")

    // A refused or indeterminate publish alone never ends the session.
    host_zenoh_set_failures(0)
    observed = linkState(table)
    expect(observed.status == AXOLOTY_ABI_STATUS_OK && observed.state == AXOLOTY_LINK_CONNECTED,
           "failed publishes leave the session open")
    var topic = [UInt8](repeating: 0, count: EmbeddedCarrierBounds.maxTopicLength)
    var payload = [UInt8](repeating: 0, count: EmbeddedCarrierBounds.maxPayloadSize)
    var topicLength: UInt32 = 0
    var payloadLength: UInt32 = 0
    let poll = topic.withUnsafeMutableBufferPointer { topicBytes in
        payload.withUnsafeMutableBufferPointer { payloadBytes in
            table.pointee.poll_one_event!(context, topicBytes.baseAddress, UInt32(topicBytes.count), &topicLength,
                                          payloadBytes.baseAddress, UInt32(payloadBytes.count), &payloadLength)
        }
    }
    expect(poll == AXOLOTY_ABI_STATUS_NO_EVENT, "polling continues after failed publishes")
    let afterFailures = publish(table)
    expect(afterFailures.outcome == AXOLOTY_PUBLISH_ACCEPTED && afterFailures.reason == AXOLOTY_PUBLISH_REASON_NONE,
           "a later publish is accepted with no reason left over")

    // --- Link state ----------------------------------------------------------------
    host_zenoh_set_failures(UInt32(HOST_ZENOH_FAIL_ROUTERS))
    observed = linkState(table)
    expect(observed.status == AXOLOTY_ABI_STATUS_OK && observed.state == AXOLOTY_LINK_RECOVERING &&
           observed.generation == 0, "an open session without a router link is recovering, in the same generation")
    // A failed observation reports nothing, so it cannot invent a transition.
    for (failure, what) in [(HOST_ZENOH_FAIL_ROUTER_COUNT_ERROR, "a failed router count"),
                            (HOST_ZENOH_FAIL_ROUTER_LOCK_BUSY, "a busy lock")] {
        host_zenoh_set_failures(UInt32(failure))
        let unobserved = linkState(table)
        expect(unobserved.status == AXOLOTY_ABI_STATUS_FAILED && unobserved.state == 77 &&
               unobserved.generation == 88, "\(what) reports no state and no generation")
    }
    host_zenoh_set_failures(0)
    observed = linkState(table)
    expect(observed.status == AXOLOTY_ABI_STATUS_OK && observed.state == AXOLOTY_LINK_CONNECTED &&
           observed.generation == 0, "the link is connected again without a new generation")

    // The backend's reconnect attempts ended without a link. No reconnect can
    // follow, so the state is closed and the wait ends at once.
    host_zenoh_set_failures(UInt32(HOST_ZENOH_FAIL_ROUTERS))
    host_zenoh_set_ended(1)
    observed = linkState(table)
    expect(observed.status == AXOLOTY_ABI_STATUS_OK && observed.state == AXOLOTY_LINK_CLOSED &&
           observed.generation == 0, "a link that the backend gave up on is closed, not recovering")
    let endedStart = host_zenoh_fake_time_us()
    let ended = waitNext(table, after: observed.generation, deadline: 5_000)
    expect(ended.status == AXOLOTY_ABI_STATUS_CLOSED && ended.generation == 0xDEAD &&
           host_zenoh_fake_time_us() == endedStart,
           "the wait for the next reconnect ends at once when none can follow")
    host_zenoh_set_ended(0)
    host_zenoh_set_failures(0)
    observed = linkState(table)
    expect(observed.status == AXOLOTY_ABI_STATUS_OK && observed.state == AXOLOTY_LINK_CONNECTED,
           "the link is connected after the backend has a link again")

    // --- Wait for the next reconnect ---------------------------------------------
    let queries = host_zenoh_router_total_queries()
    var start = host_zenoh_fake_time_us()
    var waited = waitNext(table, after: observed.generation, deadline: 100)
    expect(waited.status == AXOLOTY_ABI_STATUS_NO_EVENT && waited.generation == 0xDEAD,
           "a sound link with the observed generation does not satisfy the wait")
    expect(host_zenoh_fake_time_us() - start >= 100_000 && host_zenoh_fake_time_us() - start < 130_000,
           "the wait honours its deadline")
    expect(host_zenoh_router_total_queries() == queries, "the wait never touches the link")
    expect(table.pointee.wait_for_reconnect!(context, 100) == AXOLOTY_ABI_STATUS_OK,
           "the v1 wait still returns at once on a connected router")
    start = host_zenoh_fake_time_us()
    expect(waitNext(table, after: observed.generation, deadline: 0).status == AXOLOTY_ABI_STATUS_NO_EVENT &&
           host_zenoh_fake_time_us() == start, "a zero deadline checks once and does not wait")

    // A reconnect that completed between the query and the wait.
    host_zenoh_set_generation(1)
    start = host_zenoh_fake_time_us()
    waited = waitNext(table, after: observed.generation, deadline: 100)
    expect(waited.status == AXOLOTY_ABI_STATUS_OK && waited.generation == 1 && host_zenoh_fake_time_us() == start,
           "a reconnect that completed before the wait satisfies it at once")
    expect(waitNext(table, after: 1, deadline: 0).status == AXOLOTY_ABI_STATUS_NO_EVENT,
           "the new generation does not satisfy a wait that has observed it")
    // A reconnect during the wait.
    start = host_zenoh_fake_time_us()
    host_zenoh_reconnect_at_us(start + 50_000)
    waited = waitNext(table, after: 1, deadline: 500)
    expect(waited.status == AXOLOTY_ABI_STATUS_OK && waited.generation == 2,
           "a reconnect during the wait satisfies it")
    expect(host_zenoh_fake_time_us() - start >= 50_000 && host_zenoh_fake_time_us() - start < 100_000,
           "the wait returns when the reconnect completes, not at its deadline")
    observed = linkState(table)
    expect(observed.state == AXOLOTY_LINK_CONNECTED && observed.generation == 2,
           "the state query reports the generation of that reconnect")
    // A reconnect after the deadline.
    start = host_zenoh_fake_time_us()
    host_zenoh_set_generation(2)
    host_zenoh_reconnect_at_us(start + 400_000)
    expect(waitNext(table, after: 2, deadline: 100).status == AXOLOTY_ABI_STATUS_NO_EVENT,
           "a reconnect after the deadline does not satisfy the wait")
    // The generation is compared for inequality, so a wrap is a reconnect.
    host_zenoh_set_generation(.max)
    observed = linkState(table)
    host_zenoh_set_generation(0)
    waited = waitNext(table, after: observed.generation, deadline: 0)
    expect(observed.generation == .max && waited.status == AXOLOTY_ABI_STATUS_OK && waited.generation == 0,
           "a wrapped generation still satisfies the wait")

    // --- Counters through the table -------------------------------------------------
    let read = axoloty_carrier_read_metric_v1(table)!
    var value: UInt32 = 0
    expect(read(context, AXOLOTY_CARRIER_METRIC_PUBLISH_FAILURES, &value) == AXOLOTY_ABI_STATUS_OK &&
           value == carrier_diagnostics_get_metric(CARRIER_METRIC_PUBLISH_FAILURES) && value > 0,
           "the table reads a counter")
    expect(read(context, AXOLOTY_CARRIER_METRIC_DEFERRED_RELEASES, &value) == AXOLOTY_ABI_STATUS_OK,
           "the table reads the last counter")
    expect(read(context, AXOLOTY_CARRIER_METRIC_ACTIVE_SUBSCRIPTIONS, &value) == AXOLOTY_ABI_STATUS_OK && value == 1,
           "the table reads the subscription gauge")
    expect(read(context, AXOLOTY_CARRIER_METRIC_ACTIVE_SUBSCRIPTIONS_PEAK, &value) == AXOLOTY_ABI_STATUS_OK &&
           value >= 1, "the table reads the gauge's high-water mark")
    value = 41
    expect(read(context, AXOLOTY_CARRIER_METRIC_ACTIVE_SUBSCRIPTIONS_PEAK + 1, &value) == AXOLOTY_ABI_STATUS_FAILED &&
           value == 41, "a counter the carrier does not keep fails and writes nothing")
    expect(read(context, AXOLOTY_CARRIER_METRIC_FRAMES_DROPPED, nil) == AXOLOTY_ABI_STATUS_INVALID_ARGUMENT,
           "a read without an output pointer is an argument error")

    // --- Disconnect closes ------------------------------------------------------------
    expect(table.pointee.disconnect!(context) == AXOLOTY_ABI_STATUS_OK, "disconnect for the table contract")
    observed = linkState(table)
    expect(observed.status == AXOLOTY_ABI_STATUS_OK && observed.state == AXOLOTY_LINK_CLOSED,
           "an explicit disconnect reports closed")
    expect(waitNext(table, after: observed.generation &+ 1, deadline: 100).status == AXOLOTY_ABI_STATUS_CLOSED,
           "a closed carrier does not report a reconnect, even with another generation")
    expect(read(context, AXOLOTY_CARRIER_METRIC_SESSION_CLOSES, &value) == AXOLOTY_ABI_STATUS_OK && value >= 1,
           "the counters stay readable without a session")
    host_zenoh_reset()
}
