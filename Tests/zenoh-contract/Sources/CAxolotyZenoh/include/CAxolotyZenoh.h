// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#ifndef AXOLOTY_EMBEDDED_CONTRACT_FACADE_H
#define AXOLOTY_EMBEDDED_CONTRACT_FACADE_H

// Core's facade header, staged beside this one by the runner.
#include "axoloty_zenoh.h"

// The suite reads the receive queue length from this macro. Core's value is the
// host length, so it is replaced with the firmware's. The backend asserts that
// this number equals ZENOH_PICO_QUEUE_CAPACITY.
#undef AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY
#define AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY 4

#endif
