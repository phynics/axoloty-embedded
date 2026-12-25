// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// esptool invocations shared by the device runners. Each takes the esptool.py
// path explicitly; the runner resolves it from the ESP-IDF environment.

import path from "node:path";
import { execFileSync } from "node:child_process";
import { verifyFlashImage } from "../../Platforms/esp32c6-idf/tools/verify-flash-image.mjs";

// Flashes the image a profile build left in <proofRoot>/build and leaves the
// chip in its bootloader, so capture can start before the firmware runs. It
// refuses an image or a flash_args that is not the recorded build, and a size
// report, when one is given, of another image. Returns the provenance it checked:
// a record takes its checksum and revisions from there, not from a later read.
export function flashFirmware(esptool, device, proofRoot, sizeReport = null) {
  const provenance = verifyFlashImage(path.join(proofRoot, "build"), path.join(proofRoot, "working-evidence", "build-provenance.json"));
  if (sizeReport !== null && sizeReport.image?.sha256 !== provenance.artifact.sha256) {
    throw new Error("the size report describes another image");
  }
  execFileSync("python3", [
    esptool, "--chip", "esp32c6", "--port", device,
    "--before", "default_reset", "--after", "no_reset", "write_flash", "@flash_args",
  ], { cwd: path.join(proofRoot, "build"), stdio: "inherit" });
  return provenance;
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
