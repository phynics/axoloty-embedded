// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
import AxolotyObjectModel
import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyWire

@main
enum PresenceHostTest {
    static func objectTypeBeforeDirect() {
        var owner = PresenceSession(owner: true, epoch: 17, startMS: 200)
        var observer = PresenceSession(owner: false, epoch: 11, startMS: 200)
        let alternate: StaticString = "axoloty/1/presence/ADV::coaty.IoSource/32400000-0000-4000-8000-000000000001"
        precondition(owner.advertise(.leased, now: 200) { topic, length, payload, count in
            let bytes = ByteSlice(bytes: payload, length: Int(count))
            let copy = try! BorrowedProtocolFrame(
                topic: TopicView(topicBytes: alternate.utf8Start, length: alternate.utf8CodeUnitCount),
                payload: bytes
            )
            precondition(copy.routingKey.sourceID == PresenceObject.leased.owner)
            precondition(observer.runtime.receive(copy, nowMS: 200) == .ignored)
            precondition(observer.runtime.actionCount == 0 && observer.runtime.state.activeObjects == 0)

            let direct = try! BorrowedProtocolFrame(
                topic: TopicView(topicBytes: topic, length: Int(length)), payload: bytes
            )
            precondition(observer.runtime.receive(direct, nowMS: 201) == .accepted)
            var deliveries = 0
            observer.runtime.drain { action in
                if case .deliver = action { deliveries += 1 }
            }
            return deliveries == 1 && observer.slots == 4
        })
    }

    static func fullTableDeliversWithoutTracking() {
        var owner = PresenceSession(owner: true, epoch: 17, startMS: 200)
        var observer = PresenceSession(owner: false, epoch: 11, startMS: 200)
        let definition = try! StaticRuntimeDefinition<256>(
            registryID: ObjectID(uuid: PresenceObject.actor.owner), maximumObjects: 1,
            wireCodec: WireCodec(profile: .axoloty1CBOR), presencePolicy: .enabled
        )
        observer.runtime = PresenceRuntime(
            definition: definition, routeClassifier: ExactProtocolRouteClassifier(externalRoute: "")
        )
        precondition(observer.advertise(.actor, now: 200) { _, _, _, _ in true })
        precondition(observer.slots == 1)
        // Without space for the peer, even a same-epoch refresh is delivered anew.
        let refresh = 201 + PresenceSchedule.intervalMS
        for now in [201, refresh] {
            precondition(owner.advertise(.leased, now: now) { topic, length, payload, count in
                observer.receive(topic: topic, length: Int(length), payload: payload,
                                 count: Int(count), now: now) == .announced
            })
            precondition(observer.runtime.state.activeObjects == 1 && observer.slots == 1)
        }
        precondition(observer.runtime.expirePresence(nowMS: refresh + PresenceSchedule.leaseMS) == nil)
        precondition(observer.slots == 1)
    }

    static func main() {
        objectTypeBeforeDirect()
        fullTableDeliversWithoutTracking()
        var owner = PresenceSession(owner: true, epoch: 17, startMS: 200)
        var observer = PresenceSession(owner: false, epoch: 11, startMS: 200)
        let accept: PresencePublish = { _, _, _, _ in true }
        precondition(observer.advertise(.actor, now: 200, publish: accept))
        func transfer(_ object: PresenceObject, _ now: UInt32, _ expected: PresenceReceipt) {
            precondition(owner.advertise(object, now: now) { topic, length, payload, count in
                observer.receive(topic: topic, length: Int(length), payload: payload, count: Int(count), now: now) == expected
            })
        }
        transfer(.control, 200, .control)
        transfer(.leased, 201, .announced)
        precondition(observer.slots == 7)
        precondition(observer.associate(now: 202, publish: accept))
        precondition(observer.runtime.state.activeAssociations == 1)
        owner.runtime.suspendPresence()
        owner.runtime.resumePresence(nowMS: 4_000)
        transfer(.leased, 4_000, .renewed)
        precondition(!owner.schedule.due(at: 5_199) && owner.schedule.due(at: 5_200))
        precondition(owner.schedule.due(at: 18_000) && owner.schedule.nextMS == 20_200)
        precondition(!owner.schedule.due(at: 18_000))
        transfer(.leased, 20_200, .renewed)
        precondition(observer.runtime.expirePresence(nowMS: 65_199) == nil)
        let expired = observer.runtime.expirePresence(nowMS: 65_200)
        precondition(expired?.sourceID == PresenceObject.leased.owner && expired?.objectID == PresenceObject.leased.id)
        precondition(observer.slots == 3 && observer.runtime.state.activeAssociations == 1)
        precondition(observer.runtime.expirePresence(nowMS: 120_000) == nil)
        owner = PresenceSession(owner: true, epoch: 18, startMS: 0)
        transfer(.control, 121_000, .control)
        transfer(.leased, 121_001, .announced)
        precondition(observer.slots == 7 && observer.peerEpoch == 18 && observer.runtime.state.activeAssociations == 1)
        owner = PresenceSession(owner: true, epoch: 19, startMS: 0)
        transfer(.leased, 130_001, .released)
        precondition(observer.slots == 7 && observer.peerEpoch == 19 && observer.runtime.state.activeAssociations == 0)
        print("presence-host-test passed")
    }
}
