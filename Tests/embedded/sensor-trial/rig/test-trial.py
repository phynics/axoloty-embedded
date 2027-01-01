# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
"""The flash save and restore of trial.py against a fake esptool.

No board and no ESP-IDF. The fake keeps the flash in a file, so every case can
compare the final flash with the original byte for byte.
"""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
MAC = "02:00:00:00:00:01"
SPAN = 0x200000

if len(sys.argv) > 1 and sys.argv[1] == "--chip":
    # The fake esptool. FAKE_BOARD names its state.
    state_path = Path(os.environ["FAKE_BOARD"])
    state = json.loads(state_path.read_text())
    arguments = sys.argv[1:]
    assert arguments[:4] == ["--chip", "esp32c6", "--port", "fake-port"], arguments
    command = next(word for word in arguments[4:] if word in ("flash_id", "read_flash", "write_flash", "run"))
    rest = arguments[arguments.index(command) + 1:]
    state["log"].append(command)
    flash = Path(state["flash"])
    status = 0
    if command == "flash_id":
        print("Chip is ESP32-C6 (QFN40)\nMAC: 02:00:00:00:00:02:00:03\nBASE MAC: %s\nDetected flash size: 4MB" % state["mac"])
    elif command == "read_flash":
        offset, size = int(rest[0], 0), int(rest[1], 0)
        Path(rest[2]).write_bytes(flash.read_bytes()[offset:offset + size])
    elif command == "write_flash":
        state["writes"] += 1
        data = bytearray(flash.read_bytes())
        pairs = list(zip(rest[::2], rest[1::2]))
        for index, (offset, path) in enumerate(pairs):
            if state["failWrite"] == state["writes"] and index:
                status = 2  # A cable fault after the first region.
                break
            if state["ignoreWrite"] == state["writes"]:
                continue
            image = Path(path).read_bytes()
            data[int(offset, 0):int(offset, 0) + len(image)] = image
        flash.write_bytes(data)
    state_path.write_text(json.dumps(state))
    sys.exit(status)

sys.dont_write_bytecode = True
sys.path.insert(0, str(HERE))
import trial  # noqa: E402

SECRET = "correct horse battery"


def board(directory, mac=MAC, **faults):
    directory = Path(directory)
    original = os.urandom(SPAN)
    (directory / "flash.bin").write_bytes(original)
    state = {"flash": str(directory / "flash.bin"), "mac": MAC, "log": [], "writes": 0,
             "failWrite": 0, "ignoreWrite": 0, **faults}
    (directory / "state.json").write_text(json.dumps(state))
    os.environ["FAKE_BOARD"] = str(directory / "state.json")
    work = directory / "board"
    work.mkdir()
    return trial.Board(__file__, "fake-port", mac, work, SPAN), original, directory


def log(directory):
    return json.loads((directory / "state.json").read_text())["log"]


def flash(directory):
    return (directory / "flash.bin").read_bytes()


REGIONS = [(0, b"boot" * 100), (0x8000, b"part" * 10), (0x10000, b"app!" * 5000), (0x9000, b"nvs." * 64)]

