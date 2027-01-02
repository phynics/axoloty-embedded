// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// A device record names the checksum the build recorded, so nothing else may
// reach the board. This runs both real flash steps, the runners' flashFirmware
// and flash.sh with its GO proof, against a build directory that changed after the
// build, and against one that changes while esptool starts. A stand-in for esptool
// keeps the bytes it was told to write. No board or toolchain is used.

import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync, spawn, spawnSync } from "node:child_process";
import { flashFirmware } from "./esptool-tools.mjs";
import { writePassedDeviceEvidence } from "./write-device-evidence.mjs";

const repoRoot = path.resolve(import.meta.dirname, "../..");
const tools = "Platforms/esp32c6-idf/tools";
const work = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-flash-image.")));
const root = path.join(work, "root");
const build = path.join(root, "build");
const evidence = path.join(root, "working-evidence");
const provenancePath = path.join(evidence, "build-provenance.json");
const flashedImage = path.join(work, "flashed.bin");
const flashedCall = path.join(work, "flashed.txt");
const flashedMode = path.join(work, "flashed-mode.txt");
const temporary = path.join(work, "tmp");
const flashArgs = [
  "--flash_mode dio --flash_freq 80m --flash_size 2MB",
  "0x0 bootloader/bootloader.bin",
  "0x10000 axoloty-swift.bin",
  "0x8000 partition_table/partition-table.bin", "",
].join("\n");
const sha256 = bytes => crypto.createHash("sha256").update(bytes).digest("hex");
const image = Buffer.from("the built image");
const size = { image: { sha256: sha256(image) } };
const revision = "a".repeat(40);
const provenanceOf = bytes => JSON.stringify({
  status: "passed",
  core: { sha: "b".repeat(40) },
  firmware: { revision },
  artifact: { path: path.join(build, "axoloty-swift.bin"), sha256: sha256(bytes) },
  firmwareSha256: sha256(bytes),
});
const script = (file, text) => {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, text, { mode: 0o755 });
};

/** Leaves the state of a finished build, and no trace of a flash. */
function writeBuild() {
  for (const left of [root, temporary, flashedImage, flashedCall, flashedMode]) fs.rmSync(left, { recursive: true, force: true });
  for (const directory of ["bootloader", "partition_table"]) fs.mkdirSync(path.join(build, directory), { recursive: true });
  fs.mkdirSync(evidence, { recursive: true });
  fs.mkdirSync(temporary);
  fs.writeFileSync(path.join(build, "bootloader/bootloader.bin"), "bootloader");
  fs.writeFileSync(path.join(build, "partition_table/partition-table.bin"), "partitions");
  fs.writeFileSync(path.join(build, "axoloty-swift.bin"), image);
  fs.writeFileSync(path.join(build, "flash_args"), flashArgs);
  fs.writeFileSync(path.join(evidence, "preparation.json"), "{}");
  fs.writeFileSync(provenancePath, provenanceOf(image));
}

// esptool.py: note the call, let the case change the build, then read flash_args
// and the application the way the real tool does, after it has started.
script(path.join(work, "bin/python3"), `#!/bin/sh
printf '%s\\n' "$*" >>'${flashedCall}'
ls -ld . | cut -c1-10 >'${flashedMode}'
if [ -n "\${ON_FLASH:-}" ]; then "$ON_FLASH" || exit $?; fi
while read -r offset file; do
    if [ "$offset" = 0x10000 ]; then cp "$file" '${flashedImage}'; fi
done <flash_args
`);
script(path.join(work, "bin/esptool.py"), "#!/bin/sh\nprintf 'Chip is ESP32-C6\\nMAC: 00:00:00:00:00:01\\n'\n");
script(path.join(work, "bin/script"), "#!/bin/sh\necho '{\"caseId\":\"completion\"}'\n");
script(path.join(work, "idf/export.sh"), "");
const swapped = Buffer.from("an image swapped in after the check");
const swap = path.join(work, "swap.sh");
fs.writeFileSync(path.join(work, "swapped.bin"), swapped);
fs.writeFileSync(path.join(work, "swapped-provenance.json"), provenanceOf(swapped));
script(swap, `#!/bin/sh
set -e
cp '${work}/swapped.bin' '${build}/axoloty-swift.bin'
cp '${work}/swapped.bin' '${build}/other.bin'
printf '0x10000 other.bin\\n' >'${build}/flash_args'
cp '${work}/swapped-provenance.json' '${provenancePath}'
`);
// Holds the flash until the test lets it go on, or gives up after ten seconds.
const started = path.join(work, "started");
const release = path.join(work, "release");
const holdFlash = path.join(work, "hold.sh");
script(holdFlash, `#!/bin/sh
: >'${started}'
tries=0
until [ -e '${release}' ]; do
    tries=$((tries + 1))
    [ "$tries" -lt 100 ] || exit 1
    sleep 0.1
done
`);
const failFlash = path.join(work, "fail.sh");
script(failFlash, "#!/bin/sh\nexit 7\n");
process.env.PATH = `${path.join(work, "bin")}:${process.env.PATH}`;
process.env.TMPDIR = temporary;

