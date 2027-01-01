#!/usr/bin/env python3
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
"""Run the recovery trial of docs/sensor-trial.md on one ESP32-C6.

    trial.py run --cycles 1   --out NEW_DIRECTORY     the one-cycle pilot
    trial.py run --cycles 100 --out NEW_DIRECTORY     the 100-cycle series
    trial.py run --cycles 1 --fault wifi --out ...    one access point cut
    trial.py restore --out DIRECTORY                  after an interrupted run
    trial.py check [--fault wifi]                     name what is missing

`run` saves the board's flash, writes the probe image and the network settings,
runs the trial, and writes the saved flash back, also when the trial fails. It
compares a full readback with the saved flash before it deletes the copy. Run
it in the ESP-IDF environment (. $IDF_PATH/export.sh), after prepare.sh and
after the probe image is built. `check` and `--help` touch no board.

THE OUTPUT DIRECTORY IS PRIVATE. It holds the saved flash, which can contain
the board's earlier network settings, and the journal. Never commit it.

Operator values come from the environment, or from a settings file of
NAME=value lines (AXOLOTY_TRIAL_SETTINGS, default .axoloty/sensor-trial.env,
mode 0600). The environment wins. settings.example.env lists the names. No
value is an argument, and none is printed.

Exit status: 0 the declared claim passed and the flash is restored, 1 the trial
failed and the flash is restored, 64 bad usage or a missing value, 69 a tool is
absent, 70 THE FLASH IS NOT RESTORED (the saved copy is kept, see the message).
"""

import argparse
import hashlib
import ipaddress
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

RIG = Path(__file__).resolve().parent
ROOT = RIG.parents[3]
PLATFORM = ROOT / "Platforms" / "esp32c6-idf"
PROFILE = "esp32c6-sensor-node-zenoh"
NAMES = (
    "AXOLOTY_DEVICE_PORT", "AXOLOTY_TRIAL_BOARD_MAC", "AXOLOTY_WIFI_SSID", "AXOLOTY_WIFI_PASSWORD",
    "AXOLOTY_ZENOH_HOST", "AXOLOTY_ZENOH_PORT", "AXOLOTY_TRIAL_LISTEN_HOST", "AXOLOTY_TRIAL_AP_CONTROL",
    "AXOLOTY_TRIAL_ESPTOOL", "AXOLOTY_TRIAL_TOOLS", "AXOLOTY_TRIAL_IMAGE", "AXOLOTY_TRIAL_STOP_FILE",
)
# Only these reach the driver. The Wi-Fi values stay in this process.
DRIVER_NAMES = ("AXOLOTY_DEVICE_PORT", "AXOLOTY_ZENOH_PORT", "AXOLOTY_TRIAL_LISTEN_HOST",
                "AXOLOTY_TRIAL_AP_CONTROL", "AXOLOTY_TRIAL_ESPTOOL", "AXOLOTY_TRIAL_TOOLS",
                "AXOLOTY_TRIAL_STOP_FILE")


class Refusal(Exception):
    """A message for the operator. It never holds a value."""

    status = 64


class Missing(Refusal):
    status = 69


class NotRestored(Exception):
    """The board does not hold its saved flash."""


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def load_settings(environment=os.environ):
    """Returns the operator values: the settings file, then the environment."""
    scratch = Path(environment.get("AXOLOTY_SCRATCH") or ROOT / ".axoloty")
    path = environment.get("AXOLOTY_TRIAL_SETTINGS")
    path = Path(path) if path else scratch / "sensor-trial.env"
    values = {}
    if path.is_file():
        if path.stat().st_mode & 0o077:
            raise Refusal("the settings file is readable by others; run chmod 600 on it")
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            name, separator, value = line.partition("=")
            if not separator or name not in NAMES:
                raise Refusal("settings file line %d is not NAME=value with a known name" % number)
            values[name] = value
    elif environment.get("AXOLOTY_TRIAL_SETTINGS"):
        raise Refusal("AXOLOTY_TRIAL_SETTINGS names no file")
    for name in NAMES:
        if environment.get(name):
            values[name] = environment[name]
    # A placeholder of settings.example.env is a missing value.
    values = {name: value for name, value in values.items() if not re.fullmatch(r"<.*>", value)}
    values.setdefault("AXOLOTY_ZENOH_PORT", "7447")
    values.setdefault("AXOLOTY_TRIAL_TOOLS", str(scratch / "sensor-trial" / "tools.json"))
    values.setdefault("AXOLOTY_TRIAL_IMAGE", str(scratch / ("firmware-" + PROFILE) / "build"))
    if "AXOLOTY_TRIAL_ESPTOOL" not in values and environment.get("IDF_PATH"):
        values["AXOLOTY_TRIAL_ESPTOOL"] = str(
            Path(environment["IDF_PATH"]) / "components" / "esptool_py" / "esptool" / "esptool.py")
    host = values.get("AXOLOTY_ZENOH_HOST", "")
    if "AXOLOTY_TRIAL_LISTEN_HOST" not in values:
        try:
            ipaddress.ip_address(host)
            values["AXOLOTY_TRIAL_LISTEN_HOST"] = host
        except ValueError:
            pass
    return values


