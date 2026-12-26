// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Copy the build into a private directory and prove that `write_flash @flash_args`
// run there writes the image the build recorded. A record names the checksum from
// the provenance, so a replaced image or a changed flash_args would otherwise pass
// for bytes that never reached the board. The caller flashes the copy, so nothing
// that changes in the build directory after the check can reach the board either.
// flash.sh and the device runners share this.
//
// usage: verify-flash-image.mjs BUILD_DIR BUILD_PROVENANCE EMPTY_STAGE_DIR

import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

// What ESP-IDF writes for partitions.csv: each offset, and the file it gets.
const artifactName = "axoloty-swift.bin";
const layout = new Map([
  [0x0, "bootloader/bootloader.bin"],
  [0x8000, "partition_table/partition-table.bin"],
  [0x10000, artifactName],
]);
const options = new Set(["--flash_mode", "--flash_freq", "--flash_size"]);

/**
 * Copies flash_args, the images it may name and the provenance into `stageDir`,
 * checks the copy, and returns the provenance read from it. Throws when the flash
 * would not write that build. The caller owns and removes `stageDir`.
 */
export function stageFlashImage(buildDir, provenancePath, stageDir) {
  const copy = (source, name) => {
    fs.mkdirSync(path.dirname(path.join(stageDir, name)), { recursive: true });
    fs.copyFileSync(source, path.join(stageDir, name), fs.constants.COPYFILE_EXCL);
  };
  for (const name of layout.values()) copy(path.join(buildDir, name), name);
  copy(path.join(buildDir, "flash_args"), "flash_args");
  copy(provenancePath, "build-provenance.json");

  // Everything below reads the copy. Only the recorded path names the build.
  const provenance = JSON.parse(fs.readFileSync(path.join(stageDir, "build-provenance.json"), "utf8"));
  const actual = crypto.createHash("sha256").update(fs.readFileSync(path.join(stageDir, artifactName))).digest("hex");
  if (provenance.artifact?.path !== fs.realpathSync(path.join(buildDir, artifactName)) ||
      provenance.artifact?.sha256 !== actual || provenance.firmwareSha256 !== actual) {
    throw new Error("the built artifact changed after provenance was recorded");
  }

  const words = fs.readFileSync(path.join(stageDir, "flash_args"), "utf8").split(/\s+/).filter(Boolean);
  if (words.length % 2 !== 0) throw new Error("flash_args is not a list of pairs");
  const written = new Set();
  for (let index = 0; index < words.length; index += 2) {
    const [word, value] = [words[index], words[index + 1]];
    if (options.has(word)) continue;
    const offset = /^(0x[0-9a-f]+|[0-9]+)$/i.test(word) ? Number(word) : NaN;
    if (!layout.has(offset) || written.has(offset)) throw new Error(`flash_args has an unexpected entry: ${word}`);
    // ESP-IDF writes relative names. Any other path would leave the copy.
    if (value !== layout.get(offset)) {
      throw new Error(`flash_args does not write the built ${layout.get(offset)} at ${word}`);
    }
    written.add(offset);
  }
  if (written.size !== layout.size) throw new Error("flash_args does not write every part of the build");
  return provenance;
}

// A runner that Node reads from standard input imports this with "-" as argv[1].
const invoked = process.argv[1];
if (invoked && fs.existsSync(invoked) && fs.realpathSync(invoked) === fileURLToPath(import.meta.url)) {
  const [buildDir, provenancePath, stageDir] = process.argv.slice(2);
  if (!buildDir || !provenancePath || !stageDir) {
    console.error("usage: verify-flash-image.mjs BUILD_DIR BUILD_PROVENANCE EMPTY_STAGE_DIR");
    process.exit(64);
  }
  try {
    stageFlashImage(buildDir, provenancePath, stageDir);
  } catch (error) {
    console.error(`error: refusing to flash: ${error.message}`);
    process.exit(1);
  }
}
