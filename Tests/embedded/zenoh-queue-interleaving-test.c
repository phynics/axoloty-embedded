// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Forces the interleavings of the bounded receive queue that a running test
// reaches only by luck.
//
// It compiles the real `zenoh_pico_queue.c` into this file and calls a hook
// before each of its atomic operations. A case stops one operation at one of
// those points, runs other producers and the consumer there to completion, as a
// preemption on a single-core device does, and continues. Each case is repeated
// for every point, so a new operation in the queue is covered without a change
// here. It does not check memory ordering between cores.

#include "zenoh_pico_queue.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void before_atomic(void);

// A macro does not expand inside itself, so each of these calls the builtin.
#define __atomic_load_n(...) (before_atomic(), __atomic_load_n(__VA_ARGS__))
#define __atomic_store_n(...) (before_atomic(), __atomic_store_n(__VA_ARGS__))
#define __atomic_fetch_add(...) (before_atomic(), __atomic_fetch_add(__VA_ARGS__))
#define __atomic_fetch_sub(...) (before_atomic(), __atomic_fetch_sub(__VA_ARGS__))
#define __atomic_compare_exchange_n(...) (before_atomic(), __atomic_compare_exchange_n(__VA_ARGS__))
#include "zenoh_pico_queue.c"

static ZenohPicoQueue queue;
// What the consumer polled: a digit for each frame, `P` for the frame of the
// interrupted producer, `R` for a queue-full report, `L` for an oversized one,
// and `U` for a foreign encoding.
static char polled[64];
static size_t polled_count;
static char next_frame;

static int steps_left;
static void (*interruption)(void);

static void before_atomic(void) {
    if (!interruption || steps_left-- != 0) return;
    void (*run)(void) = interruption;
    interruption = NULL;
    run();
}

static int admit(char frame) {
    return zenoh_pico_queue_admit(&queue, "k", 1u, &frame, 1u);
}

// Polls once and returns whether there was anything to poll.
static int poll_one(void) {
    static uint8_t key[AXOLOTY_ZENOH_MAX_KEY_BYTES], payload[AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES];
    uint32_t key_length = 0, payload_length = 0;
    axoloty_zenoh_result_t result = zenoh_pico_queue_poll(&queue, key, sizeof(key), &key_length, payload,
                                                          sizeof(payload), &payload_length);
    if (result == AXOLOTY_ZENOH_QUEUE_EMPTY) return 0;
    if (polled_count + 1u >= sizeof(polled)) abort();
    polled[polled_count++] = result == AXOLOTY_ZENOH_OK                     ? (char)payload[0]
                             : result == AXOLOTY_ZENOH_QUEUE_FULL           ? 'R'
                             : result == AXOLOTY_ZENOH_FRAME_TOO_LARGE      ? 'L'
                             : result == AXOLOTY_ZENOH_UNSUPPORTED_ENCODING ? 'U'
                                                                            : '?';
    return 1;
}

static void poll_all(void) {
    while (poll_one()) {}
}

static void admit_next(int count) {
    while (count-- > 0) (void)admit(next_frame++);
}

// Starts a case near the wrap of the 31-bit positions with `frames` queued.
static void start(int frames) {
    memset(&queue, 0, sizeof(queue));
    queue.read_index = 0x7FFFFFFDu;
    queue.write_state = queue.read_index << 1;
    memset(polled, 0, sizeof(polled));
    polled_count = 0;
    next_frame = '0';
    admit_next(frames);
}

static void interrupt_at(int step, void (*run)(void)) {
    steps_left = step;
    interruption = run;
}

// Ends the interrupted operation. Returns 0 when it had fewer steps than asked,
// so that the interruption never ran.
static int was_interrupted(void) {
    int ran = interruption == NULL;
    interruption = NULL;
    return ran;
}

static int fails(const char *name, int step) {
    printf("zenoh queue interleaving: %s, interrupted at step %d: polled \"%s\"\n", name, step, polled);
    return 0;
}

// The consumer empties the queue, another producer queues one frame, and the
// consumer takes that one too.
static void drain_and_pass(void) {
    poll_all();
    admit_next(1);
    poll_all();
}

// A producer meets a full queue and is preempted. Either it drops its frame, and
// the report comes before the other producer's frame, or it sees that the other
// producer moved on, and takes the room that the consumer made.
static int late_drop_test(void) {
    int dropped = 0, admitted = 0;
    for (int step = 0;; ++step) {
        start(4);
        interrupt_at(step, drain_and_pass);
        int kept = admit('P');
        if (!was_interrupted()) break;
        poll_all();
        if (strcmp(polled, kept ? "01234P" : "0123R4") != 0) return fails("late drop", step);
        if (zenoh_pico_queue_dropped(&queue) != (kept ? 0u : 1u)) return fails("late drop count", step);
        if (kept) ++admitted; else ++dropped;
    }
    // Both outcomes occur, else the case did not reach the points it is for.
    return dropped > 0 && admitted > 0 ? 1 : fails("late drop outcomes", -1);
}

// The consumer empties the queue, and another producer fills it again and drops.
static void drain_and_overflow(void) {
    poll_all();
    admit_next(5);
}

// The preempted producer must not move the newer gap to its own old place.
static int newer_gap_test(void) {
    for (int step = 0;; ++step) {
        start(4);
        interrupt_at(step, drain_and_overflow);
        int kept = admit('P');
        if (!was_interrupted()) break;
        poll_all();
        if (kept || (strcmp(polled, "01234567R") != 0 && strcmp(polled, "0123R4567R") != 0)) {
            return fails("newer gap", step);
        }
    }
    return 1;
}

// Whether the interrupted producer had marked its gap already.
static int marked_before;

