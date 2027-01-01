// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyExperimental) import Axoloty
import AxolotyWire
import Foundation

actor Watch {
    private let reader: Reader
    private let runtime: AxolotyRuntime
    private let binding: Binding
    private let attached: UInt64
    private var lifetime: UUID16?
    private var previousBatch: UInt64 = 0
    private var ordinal: UInt64 = 0
    private var lastCommit: UInt64
    private var generation: UInt64 = 0, epoch: UInt64 = 0
    private var boundary: UInt64
    private var connected = true
    private var lastReceipt: UInt64
    private var lastSequence: UInt32?
    private var stale = false, firstInGeneration = true, needsReturn = false
    private var validUntil: UInt64?
    private var requested = true, submitting = false
    private var lastStart: UInt64?
    private var attempts = 0, exhausted = 0
    private var nextSample: UInt64 = 0, lastTick: UInt64, maxTimerGap: UInt64 = 0
    private var duplicates = 0, regressions = 0, discarded = 0, accepted = 0
    private var peakRequests = 0, peakBytes = 0
    private var returnedOrdinal: UInt64?, seenOrdinal: UInt64?
    private var busyReading = false, closing = false
    private var totalAttempts = 0
    private struct Round {
        let ordinal: UInt64, id: String, generation: UInt64, start: UInt64
    }
    private var open: Round?
    private var afterReading: UInt64 = 0

    init(_ reader: Reader, _ runtime: AxolotyRuntime, _ binding: Binding, _ attached: UInt64) {
        self.reader = reader
        self.runtime = runtime
        self.binding = binding
        self.attached = attached
        lastReceipt = attached
        boundary = attached
        lastCommit = attached
        lastTick = attached
    }

    // Avoid cancelling next() while an admission is in flight. Core can
    // discard the only start marker when cancellation detaches the reader.
    func prepareToClose() async {
        closing = true
        let limit = now() + 1000
        while submitting && now() < limit {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    func run() async -> UInt64 {
        let timer = Task { await self.service() }
        do {
            while let batch = try await reader.next() {
                busyReading = true
                await apply(batch)
                busyReading = false
            }
        } catch { fail("ordered reader \(error)") }
        let through = now()
        guard Task.isCancelled else { fail("reader unexpectedly ended") }
        timer.cancel()
        await timer.value
        guard !submitting && returnedOrdinal == seenOrdinal else { fail("missing start marker at close") }
        return through
    }

    private func record(_ kind: String, at commit: UInt64, received: UInt64? = nil,
                        batch: Reader.Batch? = nil, _ fields: [String: Any] = [:]) {
        let applied = now()
        let receipt = received ?? commit
        guard receipt >= attached, receipt <= commit, commit >= lastCommit, applied >= commit else {
            fail("clock/order violation \(kind), \(receipt), \(commit), \(applied), prior \(lastCommit)")
        }
        lastCommit = commit
        ordinal += 1
        var row = fields
        row["kind"] = kind
        row["generation"] = generation
        row["epoch"] = epoch
        row["ordinal"] = ordinal
        row["received"] = receipt
        row["committed"] = commit
        row["applied"] = applied
        if let batch {
            row["coreOrdinal"] = batch.ordinal
            row["coreLifetime"] = uuid(batch.lifetime)
        }
        emit(row)
    }

    private func invalidate(_ t: UInt64) {
        generation += 1
        firstInGeneration = true
        boundary = t
        requested = true
        validUntil = nil
        afterReading = 0
    }

    // The timer runs through offline periods. Check the same deadline at
    // every input commit, before applying it, including a first reading.
    private func expire(_ t: UInt64) {
        if !stale && t >= lastReceipt + 6000 {
            stale = true
            needsReturn = true
            invalidate(t)
            record("stale", at: t)
        }
        if let expiry = validUntil, t >= expiry {
            validUntil = nil
            requested = true
        }
    }

    private func submit() async {
        let attemptID = unique()
        let called = now()
        submitting = true
        totalAttempts += 1
        attempts += 1
        binding.arm()
        do {
            let ordinal = try await reader.discover(payload: query, timeoutMS: 5000)
            returnedOrdinal = ordinal
            if !submitting && seenOrdinal != ordinal { fail("start ordinal mismatch") }
        } catch {
            let t = now()
            binding.refused()
            submitting = false
            lastStart = t
            record("discover", at: t, received: called,
                   ["id": attemptID, "idOrigin": "local-refusal", "admitted": false,
                    "reason": String(describing: error)])
        }
    }

    private func service() async {
        while !Task.isCancelled {
            // A returned batch is applied as one turn, including its clock
            // and the UUID lookup. Never overtake an in-progress batch.
            let t = now()
            if !busyReading && !closing {
                maxTimerGap = max(maxTimerGap, t - lastTick)
                lastTick = t
                expire(t)
                if requested && open == nil && !submitting && (lastStart.map { t >= $0 + 5000 } ?? true) {
                    if attempts >= 20 {
                        exhausted += 1
                        requested = false
                        attempts = 0
                    } else if connected {
                        await submit()
                    }
                }
            }
            if t >= nextSample && !Task.isCancelled {
                nextSample = t + 1000
                let d = await runtime.diagnosticsSnapshot()
                sample(d)
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func sample(_ d: RuntimeDiagnostics) {
        // The executor can publish its snapshot before next() returns
        // .started. There is exactly one caller and at most one open round.
        peakRequests = max(peakRequests, d.pendingRequests, d.acceptedRequests == 0 ? 0 : 1)
        var row: [String: Any] = [
            "kind": "resources", "at": now(), "lifecycle": String(describing: d.lifecycleState),
            "pendingRequests": d.pendingRequests, "acceptedRequests": d.acceptedRequests,
            "rejectedRequests": d.rejectedRequests, "cancelledRequests": d.cancelledRequests,
            "expiredRequests": d.expiredRequests, "responsesReceived": d.responsesReceived,
            "transportFailures": d.transportFailures, "reconnects": d.reconnects,
            "receivedFrames": d.receivedFrames, "publishedFrames": d.publishedFrames,
            "receiveDrops": d.receiveDrops, "oversizedSamples": d.oversizedSamples,
            "malformedFrames": d.malformedFrames, "possiblyLostFrames": d.possiblyLostFrames,
            "ingressSaturation": d.ingressSaturation, "dispatchSaturation": d.dispatchSaturation,
            "activeObjects": d.activeObjects, "peakRequests": peakRequests, "discoveryAttempts": totalAttempts,
            "peakObservedKeys": peakBytes == 0 ? 0 : 1, "acceptedReadings": accepted,
            "duplicates": duplicates, "regressions": regressions, "discarded": discarded,
            "exhausted": exhausted, "maxTimerGapMS": maxTimerGap, "peakDeliveredEnvelopeBytes": peakBytes,
            "readerStride": MemoryLayout<Reader>.stride, "keyStride": MemoryLayout<Reader.Key>.stride,
            "batchStride": MemoryLayout<Reader.Batch>.stride, "queryBytes": query.count,
            "peakUnreadBytes": NSNull(), "peakUnreadChanges": NSNull(), "peakRetainedKeys": NSNull()
        ]
        row["linkCount"] = d.linkCount
        for (key, value) in binding.counters() { row[key] = value }
        emit(row)
    }

    private func apply(_ batch: Reader.Batch) async {
        let t = batch.commitMS
        if lifetime == nil { lifetime = batch.lifetime }
        guard batch.lifetime == lifetime, batch.ordinal > previousBatch, t >= lastCommit else {
            fail("lost reader lifetime or order \(batch.change) at \(t), previous \(lastCommit)")
        }
        if batch.ordinal != previousBatch + 1 {
            fail("Core discarded unread markers or deliveries before \(batch.ordinal) after \(previousBatch)")
        }
        previousBatch = batch.ordinal
        expire(t)
        switch batch.change {
        case .interrupted:
            guard batch.generation == epoch + 1 else { fail("lost interruption") }
            epoch += 1
            connected = false
            open = nil
            attempts = 0
            invalidate(t)
            record("interrupt", at: t, batch: batch)
            return
        case .gap, .failed, .stopped:
            fail("terminal ordered reader \(batch.change)")
        default:
            guard batch.generation == epoch else { fail("unknown transport epoch") }
        }
        switch batch.change {
        case .resumed:
            connected = true
            diagnostic("resumed epoch=\(epoch) committed=\(t) coreOrdinal=\(batch.ordinal)")
        case .started(let deadline):
            guard submitting, open == nil, deadline == t + 5000, batch.round == batch.ordinal,
                  lastStart.map({ t >= $0 + 5000 }) ?? true else { fail("unexpected round start") }
            seenOrdinal = batch.ordinal
            lastStart = t
            peakRequests = 1
            var id = binding.takeID()
            while id == nil && now() < t + 900 && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1))
                id = binding.takeID()
            }
            guard let id else { fail("admitted round \(batch.ordinal) missing transport UUID") }
            submitting = false
            open = Round(ordinal: batch.ordinal, id: id, generation: generation, start: t)
            record("discover", at: t, batch: batch, ["id": id, "admitted": true, "idOrigin": "transport"])
        case .ended(let reason):
            if open?.ordinal == batch.round { open = nil }
            diagnostic("round \(batch.round ?? 0) \(reason) committed=\(t)")
        case .reading, .announced, .answered:
            await delivery(batch)
        case .removed:
            requested = true
            validUntil = nil
            afterReading = batch.ordinal
            diagnostic("sensor withdrawal at \(t)")
        case .displaced, .renewed:
            fail("unexpected sensor membership \(batch.change)")
        default: break
        }
    }

    private func delivery(_ batch: Reader.Batch) async {
        guard let event = batch.event, event.context.namespace == namespace,
              event.context.sourceID == sensor, event.context.provenance == .transport else {
            fail("unexpected event identity")
        }
        let t = batch.commitMS
        let r = receipt(event.context.receiptTimeMS, by: t)
        peakBytes = max(peakBytes, event.value.count)
        guard r >= boundary,
              let payload = Payload.decode(event.value, reading: event.family == .channel) else {
            discarded += 1
            diagnostic("discarded old receipt or invalid envelope ordinal=\(batch.ordinal) received=\(r)")
            return
        }
        guard await reader.isCurrent(batch) else {
            discarded += 1
            diagnostic("discarded superseded batch ordinal=\(batch.ordinal)")
            return
        }
        var fields: [String: Any] = ["source": sensorSource, "objectId": objectID,
                                   "coreType": "CoatyObject", "objectType": sensorType]
        switch batch.change {
        case .announced:
            guard event.family == .advertise, event.context.correlationID == nil else { fail("advertise metadata") }
            validUntil = r + 45_000
            fields["primary"] = true
            record("advertise", at: t, received: r, batch: batch, fields)
        case .answered:
            guard event.family == .resolve, let id = event.context.correlationID,
                  let round = open, round.ordinal == batch.round, uuid(id) == round.id,
                  round.generation == generation, r >= round.start, t < round.start + 5000,
                  now() < r + 45_000 else {
                discarded += 1
                diagnostic("discarded out-of-round answer at \(t)")
                return
            }
            fields["id"] = round.id
            if round.ordinal > afterReading {
                requested = false
                attempts = 0
                validUntil = r + 45_000
            }
            record("resolve", at: t, received: r, batch: batch, fields)
            open = nil
            await reader.finish(round: round.ordinal)
        case .reading:
            guard event.family == .channel, event.context.channelIdentifier == channel,
                  event.context.correlationID == nil, let seq = payload.sequence, let value = payload.value else {
                fail("channel metadata")
            }
            fields["channel"] = channel
            fields["sequence"] = seq
            fields["value"] = value
            guard now() < r + 6000 else {
                discarded += 1
                diagnostic("reading stale on application sequence=\(seq)")
                return
            }
            if seq == lastSequence {
                duplicates += 1
            } else {
                if let previous = lastSequence, seq < previous {
                    regressions += 1
                    diagnostic("sequence regression \(previous) to \(seq), boot unknown")
                    fields["sequenceRegressed"] = true
                    // Only the external ledger can establish a reboot.
                    if !stale {
                        record("reading", at: t, received: r, batch: batch, fields)
                        return
                    }
                }
                if needsReturn || (firstInGeneration && t >= attached + 6000) {
                    afterReading = batch.ordinal
                    attempts = 0
                    requested = true
                    validUntil = nil
                }
                firstInGeneration = false
                needsReturn = false
                lastSequence = seq
                lastReceipt = r
                stale = false
                accepted += 1
            }
            record("reading", at: t, received: r, batch: batch, fields)
        default: fail("unexpected delivery")
        }
    }
}
