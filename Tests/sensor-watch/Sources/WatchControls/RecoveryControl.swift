// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// Application policy for a single sensor. The fixture supplies extended
/// monotonic milliseconds and the event order, including ties. Neither the
/// clock nor this order is inferred from a scope's dequeue time.
struct RecoveryControl {
    struct Round: Equatable {
        let start: UInt64
        let generation: Int
    }

    private let limit: Int
    private var generation = 0
    private var lastStart: UInt64?
    private var attempts = 0
    private var requested = true
    private var returned = false
    private var readingDeadline: UInt64 = 6_000
    private var answerDeadline: UInt64?
    private(set) var active: Round?
    private(set) var exhausted = 0
    private(set) var stale = false
    private(set) var fresh = false
    var known: Bool { answerDeadline != nil }

    init(limit: Int = 20) {
        precondition((1...20).contains(limit))
        self.limit = limit
    }

    mutating func request() { requested = true }

    mutating func reset() {
        generation += 1
        attempts = 0
        active = nil
        answerDeadline = nil
        fresh = false
        stale = true
        requested = true
        returned = false
    }

    private mutating func expire(at now: UInt64) {
        if !stale && now >= readingDeadline {
            stale = true
            fresh = false
            request()
        }
        if let deadline = answerDeadline, now >= deadline {
            answerDeadline = nil
            request()
        }
    }

    mutating func reading(received: UInt64, applied now: UInt64) {
        reading(received: received, committed: now, applied: now)
    }

    // An on-time first commit can be applied after the initial deadline.
    // A sample already stale on application must never refresh the view.
    private mutating func reading(received: UInt64, committed: UInt64, applied now: UInt64) {
        precondition(received <= committed && committed <= now)
        expire(at: committed)
        defer { expire(at: now) }
        guard now < received + 6_000 else { return }
        if stale {
            // A reply to an already open round cannot cover this return.
            returned = true
            request()
        }
        stale = false
        fresh = true
        readingDeadline = received + 6_000
    }

    /// An unleased announcement supports the same provisional knowledge as an
    /// answer. It ends no round.
    mutating func announced(at now: UInt64) {
        expire(at: now)
        answerDeadline = now + 45_000
    }

    /// Ask again. A last will can arrive after the same peer started again.
    mutating func departed() {
        answerDeadline = nil
        request()
    }

    mutating func answer(_ round: Round, at now: UInt64) -> Bool {
        answer(round, received: now, committed: now, applied: now)
    }

    /// Qualify by commit. Decoding can run past the deadline, but a reset
    /// invalidates an old round and delayed decoding cannot extend its age.
    private mutating func answer(
        _ round: Round, received: UInt64, committed: UInt64, applied now: UInt64
    ) -> Bool {
        precondition(received <= committed && committed <= now)
        expire(at: now)
        guard round == active, received >= round.start, committed < round.start + 5_000,
              now < received + 45_000 else { return false }
        active = nil
        attempts = 0
        guard !returned else { return false }
        answerDeadline = received + 45_000
        requested = false
        return true
    }

    /// Return a new send only once. A pending return survives exhaustion.
    mutating func service(_ now: UInt64, canSend: Bool = true) -> Round? {
        expire(at: now)
        if let round = active {
            guard now >= round.start + 5_000 else { return nil }
            active = nil
            if attempts == limit {
                exhausted += 1
                attempts = 0
                requested = returned
            }
        }
        guard requested, canSend, lastStart.map({ now >= $0 + 5_000 }) ?? true else { return nil }
        if returned { attempts = 0 }
        returned = false
        attempts += 1
        lastStart = now
        let round = Round(start: now, generation: generation)
        active = round
        return round
    }

    static func checkTimers() {
        for commit: UInt64 in [5_999, 6_000] {
            var reader = Self()
            let initial = reader.service(0)!
            precondition(reader.answer(initial, at: 1))
            reader.reading(received: 5_999, committed: commit, applied: 6_001)
            precondition(reader.fresh && (reader.service(6_001) != nil) == (commit == 6_000))
        }
        var delayed = Self()
        delayed.reading(received: 0, applied: 8_000)
        precondition(delayed.stale && !delayed.fresh)
        let late = delayed.service(8_000)!
        precondition(delayed.answer(late, at: 8_001))
        precondition(delayed.known && !delayed.fresh)
        precondition(delayed.service(53_000) == nil && delayed.known)
        precondition(delayed.service(53_001) != nil && !delayed.known)
        delayed.reset()
        precondition(!delayed.answer(late, at: 53_002))
        delayed.reading(received: 0, applied: 1 << 32)
        precondition(!delayed.fresh)
        print("W5 first commit at 5999/6000 ms, applied at 6001, 45 s expiry and clock wrap passed.")

        for commit: UInt64 in [4_999, 5_000, 5_001] {
            var watch = Self()
            let submitted = watch.service(0)!
            let accepted = watch.answer(submitted, received: 4_999, committed: commit, applied: 5_001)
            precondition(accepted == (commit == 4_999) && watch.known == accepted)
        }
        var interrupted = Self()
        let submitted = interrupted.service(0)!
        interrupted.reset()
        let replacement = interrupted.service(5_000)!
        precondition(!interrupted.answer(submitted, received: 4_999, committed: 4_999, applied: 5_001))
        precondition(!interrupted.known && interrupted.active == replacement)
        precondition(interrupted.answer(replacement, at: 5_002))
        print("W6 commit before, at and after deadline, late decode and reset passed with supplied times.")

        for arrival: UInt64 in [14_999, 15_001] {
            var reader = Self(limit: 3)
            var starts = [UInt64]()
            for tick in stride(from: UInt64(0), through: 15_000, by: 1_000) {
                if tick == 15_000 && arrival < tick {
                    reader.reading(received: arrival, applied: arrival)
                }
                if tick == 1_000 { reader.request(); reader.request() }
                if let next = reader.service(tick) { starts.append(next.start) }
            }
            if arrival > 15_000 {
                reader.reading(received: arrival, applied: arrival)
                if let next = reader.service(arrival) { starts.append(next.start) }
            }
            precondition(starts == [0, 5_000, 10_000, max(15_000, arrival)] && reader.exhausted == 1)
            reader.reading(received: 15_002, applied: 15_002)
            precondition(reader.service(15_002) == nil)
        }
        var pending = Self()
        let old = pending.service(0)!
        precondition(pending.answer(old, at: 1))
        let prior = pending.service(6_000)!
        pending.reading(received: 7_000, applied: 7_000)
        precondition(!pending.answer(prior, at: 7_001))
        precondition(pending.service(10_999) == nil)
        let after = pending.service(11_000)!
        precondition(!pending.answer(prior, at: 11_001))
        precondition(pending.answer(after, at: 11_002))

        var silent = Self()
        precondition(silent.service(0, canSend: false) == nil)
        for second in 1...110 {
            let now = UInt64(second) * 1_000
            let round = silent.service(now)
            precondition((round != nil) == (second <= 96 && second % 5 == 1))
        }
        precondition(silent.active == nil && silent.exhausted == 1)
        silent.reading(received: 110_001, applied: 110_001)
        let current = silent.service(110_001)!
        silent.reset()
        precondition(!silent.answer(current, at: 110_002))
        precondition(silent.service(115_000) == nil && silent.service(115_001) != nil)
        print("W7 coalescing, offline skip, 3/20 round exhaustion, early and late return passed.")
    }
}
