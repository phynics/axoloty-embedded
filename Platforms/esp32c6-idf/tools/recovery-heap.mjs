// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Compare windows rather than individual samples. Network buffers can
// still be in flight when the node reports its second reading.
export const maximumHeapLossBytes = 1024;
export function recoveryHeapLoss(recovery) {
  const samples = recovery?.freeHeapAfterEachCycleBytes;
  if (recovery?.cycles !== 100 || !Array.isArray(samples) || samples.length !== 100 ||
      !samples.every(value => Number.isSafeInteger(value) && value >= 0)) return null;
  const median = values => {
    values.sort((a, b) => a - b);
    return (values[4] + values[5]) / 2;
  };
  return median(samples.slice(0, 10)) - median(samples.slice(-10));
}
