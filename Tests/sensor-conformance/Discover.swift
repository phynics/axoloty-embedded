// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Compiled in the same file as SensorNodeSession so the host can enter its
// private frame handler before as well as after the startup Advertise.
import Foundation
import AxolotyObjectModel

struct Frame {
    let topic: String
    let payload: [UInt8]

    func withSlices<Result>(_ body: (ByteSlice, ByteSlice) -> Result) -> Result {
        Array(topic.utf8).withUnsafeBufferPointer { route in
            payload.withUnsafeBufferPointer { data in
                body(ByteSlice(bytes: route.baseAddress!, length: route.count),
                     ByteSlice(bytes: data.baseAddress!, length: data.count))
            }
        }
    }

    var admitted: Bool {
        withSlices { route, data in
            route.withBytes { key, length in
                data.withBytes { bytes, count in
                    #if canImport(_JSONCore)
                    axoloty_mqtt_event_classify(key, Int32(length), bytes, Int32(count), Int32(count), 0)
                        == AXOLOTY_MQTT_EVENT_ACCEPT
                    #else
                    axoloty_zenoh_sample_is_valid(key, Int32(length), bytes, Int32(count)) != 0
                    #endif
                }
            }
        }
    }

    var reply: [String: String] {
        payload.withUnsafeBufferPointer { data in
            let codec = WireCodec(profile: sensorNodeWireProfile())
            let reader = codec.reader(bytes: data.baseAddress!, length: data.count)
            let envelope = try! ResolveWireData(from: reader)
            let id = envelope.object.withBytes { ptr, size in
                codec.reader(bytes: ptr.assumingMemoryBound(to: UInt8.self), length: size).readUUID("objectId")
            }
            return ["topic": topic, "object": id.map { UUID(uuid: $0.bytes).uuidString.lowercased() } ?? "missing"]
        }
    }
}

// A synchronous ABI spy. Copy both buffers before the firmware reuses them.
private var publications: [Frame] = []

func withCarrier(_ body: (EmbeddedCapabilities) -> Void) {
    var platform = axoloty_platform_v1()
    platform.abi_version = AXOLOTY_PLATFORM_ABI_V1
    platform.struct_size = UInt32(MemoryLayout<axoloty_platform_v1>.size)
    platform.clock_now_microseconds = { _, time in
        time!.pointee = 0
        return AXOLOTY_ABI_STATUS_OK
    }
    var carrier = axoloty_carrier_v1()
    carrier.abi_version = AXOLOTY_CARRIER_ABI_V1
    carrier.struct_size = UInt32(MemoryLayout<axoloty_carrier_v1>.size)
    carrier.publish = { _, topic, length, payload, count in
        publications.append(Frame(
            topic: String(decoding: UnsafeBufferPointer(start: topic, count: Int(length)), as: UTF8.self),
            payload: Array(UnsafeBufferPointer(start: payload, count: Int(count)))
        ))
        return AXOLOTY_ABI_STATUS_OK
    }
    let bounds = EmbeddedApplicationRequirements.current
    precondition(bounds.maxTopicLength == 128 && bounds.maxPayloadSize == 512)
    let requirements = EmbeddedRequirements(
        platformCapabilities: 0, carrierCapabilities: 0, platformFunctions: 1, carrierFunctions: 1 << 5,
        maxTopicLength: bounds.maxTopicLength, maxPayloadSize: bounds.maxPayloadSize,
        applicationStateBytes: bounds.applicationStateBytes
    )
    withUnsafePointer(to: &platform) { p in
        withUnsafePointer(to: &carrier) { c in
            body(EmbeddedCapabilities(validatingPlatform: p, carrier: c, requirements: requirements)!)
        }
    }
}

func sensorPayload() -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: 512)
    let count = encodeSensorObjectPayload(into: &bytes, capacity: 512, name: sensorNodeSlice("probe"))!
    return Array(bytes.prefix(count))
}

func report(_ fields: [String: Any]) {
    print(String(decoding: try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self))
}

private func runDiscover(_ capabilities: EmbeddedCapabilities) {
    var buffer = [UInt8](repeating: 0, count: 128)
    let count = writeSensorDiscoverInterest(into: &buffer, capacity: buffer.count)!
    let expected = sensorNodeWireProfile() == .axoloty1CBOR
        ? "axoloty/1/axoloty-embedded/DSC/*/*" : "coaty/3/axoloty-embedded/DSC/+/+"
    precondition(buffer.prefix(count).elementsEqual(expected.utf8))
    precondition(writeSensorDiscoverInterest(into: &buffer, capacity: count - 1) == nil)
    var firmware = sensorRuntime()
    // The firmware drains privately. Replay ingress on a parallel runtime to
    // count raw deliveries independently of the number of publications.
    var observer = sensorRuntime()
    var counters = SensorNodeCounters()
    var advertised = false
    var tick: UInt32 = 0
    while let line = readLine() {
        let input = try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
        let frame = Frame(topic: input["topic"] as! String,
                          payload: Array(Data(base64Encoded: input["payload"] as! String)!))
        var topic = [UInt8](repeating: 0, count: 128)
        var payload = [UInt8](repeating: 0, count: 512)
        tick += 1
        if input["phase"] as! String == "after", !advertised {
            publications.removeAll()
            Frame(topic: frame.topic, payload: sensorPayload()).withSlices { _, object in
                let operation = ProtocolLocalOperation.advertise(sourceID: SensorNodeIdentity.agent, payload: object)
                precondition(sendSensorOperation(operation, runtime: &firmware, carrier: capabilities.carrier,
                                                 topic: &topic, topicCapacity: 128, nowMS: tick) == .sent)
                precondition(publications.count == 2)
                precondition(observer.send(operation, nowMS: tick) == .accepted)
                observer.drain { _ in }
            }
            advertised = true
            tick += 1
        }
        publications.removeAll()
        var deliveries = 0
        var outcome = "carrierRefused"
        let admitted = frame.admitted
        if admitted {
            frame.withSlices { route, data in
                let result = observer.receive(topic: route, payload: data, nowMS: tick)
                outcome = result == .rejected(.malformedPayload) ? "malformedPayload" : String(describing: result)
                observer.drain { action in
                    if case .deliver(let delivery) = action {
                        precondition(delivery.routingKey.capability == .discover)
                        deliveries += 1
                    }
                }
            }
            topic.replaceSubrange(0..<frame.topic.utf8.count, with: frame.topic.utf8)
            payload.replaceSubrange(0..<frame.payload.count, with: frame.payload)
            precondition(serveSensorFrame(
                topic: &topic, topicLength: frame.topic.utf8.count, topicCapacity: 128,
                payload: &payload, payloadLength: frame.payload.count, payloadCapacity: 512,
                name: sensorNodeSlice("probe"), platform: capabilities.platform, carrier: capabilities.carrier,
                runtime: &firmware, counters: &counters, nowMS: tick
            ) != .failed)
        }
        precondition(firmware.actionCount == 0 && observer.actionCount == 0)
        report(["admitted": admitted, "outcome": outcome, "deliveries": deliveries,
                "replies": publications.map(\.reply)])
    }
}

@main
enum SensorConformance {
    static func main() {
        precondition(CommandLine.arguments[1] == (sensorNodeWireProfile() == .axoloty1CBOR ? "zenoh" : "mqtt"))
        switch CommandLine.arguments[2] {
        case "discover": withCarrier(runDiscover)
        case "boundaries": withCarrier(runBoundaries)
        case "encoding": withCarrier(runEncoding)
        case "publishing": runPublishing()
        default: preconditionFailure("unknown sensor probe")
        }
    }
}
