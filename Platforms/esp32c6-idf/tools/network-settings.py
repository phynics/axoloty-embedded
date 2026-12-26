#!/usr/bin/env python3
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
#
# Build the network settings of a sensor node and write them to its flash, with
# ESP-IDF's own nvs_partition_gen.py and esptool.py.
#
#   network-settings.py write --transport zenoh|mqtt --port <device>
#   network-settings.py build --transport zenoh|mqtt --output <file.bin>
#
# Run it in the ESP-IDF environment (. $IDF_PATH/export.sh).
#
# THE SETTINGS REPLACE THE WHOLE NVS PARTITION: earlier settings, and the data the
# Wi-Fi driver keeps there, are gone. The firmware and the partition table are not
# touched. The password is plain text in the partition and in a file from `build`.
#
# The values come from the environment, and a terminal is asked for a missing one:
#
#   AXOLOTY_WIFI_SSID, AXOLOTY_WIFI_PASSWORD
#   AXOLOTY_ZENOH_HOST, AXOLOTY_ZENOH_PORT (7447)   for --transport zenoh
#   AXOLOTY_MQTT_HOST,  AXOLOTY_MQTT_PORT  (1883)   for --transport mqtt
#
# No value is accepted as an argument or printed: both would leave it in the
# shell history, the process list or a log.
#
# Exit status: 0 done, 1 an ESP-IDF tool failed, 64 bad usage or a bad value,
#              69 ESP-IDF is absent.

import argparse
import csv
import getpass
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

# The layout main/network_settings.h describes. Change both together.
NAMESPACE = "axoloty_net"
SCHEMA = 1
DEFAULT_PORT = {"zenoh": "7447", "mqtt": "1883"}
PLATFORM = Path(__file__).resolve().parent.parent
REPOSITORY = PLATFORM.parent.parent


class SettingsError(Exception):
    """A message for the operator. It never holds a value."""


def nvs_partition(partitions=PLATFORM / "partitions.csv"):
    """Returns the offset and the size of the NVS partition."""
    for line in partitions.read_text(encoding="utf-8").splitlines():
        fields = [field.strip() for field in line.split("#")[0].split(",")]
        if len(fields) >= 5 and fields[1:3] == ["data", "nvs"]:
            return int(fields[3], 0), int(fields[4], 0)
    raise SettingsError("partitions.csv has no nvs partition")


def check_text(name, value, minimum, maximum):
    size = len(value.encode("utf-8", "surrogateescape"))
    if not minimum <= size <= maximum:
        raise SettingsError("%s must have %d to %d bytes, found %d" % (name, minimum, maximum, size))
    # nvs_partition_gen.py reads its input as UTF-8 lines.
    if any(ord(character) < 0x20 or 0x7F <= ord(character) <= 0x9F or 0xD800 <= ord(character) <= 0xDFFF
           for character in value):
        raise SettingsError("%s holds a control character or is not UTF-8" % name)


def rows(ssid, password, host, port):
    """Checks the values and returns the nvs_partition_gen.py rows."""
    check_text("the SSID", ssid, 1, 32)
    check_text("the Wi-Fi password", password, 8, 63)
    check_text("the host", host, 1, 63)
    if not re.fullmatch(r"[A-Za-z0-9._:\[\]-]+", host):
        raise SettingsError("the host must be a name or an address")
    if not re.fullmatch(r"[0-9]{1,5}", port) or not 1 <= int(port) <= 65535:
        raise SettingsError("the port must be a number from 1 to 65535")
    return [
        ("key", "type", "encoding", "value"),
        (NAMESPACE, "namespace", "", ""),
        ("schema", "data", "u8", str(SCHEMA)),
        ("ssid", "data", "string", ssid),
        ("password", "data", "string", password),
        ("host", "data", "string", host),
        ("port", "data", "u16", str(int(port))),
    ]


