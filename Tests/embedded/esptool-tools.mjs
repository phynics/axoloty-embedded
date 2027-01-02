// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// esptool invocations shared by the device runners. Each takes the esptool.py
// path explicitly; the runner resolves it from the ESP-IDF environment.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { stageFlashImage } from "../../Platforms/esp32c6-idf/tools/verify-flash-image.mjs";

// Runs a command in the private copy "$1" and removes the copy when the command
// ends. A signal ends Node without its `finally`, so this shell cleans up even then,
// and Node needs no handler: it still dies of the signal at once. Only SIGKILL, or a
// signal in the moment before this shell starts, leaves the copy behind.
const runInStage = `stage=$1
shift
trap 'rm -rf "$stage"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
cd "$stage" || exit 1
"$@"
exit $?`;

// Flashes the image a profile build left in <proofRoot>/build and leaves the
// chip in its bootloader, so capture can start before the firmware runs. It
// flashes a private copy that it checked first, and refuses an image or a
// flash_args that is not the recorded build, and a size report, when one is
// given, of another image. Returns the provenance of the copy: a record takes its
// checksum and revisions from there, never from a later read of the build.
// A caller can require a match against the staged provenance before any write.
export function flashFirmware(esptool, device, proofRoot, sizeReport = null, matchesBuild = null) {
  const stage = fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-flash."));
  try {
    const provenance = stageFlashImage(path.join(proofRoot, "build"), path.join(proofRoot, "working-evidence", "build-provenance.json"), stage);
    if (sizeReport !== null && sizeReport.image?.sha256 !== provenance.artifact.sha256) {
      throw new Error("the size report describes another image");
    }
    if (matchesBuild !== null && matchesBuild(provenance) !== true) {
      throw new Error("refusing to flash: the staged build does not match the required provenance");
    }
    execFileSync("sh", ["-c", runInStage, "sh", stage, "python3",
      esptool, "--chip", "esp32c6", "--port", device,
      "--before", "default_reset", "--after", "no_reset", "write_flash", "@flash_args",
    ], { stdio: "inherit" });
    return provenance;
  } finally {
    fs.rmSync(stage, { recursive: true, force: true });
  }
}

// Replaces the board's NVS partition with the network settings in this process's
// environment and leaves the chip in its bootloader. The settings are not part of
// the image, so the flashed file stays the release file. The tool gets the values
// from the environment only; the command line names none.
export function writeNetworkSettings(device, transport) {
  const names = { "zenoh-pico": "zenoh", "mqtt-espidf": "mqtt" };
  if (!Object.hasOwn(names, transport)) throw new Error(`no network settings for transport ${transport}`);
  execFileSync("python3", [
    path.resolve(import.meta.dirname, "../../Platforms/esp32c6-idf/tools/network-settings.py"),
    "write", "--transport", names[transport], "--port", device,
    "--before", "default_reset", "--after", "no_reset",
  ], { stdio: ["ignore", "inherit", "inherit"] });
}

// Starts the flashed firmware.
export function runFirmware(esptool, device) {
  execFileSync("python3", [esptool, "--chip", "esp32c6", "--port", device, "run"], { stdio: "inherit" });
}
