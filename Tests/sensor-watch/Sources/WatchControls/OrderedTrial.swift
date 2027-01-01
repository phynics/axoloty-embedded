// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if ORDERED_READER
@_spi(AxolotyExperimental) import Axoloty
import AxolotyWire

typealias Reader = RuntimeOrderedReader

extension Reader {
    func read() async throws(Failure) -> Batch {
        guard let batch = try await next() else { fatalError("unexpected end of reader") }
        return batch
    }

    func expectGap(_ cause: Limit) async throws(Failure) {
        let terminal = try await read()
        let end = try await next()
        precondition(terminal.change == .gap(cause) && terminal.event == nil && end == nil)
    }
}

enum OrderedTrial {
    static let query = discover
    static let types = ["axoloty.sensor.Node"]
    static let sender = UUID16(parsing: source)!
    static let sensor = UUID16(parsing: "32400000-0000-4000-8000-000000000102")!
    static let readings = "sensor-readings"
    static let limits = Reader.Limits(keys: 1, batches: 8, changes: 8, bytes: 8192)

    static func run(builder: RuntimeBuilder, shared: RuntimeBuilder) async throws(ControlFailure) {
        print("Ordered strides reader=\(MemoryLayout<Reader>.stride) key=\(MemoryLayout<Reader.Key>.stride) batch=\(MemoryLayout<Reader.Batch>.stride)")
        print("Ordered W3 payloads request=\(discover.count) unread=\(object().count * 2) reading=\(object(reading: 1).count)")
        let peer = Loopback()
        do {
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: peer)
            try await runtime.withRunning { runtime in
                try await reconnect(runtime, peer)
                try await overflow(runtime, peer)
                let stats = await runtime.diagnosticsSnapshot()
                precondition(stats.pendingRequests == 0 && stats.transportFailures == 1)
                try await localLimits(runtime, peer)
                try await membership(runtime, peer, replaced: false)
                try await recovery(runtime, peer)
                try await silentDeadline(runtime, peer)
                for id: UInt8 in [1, 2] { try await unseenDeparture(runtime, peer, naming: id) }
            }
            let managed = try RuntimeBuilder(
                sourceID: builder.sourceID, namespace: builder.namespace, capacities: builder.capacities,
                presence: RuntimePresenceConfiguration()
            )
            let owner = Loopback()
            let leased = AxolotyRuntime(definition: try managed.finish(), transport: owner)
            try await leased.start()
            try await membership(leased, owner, replaced: true)
            try await renew(leased, owner)
            await leased.close()
            try await sameTick(managed.finish())
            try await commitTimes(builder.finish())
            let carrier = Loopback()
            let hosted = AxolotyRuntime(definition: try shared.finish(), transport: carrier)
            try await hosted.start()
            // Consume the scripted first-send Advertise before filling the pool.
            let prime = try await hosted.collect(.discover(payload: discover), limit: 1, deadline: .now + .seconds(5))
            precondition(prime.completion == .limitReached)
            try await pressure(hosted, carrier)
            try await sharedKeys(hosted, carrier)
            await hosted.close()
            for full in [false, true] {
                let linked = LinkedPeer()
                let reporting = AxolotyRuntime(definition: try builder.finish(), transport: linked)
                try await reporting.start()
                try await repeats(reporting, linked, full: full)
                if !full {
                    try await collector(reporting, linked)
                    try await deadline(reporting, linked)
                }
                await reporting.close()
            }
            for cause in Exit.allCases {
                let linked = LinkedPeer()
                let isolated = AxolotyRuntime(definition: try builder.finish(), transport: linked)
                try await isolated.start()
                try await teardown(isolated, linked, cause)
                await isolated.close()
            }
            for first in [false, true] {
                let carrier = Loopback()
                let fresh = AxolotyRuntime(definition: try builder.finish(), transport: carrier)
                try await fresh.start()
                try await immediate(fresh, carrier, first: first)
                await fresh.close()
            }
        } catch {
            throw ControlFailure(detail: "ordered reader: \(error)")
        }
    }

    // The observation is a test barrier. It witnesses the first Resolve
    // without taking anything from the paused reader.
    static func reconnect(_ runtime: AxolotyRuntime, _ peer: Loopback) async throws(ControlFailure) {
        do {
            try await runtime.withOrderedReader(
                objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
            ) { reader in
                try await runtime.observe(.family(.resolve), from: .peers, overflow: .lossSensitive(capacity: 1)) { replies in
                    var witness = replies.makeAsyncIterator()
                    let start = try await reader.startWindow()
                    let old = start.ordinal
                    precondition(old == 1)
                    do {
                        _ = try await reader.discover(payload: discover, timeoutMS: 5_000)
                        fatalError("second simultaneous request")
                    } catch Reader.Failure.busy {}
                    let reply = await witness.next()
                    precondition(reply?.value == object() && reply?.context.sourceID == sender)
                    // Start empty. Interruption and resume alone cost two
                    // batches, even with no new application traffic.
                    let one = Reader.Limits(keys: 1, batches: 1, changes: 8, bytes: 8192)
                    try await runtime.withOrderedReader(
                        objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: one
                    ) { paused in
                        await peer.interruptAndWaitForRecovery(runtime)
                        try await paused.expectGap(.batches)
                    }
                    let current = try await reader.discover(payload: discover, timeoutMS: 5_000)
                    let reset = try await reader.read()
                    let resume = try await reader.read()
                    let next = try await reader.read()
                    let answer = try await reader.read()
                    // The two discarded ordinals were the Advertise and Resolve.
                    precondition(reset.change == .interrupted && reset.ordinal == old + 3)
                    precondition(reset.generation == start.generation + 1 && reset.event == nil)
                    precondition(resume.change == .resumed && resume.event == nil)
                    precondition(next.change == .started(deadlineMS: next.commitMS + 5_000))
                    precondition(next.ordinal == current && next.round == current)
                    guard case .answered(let key) = answer.change else { fatalError("missing new Resolve") }
                    precondition(key.objectID == sensor && key.sourceID == sender && answer.round == current)
                    precondition(answer.event?.value == object() && answer.event?.context.correlationID != reply?.context.correlationID)
                    for (offset, batch) in [reset, resume, next, answer].enumerated() {
                        precondition(batch.lifetime == start.lifetime && batch.generation == reset.generation)
                        precondition(batch.ordinal == reset.ordinal + UInt64(offset))
                    }
                    let stale = await reader.isCurrent(start)
                    let valid = await reader.isCurrent(answer)
                    precondition(!stale && valid)
                    try await reader.complete(next)
                    print("Ordered W3 automatic reconnect rounds=\(old),\(current) reset=\(reset.ordinal) generation=\(reset.generation) discarded=2 oneSlot=gap")
                }
            }
            let sends = await peer.sendCount
            precondition(sends == 2)
        } catch {
            throw ControlFailure(detail: "ordered reconnect: \(error)")
        }
    }

    static func overflow(_ runtime: AxolotyRuntime, _ peer: Loopback) async throws(ControlFailure) {
        do {
            try await runtime.withOrderedReader(
                objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
            ) { independent in
                let one = Reader.Limits(keys: 1, batches: 1, changes: 1, bytes: 8192)
                try await runtime.withOrderedReader(
                    objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: one
                ) { paused in
                    for n: UInt8 in [1, 2] {
                        await peer.reading(n)
                        let value = try await independent.read()
                        precondition(value.event?.value == object(reading: n))
                    }
                    try await paused.expectGap(.batches)
                }
                await peer.reading(3)
                let third = try await independent.read()
                precondition(third.event?.value == object(reading: 3))
                print("Ordered L1 unread=0 gaps=1 end=true independent=3")
            }
        } catch {
            throw ControlFailure(detail: "ordered overflow: \(error)")
        }
    }
}
#endif
