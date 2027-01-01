// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyExperimental) import Axoloty
import AxolotyWire
import AxolotyZenoh
import Foundation
import Glibc

typealias Reader = RuntimeOrderedReader
let namespace = "axoloty-embedded"
let channel = "sensor-readings"
let sensorSource = "32400000-0000-4000-8000-000000000101"
let objectID = "32400000-0000-4000-8000-000000000102"
let sensorType = "axoloty.sensor.Node"
let sensor = UUID16(parsing: sensorSource)!
let object = UUID16(parsing: objectID)!
let query: [UInt8] = [0xa1, 0x6b] + Array("objectTypes".utf8) + [0x81, 0x73] + Array(sensorType.utf8)

func uuid(_ id: UUID16) -> String { UUID(uuid: id.bytes).uuidString.lowercased() }
func unique() -> String { UUID().uuidString.lowercased() }
func diagnostic(_ message: String) { FileHandle.standardError.write(Data((message + "\n").utf8)) }
func fail(_ detail: String) -> Never { diagnostic("observer failed: " + detail); exit(1) }
func now() -> UInt64 {
    var ts = timespec()
    guard clock_gettime(CLOCK_MONOTONIC, &ts) == 0 else { fail("no monotonic clock") }
    return UInt64(ts.tv_sec) * 1000 + UInt64(ts.tv_nsec / 1_000_000)
}
func receipt(_ stamp: UInt32, by commit: UInt64) -> UInt64 {
    let age = UInt64(UInt32(truncatingIfNeeded: commit) &- stamp)
    guard age <= commit, age < 21_600_000 else { fail("inconsistent receipt clock") }
    return commit - age
}
func emit(_ row: [String: Any]) {
    do {
        var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])
        data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    } catch { fail("stdout \(error)") }
}

struct Payload {
    var sequence: UInt32?
    var value: Int?
    static func decode(_ bytes: [UInt8], reading: Bool) -> Payload? {
        guard !bytes.isEmpty, bytes.count <= 512 else { return nil }
        let codec = WireCodec(profile: .axoloty1CBOR)
        return bytes.withUnsafeBufferPointer { buf -> Payload? in
            let envelope = codec.reader(bytes: buf.baseAddress!, length: buf.count)
            guard (try? envelope.validate()) != nil, let body = envelope.readField("object"),
                  envelope.readField("objects") == nil, envelope.readField("privateData") == nil,
                  envelope.readField("leaseMs") == nil, envelope.readField("ownerEpoch") == nil else { return nil }
            return body.withBytes { raw, n -> Payload? in
                let fields = codec.reader(bytes: raw.assumingMemoryBound(to: UInt8.self), length: n)
                guard (try? fields.validate()) != nil, fields.readUUID("objectId") == object,
                      fields.readString("coreType")?.equals("CoatyObject") == true,
                      fields.readString("objectType")?.equals("axoloty.sensor.Node") == true,
                      fields.readString("name") != nil else { return nil }
                if !reading { return Payload() }
                guard let number = fields.readInt("sequence"), let seq = UInt32(exactly: number),
                      let value = fields.readInt("value"), value == number % 100 else { return nil }
                return Payload(sequence: seq, value: value)
            }
        }
    }
}

func makeRuntime(_ source: String, transport: any AxolotyRuntimeTransport) -> AxolotyRuntime {
    do {
        let limits = try RuntimeCapacities(ingress: 8, dispatch: 8, stream: 8, eventStreams: 4,
            protocolMaximumPayloadBytes: 512, protocolMaximumTopicBytes: 128,
            protocolMaximumObjects: 2, protocolMaximumPendingCorrelations: 2)
        let builder = try RuntimeBuilder(sourceID: UUID16(parsing: source)!, namespace: namespace, capacities: limits)
        return AxolotyRuntime(definition: try builder.finish(), transport: transport)
    } catch { fail("runtime configuration \(error)") }
}

@main
struct Observer {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count == 3, args[2].hasPrefix("tcp/127.0.0.1:"),
              let port = UInt16(args[2].dropFirst("tcp/127.0.0.1:".count)), port > 0,
              args[2] == "tcp/127.0.0.1:\(port)" else { fail("usage: run A|B tcp/127.0.0.1:PORT") }
        let endpoint = args[2]
        guard ["A", "B"].contains(args[1]) else { fail("observer must be A or B") }
        let source = "32400000-0000-4000-8000-00000000000" + (args[1] == "A" ? "3" : "5")
        let process = "\(getpid())-" + unique(), runtimeID = unique(), watchID = unique()
        let before = now(), dispatchMS = DispatchTime.now().uptimeNanoseconds / 1_000_000
        guard before <= dispatchMS, dispatchMS <= now() else { fail("Core clock mismatch") }
        Task.detached {
            // The driver allows 27,000 seconds for 100 Wi-Fi cuts.
            // Only the persistent observer spans the entire series.
            let seconds = args[1] == "A" ? 28_800 : 21_600
            try? await Task.sleep(for: .seconds(seconds))
            fail("observer watchdog")
        }
        do {
            let binding = try Binding(endpoint, source: source)
            let runtime = makeRuntime(source, transport: binding)
            let through = try await runtime.withRunning(reconnect: .backoff()) { runtime in
                try await runtime.withOrderedReader(objectTypes: [sensorType], sourceID: sensor, objectID: object,
                    channel: channel, limits: .init(keys: 1, batches: 8, changes: 8, bytes: 8192)) { reader in
                    let attached = now()
                    let watch = Watch(reader, runtime, binding, attached)
                    emit(["kind": "attached", "source": source, "identityMetadata": false, "attached": attached,
                          "process": process, "runtime": runtimeID, "watch": watchID])
                    let task = Task { await watch.run() }
                    // No control vocabulary. Input bytes are discarded. Only EOF closes the watch.
                    DispatchQueue.global().async {
                        var b: UInt8 = 0
                        while true {
                            let n = Glibc.read(STDIN_FILENO, &b, 1)
                            if n == 0 {
                                Task { await watch.prepareToClose(); task.cancel() }
                                return
                            }
                            if n < 0 && errno != EINTR { fail("stdin read failure") }
                        }
                    }
                    return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
                }
            }
            let d = await runtime.diagnosticsSnapshot()
            emit(["kind": "closed", "through": through, "at": now(), "residual": d.pendingRequests,
                  "residualScope": "pendingRequests", "activeObjects": d.activeObjects,
                  "acceptedRequests": d.acceptedRequests, "cancelledRequests": d.cancelledRequests,
                  "rejectedRequests": d.rejectedRequests, "expiredRequests": d.expiredRequests,
                  "lifecycle": String(describing: d.lifecycleState), "transport": binding.counters()])
        } catch { fail("observer lifecycle \(error)") }
    }
}
