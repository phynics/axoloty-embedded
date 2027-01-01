// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// Counters reported on the metrics line. They survive a session.
///
/// The four `Us` fields are plain counters of platform-clock microseconds, with
/// no sampling buffer: the last and the largest duration of one reading (from
/// encoding through the carrier publish returning) and of one served inbound
/// frame (from `runtime.receive` through the Resolve publish returning). They
/// are zero until one has completed.
///
/// `publishRefused` counts direct sends the carrier did not take. It is on the
/// line only after the first one, so an image without direct sends reports the
/// same record as before.
struct SensorNodeCounters {
    var sessions: UInt32 = 0
    var readings: UInt32 = 0
    var resolves: UInt32 = 0
    var rejected: UInt32 = 0
    var publishFailures: UInt32 = 0
    var publishRefused: UInt32 = 0
    var readingLastUs: UInt32 = 0
    var readingMaxUs: UInt32 = 0
    var frameLastUs: UInt32 = 0
    var frameMaxUs: UInt32 = 0
}

/// Appends literal text and decimal values into one bounded metrics line.
private struct MetricsLine {
    let buffer: UnsafeMutableBufferPointer<UInt8>
    var count = 0

    mutating func append(_ text: StaticString) {
        for index in 0..<text.utf8CodeUnitCount where count < buffer.count {
            buffer[count] = text.utf8Start[index]
            count += 1
        }
    }

    mutating func append(_ value: UInt32) {
        var divisor: UInt32 = 1
        while value / divisor >= 10 { divisor *= 10 }
        while divisor > 0, count < buffer.count {
            buffer[count] = UInt8(48 + (value / divisor) % 10)
            count += 1
            divisor /= 10
        }
    }
}

// With all values at UInt32.max, including the newline, the record needs
// 437 bytes with the optional carrier counters and 381 without them.
#if AXOLOTY_CARRIER_DIAGNOSTICS
let sensorNodeMetricsLineCapacity = 440
#else
let sensorNodeMetricsLineCapacity = 384
#endif

/// Formats the production log record in caller-owned storage.
func writeSensorNodeMetrics(
    into storage: UnsafeMutableBufferPointer<UInt8>,
    counters: SensorNodeCounters, metrics: axoloty_platform_metrics_v1
) -> Int {
    var line = MetricsLine(buffer: storage)
    line.append("{\"event\":\"sensor-node-metrics\",\"sessions\":")
    line.append(counters.sessions)
    line.append(",\"readings\":")
    line.append(counters.readings)
    line.append(",\"resolves\":")
    line.append(counters.resolves)
    line.append(",\"rejected\":")
    line.append(counters.rejected)
    line.append(",\"publishFailures\":")
    line.append(counters.publishFailures)
    if counters.publishRefused > 0 {
        line.append(",\"publishRefused\":")
        line.append(counters.publishRefused)
    }
    line.append(",\"readingLastUs\":")
    line.append(counters.readingLastUs)
    line.append(",\"readingMaxUs\":")
    line.append(counters.readingMaxUs)
    line.append(",\"frameLastUs\":")
    line.append(counters.frameLastUs)
    line.append(",\"frameMaxUs\":")
    line.append(counters.frameMaxUs)
    line.append(",\"freeHeap\":")
    line.append(metrics.free_internal_heap)
    line.append(",\"minimumFreeHeap\":")
    line.append(metrics.minimum_free_internal_heap)
    line.append(",\"stackRemaining\":")
    line.append(metrics.main_stack_high_water)
    line.append(",\"stackSize\":")
    line.append(metrics.main_stack_size)
    #if AXOLOTY_CARRIER_DIAGNOSTICS
    line.append(",\"framesDropped\":")
    line.append(carrier_diagnostics_get_metric(CARRIER_METRIC_FRAMES_DROPPED))
    line.append(",\"framesOversized\":")
    line.append(carrier_diagnostics_get_metric(CARRIER_METRIC_FRAMES_OVERSIZED))
    #endif
    line.append("}\n")
    return line.count
}
