# Carrier v1 behaviour on ESP32-C6

The [carrier table](axoloty_carrier_v1.h) describes which calls an image
provides. A successful `wait_for_reconnect` has different meanings on the
two carriers. Zenoh can return success on the original link. MQTT requires a
connection after its recorded baseline.

This reference covers the existing v1 calls. The [recovery proposal](https://github.com/phynics/axoloty-embedded/issues/239#issuecomment-8292880895)
describes separate link queries, reconnect generations and refusal reasons.
The v1 table exposes none of these.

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

Each router query can wait up to 50 ms for the lock. Contention can yield a
count of zero. A query or a scheduler tick can extend the elapsed time of the
wait. A successful wait alone proves neither an outage nor delivery after it.

## Status values

The names below omit the `AXOLOTY_ABI_STATUS_` prefix from
[the shared status header](axoloty_abi_status_v1.h).

| Status | Meaning at the table |
| --- | --- |
| `OK` | A poll copied one complete frame. Publish succeeded locally without a receipt from a peer. A probe payload copy can report zero bytes. |
| `NO_EVENT` | This poll returned no frame, or the worker had no completion to consume. |
| `CLOSED` | Zenoh reports a disconnected carrier or a backend that is no longer open. MQTT also reports a lost broker link. |
| `BUFFER_TOO_SMALL` | Zenoh holds the pending frame for the next poll. A larger buffer within the profile limit can retrieve it. Neither carrier returns this status for probe copies. |
| `INVALID_ARGUMENT` | The ABI wrapper rejected an argument, such as a missing output pointer. |
| `FAILED` | The call failed. Causes include a wrong phase, invalid key, unsupported operation or transport failure. A failed synchronous publish can have effects. |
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
| Loopback | Null pointer | Function present, subject to both budgets. Neither table advertises the loopback capability. |

The network budget on MQTT counts down from network bring-up. The budgets
limit the acknowledgement wait after the SDK call. A late subscription can
have no wait time left even with a positive caller deadline.
