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
| Device/resource qualification | here | Not landed; needs a board (proposed) |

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
at v1.7.0. This repository does not choose them. The `1.10.2` tag is an annotated tag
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
payload at the composed bounds) when the subscription is declared and releases it on removal. The
steady state neither allocates nor blocks: the callback copies into that queue
and returns. A full queue drops the newest frame, an oversized frame is dropped
rather than truncated, and both counters are cumulative per subscription. The
carrier counts each of these reports and keeps polling, so neither one ends the
session. `framesDropped` counts reports, and one report can cover several frames.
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

- **The fixed five-second unicast open is an acceptance check, not a
  cancellation.** The contract bounds a single unicast link open. In this
  feature profile zenoh-pico's stable API compiles out
  `Z_CONFIG_CONNECT_TIMEOUT_KEY` (`Z_FEATURE_UNSTABLE_API` is 0), and the
  compiled bounds are `Z_CONFIG_SOCKET_TIMEOUT` (100 ms) for one link attempt
  and `Z_TRANSPORT_CONNECT_TIMEOUT` (10 s) for the handshake. The backend
  measures `z_open` and closes the session and reports
  `AXOLOTY_ZENOH_TRANSPORT_ERROR` when the call did not return inside the
  deadline, so no session is ever handed back late. It cannot interrupt a call
  that is already blocking.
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
  If the connection is down when the prefix is undeclared, the loss can continue
  after the reconnect
  ([#175](https://github.com/phynics/axoloty-embedded/issues/175)).
- **A late callback is rejected by generation, not by Zenoh.** zenoh-pico
  exposes no "wait for callbacks" primitive. The backend deactivates the
  subscriber, undeclares it, and then waits with a bounded spin for the
  callbacks that are already copying before it releases the queue, which is the
  synchronization the contract describes. A callback that Zenoh dispatches after
  the undeclare returns is outside what its API can exclude.

## The carrier keep-alive workaround

The carrier sends its own keep-alive from the polling thread every 3 s
(`keepAliveIntervalMS` in `Transports/zenoh-pico/main/ZenohCarrier.swift`). It
works around pinned `zenoh-pico 1.10.0` on ESP-IDF
([#112](https://github.com/phynics/axoloty-embedded/issues/112)):

- `_z_tcp_esp32_open` ignores its `tout` argument, so `recv()` has no receive
  timeout.
- The read, keep-alive and lease tasks share one executor thread, so keep-alive
  and lease run only after a router message arrives.
- After a reopen, with the workaround disabled, the first device keep-alive went
  out at the router's 10 s lease. The router expired the session and the client
  reopened it, repeatedly.

A scratch copy of zenoh-pico that set `SO_RCVTIMEO` from `tout`, also with the
workaround disabled, gave a keep-alive cadence of about 3.4 s and no lease expiry.
That was an experiment only: this repository has no patch mechanism for pinned
source. zenoh-pico 1.10.2 has the same socket and executor code, so the workaround
stays. Remove it when the pinned zenoh-pico sets a receive timeout on
that socket, and rerun `router-restart` and `wifi-recovery` when you do.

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
- The `esp32c6-zenoh` C backend compiles for `esp32c6` against pinned
  `zenoh-pico 1.10.0` with no warnings, and a relocatable link of the backend
  objects against `libzenoh_pico.a` leaves no undefined Zenoh symbol. It
  defines all eleven `axoloty_zenoh_*` entry points.
- **Both images build.** The main application seam receives the selected
  transport's carrier probe as an injected operation, so application source
  names neither a transport probe nor its carrier-specific adapters. Both
  profiles build from isolated workspaces and use the production
  `AxolotyProtocol` path. The Zenoh probe reports unsupported will and
  self-loopback capabilities explicitly, and reconnect observation polls the
  real router count without closing or reopening the session. ESP32-C6 image
  builds produced by the local `axoloty-embedded-dev` container: MQTT
  `660736` bytes and Zenoh `837152` bytes. The images' build outputs were
  confirmed before the profile release-manifest check.
- **Profile build isolation is verified.** Each profile builds in its own proof workspace
  Each profile builds in its own proof workspace
  (`<scratch>/firmware-<profile>`), the platform verifies the selection
  against the profile before configuring, and a build directory whose cached
  selection names another profile is cleared before reuse. The earlier
  second-profile failure on `mqtt_carrier_espidf.c` from the shared build
  directory no longer occurs. Reproducible-build and Swift-linker checks pass
  for both profiles; the observed MQTT reproducible hash was
  `123cf479116c4169512c544602d8ccb67d68b1bedafe567309517e15acdf1e2f`.
- **The C-only carrier scenario passes on a device.** `Profiles/esp32c6-zenoh/qualify-carrier-scenario.sh`
  ran 12 of 13 steps `passed`, `0` `failed`, with `router_absent_then_present`
  `unavailable` because a bare device cannot drop and restore the router. The
  record is `docs/evidence/esp32c6-zenoh-c-only-carrier-scenario.json`; it names
  the unit, the firmware SHA-256, and the locked Core revision. The run reports
  `resources` `unexecuted` because the device hook cannot read the worker-stack
  high-water mark or the steady-state allocation count, and it invents neither.
  No resource threshold is set yet.

The release manifest now knows this backend. `write-release-manifest.mjs` reads
the `eclipse-zenoh/zenoh-pico` identity, version, and revision from
`Platforms/esp32c6-idf/dependencies/zenoh-pico.lock.json` and records them in
`transport.backend`, `transport.component`, `transport.version`, and
`transport.revision`. The MQTT backend keeps its SDK-supplied identity from
`dependencies.lock`. `Tools/validate-release-manifest.py` cross-checks both
against the source the manifest cites, so a Zenoh certificate cannot carry the
SDK version. This correction changes no device result and claims no Zenoh
release.

## Ambiguities and honest gaps

- **A profile claims its Core revision only with device evidence.** The lock is
  now above the facade, so both profiles declare `68e46c76` and no longer need
  `AXOLOTY_PREVIEW_CORE_REVISION`. The C-only carrier scenario has now run on a
  board at that revision (see above), but that is transport-level evidence, not
  a protocol qualification: the Swift-protocol device checks (the serial smoke, the two-board agent
  exchange, and board-to-host interop) were blocked on the CBOR wire profile and are tracked in
  [#51](https://github.com/phynics/axoloty-embedded/issues/51) and
  [#56](https://github.com/phynics/axoloty-embedded/issues/56). The profile holds
  no release certificate.
