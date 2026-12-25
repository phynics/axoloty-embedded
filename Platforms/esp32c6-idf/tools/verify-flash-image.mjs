// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Prove, before a board is flashed, that `write_flash @flash_args` writes the
// image the build recorded. A record names the checksum from the provenance, so
// a replaced image or a changed flash_args would otherwise pass for bytes that
// never reached the board. flash.sh and the device runners share this check.
//
// usage: verify-flash-image.mjs BUILD_DIR BUILD_PROVENANCE

import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

// What ESP-IDF writes for partitions.csv: each offset, and the file it gets.
const artifactName = "axoloty-swift.bin";
const layout = new Map([
  [0x0, "bootloader/bootloader.bin"],
  [0x8000, "partition_table/partition-table.bin"],
  [0x10000, artifactName],
]);
const options = new Set(["--flash_mode", "--flash_freq", "--flash_size"]);

/** Returns the build provenance; throws when the flash would not write that build. */
export function verifyFlashImage(buildDir, provenancePath) {
  const artifact = fs.realpathSync(path.join(buildDir, artifactName));
  const provenance = JSON.parse(fs.readFileSync(provenancePath, "utf8"));
  const actual = crypto.createHash("sha256").update(fs.readFileSync(artifact)).digest("hex");
  if (provenance.artifact?.path !== artifact || provenance.artifact?.sha256 !== actual ||
      provenance.firmwareSha256 !== actual) {
    throw new Error("the built artifact changed after provenance was recorded");
  }

  const words = fs.readFileSync(path.join(buildDir, "flash_args"), "utf8").split(/\s+/).filter(Boolean);
  if (words.length % 2 !== 0) throw new Error("flash_args is not a list of pairs");
  const written = new Set();
  for (let index = 0; index < words.length; index += 2) {
    const [word, value] = [words[index], words[index + 1]];
    if (options.has(word)) continue;
    const offset = /^(0x[0-9a-f]+|[0-9]+)$/i.test(word) ? Number(word) : NaN;
    if (!layout.has(offset) || written.has(offset)) throw new Error(`flash_args has an unexpected entry: ${word}`);
    const expected = fs.realpathSync(path.join(buildDir, layout.get(offset)));
    const named = path.resolve(buildDir, value);
    if (!fs.existsSync(named) || fs.realpathSync(named) !== expected) {
      throw new Error(`flash_args does not write the built ${layout.get(offset)} at ${word}`);
    }
    written.add(offset);
  }
  if (written.size !== layout.size) throw new Error("flash_args does not write every part of the build");
  return provenance;
}

if (process.argv[1] && import.meta.url === pathToFileURL(fs.realpathSync(process.argv[1])).href) {
  const [buildDir, provenancePath] = process.argv.slice(2);
  if (!buildDir || !provenancePath) {
    console.error("usage: verify-flash-image.mjs BUILD_DIR BUILD_PROVENANCE");
    process.exit(64);
  }
  try {
    verifyFlashImage(buildDir, provenancePath);
  } catch (error) {
    console.error(`error: refusing to flash: ${error.message}`);
    process.exit(1);
  }
}
