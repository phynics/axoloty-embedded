# Persistent sensor trial on 1 January 2027

[Embedded #204](https://github.com/phynics/axoloty-embedded/issues/204)
measured one ESP32-C6 rev 0.0 on an isolated access point and a Linux host.
The results are engineering evidence. The power case remains open.

[Download the normalized traces](sensor-trial-204.zip). The archive SHA-256 is
`2b87d54688677c802feb486b86aec0b3ea2a9880a58f625ced4b53215693d6d8`.
Extract it into an empty directory. Verify the extracted files with
`sha256sum -c SHA256SUMS` there. From the repository root, set the shell
variable `traces` to that directory and run the following commands.

```bash
runner=Tests/embedded/sensor-trial/run.mjs
heavy node "$runner" replay "$traces/router/trace.json.gz"
heavy node "$runner" replay "$traces/wifi/trace.json.gz" --fault wifi --cycles 1
heavy node "$runner" replay "$traces/pilot2/trace.json.gz" --cycles 1
```

Each folder has the original compressed trace, request ledger, verdict and
collection report. The power report paraphrases one serial error to omit
a host path. No flash dump, operator settings or raw console log is included.
The original judge required 100 router cycles. It credited one cycle for
pilot 2, then rejected the incomplete series. The tracked judge accepts a
declared pilot. The historical Wi-Fi verdict used a separate check.

## Configuration

Embedded `a15dabe764c2fe09294eafb697ec791c8c582c9a`, Core 1.10.0
`0c266148ae4ae7198eb2b3082302f9620b088292` on both sides, Swift 6.4.4,
ESP-IDF 5.4, Node 24.22.3, zenoh-pico, zenoh-c and zenohd 1.10.2.
The unleased `esp32c6-sensor-node-zenoh` image used synchronous publishing,
experimental publishing off, engineering probes and 512/128 byte bounds.
The application SHA-256 was
`2daa383d428ec0d5ab0445fd5d231dd0197a3ef729c9a59b44c8cc96c09aba7a`.
These runs predate the [tracked rig](../sensor-trial.md). The old probes
serialized queue admission in a critical section. The observed peak of
two frames and 276 bytes applies only to that instrumented image.

## Results

- Pilot 1 stopped when outstanding USB clock probes filled the write
  queue. Pilot 2 allowed one outstanding challenge and completed one
  outage. Neither contributed to the 100-cycle series.
- Router recovery passed 100 consecutive cycles on one boot and one A
  watch with a new B each time. A reported stale 6,000 to 6,047 ms from
  the last advancing receipt. The worst exchanges took 11,302 ms for A
  and 11,049 ms for B. Every cycle continued through 120 seconds. The
  sender bounds used USB round trips, a relative drift allowance of
  1,000 ppm and up to ±4 ms uncertainty. Median heap declined 14 bytes.
- All 613 admitted Discover requests had independent wire observations.
  403 had matching replies. A saw 6,249 readings out of 6,350 accepted
  locally. Another 100 attempts failed. The final sample reported zero
  admission drops, oversize refusals and conversion failures. The cause
  of an individual gap remains unknown.
- The Wi-Fi cut lasted 90,001 ms. Both observers recovered within 13,690 ms
  including activation of the access point.
- The power attempt is a failed control. The hub reported its port off
  for 10,026 ms while A continued to receive readings 6 to 10. The serial
  mount then denied access. No power-on boot was verified. A fresh
  container restored the saved flash and verified all 2 MiB.