def missing_settings(values, fault):
    """Names the absent or malformed values. It never returns a value."""
    required = ["AXOLOTY_DEVICE_PORT", "AXOLOTY_TRIAL_BOARD_MAC", "AXOLOTY_WIFI_SSID",
                "AXOLOTY_WIFI_PASSWORD", "AXOLOTY_ZENOH_HOST", "AXOLOTY_TRIAL_LISTEN_HOST",
                "AXOLOTY_TRIAL_ESPTOOL"]
    if fault == "wifi":
        required.append("AXOLOTY_TRIAL_AP_CONTROL")
    problems = [name for name in required if not values.get(name)]
    mac = values.get("AXOLOTY_TRIAL_BOARD_MAC")
    if mac and not re.fullmatch(r"(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}", mac):
        problems.append("AXOLOTY_TRIAL_BOARD_MAC (six hexadecimal pairs with colons)")
    port = values.get("AXOLOTY_ZENOH_PORT", "")
    if not re.fullmatch(r"[0-9]{1,5}", port) or not 1 <= int(port) <= 65535:
        problems.append("AXOLOTY_ZENOH_PORT (1 to 65535)")
    listen = values.get("AXOLOTY_TRIAL_LISTEN_HOST")
    if listen:
        try:
            ipaddress.ip_address(listen)
        except ValueError:
            problems.append("AXOLOTY_TRIAL_LISTEN_HOST (a local address, not a name)")
    return problems


def layout(partitions=PLATFORM / "partitions.csv"):
    """Returns the NVS offset and size and the end of the last partition."""
    nvs, end = None, 0
    for line in partitions.read_text(encoding="utf-8").splitlines():
        fields = [field.strip() for field in line.split("#")[0].split(",")]
        if len(fields) < 5:
            continue
        offset, size = int(fields[3], 0), int(fields[4], 0)
        end = max(end, offset + size)
        if fields[1:3] == ["data", "nvs"]:
            nvs = (offset, size)
    if nvs is None or not end:
        raise Refusal("partitions.csv has no nvs partition")
    return nvs, end


def read_image(directory, lock=ROOT / "axoloty-core.lock.json"):
    """Checks the probe image build and returns its flash regions and sizes."""
    try:
        return _load_image(Path(directory), lock)
    except (OSError, KeyError, ValueError, TypeError) as error:
        # Neither CLI should print private build paths or raw metadata.
        raise Refusal("incomplete or malformed probe image build; rebuild the probe image") from error


