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
    enum Exit: CaseIterable { case scope, cancel, race, stop, close, ingress }

    static func teardown(_ runtime: AxolotyRuntime, _ peer: LinkedPeer, _ cause: Exit) async throws(ControlFailure) {
        let ready = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let task = Task {
            try await runtime.withOrderedReader(
                objectTypes: types, sourceID: sender, objectID: sensor, channel: readings, limits: limits
            ) { reader -> (Reader, Reader.Change?) in
                _ = try await reader.startWindow()
                let id = await peer.publication()
                ready.continuation.yield(id)
                ready.continuation.finish()
                if cause == .scope { return (reader, nil) }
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
            case .scope, .cancel: precondition(result == nil)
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
            // Pass the 100 ms link settling interval without any more frames.
            if cause == .cancel { try await Task.sleep(for: .milliseconds(250)) }
            let stats = await runtime.diagnosticsSnapshot()
            let sends = await peer.count
            let state = await runtime.state()
            precondition(stats.pendingRequests == 0 && sends == 1)
            if cause == .ingress {
                precondition(stats.ingressSaturation == 1 && state == .stopped)
            } else if cause != .stop && cause != .close {
                precondition(state == .running)
            }
            print("Ordered L3 exit=\(cause) sends=\(sends) pending=\(stats.pendingRequests) ingress=\(stats.ingressSaturation)")
        } catch {
            throw ControlFailure(detail: "ordered teardown \(cause): \(error)")
        }
    }
}
#endif