// flash.sh runs from a copy of its directory. Only the smoke validator, which
// would need a board's serial log, is replaced.
const harness = path.join(work, "repo");
fs.cpSync(path.join(repoRoot, tools), path.join(harness, tools), { recursive: true });
execFileSync("git", ["init", "-q", harness]);
fs.writeFileSync(path.join(harness, tools, "validate-smoke.mjs"), `import fs from "node:fs";
fs.writeFileSync(process.argv[3], JSON.stringify({ runId: "embedded-swift-smoke-v2", validation: { passed: true } }));
`);
const flashScriptEnvironment = Object.fromEntries(Object.entries(process.env)
  .filter(([name]) => !/^(AXOLOTY|EMBEDDED)_/.test(name)));
const runFlashScript = (onFlash = "", device = "/dev/null", workspace = { EMBEDDED_PROOF_ROOT: root }) => spawnSync(path.join(harness, tools, "flash.sh"), [], {
  encoding: "utf8",
  env: {
    ...flashScriptEnvironment, ON_FLASH: onFlash, IDF_PATH: path.join(work, "idf"), ...workspace,
    AXOLOTY_DEVICE_PORT: device, AXOLOTY_CORPUS_MANIFEST: path.join(evidence, "preparation.json"),
  },
});
const flash = report => flashFirmware("esptool.py", "/dev/none", root, report);
/** Polls until `condition` holds, for at most ten seconds. */
async function waitFor(condition, message) {
  for (let tries = 0; !condition(); tries += 1) {
    assert.ok(tries < 200, message);
    await new Promise(resolve => setTimeout(resolve, 50));
  }
}
const goProof = path.join(evidence, "go-proof.json");

/** Fails unless the board got nothing and no private copy was left behind. */
function assertNothingFlashed(name) {
  assert.equal(fs.existsSync(flashedCall), false, `${name} reached the board`);
  assert.deepEqual(fs.readdirSync(temporary), [], `${name} left a private copy`);
}

