# Container builds

How to actually build this firmware, and the five blockers that stop a first
attempt. Every one of them was hit in order, and each produced an error message
that pointed somewhere other than the cause.

There is no `swift`, `cmake`, or `idf.py` on a typical host here. That does not
mean the build is unverifiable. **Check `docker images` before concluding
anything is unverifiable.**

## The toolchain is in a container, not on PATH

| Image | Contents |
|---|---|
| `axoloty-embedded-dev` | Swift 6.4 and ESP-IDF v5.4 (`idf.py`, `esptool.py`, `riscv32-esp-elf-gcc`), built from this repository's `.devcontainer/Dockerfile`. CI runs its core, build, and broker tiers in the published copy. |
| `swift:6.4-jammy` | the base of that image; enough for Core preparation alone |

CI publishes the image to GHCR whenever `.devcontainer/Dockerfile` changes on
`main` (`.github/workflows/dev-image.yml`). Pull it and tag it with the local
name the commands below use:

```bash
docker pull ghcr.io/phynics/axoloty-embedded-dev:swift-6.4
docker tag ghcr.io/phynics/axoloty-embedded-dev:swift-6.4 axoloty-embedded-dev
```

`swift-6.4` follows the latest recipe; `swift-6.4-<Dockerfile SHA-256>` names
one recipe immutably, and each publishing run's summary records its digest.
`.github/workflows/ci.yml` selects the immutable tag for the Dockerfile in its
own checkout and runs by digest; the first job's summary records both.
Or build it yourself; the checkout is bind-mounted, so editing source never
requires a rebuild:

```bash
docker build -t axoloty-embedded-dev .devcontainer
```

`.devcontainer/devcontainer.json` opens the same image in an editor. The
Dockerfile pins every tool version as an `ARG`; the image digest is not locked
yet, so record the digest you built or pulled alongside any evidence.

