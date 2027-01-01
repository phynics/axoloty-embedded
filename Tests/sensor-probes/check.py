# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
import json
import sys

lines = [json.loads(line) for line in sys.stdin if line.startswith("{")]
records = [row for row in lines if row["event"] == "sensor-node-probe"]
zenoh = sys.argv[1] == "zenoh"
# Each session reports its own announcement, with the session and the time.
assert [row["sessions"] for row in lines if row["event"] == "sensor-node-advertised"] == [0, 1]
gaps = [row for row in lines if row["event"] == "sensor-node-queue-full"]
if zenoh:
    # Two refusals shared one gap. It is printed once, outside the poll.
    assert len(gaps) == 1
    first = records.pop(0)
    assert first["queuePeak"] == first["windowQueuePeak"] == 1
    assert first["framesAdmitted"] == 2 and first["queueDepth"] == 1 and first["queueBytes"] == 2
    reserved = records.pop(0)
    assert reserved["queuePeak"] == reserved["windowQueuePeak"] == 4
    assert reserved["framesAdmitted"] == 6 and reserved["framesDropped"] == 2
    # Claimed slots count before they are published.
    assert reserved["queueDepth"] == 4 and reserved["queueBytes"] == reserved["queueBytesPeak"] == 8
    admitted, dropped, oversized = 7, 2, 1
else:
    assert not gaps
    # The MQTT loopback test also queues two mismatches and the matching echo.
    admitted, dropped, oversized = 12, 1, 4

sample, end, restart, failed = records
for row in records:
    assert row["event"] == "sensor-node-probe"
    assert row["framesAdmitted"] == admitted and row["framesDropped"] == dropped
    assert row["framesOversized"] == oversized
    assert row["freeHeap"] == 280000 and row["minimumFreeHeap"] == 265000
    assert row["largestBlock"] == 90000 and row["stackRemaining"] == 10000
    assert row["mainRunUs"] == 5000000000
    if zenoh:
        assert row["conversionFailures"] == 2
        assert row["executorSpins"] == (1 if row["sessions"] == 0 else 0)
        assert row["keyPeak"] == row["payloadPeak"] == (1 if row["sessions"] == 0 else 0)
    else:
        assert "conversionFailures" not in row and "executorSpins" not in row
        assert "queueDepth" not in row and "publishAttempts" not in row
for row in (sample, end):
    assert row["sessions"] == 0 and row["queuePeak"] == 4
    assert row["maxGapUs"] == 1200001 and row["maxGapEndUs"] == 4296167001
    assert row["workerStackRemaining"] == 820 and row["workerRunUs"] == 410
    assert row["workerId"] == 9 and row["workerReady"] == 2
    assert row["mainReady"] == row["delayReturns"] == 1
assert sample["phase"] == "sample" and sample["windowQueuePeak"] == 4
if zenoh:
    # A claim between a release and its accounting: the depth is the true
    # four, and the byte peak carries the one released frame (documented bound).
    assert sample["queuePeak"] == 4 and sample["queueDepth"] == 1 and sample["queueBytes"] == 2
    assert sample["queueBytesPeak"] == 10 and sample["queueKeyBytesPeak"] == 5 and sample["abandoned"] == 0
    assert end["queueDepth"] == end["queueBytes"] == 0 and end["abandoned"] == 1
    assert restart["queueDepth"] == restart["abandoned"] == restart["queueBytesPeak"] == 0
assert sample["windowGapUs"] == 1200001 and sample["polls"] == 2
assert end["phase"] == "end" and end["windowQueuePeak"] == 0
assert end["windowGapUs"] == 17000 and end["windowGapEndUs"] == end["lastPollUs"]
assert end["lastPollToExitUs"] == 3000001 and end["endUs"] - end["exitUs"] == 90000
assert restart["sessions"] == 1 and restart["polls"] == 1
assert restart["maxGapUs"] == restart["queuePeak"] == restart["delayReturns"] == 0
assert restart["workerId"] is None and "workerStackRemaining" not in restart
assert not failed["polls"] and "lastPollToExitUs" not in failed and not failed["servingUs"]
print(f"sensor probes ({sys.argv[1]}) passed")
