#!/usr/bin/env python3
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

"""Exercise network-settings.py with stand-ins for the two ESP-IDF tools it runs.

The stand-ins record what they were given. The checks: the rows and the flash
command are right, a bad value is refused before any tool runs, and no value
reaches a command line, an output stream or a file that stays behind.
"""

import csv
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TOOL = ROOT / "Platforms/esp32c6-idf/tools/network-settings.py"
HEADER = (ROOT / "Platforms/esp32c6-idf/main/network_settings.h").read_text(encoding="utf-8")

# Spaces, quotes, a comma and a leading # are legal in an SSID and a passphrase.
SSID = ' made-up, "net" '
SECRET = '#made-up,"secret" \'x\' ü'
HOST = "192.0.2.7"
VALUES = {"AXOLOTY_WIFI_SSID": SSID, "AXOLOTY_WIFI_PASSWORD": SECRET, "AXOLOTY_ZENOH_HOST": HOST}

GENERATOR = """import json, os, sys, shutil
log = os.environ["FAKE_LOG"]
json.dump({"argv": sys.argv[1:], "mode": oct(os.stat(sys.argv[2]).st_mode & 0o777)}, open(log + ".gen", "w"))
shutil.copy(sys.argv[2], log + ".csv")
print("leak:", open(sys.argv[2]).read())
print("leak:", open(sys.argv[2]).read(), file=sys.stderr)
if os.environ.get("FAKE_FAIL") == "gen": sys.exit(3)
open(sys.argv[3], "wb").write(b"\\xff" * int(sys.argv[4], 0))
"""
ESPTOOL = """import json, os, sys
json.dump({"argv": sys.argv[1:], "size": os.path.getsize(sys.argv[-1])}, open(os.environ["FAKE_LOG"] + ".esp", "w"))
sys.exit(2 if os.environ.get("FAKE_FAIL") == "esp" else 0)
"""


def require(condition, message):
    if not condition:
        raise SystemExit("network-settings: " + message)


with tempfile.TemporaryDirectory() as temporary:
    base = Path(temporary)
    for relative, text in (("nvs_flash/nvs_partition_generator/nvs_partition_gen.py", GENERATOR),
                           ("esptool_py/esptool/esptool.py", ESPTOOL)):
        path = base / "idf/components" / relative
        path.parent.mkdir(parents=True)
        path.write_text(text, encoding="utf-8")
    work = base / "tmp"
    work.mkdir()
    log = base / "log"

    def run(*arguments, values=VALUES, fail="", idf=base / "idf"):
        for old in base.glob("log.*"):
            old.unlink()
        environment = {"PATH": os.environ["PATH"], "TMPDIR": str(work), "IDF_PATH": str(idf), "FAKE_LOG": str(log),
                       "FAKE_FAIL": fail, "PYTHONUTF8": "1", **values}
        result = subprocess.run([sys.executable, str(TOOL), *arguments], env=environment, stdin=subprocess.DEVNULL,
                                capture_output=True, text=True, check=False)
        commands = [json.loads(path.read_text()) for path in (Path(str(log) + ".gen"), Path(str(log) + ".esp")) if path.exists()]
        shown = result.stdout + result.stderr + json.dumps(commands, ensure_ascii=False)
        for value in ("made-up", HOST):
            require(value not in shown, "a value was shown by %r: %s" % (arguments, shown))
        require(not list(work.iterdir()), "private files stayed behind after %r" % (arguments,))
        return result, commands

    write = ("write", "--transport", "zenoh", "--port", "/dev/fake", "--before", "default_reset", "--after", "no_reset")
    result, commands = run(*write)
    require(result.returncode == 0, "write failed: " + result.stderr)
    generated, flashed = commands
    require(generated["mode"] == "0o600", "the settings file was readable by others")
    require(generated["argv"][0] == "generate" and generated["argv"][3] == "0x6000", "wrong generator command")
    require(flashed["argv"][:-1] == ["--chip", "esp32c6", "--port", "/dev/fake", "--before", "default_reset",
                                     "--after", "no_reset", "write_flash", "0x9000"], "wrong flash command")
    require(flashed["size"] == 0x6000, "the image does not fill the partition")
    with open(str(log) + ".csv", encoding="utf-8") as handle:
        rows = list(csv.reader(handle))
    # The names and the version must be the ones the firmware reads.
    namespace = re.search(r'AXOLOTY_SETTINGS_NAMESPACE "(\w+)"', HEADER).group(1)
    schema = re.search(r"AXOLOTY_SETTINGS_SCHEMA (\d+)U", HEADER).group(1)
    require(rows == [["key", "type", "encoding", "value"], [namespace, "namespace", "", ""], ["schema", "data", "u8", schema],
                     ["ssid", "data", "string", SSID], ["password", "data", "string", SECRET],
                     ["host", "data", "string", HOST], ["port", "data", "u16", "7447"]], "wrong rows")

    mqtt = {"AXOLOTY_WIFI_SSID": SSID, "AXOLOTY_WIFI_PASSWORD": SECRET, "AXOLOTY_MQTT_HOST": HOST, "AXOLOTY_ZENOH_PORT": "1"}
    require(run("write", "--transport", "mqtt", "--port", "p", values=mqtt)[0].returncode == 0, "an MQTT write failed")
    require("port,data,u16,1883" in Path(str(log) + ".csv").read_text(encoding="utf-8"), "wrong MQTT default port")

    output = base / "settings.bin"
    result, commands = run("build", "--transport", "zenoh", "--output", str(output))
    require(result.returncode == 0 and len(commands) == 1, "build failed or used the board")
    require(output.stat().st_size == 0x6000 and output.stat().st_mode & 0o777 == 0o600, "the built file is wrong or not private")
    require(run("build", "--transport", "zenoh", "--output", str(output))[0].returncode == 64, "an existing file was replaced")
    inside = ROOT / "settings-test.bin"
    require(run("build", "--transport", "zenoh", "--output", str(inside))[0].returncode == 64 and not inside.exists(),
            "a file with a password was written into the repository")

    for name, bad in (("AXOLOTY_WIFI_SSID", ""), ("AXOLOTY_WIFI_SSID", "made-up" * 5), ("AXOLOTY_WIFI_SSID", "ü" * 17),
                      ("AXOLOTY_WIFI_PASSWORD", ""), ("AXOLOTY_WIFI_PASSWORD", "made-up"),
                      ("AXOLOTY_WIFI_PASSWORD", "made-up1" * 8), ("AXOLOTY_WIFI_PASSWORD", "made-up\nport"),
                      ("AXOLOTY_ZENOH_HOST", ""), ("AXOLOTY_ZENOH_HOST", "made-up" * 10), ("AXOLOTY_ZENOH_HOST", "user@made-up"),
                      ("AXOLOTY_ZENOH_HOST", "made-up/x"), ("AXOLOTY_ZENOH_PORT", "0"), ("AXOLOTY_ZENOH_PORT", "65536"),
                      ("AXOLOTY_ZENOH_PORT", "made-up")):
        result, commands = run(*write, values={**VALUES, name: bad})
        require(result.returncode == 64 and not commands, "a bad %s was not refused before a tool ran" % name)

    for step, count in (("gen", 1), ("esp", 2)):
        result, commands = run(*write, fail=step)
        require(result.returncode == 1 and len(commands) == count, "a failed %s step was not reported" % step)
    require(run(*write, idf=base / "absent")[0].returncode == 69, "an absent ESP-IDF was not reported as such")
    require(run("write", "--transport", "zenoh")[0].returncode == 2, "a missing port was guessed")

print("network-settings tool checks passed")
