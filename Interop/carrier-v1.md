# Carrier v1 behaviour on ESP32-C6

The [carrier table](axoloty_carrier_v1.h) describes which calls an image
provides. A successful `wait_for_reconnect` has different meanings on the
two carriers. Zenoh can return success on the original link. MQTT requires a
connection after its recorded baseline.

This reference covers the v1 calls and the optional tail that the
[recovery proposal](https://github.com/phynics/axoloty-embedded/issues/239#issuecomment-8292880895)
adds: a link state query, a wait for the next reconnect, a publish that reports
its outcome and reason, and the carrier counters. The Zenoh table provides the
tail. The MQTT table provides none of it. Every v1 call keeps its behaviour.

## Session ownership

One application task owns the carrier for the image. The table and context
live for the image. Copies of the table share the same session. Calls on the
application task must be serial, including calls from different Swift wrappers.
Receive callbacks enqueue data without calling application code.

1. The platform prepares the network. The caller queries `supports_last_will`
   before configuring a will. Both carriers advertise the query. Zenoh reports
   zero support and fails `configure_last_will`. MQTT accepts a will before
   `connect`.
2. After `connect` succeeds, the caller installs its interests with `subscribe`.
   A successful subscription enables publishing, polling and reconnect waits.
3. During service the caller can change subscriptions. On Zenoh, subscribing
   twice to the same live key succeeds without consuming another slot.
4. Before network cleanup, the owner drains any background completion and
   calls `disconnect` on the open session. A later `connect` starts a new
   session. Zenoh rejects a second disconnect.

The caller owns the input and output buffers. Input bytes need to remain valid
only until the call returns. A queued offer copies the key and payload. A poll
requires both buffer pointers and both length pointers, even for an empty
payload. Only `OK` makes the output lengths and bytes valid. Topic capacity
must be positive. Neither capacity may exceed the profile limit.

`copy_probe_topic` and `copy_probe_payload` read the configured network
probe bytes. Neither call waits for a peer. Both require a destination and
a length pointer. Topic capacity zero returns `INVALID_ARGUMENT`. For a
positive capacity, Zenoh needs the topic length in bytes. MQTT requires one
extra byte, although it copies only the topic bytes. A short topic buffer
returns `FAILED`.

On both carriers a short probe payload buffer returns **`OK` with length
zero** and copies no bytes. A zero length therefore cannot distinguish an
empty probe payload from a short buffer.

## Calls while Zenoh reopens a link

The executor holds the transport lock through one open attempt, declaration
replay and any cleanup. The TCP handshake has a five-second budget per
attempt. Replay can take longer. A failed attempt leaves a one-second pause
before the next attempt. See [Calls during a reconnect](../docs/zenoh-embedded.md#calls-during-a-reconnect).

| Call | Wait and result |
| --- | --- |
| `connect` | Opens a session from idle or disconnected. An existing session rejects another connect. The call ignores `deadline_ms`. |
| `subscribe` | A new declaration waits for the reopen attempt to finish. It fails if the link is still down. The call ignores `deadline_ms`. |
| `unsubscribe` | Removal waits for the attempt and ignores `deadline_ms`. A failed removal can consume the handle. Its slot stays reserved until close and the carrier skips it during polls. |
| `publish` | The synchronous call waits up to 50 ms for the lock. Failure to acquire it returns `FAILED`. A write after acquisition can block longer. |
| `poll_one_event` | Checks local queues without waiting for new data. A queued frame can predate the outage. An empty poll says nothing about link health. |
| `wait_for_reconnect` | Checks once even at zero milliseconds. A positive router count can satisfy the first query. Later queries must finish inside the budget. Timeout returns `FAILED`. |
| `disconnect` | Waits for the attempt, removes declarations and closes the session. A failed removal does not stop cleanup. |
| `link_state` | Reports `RECOVERING` after at most 50 ms. |
| `wait_for_next_reconnect` | Waits without the lock. Returns `OK` when the attempt ends with the replay complete. |
| `reporting_publisher->publish` | Waits as `publish` does, then reports `REFUSED` with `BUSY`. |

Each router query can wait up to 50 ms for the lock. Contention can yield a
count of zero. A query or a scheduler tick can extend the elapsed time of the
wait. A successful wait alone proves neither an outage nor delivery after it.

## Optional tail

The tail follows `publisher` in the table. An older table ends before it, and
a carrier can leave any function null. Reach each function through its
accessor. The accessor checks the table version and the table length, and
returns null for a short table and for a missing function.

| Accessor | Function | Zenoh | MQTT |
| --- | --- | --- | --- |
| `axoloty_carrier_link_state_v1` | `link_state` | Provided | Null |
| `axoloty_carrier_wait_for_next_reconnect_v1` | `wait_for_next_reconnect` | Provided | Null |
| `axoloty_carrier_read_metric_v1` | `read_metric` | Provided | Null |
| `axoloty_carrier_publisher_v2` | `reporting_publisher->publish` | Provided | Null |

`axoloty_publisher_v1` has no size field and keeps its layout. The sized
publisher `axoloty_publisher_v2` has its own version and size. Its accessor
also requires the publish capability.

### Link state

`link_state` makes one observation and returns a state and a generation. The
state does not depend on subscriptions.

| State | Meaning on Zenoh |
| --- | --- |
| `AXOLOTY_LINK_CONNECTED` | The link is open, every declaration is replayed, and the link accepted a keep-alive. |
| `AXOLOTY_LINK_RECOVERING` | The session is open. The link is down, a reopen attempt is running, or the stream is retired. |
| `AXOLOTY_LINK_CLOSED` | No live session: before `connect`, after `disconnect`, or the backend session is not open. Also a session whose reconnect attempts ended without a link. |

The query waits up to 50 ms for the transport lock. If another task than a
reopen attempt holds the lock, or the router count fails, the call returns
`FAILED` and writes nothing. A failed observation therefore reports no state
and no generation. A connected link sends one keep-alive for the query.
zenoh-pico ends its reopen attempts after an open error that it does not
retry, for example a failed allocation. No reconnect follows, so the state is
`CLOSED`. The carrier's phase does not change: `disconnect` and a new
`connect` start a new session. Until then a publish is refused as `OFFLINE`.

The generation changes only when a reopen attempt ends with an open link and
every cached declaration replayed. The first open does not change it. The
value is one counter for the image and can wrap, so compare for inequality.

`wait_for_next_reconnect` takes a generation from an earlier `link_state` and
a deadline. It reads the counter, never touches the link, and checks once even
with a zero deadline.

| Status | Meaning |
| --- | --- |
| `OK` | A reconnect finished its replay after the observed generation, including one that finished between the query and the wait. The output holds the new generation. |
| `NO_EVENT` | No new generation before the deadline. A sound link with the observed generation returns this. Query the state separately. |
| `CLOSED` | The carrier has no live session, or its reconnect attempts ended without a link. The wait returns at once. |
| `INVALID_ARGUMENT` | The output pointer is null. |

### Publish outcome and reason

`reporting_publisher->publish` is the synchronous `publish` with a result. It
returns the status that `publish` returns for the same call and updates the
same counters. Every return writes the result. A null result pointer returns
`INVALID_ARGUMENT` and submits nothing.

| Outcome | Reason | What the Zenoh call established |
| --- | --- | --- |
| `ACCEPTED` | `NONE` | zenoh-pico wrote the whole publication to the socket. |
| `REFUSED` | `WRONG_PHASE` | No subscription is installed, or the carrier has no session. |
| `REFUSED` | `INVALID_KEY` | The key is null, empty or not a valid publication key. |
| `REFUSED` | `TOO_LARGE` | The key or the payload exceeds the profile limit. |
| `REFUSED` | `BUSY` | The transport lock was not free within 50 ms, or the background worker owns the link. |
| `REFUSED` | `OFFLINE` | zenoh-pico attempted no write because the link is down, or the stream is retired. |
| `REFUSED` | `RESOURCE_EXHAUSTION` | An allocation failed before any write. The link can be sound. |
| `REFUSED` | `TRANSPORT_FAILURE` | The write would block and the socket accepted no byte of this publication. |
| `REFUSED` | `UNKNOWN` | The payload pointer is null with a nonzero length, or the facade refused an argument. Also a failure in zenoh-pico before any write, on a usable link, without an allocation error. |
| `INDETERMINATE` | `TRANSPORT_FAILURE` | A write was short or failed, and bytes may have left. The stream is retired. |
| `INDETERMINATE` | `UNKNOWN` | The call failed after whole batches left, or the backend noted nothing about the call. |

A refusal guarantees that the call submitted nothing. Never repeat an
indeterminate publish automatically. The carrier does not repeat it. A refusal
or an indeterminate result does not end the session. The sized publisher has
no direct or background operation. Those stay on `axoloty_publisher_v1` with
an outcome and no reason until [#220](https://github.com/phynics/axoloty-embedded/issues/220).

### Stream retirement

A TCP stream carries length-prefixed batches. After a partial batch, later
bytes would complete it with unrelated data. The platform's batch writer
therefore retires the stream in the same write call, before the caller can
release the transport lock, in these cases:

- the socket accepted part of a batch
- a write failed after the socket accepted bytes of the same publication, including a write that would block after an earlier whole batch
- a write failed with an error other than would-block, because lwIP can report an error after it copied bytes

A retired stream takes no further write: no publish, no keep-alive probe from
`link_state` or `wait_for_reconnect`, no executor keep-alive and no close
message. The state is `RECOVERING` and a publish is refused as `OFFLINE`.
zenoh-pico's keep-alive task fails on the stream, frees the link and starts a
reopen attempt. Traffic resumes on the new stream after the declaration
replay, under a new generation. With the 10 s lease of this profile the
keep-alive task runs every 3.3 s, so the reopen can start up to 6.7 s after
the retirement. A stream that looks sound again is not reused.

The firmware sets no send timeout. `AXOLOTY_PROBE_SEND_TIMEOUT` remains a
probe-only build option. Without it a write on a stalled connection blocks
instead of returning a short count.

### Counters

`read_metric` reads one `AXOLOTY_CARRIER_METRIC_*` counter without a lock, in
any phase. It returns `FAILED` for a number the carrier does not keep and
`INVALID_ARGUMENT` for a null output. Applications read carrier counters only
through this function.

## Status values

The names below omit the `AXOLOTY_ABI_STATUS_` prefix from
[the shared status header](axoloty_abi_status_v1.h).

| Status | Meaning at the table |
| --- | --- |
| `OK` | A poll copied one complete frame. Publish succeeded locally without a receipt from a peer. A probe payload copy can report zero bytes. |
| `NO_EVENT` | This poll returned no frame, the worker had no completion to consume, or no reconnect completed within the wait. |
| `CLOSED` | Zenoh reports a disconnected carrier or a backend that is no longer open. MQTT also reports a lost broker link. |
| `BUFFER_TOO_SMALL` | Zenoh holds the pending frame for the next poll. A larger buffer within the profile limit can retrieve it. Neither carrier returns this status for probe copies. |
| `INVALID_ARGUMENT` | The ABI wrapper rejected an argument, such as a missing output pointer. |
| `FAILED` | The call failed. Causes include a wrong phase, invalid key, unsupported operation, transport failure or a link observation that could not be made. A failed synchronous publish can have effects. The sized publisher reports whether it can. |
| `TRACE_OVERFLOW` | Reserved for platform heap tracing. Carrier queue drops use separate diagnostics. |

## Experimental Zenoh publishing

Only Zenoh builds with experimental publishing enabled provide these calls.
The MQTT table has a null `publisher`. Older tables can omit the field.
`axoloty_carrier_publisher_v1` checks the version, field extent and publish
capability. Each operation also needs a non-null function pointer.

| Result | Ownership and retry |
| --- | --- |
| `AXOLOTY_PUBLISH_ACCEPTED` | Local acceptance. The operation is complete. |
| `AXOLOTY_PUBLISH_QUEUED` | The worker owns a copy. The caller collects the result with `take_completion`. |
| `AXOLOTY_PUBLISH_REFUSED` | No submission occurred. The caller can check freshness before offering again. |
| `AXOLOTY_PUBLISH_INDETERMINATE` | The send may have had effects. Automatic replay risks a duplicate. |

Direct mode limits the work attempted per offer. It gives no elapsed-time
guarantee. Background mode has one slot. Even a finished job occupies the
slot until the caller consumes its result. While occupied, new offers are
refused. Connect, subscription changes, synchronous publish, reconnect wait
and disconnect return `FAILED`. Polling remains available.

## MQTT differences

| Behaviour | Zenoh | MQTT |
| --- | --- | --- |
| Receive slots | Four per subscription | Four shared |
| Subscription slots | Eight | Four |
| Duplicate live subscription | Succeeds immediately | Reuses the slot but submits another subscribe and waits for acknowledgement |
| Synchronous publish with zero payload length | Allows a null payload pointer | A null payload pointer returns `INVALID_ARGUMENT` |
| Queue overflow | Counts drops and continues polling | One failed poll for a pending overflow flag |
| Frame exceeds caller capacity | Retains the frame | Dequeues the frame and returns `FAILED` |
| Key checks | Rejects empty chunks, NUL, `#`, `?` and wildcards in publication keys | No Zenoh key checks |
| Connect and subscribe | Ignore caller deadlines | Wait for connection or subscription acknowledgement within the caller and network budgets |
| Unsubscribe | Ignores caller deadline | Ignores caller deadline and submits removal without waiting for acknowledgement |
| Reconnect wait | Tests current connectivity | Requires a later connection count with both the connected and subscribed flags set. Success advances the baseline by one. Both wait budgets apply. |
| Link state and next-reconnect wait | Provided | Null. `wait_for_reconnect` is the only reconnect observation. |
| Publish outcome and reason | Provided by the sized publisher | Null. A failed publish returns `FAILED` without a reason. |
| Stream retirement | A possibly partial write retires the stream | Not applicable. ESP-MQTT owns the socket and its reconnect. |
| Counters | `read_metric` | Null. The carrier keeps no counters. |
| Loopback | Null pointer | Function present, subject to both budgets. Neither table advertises the loopback capability. |

The network budget on MQTT counts down from network bring-up. The budgets
limit the acknowledgement wait after the SDK call. A late subscription can
have no wait time left even with a positive caller deadline.
