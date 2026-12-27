// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if AXOLOTY_PRESENCE_CHECK
import AxolotyObjectModel
import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyWire

/// One local actor and two peer slots. The first returning source has to use
/// the slot that expired. All three envelopes are canonical, one route each.
typealias PresenceRuntime = StaticRuntime<3, 256>
typealias PresencePublish = (UnsafePointer<UInt8>, Int32, UnsafePointer<UInt8>, Int32) -> Bool

struct PresenceSchedule {
    static let leaseMS: UInt32 = 45_000
    static let intervalMS: UInt32 = 5_000
    private(set) var nextMS: UInt64

    init(startMS: UInt64) { nextMS = startMS + UInt64(Self.intervalMS) }

    /// Skip missed periods without bursting or moving the boot-time phase.
    mutating func due(at now: UInt64) -> Bool {
        guard now >= nextMS else { return false }
        let interval = UInt64(Self.intervalMS)
        nextMS += ((now - nextMS) / interval + 1) * interval
        return true
    }
}

private func presenceSlice(_ value: StaticString) -> ByteSlice {
    ByteSlice(bytes: value.utf8Start, length: value.utf8CodeUnitCount)
}

enum PresenceObject {
    case leased, control, actor

    var id: UUID16 {
        switch self {
        case .leased: StaticDeviceAgent.sourceAId
        case .control: StaticDeviceAgent.sourceBId
        case .actor: StaticDeviceAgent.actorBId
        }
    }

    // The control is an independent logical peer carried by the owner board.
    var owner: UUID16 {
        switch self {
        case .leased: StaticDeviceAgent.agentAId
        case .control: StaticDeviceAgent.objectAId
        case .actor: StaticDeviceAgent.agentBId
        }
    }

    func encode(into buffer: UnsafeMutablePointer<UInt8>, epoch: UInt32) -> Int? {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 160) { body in
            let codec = WireCodec(profile: .axoloty1CBOR)
            var object = codec.writer(buffer: body.baseAddress!, capacity: body.count)
            var envelope = codec.writer(buffer: buffer, capacity: PresenceRuntime.maximumPayloadBytes)
            do throws(WireEncodeError) {
                try object.beginObject()
                try object.writeStringField("coreType", presenceSlice(self == .actor ? "IoActor" : "IoSource"))
                try object.writeUUIDField("objectId", id)
                try object.writeStringField("objectType", presenceSlice(self == .actor ? "coaty.IoActor" : "coaty.IoSource"))
                try object.writeStringField("name", presenceSlice("presence"))
                try object.endObject()
                try envelope.beginObject()
                try envelope.writeRawField("object", ByteSlice(bytes: body.baseAddress!, length: object.position))
                if self == .leased {
                    try envelope.writeIntField("leaseMs", Int(PresenceSchedule.leaseMS))
                    try envelope.writeIntField("ownerEpoch", Int(epoch))
                }
                try envelope.endObject()
                return envelope.position
            } catch { return nil }
        }
    }
}

enum PresenceReceipt {
    case control, announced, renewed, released
}

/// The runtime and its caller-owned schedule live for one boot, across carrier
/// sessions. Only the owner connects through the outage relay.
struct PresenceSession: ~Copyable {
    var runtime: PresenceRuntime
    var schedule: PresenceSchedule
    let epoch: UInt32
    private(set) var peerEpoch: UInt32 = 0

    init(owner: Bool, epoch: UInt32, startMS: UInt64) {
        self.epoch = epoch
        schedule = PresenceSchedule(startMS: startMS)
        let definition = try! StaticRuntimeDefinition<256>(
            registryID: ObjectID(uuid: owner ? PresenceObject.leased.owner : PresenceObject.actor.owner),
            wireCodec: WireCodec(profile: .axoloty1CBOR), presencePolicy: .enabled
        )
        runtime = PresenceRuntime(definition: definition, routeClassifier: ExactProtocolRouteClassifier(externalRoute: ""))
    }

    /// Identity mask, so a delivered but untracked object cannot pass a slot check.
    var slots: UInt32 {
        var projection = ProtocolFixedStateSnapshot<3>()
        runtime.copyState(into: &projection)
        var mask: UInt32 = 0
        for index in 0..<projection.activeObjectCount {
            let id = projection.activeObjectIDs[index]
            if id == PresenceObject.actor.id { mask |= 1 }
            if id == PresenceObject.control.id { mask |= 2 }
            if id == PresenceObject.leased.id { mask |= 4 }
        }
        return mask
    }