def read_values(transport):
    """Takes the values from the environment, or asks for them on a terminal."""
    def value(name, prompt, secret=False):
        found = os.environ.get(name)
        if found:
            return found
        if not sys.stdin.isatty():
            raise SettingsError("%s is not set, and there is no terminal to ask on" % name)
        return getpass.getpass(prompt + ": ") if secret else input(prompt + ": ")

    prefix = "AXOLOTY_%s_" % transport.upper()
    return (value("AXOLOTY_WIFI_SSID", "Wi-Fi network (SSID)"),
            value("AXOLOTY_WIFI_PASSWORD", "Wi-Fi password", secret=True),
            value(prefix + "HOST", "Router or broker host"),
            os.environ.get(prefix + "PORT") or DEFAULT_PORT[transport])


def idf_tool(relative):
    path = Path(os.environ.get("IDF_PATH", "/opt/esp/idf")) / "components" / relative
    if not path.is_file():
        print("network-settings: ESP-IDF is absent: %s" % path, file=sys.stderr)
        raise SystemExit(69)
    return str(path)


def build_image(settings_rows, directory, size):
    """Writes the NVS image into the private `directory` and returns its path."""
    source, image = directory / "settings.csv", directory / "settings.bin"
    with open(source, "w", encoding="utf-8", newline="") as handle:
        csv.writer(handle, lineterminator="\n").writerows(settings_rows)
    # Its output is dropped: a message about a bad row could quote the row.
    result = subprocess.run(
        [sys.executable, idf_tool("nvs_flash/nvs_partition_generator/nvs_partition_gen.py"),
         "generate", str(source), str(image), hex(size)],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    source.unlink()
    if result.returncode != 0 or not image.is_file() or image.stat().st_size != size:
        raise RuntimeError("nvs_partition_gen.py failed (exit %d); is the ESP-IDF environment loaded?" % result.returncode)
    return image


def main():
    parser = argparse.ArgumentParser(description="Build or write the network settings of a sensor node. "
                                     "Values come from the environment or a prompt, never from arguments.")
    commands = parser.add_subparsers(dest="command", required=True)
    write = commands.add_parser("write", help="replace the NVS partition of a connected board")
    write.add_argument("--port", required=True, help="serial device; it is never guessed")
    write.add_argument("--before", default="default_reset", help="esptool --before")
    write.add_argument("--after", default="hard_reset", help="esptool --after")
    build = commands.add_parser("build", help="write the partition image to a private file")
    build.add_argument("--output", required=True, type=Path)
    for command in (write, build):
        command.add_argument("--transport", required=True, choices=sorted(DEFAULT_PORT))
    arguments = parser.parse_args()

    # Turn the usual stop signals into an exit, so the private files are removed.
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, lambda received, frame: sys.exit(128 + received))
    os.umask(0o077)
    try:
        if arguments.command == "build":
            output = arguments.output.resolve()
            if output.is_relative_to(REPOSITORY):
                raise SettingsError("the output holds the password in plain text; choose a path outside the repository")
            if output.exists():
                raise SettingsError("the output file exists already")
        offset, size = nvs_partition()
        settings_rows = rows(*read_values(arguments.transport))
        with tempfile.TemporaryDirectory(prefix="axoloty-settings.") as directory:
            image = build_image(settings_rows, Path(directory), size)
            if arguments.command == "build":
                shutil.copyfile(image, output)
                print("network-settings: wrote %s (offset %#x). It holds the password in plain text; delete it after use."
                      % (output, offset))
                return 0
            print("network-settings: replacing the NVS partition (%#x, %d bytes) on %s" % (offset, size, arguments.port),
                  flush=True)
            subprocess.run([sys.executable, idf_tool("esptool_py/esptool/esptool.py"), "--chip", "esp32c6",
                            "--port", arguments.port, "--before", arguments.before, "--after", arguments.after,
                            "write_flash", hex(offset), str(image)], check=True)
            print("network-settings: settings written")
            return 0
    except SettingsError as error:
        print("network-settings: %s" % error, file=sys.stderr)
        return 64
    except subprocess.CalledProcessError as error:
        print("network-settings: esptool failed (exit %d); the settings may be incomplete, write them again"
              % error.returncode, file=sys.stderr)
        return 1
    except (RuntimeError, OSError) as error:
        print("network-settings: %s" % error, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