def _load_image(directory, lock):
    cache = directory / "CMakeCache.txt"
    if not cache.is_file():
        raise Missing("no image build in AXOLOTY_TRIAL_IMAGE; build the probe image first")
    settings = cache.read_text(encoding="utf-8", errors="replace").splitlines()
    if "AXOLOTY_SENSOR_PROBES:BOOL=ON" not in settings:
        raise Refusal("the image is not a probe image; build it with AXOLOTY_SENSOR_PROBES=1")
    if "AXOLOTY_EXPERIMENTAL_PUBLISHING:STRING=off" not in settings:
        raise Refusal("the image was built with experimental publishing")
    report = json.loads((directory / "size.json").read_text(encoding="utf-8"))
    sections = ("enforcement", "image", "configuration", "metrics")
    if not isinstance(report, dict) or any(not isinstance(report.get(key), dict) for key in sections):
        raise Refusal("incomplete or malformed size.json; rebuild the probe image")
    regions = []
    for line in (directory / "flash_args").read_text(encoding="utf-8").splitlines()[1:]:
        offset, _, name = line.strip().partition(" ")
        if name:
            regions.append((int(offset, 0), (directory / name).read_bytes()))
    application = (directory / "axoloty-swift.bin").read_bytes()
    revision = json.loads(Path(lock).read_text(encoding="utf-8"))["core"]["revision"]
    if report.get("profile") != PROFILE or report.get("coreRevision") != revision:
        raise Refusal("the image is not %s at the locked Core revision" % PROFILE)
    if report.get("enforcement", {}).get("status") != "passed":
        raise Refusal("the image is over a build budget")
    if report.get("image", {}).get("sha256") != sha256(application):
        raise Refusal("size.json does not describe axoloty-swift.bin")
    # Settings compiled into an image would make it a private file.
    if report.get("configuration", {}).get("networkSettings") != "flash":
        raise Refusal("the image does not read its network settings from flash")
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(ROOT / "Tools" / "EmbeddedApplicationMacros"))
    from application_state_limit import AuditError, StateLimitError, parse_elf, recorded_stride
    metrics = report["metrics"]
    sizes = {"image": metrics["imageBytes"], "flashText": metrics["flashTextBytes"],
             "staticRAM": metrics["staticRamBytes"], "dramBSS": metrics["dramBssBytes"]}
    if any(type(value) is not int or value < 0 for value in sizes.values()):
        raise Refusal("invalid byte counts in size.json; rebuild the probe image")
    elf = (directory / "axoloty-swift.elf").read_bytes()
    try:
        sizes["application"] = recorded_stride(elf, parse_elf(elf))
    except (AuditError, StateLimitError) as error:
        raise Refusal("cannot read the probe image state size; rebuild the probe image") from error
    if sizes["image"] != len(application):
        raise Refusal("size.json does not describe axoloty-swift.bin")
    return {"regions": regions, "sizes": sizes, "sha256": sha256(application)}


class Board:
    """One identified ESP32-C6 and the saved copy of its flash."""

    def __init__(self, esptool, port, mac, work, span):
        self.esptool, self.port, self.mac, self.work, self.span = esptool, port, mac, Path(work), span
        self.backup = self.work / "original.bin"

    def tool(self, *arguments, timeout=240):
        command = [sys.executable, self.esptool, "--chip", "esp32c6", "--port", self.port, "--baud", "460800",
                   "--before", "default_reset", "--after", "no_reset", *map(str, arguments)]
        result = subprocess.run(command, timeout=timeout, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                stdin=subprocess.DEVNULL, check=False)
        text = result.stdout.decode(errors="replace")
        if result.returncode:
            raise RuntimeError("esptool %s failed (exit %d): %s" % (arguments[0], result.returncode, text[-500:]))
        return text

    def identify(self):
        """Refuses any board but the declared one, before every write."""
        text = self.tool("flash_id")
        # The C6 also prints an eight-byte MAC. Only a complete six-byte
        # MAC line can identify the board, never a prefix of the longer one.
        matches = re.findall(r"(?im)^(?:BASE )?MAC:[ \t]*((?:[0-9a-f]{2}:){5}[0-9a-f]{2})[ \t]*\r?$", text)
        if len(matches) != 1 or matches[0].lower() != self.mac.lower() or "ESP32-C6" not in text:
            raise Refusal("the connected board is not the ESP32-C6 that AXOLOTY_TRIAL_BOARD_MAC names")
        return {"chip": "ESP32-C6", "mac": matches[0].lower(), "span": self.span}

    def read(self, path):
        path.unlink(missing_ok=True)
        self.tool("read_flash", "0", hex(self.span), path)
        data = path.read_bytes()
        if len(data) != self.span:
            raise RuntimeError("short flash read")
        return data

    def save(self):
        if self.backup.exists():
            raise Refusal("a saved flash already exists; run `trial.py restore` first")
        identity = self.identify()
        partial = self.work / "original.partial"
        data = self.read(partial)
        record = {"board": identity, "sha256": sha256(data)}
        (self.work / "original.json").write_text(json.dumps(record) + "\n", encoding="utf-8")
        partial.rename(self.backup)
        return data

    def write(self, regions):
        arguments = []
        for offset, data in regions:
            if offset < 0 or offset + len(data) > self.span:
                raise Refusal("an image region lies outside the saved flash")
        with tempfile.TemporaryDirectory(dir=self.work) as directory:
            for index, (offset, data) in enumerate(regions):
                path = Path(directory) / ("region-%d.bin" % index)
                path.write_bytes(data)
                arguments += [hex(offset), path]
            self.identify()
            self.tool("write_flash", *arguments)

    def restore(self):
        """Writes the saved flash back. Deletes the copy only after a full match."""
        if not self.backup.is_file():
            raise NotRestored("no saved flash in %s" % self.work)
        try:
            original = self.backup.read_bytes()
            record = json.loads((self.work / "original.json").read_text(encoding="utf-8"))
            if not isinstance(record, dict) or len(original) != self.span or sha256(original) != record.get("sha256"):
                raise Refusal("the saved flash or its record is damaged")
            if self.identify() != record.get("board"):
                raise Refusal("the saved flash belongs to another board or flash span")
            self.tool("write_flash", "0", self.backup, timeout=600)
            readback = self.work / "readback.bin"
            try:
                same = self.read(readback) == original
            finally:
                readback.unlink(missing_ok=True)
        except (RuntimeError, Refusal, subprocess.TimeoutExpired, OSError, ValueError) as error:
            raise NotRestored("%s; the saved flash stays in %s" % (error, self.backup)) from error
        if not same:
            raise NotRestored("the readback differs; the saved flash stays in %s" % self.backup)
        (self.work / "restored").write_text("%d bytes identical to the saved flash\n" % self.span, encoding="utf-8")
        self.backup.unlink()

    def start(self):
        subprocess.run([sys.executable, self.esptool, "--chip", "esp32c6", "--port", self.port, "run"],
                       timeout=60, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)


