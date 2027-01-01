// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

private var outcome = AXOLOTY_PUBLISH_ACCEPTED
private var called = 0

private func withCarrier(
    _ publisher: UnsafePointer<axoloty_publisher_v1>?, declared: Bool = true,
    legacy: Bool = false, check: (EmbeddedCarrierCapabilities) -> Void
) {
    var platform = axoloty_platform_v1()
    platform.abi_version = AXOLOTY_PLATFORM_ABI_V1
    platform.struct_size = UInt32(MemoryLayout<axoloty_platform_v1>.size)
    var table = axoloty_carrier_v1()
    table.abi_version = AXOLOTY_CARRIER_ABI_V1
    table.struct_size = UInt32(MemoryLayout<axoloty_carrier_v1>.size)
    if legacy { table.struct_size -= UInt32(MemoryLayout<UnsafeRawPointer>.size) }
    table.capabilities = 0x10
    table.publish = { _, _, _, _, _ in fatalError("unexpected synchronous fallback") }
    table.publisher = publisher
    let requirements = EmbeddedRequirements(
        platformCapabilities: 0, carrierCapabilities: declared ? 0x10 : 0,
        platformFunctions: 0, carrierFunctions: declared ? (1 << 5) : 0,
        maxTopicLength: 1, maxPayloadSize: 2, applicationStateBytes: 0
    )
    withUnsafePointer(to: &platform) { platformPointer in
        withUnsafePointer(to: &table) { carrierPointer in
            let api = EmbeddedCapabilities(validatingPlatform: platformPointer,
                                           carrier: carrierPointer, requirements: requirements)!
            check(api.carrier)
        }
    }
}

private func offer(
    _ carrier: EmbeddedCarrierCapabilities, _ mode: EmbeddedPublishMode, length: UInt32 = 1,
    payloadLength: UInt32 = 0
) -> Result<EmbeddedPublishResult, EmbeddedCapabilityError> {
    var topic: UInt8 = 97
    do {
        return .success(try carrier.offer(topic: &topic, topicLength: length,
                                          payload: nil, payloadLength: payloadLength, using: mode))
    } catch { return .failure(error) }
}

private func unavailable(_ carrier: EmbeddedCarrierCapabilities) {
    precondition(!carrier.supportsPublishing(.direct) && !carrier.supportsPublishing(.background))
    precondition(offer(carrier, .direct) == .failure(.capabilityUnavailable))
    precondition(offer(carrier, .background) == .failure(.capabilityUnavailable))
    do {
        _ = try carrier.takePublishCompletion()
        fatalError("unexpected completion support")
    } catch { precondition(error == .capabilityUnavailable) }
}

@main
private enum PublishPolicyTest {
    static func main() {
        withCarrier(nil, check: unavailable)
        var ops = axoloty_publisher_v1()
        ops.direct = { _, key, n, payload, len in
            precondition(key?.pointee == 97 && n == 1 && payload == nil && len == 0)
            called += 1
            return outcome
        }
        ops.background = { _, _, _, _, _ in called += 10; return outcome }
        withUnsafePointer(to: &ops) { publisher in
            withCarrier(publisher, declared: false, check: unavailable)
            withCarrier(publisher, legacy: true, check: unavailable)
            withCarrier(publisher) { carrier in
                precondition(carrier.supportsPublishing(.direct) && !carrier.supportsPublishing(.background))
                precondition(offer(carrier, .background) == .failure(.capabilityUnavailable))
                precondition(offer(carrier, .direct, length: 2) == .failure(.invalidArgument))
                precondition(offer(carrier, .direct, length: 0) == .failure(.invalidArgument))
                precondition(offer(carrier, .direct, payloadLength: 1) == .failure(.invalidArgument))
                precondition(called == 0)
                precondition(offer(carrier, .direct) == .success(.accepted))
                outcome = AXOLOTY_PUBLISH_REFUSED
                precondition(offer(carrier, .direct) == .success(.refused))
                outcome = AXOLOTY_PUBLISH_INDETERMINATE
                precondition(offer(carrier, .direct) == .success(.indeterminate))
                outcome = AXOLOTY_PUBLISH_QUEUED
                precondition(offer(carrier, .direct) == .failure(.invalidABI))
                outcome = AXOLOTY_ABI_STATUS_CLOSED
                precondition(offer(carrier, .direct) == .failure(.closed))
                precondition(called == 5)
            }
        }
        ops.take_completion = { _ in outcome }
        withUnsafePointer(to: &ops) { publisher in
            withCarrier(publisher) { carrier in
                precondition(carrier.supportsPublishing(.background))
                outcome = AXOLOTY_PUBLISH_ACCEPTED
                precondition(offer(carrier, .background) == .failure(.invalidABI))
                outcome = AXOLOTY_PUBLISH_QUEUED
                precondition(offer(carrier, .background) == .success(.queued) && called == 25)
                do {
                    _ = try carrier.takePublishCompletion()
                    fatalError("queued is not a terminal result")
                } catch EmbeddedCapabilityError.invalidABI {
                    // Expected rejection of a malformed completion.
                } catch { fatalError("wrong completion error") }
                outcome = AXOLOTY_ABI_STATUS_NO_EVENT
                let pending = try! carrier.takePublishCompletion()
                precondition(pending == nil)
                outcome = AXOLOTY_PUBLISH_INDETERMINATE
                let completion = try! carrier.takePublishCompletion()
                precondition(completion == .indeterminate)
            }
        }
        print("PASS Swift publish policy, prefix compatibility, bounds, outcomes and no fallback")
    }
}
