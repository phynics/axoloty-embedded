// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// One provisioned source/object pair. The test supplies executor commit
/// ordinals. Delivery order on separate public streams cannot supply them.
struct MembershipControl {
    enum Evidence { case announcement, provisional }
    let key: SourceEvidence.Key
    private(set) var evidence: Evidence?
    private var revision = 0
    private var ended = 0

    struct Timer {
        let revision: Int
        let due: UInt64
    }

    mutating func announce(at time: UInt64, ordinal: Int) -> Timer {
        precondition(ordinal > revision)
        revision = ordinal
        evidence = .announcement
        return Timer(revision: revision, due: time + 45_000)
    }

    mutating func expire(_ timer: Timer, at time: UInt64, ordinal: Int) {
        guard time >= timer.due, timer.revision == revision else { return }
        end(at: ordinal)
    }

    mutating func end(at ordinal: Int) {
        guard evidence != nil, ordinal > revision else { return }
        evidence = nil
        revision = ordinal
        ended = ordinal
    }

    mutating func resolve(_ answer: SourceEvidence.Key, started: Int, ordinal: Int) {
        guard answer == key, started > ended, ordinal > revision, ordinal > started else { return }
        revision = ordinal
        evidence = .provisional
    }

    static func check(primary: SourceEvidence.Key, sibling: SourceEvidence.Key) {
        for origin in [UInt64(0), UInt64(UInt32.max) - 44_999] {
            for expiryFirst in [true, false] {
                var watch = Self(key: primary)
                let old = watch.announce(at: origin, ordinal: 1)
                precondition(old.due == origin + 45_000)
                if expiryFirst {
                    watch.expire(old, at: old.due, ordinal: 2)
                    precondition(watch.evidence == nil)
                }
                _ = watch.announce(at: old.due, ordinal: 3)
                watch.expire(old, at: old.due, ordinal: 4)
                watch.end(at: 2)
                precondition(watch.evidence == .announcement)
                watch.end(at: 5)
                precondition(watch.evidence == nil)
            }
        }
        // The fixture maps a wrong type to the same end as a withdrawal.
        for replacement in [false, true] {
            var first = Self(key: primary)
            var other = Self(key: sibling)
            first.end(at: 1)
            precondition(first.evidence == nil)
            _ = first.announce(at: 10, ordinal: 2)
            precondition(first.evidence == .announcement)
            let round = 3
            if replacement {
                first.replace(type: "other", at: 4)
            } else {
                first.end(at: 4)
            }
            first.resolve(primary, started: round, ordinal: 5)
            other.resolve(sibling, started: round, ordinal: 6)
            precondition(first.evidence == nil && other.evidence == .provisional)
            first.resolve(sibling, started: 7, ordinal: 8)
            precondition(first.evidence == nil)
            first.resolve(primary, started: 7, ordinal: 9)
            precondition(first.evidence == .provisional)
        }
        print("W2/W4 supplied order, wrap, replacement, withdrawal and new round passed.")
        print("Fixed membership stride in bytes: \(MemoryLayout<Self>.stride).")
    }

    private mutating func replace(type: String, at ordinal: Int) {
        if type != "axoloty.sensor.Node" { end(at: ordinal) }
    }
}
