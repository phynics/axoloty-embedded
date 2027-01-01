# axoloty-embedded

Concrete embedded firmware products built on [Axoloty](https://github.com/phynics/axoloty).

This repository owns firmware composition and physical-device qualification.
Axoloty owns the portable protocol and runtime implementation and proves it
stays Embedded-Swift compatible. The split is tracked by
[epic #845](https://github.com/phynics/axoloty/issues/845).

## Current state

The firmware targets the [Core 1.10.0 release](https://github.com/phynics/axoloty/releases/tag/v1.10.0).
All four profiles run on ESP32-C6 with ESP-IDF. Zenoh uses zenoh-pico 1.10.2
and CBOR. The existing ESP-MQTT profiles use Coaty JSON pending
[the MQTT decision](https://github.com/phynics/axoloty-embedded/issues/163).

| Application | Zenoh | MQTT |
|---|---|---|
| Smoke and interoperability harness | [esp32c6-zenoh](./Profiles/esp32c6-zenoh) | [esp32c6-mqtt](./Profiles/esp32c6-mqtt) |
| Production reference sensor | [esp32c6-sensor-node-zenoh](./Profiles/esp32c6-sensor-node-zenoh) | [esp32c6-sensor-node-mqtt](./Profiles/esp32c6-sensor-node-mqtt) |

The [superseded certificates](./releases/revocations) include both Zenoh profiles on Core 1.8.0.
Each profile needs fresh evidence on Core 1.10.0.
The [normal sensor runs](https://github.com/phynics/axoloty-embedded/issues/178#issuecomment-8096632781)
establish a baseline for the upgrade. For qualification, check the profile's
unrevoked certificate in [releases](./releases) and its
[device evidence](./docs/evidence). The [roadmap](https://github.com/phynics/axoloty-embedded/issues/162)
tracks outstanding checks.

## Ownership boundary

| Here | In [Axoloty](https://github.com/phynics/axoloty) |
|---|---|
| Firmware applications | `AxolotyWire`, `AxolotyObjectModel`, `AxolotyProtocol`, `AxolotyCoatyModels`, `AxolotyStaticRuntime` |
| Board and SDK integration (ESP-IDF today) | Portable protocol semantics and wire format |
| Embedded transport backends | Host transports and shared transport contracts |
| Firmware profiles and releases | The Embedded-Swift compatibility contract and its hardware-free gates |
| Physical-device qualification | Host and static protocol trace parity |

Ordinary Axoloty development needs no checkout of this repository.

Portable source is never copied here. The packages above are compiled in place
from a locked Axoloty checkout.

## Composition model

Firmware is `application x platform x transport`, selected by a profile:

```text
Applications/   what the firmware does
Platforms/      board, SDK, and toolchain integration
Transports/     embedded transport backends
Profiles/       a named application x platform x transport selection
Tools/          repository tooling
docs/           this repository's contracts
```

ESP-IDF is the platform integration that exists first, not a permanent
architectural assumption.

See the [Embedded application and platform ABI](./docs/embedded-abi.md) for
the entry contract, capability tables, manifests, and extension workflow.

The sensor-node profiles take their Wi-Fi and router settings from flash. See
[network settings](./docs/network-settings.md).

## Exact Core dependency

[`axoloty-core.lock.json`](./axoloty-core.lock.json) names the exact Axoloty
revision this repository builds against. The commit SHA is authoritative. The
tag is set only when that commit is a Core release, and a release certificate
requires one. See
[docs/core-dependency.md](./docs/core-dependency.md).

Prepare Core for a build:

```bash
Tools/prepare-core.sh
```

A clean clone needs no prepared sibling checkout. The script fetches the locked
commit into `.axoloty/` and runs Axoloty's supported
`axoloty-tool embedded consumer prepare` command, writing
`.axoloty/core-preparation.json`.

For coordinated local development against a working Axoloty checkout:

```bash
AXOLOTY_SOURCE_DIR=/absolute/path/to/axoloty Tools/prepare-core.sh
```

Release and CI builds run in strict mode, where a dirty or off-lock local
checkout is an error rather than a warning.

## Related

- [`phynics/axoloty`](https://github.com/phynics/axoloty) — Core: the portable
  packages this firmware compiles, their documentation, and the
  Embedded-Swift compatibility gates
- [Axoloty embedded consumer contract](https://github.com/phynics/axoloty/blob/main/docs/embedded-consumer-contract.md)
- [Axoloty README](https://github.com/phynics/axoloty/blob/main/README.md) and
  [ARCHITECTURE.md](https://github.com/phynics/axoloty/blob/main/ARCHITECTURE.md)
- [Epic #845](https://github.com/phynics/axoloty/issues/845) — the split
- [Epic #796](https://github.com/phynics/axoloty/issues/796) — Zenoh; the
  embedded implementation lands here, host and shared work stays in Axoloty

## License

MIT, matching Axoloty.
