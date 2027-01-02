# Embedded Zenoh ownership

The device side of the Zenoh transport: `zenoh-pico` integration, the embedded
Zenoh client, ESP-IDF backend wiring, embedded route/subscription wiring, and
device resource qualification. Tracked by
[axoloty-embedded#4](https://github.com/phynics/axoloty-embedded/issues/4),
re-scoped for the repository split by
[axoloty#853](https://github.com/phynics/axoloty/issues/853), part of epic
[axoloty#796](https://github.com/phynics/axoloty/issues/796).

## The split

| Concern | Repository | State |
|---|---|---|
| Portable/shared Zenoh contracts, the `axoloty_zenoh_*` facade ABI | `phynics/axoloty` | Landed (`#956`) |
| `AxolotyZenohCore` (Embedded-Swift-safe Swift types over the facade) | `phynics/axoloty` | Landed (`#974`); compiled in place by the Zenoh profile |
| `zenoh-c` host backend (`CZenohC` + `CAxolotyZenoh`) | `phynics/axoloty` | Landed (`#956`); not consumed by a device image |
| `AxolotyZenoh` host runtime transport, host parity | `phynics/axoloty` | Landed (`ZenohBinding: AxolotyRuntimeTransport` at `68e46c76`); not consumed by a device image |
| Device carrier adapter | here | `ZenohCarrier` adapts the Core-owned session and frame-storage types |
| `zenoh-pico` backend of the facade | here | Landed here (`#814`), compiles and links, not qualified |
| ESP-IDF component wiring for pinned `zenoh-pico` | here | Pin and wrapper landed; the wrapper publishes its platform profile |
| Embedded route/subscription wiring | here | Application installs the two host-equivalent profile-interest key expressions |
| Device/resource qualification | here | Per profile, using checks declared in the profile manifest |

The C seam this repository compiles is Axoloty's: the header Core names in the
preparation report as `zenohCore.facadeHeader`, reached through
`Tools/prepare-core.sh`. Firmware implements that ABI and restates none of it.
The backend is `Transports/zenoh-pico/main/zenoh_pico_facade.c`; the bounded
receive state is `zenoh_pico_queue.c`, which includes no Zenoh and no SDK header
so the host seam can check it without a board.

The host side of Core's Zenoh adapter is landed, and none of it reaches a
device image. `CZenohC` is a host `systemLibrary` bound to `zenoh-c` through
pkg-config, and the Core contract explicitly does not export or link it. A
device supplies the `axoloty_zenoh_*` implementations through the transport
instead, which is why the two are alternatives rather than stages.

## Pin

`Platforms/esp32c6-idf/dependencies/zenoh-pico.lock.json`:

| Field | Value |
|---|---|
| Component | `eclipse-zenoh/zenoh-pico` |
| Version | `1.10.2` |
| Revision | `6a881c21dad1f778d0529eb9f297bea339016526` |
| License | `Apache-2.0 OR EPL-2.0` |

The version and revision come from `docs/dependencies/zenoh.md` of `phynics/axoloty`
at 5af91d0b. This repository does not choose them. The `1.10.2` tag is an annotated tag
object; the revision above is the commit it points at. All three Zenoh components (`zenoh`, `zenoh-c`,
`zenoh-pico`) ship as one release train and must move together, so this pin
must move whenever the host `zenoh-c` pin in Axoloty moves.

`Tools/prepare-zenoh-pico.sh` fetches that exact revision into scratch and
writes `zenoh-pico-preparation.json`. The build never fetches; the component
wrapper reads only that report, mirroring `Tools/prepare-core.sh`. The
`esp32c6-zenoh` image build therefore needs `AXOLOTY_ZENOH_PICO_REPORT` in the
environment, and the wrapper fails closed without it.

## The Core contract dependency

The facade header is Core-owned. The Core that `axoloty-core.lock.json` pins
carries the header from `#956` and the `zenohCore` report entry from `#974`.

The preparation report is the supported channel, and for the Zenoh consumer
artifacts it is now the *only* channel. `zenohCore` carries `module`,
`sourceDir`, `facadeModule`, `facadeHeader`, `facadeHeaderSHA256`, and
`moduleMap` — a generated module map in caller-owned scratch that names the
header by absolute path. `Platforms/esp32c6-idf/cmake/axoloty-source.cmake`
reads all six, and checks that the two Core-side paths are absolute, canonical,
present, and inside the Core checkout the report names; that the module map is
canonical and inside caller scratch; and that the header matches the reported
SHA-256. It publishes `AXOLOTY_ZENOH_FACADE_INCLUDE_DIR`,
`AXOLOTY_ZENOH_CORE_SOURCE_DIR`, and `AXOLOTY_ZENOH_FACADE_MODULE_MAP` to the
selected transport.

Two things this repository deliberately does **not** do:

- **No Core-relative path anywhere.** Before `#974` the resolver kept one
  Core-relative facade path and reached for it when the report carried nothing.
  That fallback, and the `private-reference` invariant exception that permitted
  two files to name a `Packages/` path, are both removed. `Tools/verify.sh
  --tier repo` now fails on the literal `Packages/` in any tracked firmware
  file. `Tests/embedded/run-zenoh-host-test.sh` reads the same report, requires
  all six fields, checks the same paths and digest, and uses Core's generated
  module map instead of reconstructing one.
- **The Core session module is now composed.** The ESP-IDF component
  `axoloty_zenoh_core` compiles the Core-reported `AxolotyZenohCore` sources in
  place with the report-generated `CAxolotyZenoh` module map. `ZenohCarrier`
  adapts `ZenohSession`, `ZenohSubscription`, and `ZenohFrameStorage` for the
  application carrier seam; the former firmware-local direct facade client is
  removed. The host seam compiles the same Core sources and carrier.

Failing closed stays scoped to the selected transport. The resolver never fails
a profile that did not select Zenoh, and
`Transports/zenoh-pico/main/idf_sources.cmake`, which is read only when this
transport is selected, fails with a message that names the missing Core
contract.

The report is a contract, not a hint, and both consumers enforce it the same
way: every published field required, every path absolute, canonical, and inside
the root the report names, the digest 64 lowercase hexadecimal characters and
matching the header. Neither has a fallback. A fallback would let the host
check pass against declarations the firmware image will not compile against.

`Tools/check-invariants.sh` enforces all of it: the resolver must read
`facadeHeader`, `sourceDir`, and `moduleMap`, must compute a SHA-256, and must
not reconstruct a relative path; the manifest must request the include
directory, name the header, name no `Packages/` path, and fail closed.
`Tests/embedded/check-zenoh-report-validation.sh` enforces the other half, by
running the host seam against mutated reports and requiring a refusal.

## v1 feature profile and tuning

Carried from `#797`'s qualification, not re-measured here:

- client mode over TCP, publication and subscription only;
- query, queryable, liveliness, matching, advanced publication/subscription,
  scouting, multicast, and peer mode disabled;
- serial, Bluetooth, WebSocket, and TLS links disabled;
- `BATCH_UNICAST_SIZE` reduced from `2048` to `1024`;
- `FRAG_MAX_SIZE` derived from the composed bounds
  (`Platforms/esp32c6-idf/components/zenoh_pico/fragmentation.cmake`): the
  payload bound plus the key bound plus a 1 KiB allowance for message headers,
  rounded up to a whole KiB. That is `4096`, zenoh-pico's own default, for a
  2,048-byte payload and a 256-byte key, and `2048` for 512 and 128. It was
  first reduced to `1024`, which is below a 2,048-byte payload plus a 256-byte
  key, and zenoh-pico silently drops a reassembled message longer than it: the
  first on-device carrier scenario lost its maximum payload until it was
  restored. zenoh-pico also reserves this many bytes of heap while a
  fragmented message arrives, and drops an oversized one without a count, so a
  frame beyond it never reaches the carrier's own counter;
- `Z_RUNTIME_MAX_TASKS` reduced from `64` to `8`;
- `Z_RUNTIME_IDLE_READ_TASK_SLEEP` raised from `0` to `10` ms. At `0` the
  unicast read task spins on an idle socket, which starved the IDLE task on
  the single-core ESP32-C6 until the task watchdog fired;
- `esp_driver_uart` required even with serial links disabled.

These are a starting point, not a measured optimum. The qualification issue
sets the final numbers.

The wrapper publishes `ZENOH_ESPIDF`, `ZENOH_C_STANDARD`, and `Z_BUILD_LOG` and
requires `esp_driver_uart` **publicly**, not privately: zenoh-pico's ESP-IDF
platform header selects the platform through those definitions and includes
`driver/uart.h`, so a component that includes a zenoh-pico header needs the
same profile as the compiled library. A private definition compiles the library
and leaves every consumer on `#error "Unknown platform"`.

## Bounds

The facade bounds come from Core and are not restated here. The device client's
own limits are the composed bounds: the selected application's declared
`maxTopicLength` and `maxPayloadSize`, never above the facade's 256-byte key and
2,048-byte payload. They reach the Swift carrier as `EmbeddedCarrierBounds` and
the C backend as `AXOLOTY_CARRIER_MAX_TOPIC_BYTES` and
`AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES`, from one generator
(`Tools/validate-composition.py`); `zenoh_carrier_bounds.h` and
`zenoh_pico_queue.h` refuse a build where they exceed the facade's. A zero-length
payload is a legal sample; a null pointer with a non-zero length is not.

The Core-owned `ZenohFrameStorage` the Swift carrier polls into is 256 bytes of
key and 2,048 bytes of payload whatever the composed bounds are. It is Core's
fixed inline storage, and it also holds the retained pending frame, so those
2,304 bytes of `.bss` are not reduced here.

Per subscription, the backend allocates one bounded queue of four frames
(`ZENOH_PICO_QUEUE_CAPACITY` in `zenoh_carrier_bounds.h`, each frame a key and a
payload at the composed bounds). Removal closes admission immediately.
[Outstanding claims](#subscriber-lifetime-and-registry-ownership) can delay
reclamation. A failed undeclare reserves the inactive slot and prefix until
session teardown. The consumed handle cannot be reused.

The callback never waits for space. The newest frame is dropped on a full
queue. A frame beyond the bounds is discarded in full. The Zenoh sensor node
reports both counts in its metrics. `framesDropped` counts frames refused
by full queues and `framesOversized` counts oversized frames. Each refusal
increments its counter at admission, even if several losses share a report
or the session ends before polling. Both counters saturate at `UInt32.max`.
Queue depth counts consecutive published frames available to poll. A producer
that has only reserved a slot contributes no readable frame yet.

Neither loss ends the session. A sender whose Discover was dropped may time
out. The node exposes the loss in diagnostics and keeps serving later frames.
The queue-full report comes at the place of the gap: after every frame queued
before the first drop, and before any later frame. One report covers the drops
at one place until it is polled. The other reports come when no frame is queued.
A dropped frame found the queue full when the callback looked; the consumer may
have made room before the drop was complete.

The queue accepts several producers, although it has only one today. zenoh-pico
1.10.2 runs the read, lease, keep-alive and reconnect jobs of a session on one
thread, its background executor, and calls a subscriber only from the read job.
The other ways to a callback are not used here: delivery of a session's own
publications (`Z_FEATURE_LOCAL_SUBSCRIBER`) and liveliness are compiled out, and
the backend never calls `zp_read`. The queue does not depend on this. A producer
that finds the queue full marks the gap in the same atomic word as the write
position, so the mark cannot land at a position that another producer has claimed.
`Tests/embedded/zenoh-queue-interleaving-test.c` forces those interleavings.

Every publication carries a checksum of its key and payload as its Zenoh
attachment, and the backend checks it before a frame reaches the queue. Core's
`docs/protocol/axoloty-1.md` owns the format and the rules. A frame that fails
the check is dropped and reported as `AXOLOTY_ZENOH_DAMAGED_FRAME`. The carrier
counts it as `framesDamaged` and keeps polling. `zenoh_checksum.c` reads the
attachment in place and needs no buffer beyond 16 bytes of stack; its table takes
64 bytes of flash.

The queue length is firmware's own. `AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY` in
Core's facade header is the length for hosts, which is 1,024 frames since Core
1.4.0. The facade contract allows each implementation its own length of at least
four frames.

## The shared contract suite

Core owns one test suite for every implementation of the facade.
`Tests/embedded/run-zenoh-contract-suite.sh` runs it against the zenoh-pico
backend, on a host. It is part of `Tools/verify.sh --tier build` and required in
CI. It is not a device result.

- The suite, its fixture and the facade header come from the prepared Core commit
  through `git archive`, into scratch. Nothing of Core is copied into this
  repository.
- The backend is the production source, over the pinned zenoh-pico built with the
  options of `Platforms/esp32c6-idf/components/zenoh_pico/CMakeLists.txt`. The
  runner stops when one of them differs.
- The test publisher uses the pinned zenoh-c, as hosts do. zenoh-c and zenoh-pico
  define the same names, so the backend is a shared library that exports the
  facade only.
- The runner sets the receive queue length in the staged header, which the suite
  reads, to the firmware's four frames.
- The backend leaves out `axoloty_zenoh_link_status()`,
  `axoloty_zenoh_declare_liveliness()`, `axoloty_zenoh_watch_liveliness()` and
  `axoloty_zenoh_poll_liveliness()`. The facade contract marks them as host only and
  lets firmware leave them out; hosts then use the presence lease of the device.
  The shared suite does not call them, so they need no entry in
  `known-failures.json`. They are a decision, not a gap
  ([#160](https://github.com/phynics/axoloty-embedded/issues/160)).

**The suite runs through a router.** It opens peer sessions without an endpoint.
zenoh-pico cannot do that (see [below](#why-peer-mode-and-scouting-are-off)), and
firmware does not ship peer mode. `Tests/zenoh-contract/backend/contract_backend.c`
opens a client session to a local `zenohd` instead, so the suite tests the mode
that firmware ships.

The runner also checks one case that the suite reaches only by chance: a frame
that the router sends while an unsubscribe is on its way.
`Tests/zenoh-contract/unsubscribe-in-flight.py` delays the backend's messages to
the router, so the case occurs every time.
`Tests/zenoh-contract/refused-configurations.c` checks the configurations that the
backend must refuse.

`Tests/zenoh-contract/reconnect-serialization.c` stops the reconnect in the replay,
in the cleanup after a failed replay, in the teardown of a lost link and in a slow
connect, and calls the backend from another thread each time. It checks the table
in [Calls during a reconnect](#calls-during-a-reconnect), and that a subscription
works after a normal reconnect. It runs under AddressSanitizer, and each wait has a
time limit. To run it alone, pass `--reconnect-only` to the runner.

`Tests/zenoh-contract/known-failures.json` lists the tests that fail, each with a
reason. A `divergence` is a consequence of the router and stays. A `gap` is a
missing part of the backend. The check fails when another test fails, and also
when a listed test passes.

## Why peer mode and scouting are off

The first release was planned as a client of a router, so every other feature was
compiled out. Core's `docs/dependencies/zenoh.md` calls these options a starting
point for a constrained target, not a measured optimum. No technical problem was
the reason. Router-less boards are a separate question
([#60](https://github.com/phynics/axoloty-embedded/issues/60)).

Turning them on is cheap in flash. `esp32c6-sensor-node-zenoh`, Core 1.0.1, built
on 2026-12-25; static RAM did not change, and heap was not measured:

| Options | Image | Added |
|---|---:|---:|
| As shipped | 739,552 B | |
| `Z_FEATURE_UNICAST_PEER` | 745,744 B | 6,192 B |
| Also `Z_FEATURE_SCOUTING` and `Z_FEATURE_LINK_UDP_MULTICAST` | 750,384 B | 10,832 B |

It would not let the contract suite open its peer sessions. The same zenoh-pico
revision on a host gave:

| Peer session | As shipped | All options on |
|---|---|---|
| No endpoint | fails | fails |
| No endpoint, finds another zenoh-pico peer by scouting | fails | fails |
| Listens on, or connects to, a given address | fails | works |

zenoh-pico needs an address or a host that answers its scouting message, and its
own peers do not answer. zenoh-c opens such a session because it listens on a port
that the system chooses. Boards without a router therefore need given addresses.

## zenoh-pico incompatibilities

These are real differences between the facade contract and what pinned
`zenoh-pico 1.10.2` can do. None of them is hidden behind a special case in the
backend; each is visible in the code or in a returned result code.

- **TCP connect and both handshake replies share five seconds.** The
  ESP-IDF component redirects TCP open and exact reads in the pinned
  `src/link/unicast/tcp.c` for the initial attempt and each executor reopen.
  `tcp_deadline.c` starts a monotonic clock on the opening task. Connect
  uses a nonblocking socket and checks `SO_ERROR` before restoring blocking
  mode. A receive timeout during either ACK keeps the bytes already read,
  including a single byte of the length prefix. Expiry returns a receive
  failure, which zenoh-pico can retry on a new link. Returning `SIZE_MAX`
  instead would restart the length read under the upstream 10 s deadline.
  The device reserves one 100 ms socket interval for cleanup and starts
  another read only if the interval fits. The facade still rejects a late
  success. Scheduling, synchronous DNS resolution and blocking sends can
  add delays outside these socket waits.
- **Client mode requires a connect endpoint.** The contract allows a client
  session with no endpoint, relying on Zenoh scouting. zenoh-pico's
  `_z_open_locators_client` fails with `_Z_ERR_CONFIG_LOCATOR_INVALID` when no
  connect locator is configured, and the v1 profile compiles scouting out
  entirely. The backend forwards the configuration unchanged, so such an open
  fails as `AXOLOTY_ZENOH_TRANSPORT_ERROR`. Nothing in the backend special-cases
  it.
- **The connected-router count is 0 or 1.** The contract counts routers through
  a per-router callback. `z_info_routers_zid` is implemented for a unicast
  client transport by walking the single unicast link, so the count is 1 while
  that link is up and 0 otherwise. The backend counts the callback invocations
  exactly as the contract describes, and a router-less peer session reports 0.
- **A router counts only while its link accepts a keep-alive.** zenoh-pico
  1.10 treats a receive error on a TCP stream as "nothing to read", so after a
  short Wi-Fi outage it keeps reporting a router over a link that is already
  gone, until its keep-alive task notices up to a third of the lease later.
  The first publication in that window failed with `_Z_ERR_TRANSPORT_TX_FAILED`.
  The pico backend sends a keep-alive before reporting a router and reports 0
  when that send fails, so `waitForReconnect` returns only once zenoh-pico has
  reconnected. The public `zp_send_keep_alive` exists only without
  `Z_FEATURE_MULTI_THREAD`, so the backend calls the internal
  `_zp_send_keep_alive` it wraps, pinned with the zenoh-pico revision.
- **Multicast scouting is a no-op in this profile.** The contract carries the
  flag. The backend inserts it into the Zenoh configuration, and
  `Z_FEATURE_SCOUTING` and `Z_FEATURE_LINK_UDP_MULTICAST` are 0 in the pinned
  profile, so Zenoh ignores it. The backend does not pretend otherwise. Gossip
  scouting is a no-op too: zenoh-pico has no such option.
- **One endpoint, no listener, no router.** zenoh-pico reads one locator for each
  mode: a client connects to it and a peer listens on it. The backend returns
  `AXOLOTY_ZENOH_INVALID_ARGUMENT` for further connect endpoints, for listen
  endpoints and for router mode, as the contract requires. Clear the
  configuration structure before use: a field that is not zero asks for more.
- **A publication must ask zenoh-pico to wait for the send lock.** By default
  `z_put` fails at once when another task holds the lock, for example while it
  sends a keep-alive. `sensor-node` ends its session after a failed publication.
  On a host, 494 of 7,500 publications failed that way in a tight loop, and none
  with `Z_CONGESTION_CONTROL_BLOCK`, which the backend sets.
- **An unsubscribe must not undeclare the key's prefix.** zenoh-pico declares
  the part of a subscribed key before its first wildcard under a numeric id. It
  forgets the id before it sends the undeclare, and the router uses the id until
  it reads that message. A frame in between ends in `_Z_ERR_KEYEXPR_UNKNOWN`:
  every other subscription loses it, and zenoh-pico closes and reopens the link.
  With 50 ms between the backend and the router, every unsubscribe under traffic
  did this. The backend holds the prefix declared instead, for up to 16 prefixes
  per session, including those of live subscriptions. A session that uses more
  undeclares the one that is idle for longest, and can then hit the fault. With
  the connection up, that costs the frames for that prefix that are on their way.
  If the connection is down when the prefix is undeclared, the loss could continue
  after the reconnect
  ([#175](https://github.com/phynics/axoloty-embedded/issues/175)). The next
  connection no longer declares such a prefix again (see
  [below](#calls-during-a-reconnect)), but no test covers a session with more than
  16 prefixes.

## Subscriber lifetime and registry ownership

On the ESP32-C6 the executor outranks the application **12 to 1**.
In [zenoh-pico 1.10.2](https://github.com/eclipse-zenoh/zenoh-pico/tree/6a881c21dad1f778d0529eb9f297bea339016526/src),
`src/api/api.c` defaults the executor attributes to NULL and
`src/runtime/background_executor.c` passes them to `_z_task_init`.
The [firmware adapter](../Platforms/esp32c6-idf/components/zenoh_pico/executor_task.c)
keeps the default from `src/system/espidf/system.c`, integer
`configMAX_PRIORITIES / 2`. ESP-IDF 5.4 sets
[25 priorities](https://github.com/espressif/esp-idf/blob/v5.4/components/freertos/config/include/freertos/FreeRTOSConfig.h)
and [main priority 1](https://github.com/espressif/esp-idf/blob/v5.4/components/esp_system/include/esp_task.h).
`Esp32c6AppMain.c` calls the application on that main task. Scheduling
priority alone cannot prove that a callback has finished.

**Normal owned undeclare waits.** In
[primitives.c](https://github.com/eclipse-zenoh/zenoh-pico/blob/6a881c21dad1f778d0529eb9f297bea339016526/src/net/primitives.c#L253-L315),
`_z_declare_subscriber` creates a callback drop sync group. After lookup,
`_z_undeclare_subscriber` unregisters and waits on that group even when the
undeclare send failed. The dispatch vector in
[subscription.c](https://github.com/eclipse-zenoh/zenoh-pico/blob/6a881c21dad1f778d0529eb9f297bea339016526/src/session/subscription.c#L277-L326)
holds references through callback return. The last clear drops the notifier.
With multithreading enabled, [the wait](https://github.com/eclipse-zenoh/zenoh-pico/blob/6a881c21dad1f778d0529eb9f297bea339016526/src/collections/sync_group.c#L43-L69)
uses a condition variable without a deadline. Never hold the transport lock
across it. Early errors can bypass the wait. A failed declaration send also
unregisters without waiting. The public undeclare consumes its handle even
on error.

The callback receives the encoded handle. It atomically claims a fixed slot
while admission is open, checks the generation under that claim, then reads
the queue. Closing admission and claiming use the same word. A late callback
can therefore touch only static storage until it has a valid claim. After
10,000 unsuccessful checks the owner keeps the slot and queue and increments
`deferredReleases` once. A later reservation that visits the slot or a session
release frees it after the last leave. Until then the row has one fewer
available slot, even across session reuse. Without another owner operation
the queue remains allocated. The bound stays at eight queues per session.
`Tests/embedded/zenoh-queue-test.c` holds two claims across release and reopen.

**One application task owns the facade registry.** It alone changes the
session handles, subscriber declarations and held prefixes. The executor
uses the callback claim protocol. In experimental `both` mode,
`zenoh_try_publish.c` publishes the copied offer and session with a release
store to QUEUED. The worker acquires it, reads the stable session for
`axoloty_zenoh_publish`, and release-stores COMPLETE after its last access.
It never needs the declaration or prefix tables. The owner acquires COMPLETE
before clearing the slot. While the slot is occupied, `axoloty_carrier_v1.c`
refuses lifecycle changes, reconnect waits and synchronous publishes.
Receive polling may continue. `--try-publish-only` tests these gates.
Concurrent application callers or raw facade calls during handoff violate
this contract. The entry points of [#239](https://github.com/phynics/axoloty-embedded/issues/239)
do not change the registry. The state query fails during a handoff, the
reporting publish is refused as busy, and the wait and the counters read
atomic words only. Any later entry point that changes the registry must
preserve the gates.

## Calls during a reconnect

zenoh-pico 1.10.2 replaces a lost link on its background executor. It locks the
open of the new link, but not the replay of the declarations or the cleanup after
a replay that fails. A call from the application in that time could use a link
that the executor was freeing, or change the list of declarations during the
replay ([#218](https://github.com/phynics/axoloty-embedded/issues/218)).

`Platforms/esp32c6-idf/components/zenoh_pico/transport_lock.c` closes the gap with
zenoh-pico's own session transport lock. For both firmware and host tests,
`transport_lock.cmake` redirects calls in the pinned primitives, lease, session
and TCP sources at compile time. `transport_lock.h` states the lock order. One
reopen attempt, from the open to the end of its cleanup, now holds the lock.

| Call during a reopen attempt | Result |
|---|---|
| Publish | `AXOLOTY_ZENOH_TRANSPORT_ERROR` after at most 50 ms. The carrier reports it as refused, busy. |
| Connected-router count | `AXOLOTY_ZENOH_OK` with 0 routers after at most 50 ms. The carrier's link state is recovering. |
| Subscribe, unsubscribe | Waits for the attempt to end, then runs |
| Close | Waits for the attempt to end, as before |

Publish and the router count run on the application's only task, so they do not
wait for the attempt. The 50 ms cover the executor's other use of the lock, which
is to free the memory of a dead link. The limit applies to the wait for the lock,
not to a send that the network holds up. Subscribe, unsubscribe and close must not
lose work, so they wait. See [the pressure measurements](recovery-load.md#synchronous-send-diagnostic)
for the effect of a socket timeout and the limits on stream reuse.

A silent TCP handshake now releases the lock within the same five-second
budget as an initial attempt. The budget covers one attempt. Replaying the
declarations after a successful handshake still takes the ordinary send path.

After a failed attempt the executor sleeps for 1 s, and the waiting calls run
then. zenoh-pico retried a failed replay at once; it now waits the same 1 s as
after a failed open.

An unsubscribe that finds no link still returns `AXOLOTY_ZENOH_TRANSPORT_ERROR`,
and the subscription keeps its slot until the session closes. The next link does
not declare it again. A subscribe that finds no link fails as before.

A caller that must not wait at all, such as a publish policy, can call
`axoloty_transport_lock_within(session, 0)`. The lock is recursive, so `z_put` can
run inside it.

## Link state, reconnect generation and stream retirement

[#239](https://github.com/phynics/axoloty-embedded/issues/239) gives link
recovery three facts that the Core facade has no room for. The
[carrier reference](../Interop/carrier-v1.md#optional-tail) states what a
caller of the table can rely on. This section states where each fact comes from.

**Reconnect generation.** `axoloty_transport_reopen` in `transport_lock.c`
increments one counter when zenoh-pico's reopen task returns ready with an open
transport. zenoh-pico returns that only after the open and the replay of every
cached declaration. The increment happens before the attempt releases the
lock. A failed open, a failed replay and the first open of a session do not
count. The same function sets a flag for the length of the attempt, so a
caller that finds the lock busy can tell a reopen attempt from another holder.

**Link observation and publish cause.** `zenoh_link.c` holds the result of the
last router count and the cause of the last failed publish. The backend notes
them in `axoloty_zenoh_connected_router_count` and `axoloty_zenoh_publish`,
and `ZenohCarrier.swift` reads them after the facade call returns. The
carrier clears the record before each call, so a call that stops before the
backend cannot read an old fact. The record needs no lock: one application
task makes every carrier call, and in the experimental `both` mode the table
refuses every synchronous publish while the worker owns the link.

**Stream retirement.** `transport_lock.cmake` renames zenoh-pico's
`_z_link_send_wbuf` in `link.c`, and `transport_lock.c` defines the writer
that every caller reaches. It writes one encoded batch under the transport's
send lock. After a short write, after a failure that follows accepted bytes,
and after any failure other than would-block, it replaces the link's write
function with one that refuses. The backend watches the writes of its own
`z_put` through `axoloty_stream_watch` to tell a refusal from a possibly
partial submission. When `z_put` fails without a write, the backend reports
offline only if the session has no usable link. On a usable link the cause is
zenoh-pico's own, an allocation or one it does not name. It checks `axoloty_stream_retired` before a publish and
before the keep-alive probe of a router count. zenoh-pico's own keep-alive
task then fails on the retired stream. Its failure path tries to send a close
message, which the retired stream also refuses, frees the link and starts the
reopen task. The executor sets the mark under the transport's send lock and
the application reads it under the transport lock, so every read and write of
the mark is one atomic word. The experimental direct mode in
`zenoh_try_publish.c` sends on the socket itself. It reads and sets the same
mark, so it never sends on a stream that a keep-alive retired.

**End of the reopen attempts.** zenoh-pico's reopen task asks for another
call after each failure that it retries. It returns ready without an open
transport only when it gives up: after an open error outside its retry list,
or for a session without a configuration. `axoloty_transport_reopen` records
that session, and `axoloty_transport_ended` reports it. The transport state
alone does not show the end, because `_z_transport_clear` sets the closed
state for a moment inside every attempt. The backend answers
`zenoh_link_ended` from the record, the carrier reports `CLOSED`, and the
wait for the next reconnect returns at once. An attempt can end while the
close waits for the executor, and a later session can have the same address.
So the backend forgets the record after the close has returned and again
after each open.

zenoh-pico opens the new stream as soon as it has closed the old one. The
router can attach that stream to the old transport while it closes the
transport, and then closes the new stream too. The carrier then reports one
more failure and one more generation. A publish that the first new stream
accepted can be lost, as on any link that fails after a write.

`Tests/embedded/zenoh-carrier-table-test.swift` checks the state, the wait, the
outcome and reason, and the counters through the production table over the
fake facade. `Tests/zenoh-contract/stream-retirement.c` checks the retirement
through the same table over the real backend and a router. It cuts one write
short, fails another after accepted bytes, and leaves the socket writable both
times. It also blocks the second batch of a fragmented publication, fails each
allocation of a publish in turn, stops the router to query the state during a
reopen attempt, and fails the allocations of a reopen to end the attempts. To
run it alone, pass `--retirement-only` to the contract runner.
`Tests/embedded/carrier-tail-test.c` shortens the table and removes one function
at a time, for both carriers.

## The carrier keep-alive workaround

The three-second polling workaround from
[#112](https://github.com/phynics/axoloty-embedded/issues/112) is retired.
Upstream `_z_tcp_esp32_open` ignores its socket timeout. The component now
sets `SO_RCVTIMEO` to at most 100 ms on each TCP client socket it opens.
If the option fails, the connection attempt fails. The read, keep-alive and lease tasks share an executor.
On timeout the client read task keeps an incomplete batch, sleeps for 10 ms
and lets the other tasks run. The executor sends a keep-alive at a third of
the negotiated lease when there has been no outbound traffic. Receive polls
no longer touch the socket. Explicit router counts still probe the link to
catch send failures during Wi-Fi loss.

A complete incoming batch sets the peer's received flag. At a lease check
the executor clears a set flag or starts recovery if it was already clear.
Outgoing traffic cannot set that flag. Allow **two negotiated leases** from
the last complete batch, at most 20 s with this profile, plus executor delay.
On an otherwise idle stream each check can fall behind a 100 ms receive.
Allow 21 s for detection on a normally scheduled device with TCP still
accepting writes. That includes margin for the last partial batch and
scheduler jitter. It excludes time to complete a new connection.

The host reconnect test uses a 2 s negotiated lease and allows 5 s for
detection. It holds TCP open, discards data, observes a silent reopen expire,
then checks delivery after replay. It also splits a handshake reply and a
batch across timeouts and leaves a healthy connection idle for two leases.

`router_absent_then_present` is unavailable by design in the device carrier
scenario; `router-restart` and the sensor-node recovery runs cover a router that
goes away and returns ([#114](https://github.com/phynics/axoloty-embedded/issues/114), closed).

## What builds, and what is still blocked

- `Tools/verify.sh --tier repo` passes.
- `Tests/embedded/run-zenoh-host-test.sh` passes with the prepared Core: it
  compiles the real `AxolotyZenohCore` and transport carrier/probe, the real
  endpoint helper, validator, and bounded queue against a host-only facade.
  It runs queue conformance, the sample vectors, multiple subscriptions,
  operation order, bounds, will-unsupported reporting, router-count success,
  bounded timeout and closed-session behavior. It needs the Core preparation
  report and reports 69 when no report or tool is available, which is a skip,
  not a pass.
- `Tests/embedded/check-zenoh-report-validation.sh` passes: it proves the seam
  above *refuses* a report that breaks the contract — a missing
  `facadeHeaderSHA256` or `moduleMap`, a digest that is not 64 lowercase hex,
  a digest that does not match the header, a path spelled non-canonically, a
  header outside the Core checkout the report names, a module map outside
  caller-owned scratch, and a relative path — by running it against focused
  mutations of a real prepared report, and it also asserts the unmutated report
  still passes, so a seam that rejected everything would not pass this check
  either. A malformed report is a **failure**, not a skip: the locked Core
  publishes the contract, so a report without it is not a missing capability.
- Both Zenoh profiles use the same pinned backend. Each builds in a separate
  proof workspace. The build verifies the profile selection before configuring
  and clears a build directory whose cached selection names another profile.
- The host contract suite exercises the firmware backend through a router.
  Five runs at Core `d00fc272` each passed 22 of 23 tests. The one expected
  difference was `connectedRouterCount()`. A router client sees one router,
  while the suite expects a peer session with none.

The release manifest now knows this backend. `write-release-manifest.mjs` reads
the `eclipse-zenoh/zenoh-pico` identity, version, and revision from
`Platforms/esp32c6-idf/dependencies/zenoh-pico.lock.json` and records them in
`transport.backend`, `transport.component`, `transport.version`, and
`transport.revision`. The MQTT backend keeps its SDK-supplied identity from
`dependencies.lock`. `Tools/validate-release-manifest.py` cross-checks both
against the source the manifest cites, so a Zenoh certificate cannot carry the
SDK version. This correction changes no device result and claims no Zenoh
release.

## Device qualification

The [Core lock](../axoloty-core.lock.json) selects the 1.8.0 release. The
[older Zenoh certificate](../releases/revocations/esp32c6-zenoh) covered 1.0.1.
A certificate needs a published Core tag and passing records for every check
in the corresponding profile.

- [Smoke and interoperability](../Profiles/esp32c6-zenoh/profile.json) covers
  serial smoke, networking, two-device exchange, presence expiry, the C carrier, host interop
  and recovery from both router and Wi-Fi loss.
- [Sensor node](../Profiles/esp32c6-sensor-node-zenoh/profile.json) requires
  normal operation, 100 recoveries and largest-frame handling on the same
  firmware image. Write the [network settings](network-settings.md) separately.

See [release validation](releases.md) for the artifact and source revision
requirements and [resource budgets](resource-budgets.md) for the measurements.

See [recovery under load](recovery-load.md) for the separate unforced
Wi-Fi, loss, latency, blackhole and interrupted exchange checks.

## Two-board presence check

The Zenoh smoke certificate requires a [two-board presence check](https://github.com/phynics/axoloty-embedded/issues/156).
Each board runs its own network variant at the release source revision.
The runner writes one record per board. A failed qualification after both
images are verified blocks a previous pass until a successful rerun. The
measurement mode leaves both records untouched. Neither the release image
nor the sensor node enables this fixture.

Use two boards and an isolated router. Set the usual private Wi-Fi settings,
`AXOLOTY_ZENOH_HOST` and `AXOLOTY_ZENOH_PORT` for the direct route to the
router. Set `PRESENCE_RELAY_PORT` and, if different, `PRESENCE_RELAY_HOST`
for a TCP relay forwarding to that router. Only A uses this relay. B needs
an uninterrupted path to judge absence. The commands below are operator
inputs, the same synchronous shell commands as the sensor recovery runner.

```sh
export AXOLOTY_DEVICE_PORT=/dev/BOARD_A EMBEDDED_DEVICE_B=/dev/BOARD_B
export SENSOR_OUTAGE_STOP_COMMAND='my-relay down'
export SENSOR_OUTAGE_START_COMMAND='my-relay up'
export SENSOR_OUTAGE_SECONDS=8
heavy Tests/embedded/run-presence-test.sh
```

Run in the build environment with ESP-IDF, Node and Swift. Use
`--build-only` without devices and `--run-only` to reuse the same proof
directories at the same absolute paths. They default to
`$AXOLOTY_SCRATCH/device/presence-a` and `$AXOLOTY_SCRATCH/device/presence-b`.
The builds contain private settings. Keep binaries and logs private.

The session loop polls Core's static runtime and refreshes one canonical
IoSource every 5 s with a 45 s lease. Reopening a session sends an immediate
Advertise, skips missed periods and keeps the original phase. The fixture
samples network bring-up time for its boot epoch and rejects repeated
epochs. A second logical source on A advertises without a lease. B advertises
a local actor and establishes an Associate with the leased source. These
three identities fill the check's three 256-byte runtime slots. Carrier
bounds stay at 256/2048. This exercise cannot establish a seven-agent limit.

The runner requires an observed short disconnect and return without a
departure. It then resets A into the loader without a Deadvertise, waits
for B's expiry and starts A again. B checks identity membership through
Core's fixed state projection. The control must remain, and the returning
source must fill the freed slot. Expiry age uses B's clock from its last
accepted refresh through the first expiry poll. The validator allows
100 ms of polling delay and rejects early expiry.

Expiry removes the object, leaving its Associate row. The first Advertise
after expiry fills a vacant slot. Core has no previous epoch there to replace,
so the row can remain indefinitely. The check measures that residual window
by resetting A again while the new lease is still live. B must observe
Core's removal action and zero rows on the changed-epoch delivery. A pass
does **not** demonstrate automatic Associate cleanup after lease expiry.

### Observed presence under impairment

The [two-board run](https://github.com/phynics/axoloty-embedded/issues/156#issuecomment-8106155745)
used firmware `38748c17`, Core `5af91d0b` and Zenoh 1.10.2 on ESP32-C6.
Each private network variant occupied 1,152,800 bytes. With a 45 s lease
and a 5 s refresh interval, the observer saw a 12,098 ms gap across a
short disconnect and expired the object 45,003 ms after the last refresh
when the owner reset. The unleased control stayed in the table. The
Associate remained for another 13,168 ms, until the second reset changed
the live epoch. That interval depended on the test sequence.

The sweep used the same two images. Each row covers one run, including
startup and recovery. Sent includes session replays and periodic sends.
Skipped periods count refresh opportunities without a send. The gap
uses the observer's clock. The loss settings applied a
10 ms delay and probabilistic drops of whole Zenoh batches, with seed 107.
In the first 20 seconds at 1% and 5% the relay delayed 59 batches per run
and dropped none. The 120 s runs reused that seed. Relay drops include
both directions and can include control traffic.

| Condition | Sent | Received | Skipped periods | Longest gap (ms) | Expiries | Relay drops |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Blackhole 2 s | 5 | 5 | 0 | 5130 | 0 | 5 |
| Blackhole 8 s | 6 | 5 | 0 | 10046 | 0 | 23 |
| Blackhole 15 s | 8 | 5 | 0 | 16670 | 0 | 42 |
| Blackhole 30 s | 11 | 5 | 0 | 31765 | 0 | 80 |
| Blackhole 90 s | 24 | 6 | 0 | 91527 | 1 | 231 |
| 1% for 20 s | 9 | 9 | 0 | 5135 | 0 | 0 |
| 5% for 20 s | 9 | 9 | 0 | 5131 | 0 | 0 |
| 10% for 20 s | 9 | 9 | 0 | 5120 | 0 | 1 |
| Cut during refresh | 6 | 5 | 2 | 17012 | 0 | 1 |
| 1% for 120 s | 28 | 27 | 0 | 10035 | 0 | 4 |
| 5% for 120 s | 29 | 28 | 0 | 9896 | 0 | 16 |
| 10% for 120 s | 29 | 27 | 0 | 10016 | 0 | 31 |

The 30 s blackhole caused no departure. During the 90 s blackhole, B
expired the peer once, then accepted its announcement and two renewals.
Cutting a refresh after 198 of 212 bytes produced a 17,012 ms gap without
a departure. Two periodic opportunities passed without a send.

With a full table, Core can deliver an untracked peer's refresh repeatedly
without scheduling expiry. The host regression covers this case. Size
the table for every object whose expiry matters.

Across the twelve runs, the owner had at least 120,496 bytes
of free heap and 25,044 bytes of stack remaining.
The observer minima were 114,764 and 24,920 bytes,
respectively. Neither board reported a queue gap. These are observed
minima in the presence fixture. The smoke and sensor release images
require their own qualification.

### Reproducing the impairment runs

For each impairment, set `PRESENCE_MODE=measure`, a descriptive
`PRESENCE_IMPAIRMENT` and the stop/start commands to apply and clear that
impairment. Choose 1–120 seconds, for example 2, 8, 15, 30 or 90 for a
blackhole, or apply 1–10 percent loss during the observation window.
This mode observes recovery and skips the two resets. It produces no
certificate. B's working evidence holds a timestamped JSON trace of both
boards, including device and image identities, resource minima, queue-full
notifications (which may coalesce), and accepted sends versus received
Advertisements. Those counts include connection replays and exclude periods
skipped while disconnected. They measure application delivery over the
capture window, not packet loss. Each board also has its last serial log.
Preview runs keep all records in working evidence.

For a mid-exchange interruption, use the dedicated relay in `--zenoh`
mode with only A connected. Set `PRESENCE_IMPAIRMENT=mid-exchange`.
Use `tcp-relay.py --control "$socket" cut-refresh` to stop and
`tcp-relay.py --control "$socket" up` to restore. The relay waits up to
12 seconds for the next unfragmented batch containing both lease fields,
sends the original length and part of the envelope, then closes the stream.
The relay log records both byte counts. The outage timer starts after the
cut. A timeout fails the run.

Run `heavy Tests/embedded/run-presence-host-test.sh` against prepared Core
and `heavy node --test Tests/embedded/test-presence-validator.mjs` for the
hardware-free checks.