try {
  writeBuild();
  assert.throws(() => flashFirmware("esptool.py", "/dev/none", root, size,
    staged => staged.firmware.revision === "c".repeat(40)), /staged build/);
  assertNothingFlashed("mismatched release revision");

  // An unchanged build, and one that is replaced once esptool has started. The
  // bytes on the board, and every record of them, are the recorded build's.
  for (const [name, onFlash] of [["an unchanged build", ""], ["a build replaced during the flash", swap]]) {
    writeBuild();
    process.env.ON_FLASH = onFlash;
    const provenance = flash(size);
    assert.match(fs.readFileSync(flashedCall, "utf8"), /^esptool\.py .*write_flash @flash_args\n$/);
    assert.equal(sha256(fs.readFileSync(flashedImage)), sha256(image), `${name}: other bytes were flashed`);
    assert.equal(fs.readFileSync(flashedMode, "utf8"), "drwx------\n", `${name}: the copy is not private`);
    assert.equal(provenance.artifact.sha256, sha256(image), `${name}: the flash step returned another build`);
    assert.deepEqual(fs.readdirSync(temporary), [], `${name}: the private copy was left behind`);
    if (onFlash) assert.equal(sha256(fs.readFileSync(path.join(build, "axoloty-swift.bin"))), sha256(swapped), "the build was not replaced");

    const devicePath = path.join(work, "device.json");
    const output = path.join(work, "record.json");
    fs.writeFileSync(devicePath, JSON.stringify({ device: "/dev/none" }));
    writePassedDeviceEvidence({
      provenance, devicePath, validation: { passed: true, counts: { passed: 1 } },
      profile: "profile", check: "check", cases: "cases", output,
    });
    assert.equal(JSON.parse(fs.readFileSync(output, "utf8")).firmwareSHA256, sha256(fs.readFileSync(flashedImage)),
      `${name}: the device record names bytes that were not flashed`);

    writeBuild();
    const result = runFlashScript(onFlash);
    assert.equal(result.status, 0, `${name}: flash.sh failed: ${result.stderr}`);
    assert.equal(fs.readFileSync(flashedMode, "utf8"), "drwx------\n", `${name}: the copy of flash.sh is not private`);
    const bytes = sha256(fs.readFileSync(flashedImage));
    assert.equal(bytes, sha256(image), `${name}: flash.sh flashed other bytes`);
    assert.equal(JSON.parse(fs.readFileSync(goProof, "utf8")).firmwareSha256, bytes, `${name}: the GO proof names other bytes`);
    assert.equal(JSON.parse(fs.readFileSync(path.join(evidence, "flashed-provenance.json"), "utf8")).artifact.sha256, bytes);
    assert.deepEqual(fs.readdirSync(temporary), [], `${name}: flash.sh left the private copy behind`);
  }

  writeBuild();
  process.env.ON_FLASH = failFlash;
  assert.throws(() => flash(size), error => error.status === 7, "a runner does not get esptool's exit status");
  assert.deepEqual(fs.readdirSync(temporary), [], "a failed flash left the private copy behind");
  writeBuild();
  assert.equal(runFlashScript(failFlash).status, 1);
  assert.equal(fs.existsSync(goProof), false, "a failed flash has a GO proof");
  assert.deepEqual(fs.readdirSync(temporary), [], "a failed flash.sh left the private copy behind");
  process.env.ON_FLASH = "";

  // A signal ends a runner at once, as before, and the private copy still goes:
  // when only the runner gets it, and when its whole process group does.
  for (const [signal, group] of [["SIGTERM", false], ["SIGTERM", true], ["SIGINT", true]]) {
    writeBuild();
    for (const left of [started, release]) fs.rmSync(left, { force: true });
    // Node reads the runner from standard input, as in run-agent-test.sh.
    const runner = spawn(process.execPath, ["--input-type=module", "-", root],
      { detached: true, stdio: ["pipe", "ignore", "inherit"], env: { ...process.env, ON_FLASH: holdFlash } });
    runner.stdin.end(`const { flashFirmware } = await import(${JSON.stringify(path.join(import.meta.dirname, "esptool-tools.mjs"))});
flashFirmware("esptool.py", "/dev/none", process.argv[2]);
`);
    const ended = new Promise(resolve => runner.once("exit", (code, by) => resolve(by)));
    const name = `${signal} to ${group ? "the process group" : "the runner"}`;
    await waitFor(() => fs.existsSync(started), `${name}: the flash did not start`);
    assert.equal(fs.readdirSync(temporary).length, 1, `${name}: there is no private copy to remove`);
    process.kill(group ? -runner.pid : runner.pid, signal);
    assert.equal(await ended, signal, `${name}: the runner did not end by the signal`);
    fs.writeFileSync(release, "");
    await waitFor(() => fs.readdirSync(temporary).length === 0, `${name}: the private copy was left behind`);
  }

  // A flash that is refused early leaves nothing of the flash before it: a caller
  // would record that one's result and checksum for a run that never happened.
  for (const [device, status] of [[path.join(work, "no-such-device"), 1], ["", 64]]) {
    writeBuild();
    assert.equal(runFlashScript().status, 0);
    const records = ["flashed-provenance.json", "swift-smoke-result.json", "device-manifest.json", "go-proof.json"];
    for (const name of records) assert.ok(fs.existsSync(path.join(evidence, name)), `the first flash wrote no ${name}`);
    assert.equal(runFlashScript("", device).status, status);
    for (const name of records) {
      assert.equal(fs.existsSync(path.join(evidence, name)), false, `a refused flash kept ${name} of the previous one`);
    }
  }

  // The shared default workspace can hold any profile's records. A run that names no
  // profile, also through a directory whose name is not one, must not touch them. A
  // named workspace is cleaned, whatever its path holds.
  const old = ["flashed-provenance.json", "swift-smoke-result.json", "go-proof.json"];
  const seed = workspace => {
    fs.mkdirSync(path.join(workspace, "working-evidence"), { recursive: true });
    for (const name of old) fs.writeFileSync(path.join(workspace, "working-evidence", name), "old");
  };
  const left = workspace => old.filter(name => fs.existsSync(path.join(workspace, "working-evidence", name)));
  const scratch = path.join(work, "scratch");
  const shared = path.join(scratch, "firmware");
  for (const profile of ["", ".", "Profiles/esp32c6-mqtt/.", "/", "-"]) {
    seed(shared);
    const result = runFlashScript("", "/dev/null", { AXOLOTY_SCRATCH: scratch, AXOLOTY_PROFILE_DIR: profile });
    assert.equal(result.status, 64, `profile "${profile}": the shared workspace was accepted`);
    assert.match(result.stderr, /shared default proof workspace/);
    assert.deepEqual(left(shared), old, `profile "${profile}": records in the shared workspace were removed`);
  }
  const noDevice = path.join(work, "no-such-device");
  const spaced = path.join(work, "a work space");
  seed(spaced);
  assert.equal(runFlashScript("", noDevice, { EMBEDDED_PROOF_ROOT: spaced }).status, 1);
  assert.deepEqual(left(spaced), [], "a workspace path with a space was not cleaned");
  const ofProfile = path.join(scratch, "firmware-esp32c6-mqtt");
  seed(ofProfile);
  assert.equal(runFlashScript("", noDevice, { AXOLOTY_SCRATCH: scratch, AXOLOTY_PROFILE_DIR: "Profiles/esp32c6-mqtt" }).status, 1);
  assert.deepEqual(left(ofProfile), [], "the workspace of a named profile was not cleaned");

  const setArgs = text => () => fs.writeFileSync(path.join(build, "flash_args"), text);
  const writeOther = () => fs.writeFileSync(path.join(build, "other.bin"), "another image");
  const cases = [
    ["a replaced image", () => fs.writeFileSync(path.join(build, "axoloty-swift.bin"), "another image"), /changed after provenance/],
    ["flash_args that name another image", () => {
      writeOther();
      setArgs(flashArgs.replace("axoloty-swift.bin", "other.bin"))();
    }, /does not write the built axoloty-swift\.bin at 0x10000/],
    ["flash_args that name the image outside the checked copy", () => {
      setArgs(flashArgs.replace("axoloty-swift.bin", path.join(build, "axoloty-swift.bin")))();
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
    assertNothingFlashed(name);
    const result = runFlashScript();
    assert.equal(result.status, 1, `${name}: flash.sh accepted it`);
    assert.match(result.stderr, reason);
    assertNothingFlashed(`${name} (flash.sh)`);
    assert.equal(fs.existsSync(goProof), false, `${name}: flash.sh wrote a GO proof`);
  }

  writeBuild();
  assert.throws(() => flash({ image: { sha256: sha256("another image") } }), /size report/);
  assertNothingFlashed("the size report of another image");
  writeBuild();
  fs.rmSync(provenancePath);
  assert.throws(() => flash(size), /ENOENT/);
  assertNothingFlashed("a build without provenance");
  console.log("flash-image: all cases passed");
} finally {
  fs.rmSync(work, { recursive: true, force: true });
}