def build_settings(values, directory, size):
    """Builds the NVS image with the platform tool. The values stay in its environment."""
    output = Path(directory) / "settings.bin"
    environment = dict(os.environ, **{name: values[name] for name in
                                       ("AXOLOTY_WIFI_SSID", "AXOLOTY_WIFI_PASSWORD", "AXOLOTY_ZENOH_HOST",
                                        "AXOLOTY_ZENOH_PORT")})
    result = subprocess.run([sys.executable, PLATFORM / "tools" / "network-settings.py", "build",
                             "--transport", "zenoh", "--output", output], env=environment,
                            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, check=False)
    if result.returncode or not output.is_file() or output.stat().st_size != size:
        raise Refusal("network-settings.py refused the settings (exit %d)" % result.returncode)
    return output.read_bytes()


def drive(values, cycles, fault, out, sizes_path):
    """Runs the Node driver and returns its exit status."""
    environment = {name: value for name, value in os.environ.items() if not name.startswith("AXOLOTY_")}
    environment.update({name: values[name] for name in DRIVER_NAMES if values.get(name)})
    environment["AXOLOTY_TRIAL_SIZES"] = str(sizes_path)
    seconds = max(650, 400 + (176 + (90 if fault == "wifi" else 0)) * cycles)
    process = subprocess.Popen(["node", RIG / "drive.mjs", "--cycles", str(cycles), "--fault", fault,
                                "--out", out], env=environment)
    try:
        return process.wait(timeout=seconds)
    except subprocess.TimeoutExpired:
        return 1
    finally:
        if process.poll() is None:
            # Allow an in-flight AP command and a cleanup attempt (30 s
            # each), then the driver closes its observers and router.
            process.terminate()
            try:
                process.wait(timeout=90 if fault == "wifi" else 30)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)


def interrupt(number, frame):
    raise KeyboardInterrupt(number)


def trial(board, regions, run):
    """Saves, writes, runs and always restores. Returns the status of `run`."""
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, interrupt)
    status, saved = 1, False
    try:
        board.save()
        saved = True
        board.write(regions)
        status = run()
    except KeyboardInterrupt:
        print("trial: interrupted; restoring the flash", file=sys.stderr)
    finally:
        for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(number, signal.SIG_IGN)
        if saved:
            board.restore()
            board.start()
    return status


def make_board(values, work):
    (_, _), span = layout()
    return Board(values["AXOLOTY_TRIAL_ESPTOOL"], values["AXOLOTY_DEVICE_PORT"],
                 values["AXOLOTY_TRIAL_BOARD_MAC"], work, span)


