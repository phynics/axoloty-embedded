// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if ORDERED_READER
@_spi(AxolotyExperimental) import Axoloty

extension Loopback {
    // Feed the unpaced transport synchronously, without suspending between
    // callbacks. This Channel cannot fill the sensor reader's own queue.
    func burst() {
        let bytes = object(reading: 1)
        for _ in 0..<256 { inject("CHN:burst/" + source, bytes) }
    }
}

extension OrderedTrial {
    enum Exit: CaseIterable { case scope, cancel, timed, retry, race, stop, close, ingress }

    static func teardown(_ runtime: AxolotyRuntime, _ peer: LinkedPeer, _ cause: Exit) async throws(ControlFailure) {
        let ready = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let ticks = AsyncStream<UInt64>.makeStream(bufferingPolicy: .bufferingOldest(1))
        if cause == .retry { ticks.continuation.yield(1_000) }
        let task = Task {
            try await runtime.withOrderedReader(
                objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
            ) { reader -> (Reader, Reader.Change?) in
                _ = try await reader.startWindow()
                let id = await peer.publication()
                if cause == .retry {
                    // Service one injected tick. Only cancellation can
                    // release the wait for the next one during silence.
                    var policy = RecoveryControl()
                    precondition(policy.service(0) != nil)
                    var clock = ticks.stream.makeAsyncIterator()
                    guard let first = await clock.next() else { fatalError("missing first tick") }
                    precondition(policy.service(first) == nil && policy.active != nil)
                    ready.continuation.yield(id)
                    ready.continuation.finish()
                    let next = await clock.next()
                    precondition(next == nil && Task.isCancelled)
                    return (reader, nil)
                }
                ready.continuation.yield(id)
                ready.continuation.finish()
                if cause == .scope { return (reader, nil) }
                if cause == .timed {
                    guard case .end = try await reader.next(untilMS: reader.nowMS + 60_000) else {
                        fatalError("a cancelled timed read must end the reader")
                    }
                    return (reader, nil)
                }
                return (reader, try await reader.next()?.change)
            }
        }
        do {
            var signal = ready.stream.makeAsyncIterator()
            guard let id = await signal.next() else { fatalError("missing send") }
            if cause != .scope {
                let snapshot = await runtime.diagnosticsSnapshot()
                precondition(snapshot.pendingRequests == 1)
            }
            switch cause {
            case .scope: break
            case .retry: task.cancel()
            case .timed:
                while await runtime.orderedReaderSnapshot().timedReads == 0 { await Task.yield() }
                task.cancel()
            case .cancel:
                var links = await runtime.linkCounts().makeAsyncIterator()
                let initial = await links.next()
                await peer.addLink()
                let linked = await links.next()
                precondition(initial == 0 && linked == 1)
                task.cancel()
            case .race:
                async let reply: Void = peer.carrier.inject("RSV/" + source + "/" + id, object())
                task.cancel()
                await reply
            case .stop: await runtime.stop()
            case .close: await runtime.close()
            case .ingress: await peer.carrier.burst()
            }
            let (reader, result) = try await task.value
            switch cause {
            case .scope, .cancel, .timed: precondition(result == nil)
            case .retry:
                guard case .terminated = ticks.continuation.yield(5_000) else { fatalError("retry clock still attached") }
                precondition(result == nil)
            case .race:
                if let result {
                    guard case .answered(let key) = result else { fatalError("unexpected race result") }
                    precondition(key.sourceID == sender && key.objectID == sensor)
                }
            case .stop, .close: precondition(result == .stopped)
            case .ingress:
                precondition(result == .failed)
                // Failure schedules automatic shutdown. Join it before
                // sampling state, as .failed is only a transition.
                await runtime.stop()
            }
            let end = try await reader.next()
            precondition(end == nil)
            await runtime.orderedReaderSnapshot().expectEmpty()
            let stats = await runtime.diagnosticsSnapshot()
            let sends = await peer.count
            let state = await runtime.state()
            precondition(stats.pendingRequests == 0 && stats.acceptedRequests == 1)
            if cause == .cancel || cause == .timed || cause == .retry { precondition(stats.cancelledRequests == 1) }
            // A link report can race cancellation. A repeat already sent
            // must reuse the wire ID. A quiet interval cannot prove release.
            if cause == .cancel && sends == 2 {
                let repeated = await peer.publication()
                precondition(repeated == id)
            } else {
                precondition(sends == 1)
            }
            if cause == .ingress {
                precondition(stats.ingressSaturation == 1 && state == .stopped)
            } else if cause != .stop && cause != .close {
                precondition(state == .running)
            }
            print("Ordered L3 exit=\(cause) sends=\(sends) pending=\(stats.pendingRequests) cancelled=\(stats.cancelledRequests) ingress=\(stats.ingressSaturation)")
        } catch {
            throw ControlFailure(detail: "ordered teardown \(cause): \(error)")
        }
    }
}
#endif
