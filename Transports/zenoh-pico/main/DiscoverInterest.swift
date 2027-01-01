// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyExperimental) import AxolotyWire

extension TopicBuilder {
    mutating func writeCarrierDiscoverInterest(namespace: StaticString) throws(WireEncodeError) {
        try writeDiscoverInterest(for: .axoloty1Zenoh, namespace: namespace)
    }
}