with tempfile.TemporaryDirectory() as scratch:
    def case(name):
        path = Path(scratch) / name
        path.mkdir()
        return path

    # The trial runs against the written image, and the original comes back.
    device, original, directory = board(case("pass"))
    seen = {}

    def run():
        seen["flash"] = flash(directory)
        return 0

    assert trial.trial(device, REGIONS, run) == 0
    assert seen["flash"][0x10000:0x10000 + 20000] == b"app!" * 5000 and seen["flash"] != original
    assert flash(directory) == original
    assert log(directory) == ["flash_id", "read_flash", "flash_id", "write_flash",
                              "flash_id", "write_flash", "read_flash", "run"]
    assert not device.backup.exists() and (device.work / "restored").is_file()
    assert not any(path.name.startswith("region") or path.name == "readback.bin" for path in device.work.rglob("*"))

    # A failed or interrupted trial still restores.
    for outcome in (1, KeyboardInterrupt, RuntimeError):
        device, original, directory = board(case("fail-%s" % getattr(outcome, "__name__", outcome)))

        def run(outcome=outcome):
            if outcome == 1:
                return 1
            raise outcome("the driver stopped")

        try:
            assert trial.trial(device, REGIONS, run) == 1
        except RuntimeError:
            assert outcome is RuntimeError
        assert flash(directory) == original and not device.backup.exists()

    # Another board is never read or written.
    device, original, directory = board(case("other"), mac="02:00:00:00:00:02")
    try:
        trial.trial(device, REGIONS, lambda: 0)
        raise AssertionError("another board was accepted")
    except trial.Refusal as refusal:
        assert MAC not in str(refusal)
    assert log(directory) == ["flash_id"] and flash(directory) == original

    # A write that fails after the first region is undone.
    device, original, directory = board(case("cable"), failWrite=1)
    try:
        trial.trial(device, REGIONS, lambda: 0)
        raise AssertionError("a failed write passed")
    except RuntimeError as error:
        assert "write_flash" in str(error)
    assert flash(directory) == original and not device.backup.exists()

    # A region outside the saved span is refused before any write.
    device, original, directory = board(case("span"))
    try:
        trial.trial(device, [(SPAN - 2, b"four")], lambda: 0)
        raise AssertionError("a region outside the saved flash was written")
    except trial.Refusal:
        pass
    assert flash(directory) == original

    # A restore that does not take keeps the saved copy and says so.
    device, original, directory = board(case("stuck"), ignoreWrite=2)
    try:
        trial.trial(device, REGIONS, lambda: 0)
        raise AssertionError("a failed restore passed")
    except trial.NotRestored as failure:
        assert "stays" in str(failure)
    assert device.backup.read_bytes() == original and flash(directory) != original
    assert not (device.work / "restored").exists()
    # The operator repeats the restore from the kept copy.
    device.restore()
    assert flash(directory) == original and not device.backup.exists()

    # Configuring a second board cannot redirect an interrupted restore.
    device, original, directory = board(case("redirect"))
    device.save()
    state_path = directory / "state.json"
    state = json.loads(state_path.read_text())
    state["mac"] = "02:00:00:00:00:02"
    state_path.write_text(json.dumps(state))
    other = trial.Board(__file__, "fake-port", state["mac"], device.work, SPAN)
    try:
        other.save()
        raise AssertionError("another save overwrote the original identity")
    except trial.Refusal:
        pass
    try:
        other.restore()
        raise AssertionError("a backup was restored to a different board")
    except trial.NotRestored as error:
        assert "another board" in str(error)
    assert "write_flash" not in log(directory) and device.backup.read_bytes() == original
    (device.work / "original.json").unlink()
    try:
        other.restore()
        raise AssertionError("a backup without a record was accepted")
    except trial.NotRestored:
        pass
    assert "write_flash" not in log(directory) and device.backup.read_bytes() == original

    # A damaged copy is never written back.
    device, original, directory = board(case("damaged"))
    device.save()
    device.backup.write_bytes(original[:-1] + bytes([original[-1] ^ 1]))
    try:
        device.restore()
        raise AssertionError("a damaged copy was written")
    except trial.NotRestored:
        pass
    assert "write_flash" not in log(directory)

    # Settings: the file, then the environment. A placeholder is a missing value.
    settings = Path(scratch) / "settings.env"
    settings.write_text("# lab\nAXOLOTY_DEVICE_PORT=fake-port\nAXOLOTY_WIFI_PASSWORD=%s\n"
                        "AXOLOTY_WIFI_SSID=<lab-network-name>\nAXOLOTY_ZENOH_HOST=192.0.2.7\n" % SECRET)
    settings.chmod(0o644)
    environment = {"AXOLOTY_TRIAL_SETTINGS": str(settings), "AXOLOTY_SCRATCH": scratch}
    try:
        trial.load_settings(environment)
        raise AssertionError("a readable settings file was accepted")
    except trial.Refusal:
        pass
    settings.chmod(0o600)
    values = trial.load_settings({**environment, "AXOLOTY_TRIAL_BOARD_MAC": MAC})
    assert values["AXOLOTY_TRIAL_LISTEN_HOST"] == "192.0.2.7" and values["AXOLOTY_ZENOH_PORT"] == "7447"
    assert "AXOLOTY_WIFI_SSID" not in values and values["AXOLOTY_TRIAL_BOARD_MAC"] == MAC
    missing = trial.missing_settings(values, "wifi")
    assert missing == ["AXOLOTY_WIFI_SSID", "AXOLOTY_TRIAL_ESPTOOL", "AXOLOTY_TRIAL_AP_CONTROL"], missing
    assert trial.missing_settings(values, "router") == ["AXOLOTY_WIFI_SSID", "AXOLOTY_TRIAL_ESPTOOL"]
    named = trial.load_settings({**environment, "AXOLOTY_ZENOH_HOST": "router.lab.example"})
    assert "AXOLOTY_TRIAL_LISTEN_HOST" not in named
    settings.write_text("AXOLOTY_WIFI_PASSWORD\n")
    try:
        trial.load_settings(environment)
        raise AssertionError("a malformed settings line was accepted")
    except trial.Refusal as refusal:
        assert "line 1" in str(refusal)

    # The command names what is missing, prints no value and touches no board.
    settings.write_text("AXOLOTY_WIFI_PASSWORD=%s\nAXOLOTY_TRIAL_BOARD_MAC=%s\n" % (SECRET, MAC))
    clean = {name: value for name, value in os.environ.items() if not name.startswith(("AXOLOTY_", "IDF_"))}
    clean.update(environment)
    for arguments, status in ((["check"], 64), (["run", "--cycles", "1", "--out", str(Path(scratch) / "new")], 64),
                              (["restore", "--out", str(Path(scratch) / "new")], 64)):
        result = subprocess.run([sys.executable, str(HERE / "trial.py"), *arguments], env=clean,
                                capture_output=True, text=True)
        assert result.returncode == status, (arguments, result)
        output = result.stdout + result.stderr
        assert "AXOLOTY_DEVICE_PORT" in output and SECRET not in output and MAC not in output, output
    assert not (Path(scratch) / "new").exists()

    # An image that is not a probe image is refused.
    image = Path(scratch) / "image"
    image.mkdir()
    (image / "CMakeCache.txt").write_text("AXOLOTY_SENSOR_PROBES:BOOL=OFF\n")
    try:
        trial.read_image(image)
        raise AssertionError("a release image was accepted")
    except trial.Refusal as refusal:
        assert "AXOLOTY_SENSOR_PROBES=1" in str(refusal)

    # Both commands reject bad metadata before creating output or opening
    # the port. Supply all settings so the image check is reached.
    clean.update(AXOLOTY_DEVICE_PORT="fake-port", AXOLOTY_WIFI_SSID=Path(scratch).name, AXOLOTY_ZENOH_HOST="192.0.2.7",
                 AXOLOTY_TRIAL_ESPTOOL=__file__, AXOLOTY_TRIAL_TOOLS=__file__, AXOLOTY_TRIAL_IMAGE=str(image))
    (image / "CMakeCache.txt").write_text("AXOLOTY_SENSOR_PROBES:BOOL=ON\nAXOLOTY_EXPERIMENTAL_PUBLISHING:STRING=off\n")
    (image / "flash_args").write_text("--flash_mode dio\n0x10000 axoloty-swift.bin\n")
    (image / "axoloty-swift.bin").write_bytes(b"app")
    (image / "axoloty-swift.elf").write_bytes(b"invalid")
    revision = json.loads((trial.ROOT / "axoloty-core.lock.json").read_text())["core"]["revision"]
    report = {"profile": trial.PROFILE, "coreRevision": revision, "enforcement": {"status": "passed"},
              "image": {"sha256": trial.sha256(b"app")}, "configuration": {"networkSettings": "flash"}}
    metrics = {"imageBytes": 3, "flashTextBytes": 2, "staticRamBytes": 1, "dramBssBytes": 0}
    out = Path(scratch) / "invalid-image-run"
    before = log(directory)
    for content in ("{", "null", json.dumps(dict(report, metrics={})),
                    json.dumps(dict(report, metrics=dict(metrics, staticRamBytes=None))),
                    json.dumps(dict(report, metrics=metrics))):  # valid report, invalid ELF
        (image / "size.json").write_text(content)
        for args in (["check"], ["run", "--cycles", "1", "--out", str(out)]):
            result = subprocess.run([sys.executable, str(HERE / "trial.py"), *args], env=clean,
                                    capture_output=True, text=True)
            output = result.stdout + result.stderr
            assert result.returncode == 64 and "rebuild the probe image" in output, output
            assert "Traceback" not in output and str(image) not in output and SECRET not in output, output
            assert not out.exists() and log(directory) == before

(nvs_offset, nvs_size), span = trial.layout()
assert (nvs_offset, nvs_size, span) == (0x9000, 0x6000, SPAN)
print("trial flash save, restore and settings: 10 board cases passed")