    mutating func advertise(_ object: PresenceObject, now: UInt32, publish: PresencePublish) -> Bool {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: PresenceRuntime.maximumPayloadBytes) { storage in
            guard let count = object.encode(into: storage.baseAddress!, epoch: epoch) else { return false }
            let payload = ByteSlice(bytes: storage.baseAddress!, length: count)
            return send(.advertise(sourceID: object.owner, payload: payload), now: now, publish: publish)
        }
    }

    mutating func associate(now: UInt32, publish: PresencePublish) -> Bool {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: PresenceRuntime.maximumPayloadBytes) { storage in
            var writer = WireCodec(profile: .axoloty1CBOR).writer(buffer: storage.baseAddress!, capacity: storage.count)
            do throws(WireEncodeError) {
                try writer.beginObject()
                try writer.writeUUIDField("ioSourceId", PresenceObject.leased.id)
                try writer.writeUUIDField("ioActorId", PresenceObject.actor.id)
                try writer.writeStringField("associatingRoute", presenceSlice("axoloty/1/presence/IOV/32400000-0000-4000-8000-000000000021"))
                try writer.endObject()
            } catch { return false }
            let payload = ByteSlice(bytes: storage.baseAddress!, length: writer.position)
            return send(.associate(sourceID: PresenceObject.actor.owner, payload: payload, contextName: presenceSlice("presence")),
                        now: now, publish: publish)
        }
    }

    private mutating func send(_ operation: ProtocolLocalOperation, now: UInt32, publish: PresencePublish) -> Bool {
        guard runtime.send(operation, nowMS: now) == .accepted else { return false }
        var sent = false
        runtime.drain { action in
            guard case .publish(let publication) = action,
                  case .profile(let filter, let kind) = publication.target else { return }
            sent = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: WireBufferConfig.maxTopicLength) { topic in
                var route = TopicBuilder(buffer: topic.baseAddress!, capacity: topic.count)
                do throws(WireEncodeError) {
                    try route.writePrefix(.axoloty1CBOR)
                    try route.writeNamespace("presence")
                    try route.writeEventType(publication.routingKey.capability.wireEventType,
                                             filter: filter, filterKind: kind == .objectType ? .objectType : .direct)
                    try route.writeSourceId(publication.routingKey.sourceID)
                } catch { return false }
                return publication.payload.withBytes { bytes, count in
                    publish(topic.baseAddress!, Int32(route.position), bytes.assumingMemoryBound(to: UInt8.self), Int32(count))
                }
            }
        }
        return sent
    }

    mutating func receive(topic: UnsafePointer<UInt8>, length: Int, payload: UnsafePointer<UInt8>,
                          count: Int, now: UInt32) -> PresenceReceipt? {
        let view = TopicView(topicBytes: topic, length: length)
        let reader = WireCodec(profile: .axoloty1CBOR).reader(bytes: payload, length: count)
        guard let frame = try? BorrowedProtocolFrame(topic: view, payload: ByteSlice(bytes: payload, length: count)),
              frame.routingKey.capability == .advertise,
              let envelope = try? AdvertiseWireData(from: reader) else { return nil }
        let id = envelope.object.withBytes { bytes, length in
            WireCodec(profile: .axoloty1CBOR).reader(
                bytes: bytes.assumingMemoryBound(to: UInt8.self), length: length
            ).readUUID("objectId")
        }
        let control = id == PresenceObject.control.id && frame.routingKey.sourceID == PresenceObject.control.owner
        if control {
            guard envelope.leaseMS == nil, envelope.ownerEpoch == nil else { return nil }
        } else {
            guard id == PresenceObject.leased.id, frame.routingKey.sourceID == PresenceObject.leased.owner,
                  envelope.leaseMS == Int(PresenceSchedule.leaseMS), envelope.ownerEpoch != nil else { return nil }
        }
        let result = runtime.receive(frame, nowMS: now)
        var delivered = false
        var removed = false
        runtime.drain { action in
            if case .deliver = action { delivered = true }
            if case .associationChanged(let change) = action, case .removed = change.change { removed = true }
        }
        if control {
            return (result == .accepted && delivered) || result == .rejected(.duplicate) ? .control : nil
        }
        guard result == .accepted, let ownerEpoch = envelope.ownerEpoch else { return nil }
        peerEpoch = UInt32(ownerEpoch)
        if !delivered { return .renewed }
        return removed ? .released : .announced
    }
}
#endif
