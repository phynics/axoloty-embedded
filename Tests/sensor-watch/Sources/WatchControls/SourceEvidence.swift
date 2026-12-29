// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire
import Foundation

/// A second source is adversarial input to the one-sensor dashboard.
/// Keep the encoded evidence even when the dashboard cannot project it.
struct SourceEvidence {
    struct Key: Hashable {
        let source: UUID
        let object: UUID
    }

    let key: Key
    let payload: [UInt8]
    let version: Int
    let extensionValue: Int

    init(_ event: RuntimeTypedEvent<[UInt8]>) {
        self.init(try! event.get(), sourceID: event.context.sourceID)
    }

    init(_ bytes: [UInt8], sourceID: UUID16) {
        precondition(!bytes.isEmpty && bytes.count <= 512)
        let codec = WireCodec(profile: .axoloty1CBOR)
        let fields = bytes.withUnsafeBufferPointer { buffer in
            let reader = codec.reader(bytes: buffer.baseAddress!, length: buffer.count)
            let reply = try! ResolveWireData(from: reader)
            return reply.object.withBytes { ptr, size in
                let object = codec.reader(bytes: ptr.assumingMemoryBound(to: UInt8.self), length: size)
                precondition(object.readString("objectType")?.equals("axoloty.sensor.Node") == true)
                return (UUID(uuid: object.readUUID("objectId")!.bytes),
                        object.readInt("schemaVersion")!, object.readInt("extra")!)
            }
        }
        key = Key(source: UUID(uuid: sourceID.bytes), object: fields.0)
        payload = bytes
        version = fields.1
        extensionValue = fields.2
    }

    func project() -> Key? { version == 1 ? key : nil }
}
