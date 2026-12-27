// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// Consumer control for L1. The projection sees a whole change batch
/// before the application reads it. Stock scopes do not promise this cut.
struct PausedReader {
    struct Change: Equatable {
        let key: Int
        let bytes: [UInt8]
    }

    enum Output: Equatable {
        case change(Change)
        case gap
    }

    let slots: Int
    let keys: Int
    let bytes: Int
    private var unread: [Change] = []
    private var terminal = false
    private var gapPending = false

    init(slots: Int = 8, keys: Int = 1, bytes: Int = 8192) {
        self.slots = slots
        self.keys = keys
        self.bytes = bytes
    }

    mutating func commit(_ batch: [Change]) {
        guard !terminal else { return }
        guard batch.count <= slots - unread.count,
              Set(unread.map(\.key) + batch.map(\.key)).count <= keys,
              unread.reduce(0, { $0 + $1.bytes.count }) + batch.reduce(0, { $0 + $1.bytes.count }) <= bytes else {
            unread.removeAll()
            terminal = true
            gapPending = true
            return
        }
        unread.append(contentsOf: batch)
    }

    mutating func next() -> Output? {
        if gapPending {
            gapPending = false
            return .gap
        }
        return unread.isEmpty ? nil : .change(unread.removeFirst())
    }

    static func checkBoundaries() {
        let first = Change(key: 1, bytes: [1])
        let second = Change(key: 2, bytes: [2])
        for (var paused, batch) in [
            (PausedReader(slots: 1), [first]),
            (PausedReader(bytes: 1), [first]),
            (PausedReader(keys: 1), [second]),
            (PausedReader(slots: 2, keys: 2), [first, second]),
        ] {
            paused.commit([first])
            paused.commit(batch)
            precondition(paused.next() == .gap && paused.next() == nil)
            paused.commit([first])
            precondition(paused.next() == nil)
        }
        var full = PausedReader(slots: 2, keys: 2, bytes: 2)
        full.commit([first, second])
        precondition(full.next() == .change(first) && full.next() == .change(second))
        print("L1 consumer projection yielded one terminal gap on slot, byte, key and multi-change overflow.")
    }
}