static void note_mark(void) { marked_before = (queue.write_state & ZENOH_PICO_GAP_BIT) != 0u; }

static void drain(void) {
    note_mark();
    poll_all();
}

// The same, after another producer dropped a frame.
static void drop_and_drain(void) {
    note_mark();
    (void)admit('Q');
    poll_all();
}

// A producer meets a full queue and is preempted while the consumer empties it.
// It may still drop its frame, because the queue was full when it looked. Each
// drop is then counted and covered by one report, after the frames from before it,
// and the queue accepts the next frame. When another producer dropped too, that
// drop shares the report only if both were marked before the report was taken.
static int drained_drop_test(void) {
    for (int another_drop = 0; another_drop <= 1; ++another_drop) {
        int marked_after_drain = 0;
        for (int step = 0;; ++step) {
            start(4);
            interrupt_at(step, another_drop ? drop_and_drain : drain);
            int kept = admit('P');
            if (!was_interrupted()) break;
            poll_all();
            if (!admit(next_frame)) return fails("frame after a drained drop", step);
            poll_all();
            const char *expected = !another_drop   ? (kept ? "0123P4" : "0123R4")
                                   : kept          ? "0123RP4"
                                   : marked_before ? "0123R4"
                                                   : "0123RR4";
            if (strcmp(polled, expected) != 0) return fails("drained drop", step);
            uint32_t dropped = (uint32_t)another_drop + (kept ? 0u : 1u);
            if (zenoh_pico_queue_dropped(&queue) != dropped) return fails("drained drop count", step);
            if (!kept && !marked_before) ++marked_after_drain;
        }
        // Else the case did not reach the drop that it is for.
        if (marked_after_drain == 0) return fails("drained drop outcomes", -1);
    }
    return 1;
}

static void admit_one(void) { admit_next(1); }
static void admit_two(void) { admit_next(2); }

// A poll is preempted by producers, first with a gap at the end of the queue,
// then with a full queue.
static int poll_test(void) {
    for (int queued = 4; queued >= 0; --queued) {
        for (int step = 0;; ++step) {
            start(5);
            for (int index = queued; index < 4; ++index) (void)poll_one();
            interrupt_at(step, admit_one);
            (void)poll_one();
            if (!was_interrupted()) break;
            poll_all();
            // Frame 4 was dropped. With four frames queued, frame 5 meets a full
            // queue too, and shares the report.
            const char *expected = "0123R5";
            if (strcmp(polled, expected) != 0 && !(queued == 4 && strcmp(polled, "0123R") == 0)) {
                return fails("poll with a gap", step);
            }
        }
    }
    for (int step = 0;; ++step) {
        start(3);
        interrupt_at(step, admit_two);
        (void)poll_one();
        if (!was_interrupted()) break;
        poll_all();
        if (strcmp(polled, "0123R") != 0) return fails("poll of a filling queue", step);
    }
    return 1;
}

// A second producer can finish behind a reserved but unpublished head.
// The depth must promise exactly the frames the consumer can take now.
static int saw_unpublished;
static void check_depth(void) {
    admit_next(1);
    uint32_t depth = zenoh_pico_queue_depth(&queue);
    if (depth == 0u) saw_unpublished = 1;
    poll_all();
    if (depth != polled_count) {
        printf("zenoh queue interleaving: depth %u, polled %zu\n", depth, polled_count);
        exit(1);
    }
}

static int depth_test(void) {
    for (int queued = 0; queued <= 2; ++queued) {
        for (int step = 0;; ++step) {
            start(queued);
            interrupt_at(step, check_depth);
            if (!admit('P')) return fails("admission", step);
            if (!was_interrupted()) break;
            poll_all();
            if (polled_count != (size_t)queued + 2u) return fails("published frames", step);
        }
    }
    return saw_unpublished || fails("unpublished head", -1);
}

static char promised_report;
static uint32_t (*promised_count)(const ZenohPicoQueue *);

// Whoever sees a count must also find the report that goes with it.
static void check_promise(void) {
    uint32_t count = promised_count(&queue);
    poll_all();
    if (count > 0u && !strchr(polled, promised_report)) {
        printf("zenoh queue interleaving: a count without its report '%c'\n", promised_report);
        exit(1);
    }
}

static void drop_one(void) { (void)admit('P'); }
static void note_oversized(void) { zenoh_pico_queue_note_oversized(&queue); }
static void note_unsupported(void) { zenoh_pico_queue_note_unsupported_encoding(&queue); }

static int report_before_count_test(void) {
    static const struct {
        void (*operation)(void);
        uint32_t (*count)(const ZenohPicoQueue *);
        char report;
    } cases[] = {
        {drop_one, zenoh_pico_queue_dropped, 'R'},
        {note_oversized, zenoh_pico_queue_oversized, 'L'},
        {note_unsupported, zenoh_pico_queue_unsupported_encodings, 'U'},
    };
    for (size_t index = 0; index < sizeof(cases) / sizeof(cases[0]); ++index) {
        promised_report = cases[index].report;
        promised_count = cases[index].count;
        for (int step = 0;; ++step) {
            start(4);
            interrupt_at(step, check_promise);
            cases[index].operation();
            if (!was_interrupted()) break;
        }
        // And after the whole operation.
        start(4);
        cases[index].operation();
        if (promised_count(&queue) != 1u) return fails("count", -1);
        check_promise();
    }
    return 1;
}

int main(void) {
    if (!late_drop_test() || !newer_gap_test() || !drained_drop_test() || !poll_test() ||
        !depth_test() || !report_before_count_test()) {
        return 1;
    }
    puts("zenoh queue interleaving tests passed");
    return 0;
}
