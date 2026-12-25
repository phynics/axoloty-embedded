// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// A device record names the checksum the build recorded, so nothing else may
// reach the board. This runs the runners' real flash step against a build
// directory in which the image or flash_args changed after the build, with a
// stand-in for esptool that only notes that it was started. No board is used.

import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { flashFirmware } from "./esptool-tools.mjs";

const work = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-flash-image.")));
const root = path.join(work, "root");
const build = path.join(root, "build");
const provenancePath = path.join(root, "working-evidence", "build-provenance.json");
const flashed = path.join(work, "flashed");
const verifier = path.resolve(import.meta.dirname, "../../Platforms/esp32c6-idf/tools/verify-flash-image.mjs");
const flashArgs = [
  "--flash_mode dio --flash_freq 80m --flash_size 2MB",
  "0x0 bootloader/bootloader.bin",
  "0x10000 axoloty-swift.bin",
  "0x8000 partition_table/partition-table.bin", "",
].join("\n");
const sha256 = bytes => crypto.createHash("sha256").update(bytes).digest("hex");
const image = Buffer.from("the built image");
const size = { image: { sha256: sha256(image) } };

fs.mkdirSync(path.join(work, "bin"));
fs.writeFileSync(path.join(work, "bin", "python3"), `#!/bin/sh\nprintf '%s\\n' "$*" >> '${flashed}'\n`, { mode: 0o755 });
process.env.PATH = `${path.join(work, "bin")}:${process.env.PATH}`;

/** Leaves the state of a finished build, and no trace of a flash. */
function writeBuild() {
  fs.rmSync(root, { recursive: true, force: true });
  fs.rmSync(flashed, { force: true });
  for (const directory of ["bootloader", "partition_table"]) fs.mkdirSync(path.join(build, directory), { recursive: true });
  fs.mkdirSync(path.dirname(provenancePath), { recursive: true });
  fs.writeFileSync(path.join(build, "bootloader/bootloader.bin"), "bootloader");
  fs.writeFileSync(path.join(build, "partition_table/partition-table.bin"), "partitions");
  fs.writeFileSync(path.join(build, "axoloty-swift.bin"), image);
  fs.writeFileSync(path.join(build, "flash_args"), flashArgs);
  fs.writeFileSync(provenancePath, JSON.stringify({
    artifact: { path: path.join(build, "axoloty-swift.bin"), sha256: sha256(image) }, firmwareSha256: sha256(image),
  }));
}
const flash = report => flashFirmware("esptool.py", "/dev/none", root, report);
const runVerifier = () => spawnSync(process.execPath, [verifier, build, provenancePath], { encoding: "utf8" });

try {
  writeBuild();
  assert.equal(flash(size).artifact.sha256, sha256(image), "the flash step returns the provenance it checked");
  assert.match(fs.readFileSync(flashed, "utf8"), /^esptool\.py .*write_flash @flash_args\n$/);
  assert.equal(runVerifier().status, 0);

  const setArgs = text => () => fs.writeFileSync(path.join(build, "flash_args"), text);
  const writeOther = () => fs.writeFileSync(path.join(build, "other.bin"), "another image");
  const cases = [
    ["a replaced image", () => fs.writeFileSync(path.join(build, "axoloty-swift.bin"), "another image"), /changed after provenance/],
    ["flash_args that name another image", () => {
      writeOther();
      setArgs(flashArgs.replace("axoloty-swift.bin", "other.bin"))();
    }, /does not write the built axoloty-swift\.bin at 0x10000/],
    ["flash_args that name another image beside the built one", () => {
      writeOther();
      setArgs(flashArgs.replace("0x10000 axoloty-swift.bin", "0x10000 other.bin\n0x180000 axoloty-swift.bin"))();
    }, /does not write the built axoloty-swift\.bin at 0x10000/],
    ["flash_args that write the application twice", () => {
      writeOther();
      setArgs(`${flashArgs}65536 other.bin\n`)();
    }, /unexpected entry: 65536/],
    ["flash_args that also write the network settings", () => {
      writeOther();
      setArgs(`${flashArgs}0x9000 other.bin\n`)();
    }, /unexpected entry: 0x9000/],
    ["flash_args without the application", setArgs(flashArgs.replace("0x10000 axoloty-swift.bin\n", "")), /every part/],
    ["flash_args that read another argument file", setArgs(`${flashArgs}@more_args\n`), /not a list of pairs/],
  ];
  for (const [name, change, reason] of cases) {
    writeBuild();
    change();
    assert.throws(() => flash(size), reason, name);
    assert.equal(fs.existsSync(flashed), false, `${name} reached the board`);
    const result = runVerifier();
    assert.equal(result.status, 1, `${name}: the command flash.sh runs accepted it`);
    assert.match(result.stderr, reason);
  }

  writeBuild();
  assert.throws(() => flash({ image: { sha256: sha256("another image") } }), /size report/);
  assert.equal(fs.existsSync(flashed), false, "the size report of another image reached the board");
  writeBuild();
  fs.rmSync(provenancePath);
  assert.throws(() => flash(size), /ENOENT/);
  assert.equal(fs.existsSync(flashed), false, "a build without provenance reached the board");
  console.log("flash-image: all cases passed");
} finally {
  fs.rmSync(work, { recursive: true, force: true });
}
