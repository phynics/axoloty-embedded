# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
import json
import sys

records = [json.loads(line) for line in sys.stdin if line.startswith("{")]
if sys.argv[1] == "zenoh":
    first = records.pop(0)
    assert first["queuePeak"] == first["windowQueuePeak"] == 1
    assert first["framesAdmitted"] == 2
    reserved = records.pop(0)
    assert reserved["queuePeak"] == reserved["windowQueuePeak"] == 4
    assert reserved["framesAdmitted"] == 6 and reserved["framesDropped"] == 2
    admitted, dropped, oversized = 6, 2, 1
else:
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
    if sys.argv[1] == "zenoh":
        assert row["conversionFailures"] == 2
        assert row["executorSpins"] == (1 if row["sessions"] == 0 else 0)
    else:
        assert "conversionFailures" not in row and "executorSpins" not in row
for row in (sample, end):
    assert row["sessions"] == 0 and row["queuePeak"] == 4
    assert row["maxGapUs"] == 1200001 and row["maxGapEndUs"] == 4296167001
    assert row["workerStackRemaining"] == 820 and row["workerRunUs"] == 410
    assert row["workerId"] == 9 and row["workerReady"] == 2
    assert row["mainReady"] == row["delayReturns"] == 1
assert sample["phase"] == "sample" and sample["windowQueuePeak"] == (0 if sys.argv[1] == "zenoh" else 4)
assert sample["windowGapUs"] == 1200001 and sample["polls"] == 2
assert end["phase"] == "end" and end["windowQueuePeak"] == 0
assert end["windowGapUs"] == 17000 and end["windowGapEndUs"] == end["lastPollUs"]
assert end["lastPollToExitUs"] == 3000001 and end["endUs"] - end["exitUs"] == 90000
assert restart["sessions"] == 1 and restart["polls"] == 1
assert restart["maxGapUs"] == restart["queuePeak"] == restart["delayReturns"] == 0
assert restart["workerId"] is None and "workerStackRemaining" not in restart
assert not failed["polls"] and "lastPollToExitUs" not in failed and not failed["servingUs"]
print(f"sensor probes ({sys.argv[1]}) passed")
