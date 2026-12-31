// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#pragma once

/// The heap blocks that this process holds now, and their usable bytes.
struct live_memory {
    long blocks;
    long bytes;
};

/// Zero in both fields where the C library cannot be interposed.
struct live_memory live_memory_now(void);
