# Network settings of a sensor node

The `sensor-node` profiles read their Wi-Fi and router settings from flash. The
firmware image holds none, so the file that is tested on a board is the file that is
released ([#167](https://github.com/phynics/axoloty-embedded/issues/167)). The smoke
profiles still take their settings from a private header at build time.

> **The settings are plain text in flash.** Flash encryption and NVS encryption are
> off, so anyone who can connect to the board can read the Wi-Fi password.

## Write the settings

You need the ESP-IDF environment and the serial device of the board.

1. Flash the firmware. In the `build` directory of the profile:

   ```bash
   esptool.py --chip esp32c6 --port /dev/ttyACM0 write_flash @flash_args
   ```

2. Write the settings. Use `--transport mqtt` for the MQTT profile.

   ```bash
   Platforms/esp32c6-idf/tools/network-settings.py write --transport zenoh --port /dev/ttyACM0
   ```

The tool asks for the SSID, the password and the host. A script can set
`AXOLOTY_WIFI_SSID`, `AXOLOTY_WIFI_PASSWORD`, and `AXOLOTY_ZENOH_HOST` or
`AXOLOTY_MQTT_HOST` instead. The port is 7447 for Zenoh and 1883 for MQTT unless
`AXOLOTY_ZENOH_PORT` or `AXOLOTY_MQTT_PORT` is set. The tool takes no value as an
argument, because arguments stay in the shell history and in the process list.

The tool builds the partition with ESP-IDF's `nvs_partition_gen.py` and writes it with
`esptool.py`. Its temporary files are private and are removed. To write the partition
later or with other software, `network-settings.py build --transport zenoh --output
<file.bin>` makes a file. That file holds the password; delete it after use.

### What is overwritten

| Action | Settings | Firmware |
|---|---|---|
| `network-settings.py write` | replaced, with everything else in the `nvs` partition (`0x9000`, 24 KiB) | kept |
| `write_flash @flash_args` | kept: it writes the bootloader, the partition table and the application only | replaced |
| `erase_flash`, or an image made with `merge_bin` | **deleted** | deleted or replaced |

The `nvs` partition also holds data of the Wi-Fi driver: its own copy of the SSID and
the password, and the radio calibration. Writing settings removes both. The driver
stores them again at the next start, which is slower once because the radio is
calibrated in full.

To remove the settings from a board:

```bash
esptool.py --chip esp32c6 --port /dev/ttyACM0 erase_region 0x9000 0x6000
```

## Stored layout

Namespace `axoloty_net`, version 1:

| Key | Type | Allowed |
|---|---|---|
| `schema` | `u8` | `1` |
| `ssid` | string | 1 to 32 bytes |
| `password` | string | 8 to 63 bytes (WPA2) |
| `host` | string | 1 to 63 letters, digits, `.`, `-`, `_`, `:`, `[`, `]` |
| `port` | `u16` | 1 to 65535 |

The layout is defined in `Platforms/esp32c6-idf/main/network_settings.h`. A change to
it raises the version, in that file and in the tool.

## When the node does not connect

A node with settings it cannot use logs the reason, reports
`{"event":"sensor-node-unconfigured"}`, and stops without starting Wi-Fi. It stays
stopped until a reset. The log names the key, never a value:

| Log line (tag `axoloty_network`) | Meaning | Action |
|---|---|---|
| `not configured: no network settings in flash` | the board was never configured, or the partition was erased | write the settings |
| `not configured: the stored setting 'host' is missing` (or `truncated`, `too long`, `too short`, ...) | incomplete or damaged settings | write the settings |
| `not configured: the stored setting 'schema' is not a version this firmware reads` | settings for another firmware version | write the settings with the tool of this firmware's revision |
| `NVS cannot be opened (error 0x...); this firmware does not erase it` | ESP-IDF cannot use the partition | write the settings, which replaces the partition |

### A sensor node never erases its settings

ESP-IDF examples erase the partition when `nvs_flash_init` reports no free page or a
newer format. The smoke profiles do the same: their settings are compiled in, so NVS holds
none. An image that reads its settings from flash does not. It reports the error and does not
start the Wi-Fi driver, so the driver's data stays in the partition too, and nothing
reads or changes it. Writing the settings replaces both.

One limit remains. NVS itself erases an entry or a page whose checksum is wrong, and an
older copy of an entry, when it opens the partition or needs space. A damaged setting is
therefore gone, and the node reports it as missing.