def require(values, fault):
    problems = missing_settings(values, fault)
    if problems:
        raise Refusal("missing or malformed operator values: " + ", ".join(problems))
    for name, what in (("AXOLOTY_TRIAL_ESPTOOL", "esptool.py"), ("AXOLOTY_TRIAL_TOOLS", "tools.json; run prepare.sh")):
        if not Path(values[name]).is_file():
            raise Missing("%s names no file (%s)" % (name, what))


def command_run(arguments):
    values = load_settings()
    require(values, arguments.fault)
    if not 1 <= arguments.cycles <= 100:
        raise Refusal("--cycles takes 1 to 100")
    image = read_image(arguments.image or values["AXOLOTY_TRIAL_IMAGE"])
    os.umask(0o077)
    out = Path(arguments.out)
    out.mkdir(mode=0o700)
    work = out / "board"
    work.mkdir(mode=0o700)
    sizes_path = out / "sizes.json"
    sizes_path.write_text(json.dumps(image["sizes"], indent=2) + "\n", encoding="utf-8")
    (out / "image.sha256").write_text(image["sha256"] + "\n", encoding="utf-8")
    (nvs_offset, nvs_size), _ = layout()
    with tempfile.TemporaryDirectory(dir=work) as directory:
        settings = build_settings(values, directory, nvs_size)
    regions = image["regions"] + [(nvs_offset, settings)]
    board = make_board(values, work)
    status = trial(board, regions, lambda: drive(values, arguments.cycles, arguments.fault, out / "trial", sizes_path))
    print("trial: flash restored and verified; status %d; results in %s" % (status, out / "trial"))
    return 0 if status == 0 else 1


def command_restore(arguments):
    values = load_settings()
    problems = [name for name in ("AXOLOTY_DEVICE_PORT", "AXOLOTY_TRIAL_BOARD_MAC", "AXOLOTY_TRIAL_ESPTOOL")
                if not values.get(name)]
    if problems:
        raise Refusal("missing operator values: " + ", ".join(problems))
    os.umask(0o077)
    board = make_board(values, Path(arguments.out) / "board")
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, signal.SIG_IGN)
    board.restore()
    board.start()
    print("trial: flash restored and verified")
    return 0


def command_check(arguments):
    values = load_settings()
    problems = missing_settings(values, arguments.fault)
    for name in ("AXOLOTY_TRIAL_ESPTOOL", "AXOLOTY_TRIAL_TOOLS"):
        if values.get(name) and not Path(values[name]).is_file():
            problems.append(name + " (names no file)")
    try:
        read_image(values["AXOLOTY_TRIAL_IMAGE"])
    except Refusal as error:
        problems.append("probe image: %s" % error)
    for problem in problems:
        print("missing:", problem)
    if not problems:
        print("trial: every operator value, tool and the probe image is present")
    return 64 if problems else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    run = commands.add_parser("run", help="save the flash, run the trial, restore the flash")
    run.add_argument("--cycles", type=int, required=True, help="1 for the pilot, 100 for the series")
    run.add_argument("--fault", choices=("router", "wifi"), default="router")
    run.add_argument("--out", required=True, help="a new private directory")
    run.add_argument("--image", help="the probe image build directory")
    restore = commands.add_parser("restore", help="write the saved flash back after an interrupted run")
    restore.add_argument("--out", required=True, help="the output directory of the interrupted run")
    check = commands.add_parser("check", help="name the missing operator values and tools; touches no board")
    check.add_argument("--fault", choices=("router", "wifi"), default="router")
    arguments = parser.parse_args()
    try:
        return {"run": command_run, "restore": command_restore, "check": command_check}[arguments.command](arguments)
    except Refusal as refusal:
        print("trial: %s" % refusal, file=sys.stderr)
        return refusal.status
    except (RuntimeError, OSError, subprocess.TimeoutExpired) as failure:
        print("trial: %s" % failure, file=sys.stderr)
        return 1
    except NotRestored as failure:
        print("trial: THE FLASH IS NOT RESTORED: %s\n       Keep the output directory and run: trial.py restore --out <it>"
              % failure, file=sys.stderr)
        return 70


if __name__ == "__main__":
    sys.exit(main())