Hardware tooling lives here, not in Core. Axoloty's `axoloty-dev` image carries
only host development tools since
[axoloty#914](https://github.com/phynics/axoloty/pull/914). An ESP-IDF v5.4
installation in your own environment works as well, provided `IDF_PATH` points
at it and Swift 6.4 is on `PATH`.

## The working invocation

```bash
docker run --rm \
  --user "$(id -u):$(id -g)" \
  -v /path/to/axoloty-embedded:/workspace \
  -v /path/to/axoloty-at-locked-revision:/core \
  -v /path/to/writable/home:/tmp/h \
  -w /workspace \
  -e HOME=/tmp/h \
  -e AXOLOTY_DEVCONTAINER=1 \
  -e AXOLOTY_SOURCE_DIR=/core \
  -e AXOLOTY_STRICT_CORE=1 \
  -e AXOLOTY_SCRATCH=/tmp/h/scratch \
  -e AXOLOTY_PROOF_RUN_ID=<stable-id> \
  axoloty-embedded-dev \
  bash -lc 'Profiles/esp32c6-mqtt/build.sh'
```

Every flag above is load-bearing. The five reasons follow.

## 1. `AXOLOTY_DEVCONTAINER=1` is mandatory on Linux

**Symptom:** `error: AXOLOTY_SOURCE_DIR must be the canonical Git checkout root`,
no matter how canonical the checkout is. Hours can go into proving the path is
canonical, because the message names the path.

**Cause:** Axoloty's `AxolotyCheckExecutionContext.swift` selects its execution
context from this variable. Unset on Linux, it picks the host path, and the
tool's internal `git rev-parse --show-toplevel` never runs. The guard that
reports the failure cannot distinguish "git said no" from "git never ran".

`Tools/prepare-core.sh` now fails fast with this explanation instead.

## 2. Linked Git worktrees do not survive a bind mount

**Symptom:** `fatal: not a git repository`, or
`AXOLOTY_SOURCE_DIR is not a Git checkout`.

**Cause:** a linked worktree's `.git` is a *file* containing an absolute path
to the parent repository's git directory. Bind-mount the worktree alone and
that path does not exist in the container.

**Fix:** build from a standalone clone, not a linked worktree.

```bash
git clone --no-hardlinks "$(git -C <repo> rev-parse --git-common-dir)" /tmp/core-sa
git -C /tmp/core-sa checkout --detach <locked-revision>
```

Both repositories are small — tens of megabytes — so this costs nothing.

## 3. Run as your own uid, not root

**Symptom:** `fatal: detected dubious ownership in repository at '/core'`.

**Cause:** the mounts are owned by your host uid and the image defaults to
root, so Git refuses the repository.

Setting `safe.directory` in the container's global Git config fixes an
interactive shell but **not** the Core tool: it runs Git through a sanitized
execution context that does not inherit `GIT_CONFIG_*`. Configuring around this
wastes time.

**Fix:** `--user "$(id -u):$(id -g)"`. The image has a matching user at uid
1000, and Swift and ESP-IDF both work under it. `export.sh` succeeds without a
writable `/opt/esp`.

**Podman:** where `docker` is Podman (rootless), `--user` alone is not enough.
The user namespace maps your host uid to root inside the container, so the
bind mounts still look foreign and Git reports `dubious ownership` for
`/workspace`, not only `/core`. Add `--userns=keep-id` to the `docker run`
command. The full build tier passes under this form.

Pass `-e HOME=` to a writable directory, because that uid may not own `/root`.

## 4. Never reuse a scratch tree across users

**Symptom:** SwiftPM aborts inside llbuild with
`attempt to write a readonly database`, plus a full crash backtrace naming
neither the path nor the cause.

**Cause:** an earlier run as a different user owns `.axoloty/`. A root-owned
scratch tree cannot even be deleted by your uid afterwards — removing it needs
a throwaway root container:

```bash
docker run --rm -v /path/to/parent:/t alpine sh -c 'rm -rf /t/<stale-dir>'
```

**Fix:** set `AXOLOTY_SCRATCH` to a fresh path outside the repository.
`Tools/prepare-core.sh` now checks writability first and says so plainly.

## 5. ESP-IDF's requirements pass does not inherit `-D`

This one is a property of ESP-IDF, and it is the most likely to bite again.

**Symptom:** a CMake variable passed with `-D` on the `idf.py` command line is
empty inside a component `CMakeLists.txt`. The failure surfaces far from the
cause — an empty path becomes a missing file, and the error names the file.

Instances found and fixed while first building this firmware:

- `AXOLOTY_PREPARATION_REPORT` was passed only with `-D`, and the requirements
  pass reported `AXOLOTY_PREPARATION_REPORT is required; run
  Tools/prepare-core.sh first` — after `prepare-core.sh` had already succeeded.
- `AXOLOTY_APPLICATION_DIR` and `AXOLOTY_TRANSPORT_DIR` were read as cache
  variables in `Platforms/esp32c6-idf/main/CMakeLists.txt`. Empty, they made
  the corpus generator path `/fixtures/generate-embedded-corpus.mjs`, which
  failed as `Failed to generate Embedded Swift corpus vectors` — a message
  about a generator, caused by a missing selection.
- `Tests/embedded/check-swift-linker.sh` re-ran `idf.py` in an
  already-configured tree to flip the Unicode linker probe. The reconfigure
  enters the requirements pass again, which reads no cache, and the script
  did not export the selection its own first build had produced — so the
  check failed with "AXOLOTY_PREPARATION_REPORT is required" and then, once
  that was exported, "AXOLOTY_APPLICATION_DIR is required" from the tree it
  had just built. Export the report, `AXOLOTY_APPLICATION_DIR`, and
  `AXOLOTY_TRANSPORT_DIR` before the second invocation.

**Cause:** `idf_build_process` expands component requirements in a separate
CMake sub-invocation. Cache variables from the outer command line are not
present there.

**Rule:** any value a component `CMakeLists.txt` needs must be **exported into
the environment**, and read with an `ENV{}` fallback. `-D` alone is not enough.
`cmake/axoloty-source.cmake` has always done this correctly; use it as the
pattern.

```cmake
if(NOT DEFINED SOMETHING OR "${SOMETHING}" STREQUAL "")
    if(DEFINED ENV{SOMETHING} AND NOT "$ENV{SOMETHING}" STREQUAL "")
        set(SOMETHING "$ENV{SOMETHING}")
    endif()
endif()
if(NOT DEFINED SOMETHING OR "${SOMETHING}" STREQUAL "")
    message(FATAL_ERROR "SOMETHING is required; ...")
endif()
```

Fail fast and name the variable. An empty path that travels two layers before
failing costs far more than a guard.

## What a container still cannot do

A container produces a firmware **image**. It cannot flash one.

The `device` tier needs a physical ESP32-C6 on `AXOLOTY_DEVICE_PORT`.
`esptool.py` exists in the image, but with no board attached, `qualify.sh` and
the `embedded-swift-smoke-v2` run stay genuinely unexecuted, and their evidence
records say so. See [evidence.md](./evidence.md).

Do not describe a successful container build as a qualified profile. A build
proves the image compiles against the locked Core. It proves nothing about the
device.

## 6. An unselected component still runs, and can still fail the build

A third instance of the same ESP-IDF requirements-pass trap, found after §5
was written, by rebuilding a working profile after an unrelated merge.

**Symptom:** adding `Platforms/esp32c6-idf/components/zenoh_pico/` broke the
**mqtt** profile, which does not use Zenoh:

```
CMake Error at .../components/zenoh_pico/CMakeLists.txt:28 (message):
  AXOLOTY_ZENOH_PICO_REPORT must name a prepared zenoh-pico report;
  run Tools/prepare-zenoh-pico.sh first
Call Stack:
  component_get_requirements.cmake:107 (include)
```

**Cause:** `idf_build_process` walks *every* directory under `components/`
during the requirements pass, regardless of what the build actually needs. A
component that calls `message(FATAL_ERROR)` at file scope therefore fails
every profile in the repository, not just its own.

Failing closed is right, and the wrapper was right to want it. The mistake is
the *scope*: a component cannot treat its own prerequisites as the build's
prerequisites, because it does not yet know whether it is in the build.

**Rule:** a component that needs a prepared dependency must first ask whether
it is selected, and register empty if not:

```cmake
get_filename_component(SELECTED "${AXOLOTY_TRANSPORT_DIR}" NAME)
if(NOT SELECTED STREQUAL "<this-transport>")
    idf_component_register()
    return()
endif()
# ... now the hard requirements checks, which only apply when selected
```

Read the selection from the environment, per §5.

**And the wider lesson:** this was caught by rebuilding a profile that the
change did not touch, and comparing the image digest against a known one. A
second profile does not only add coverage for itself — it adds a way for any
new axis to break an existing one. Rebuild the *other* profile after any
change under `Platforms/`, `components/`, or a transport.

## 7. Two profiles must never share one build directory

A fourth instance of stale-selection trouble, found when `verify.sh` started
building MQTT and Zenoh in sequence.

**Symptom:** the Zenoh profile builds MQTT sources, or fails in the Zenoh
component's requirements with a cache that names
`Transports/mqtt-espidf` — even though the profile selects `zenoh-pico`.

**Cause:** both profiles defaulted to `$scratch/firmware`, so they shared one
`$proof_root/build`. The platform build only ran `set-target` when the cache
was missing or named another chip; MQTT and Zenoh target the same ESP32-C6, so
the second build skipped it and inherited the first profile's cached
`AXOLOTY_TRANSPORT_DIR`. The requirements pass then composed the wrong
transport's sources and component requirements.

**Rule:** the default proof workspace is per profile —
`<scratch>/firmware-<profile>` — resolved by the one helper every caller
shares, `Platforms/esp32c6-idf/tools/profile-build-env.sh`. An explicit
`EMBEDDED_PROOF_ROOT` or `EMBEDDED_BUILD_DIR` still wins, but a build
directory whose `CMakeCache.txt` selection names another profile's axes is
cleared before reuse, loudly. The platform build also verifies the selection
against `AXOLOTY_PROFILE_DIR/profile.json` before configuring, and exports the
selection plus passes it with `-D` on every `idf.py` invocation, so the
requirements pass of §5 always sees the current profile.

Rebuilding the profiles in the opposite order is the regression probe: if the
second build ever inherits the first profile's transport again, the eviction
message names both selections.
