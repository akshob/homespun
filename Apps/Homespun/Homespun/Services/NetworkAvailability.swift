// SPDX-License-Identifier: Apache-2.0
import Foundation
import Network
import os

protocol NetworkAvailabilitySource: Sendable {
    var path: NetworkPath { get }
    func observe(_ change: @escaping @Sendable (NetworkPath) -> Void) -> UUID
    func removeObserver(_ id: UUID)
}

struct NetworkPath: Equatable, Sendable {
    enum Interface: Hashable, Sendable { case cellular, wifi, wired, loopback, other }
    var satisfied: Bool
    var interfaces: Set<Interface>
    var cellularOnly: Bool { interfaces == [.cellular] }

    init(satisfied: Bool, cellularOnly: Bool = false) {
        self.satisfied = satisfied
        interfaces = cellularOnly ? [.cellular] : [.other]
    }

    init(satisfied: Bool, interfaces: Set<Interface>) {
        self.satisfied = satisfied
        self.interfaces = interfaces
    }

    func canReach(_ url: URL) -> Bool {
        satisfied && (!cellularOnly || !Self.isLocalAddress(url.host ?? ""))
    }

    static func isLocalAddress(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
            .components(separatedBy: "%").first ?? ""
        if host.hasSuffix(".local") { return true }
        func privateIPv4(_ bytes: [UInt8]) -> Bool {
            bytes[0] == 10 || bytes[0] == 172 && (16...31).contains(bytes[1])
                || bytes[0] == 192 && bytes[1] == 168 || bytes[0] == 100 && (64...127).contains(bytes[1])
                || bytes[0] == 169 && bytes[1] == 254
        }
        if let address = IPv4Address(host) { return privateIPv4(Array(address.rawValue)) }
        if let address = IPv6Address(host) {
            let bytes = Array(address.rawValue)
            if bytes[0] & 0xfe == 0xfc || bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { return true }
            if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255 {
                return privateIPv4(Array(bytes.suffix(4)))
            }
        }
        return false
    }
}

final class NetworkAvailability: NetworkAvailabilitySource, Sendable {
    static let shared = NetworkAvailability()
    private struct State {
        var path = NetworkPath(satisfied: false)
        var observers: [UUID: @Sendable (NetworkPath) -> Void] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let types: [(NWInterface.InterfaceType, NetworkPath.Interface)] = [
                (.cellular, .cellular), (.wifi, .wifi), (.wiredEthernet, .wired),
                (.loopback, .loopback), (.other, .other)
            ]
            var interfaces = Set(types.filter { path.usesInterfaceType($0.0) }.map(\.1))
            // A split-tunnel VPN may not carry the default path but can still reach a private server.
            if path.availableInterfaces.contains(where: { interface in
                interface.type == .other || !types.contains(where: { $0.0 == interface.type })
            }) { interfaces.insert(.other) }
            let value = NetworkPath(satisfied: path.status == .satisfied, interfaces: interfaces)
            let observers = state.withLock {
                $0.path = value
                return Array($0.observers.values)
            }
            // A satisfied update also covers interface, gateway and Wi-Fi network changes.
            for observer in observers { observer(value) }
        }
        monitor.start(queue: DispatchQueue(label: "photos.homespun.network"))
    }

    var path: NetworkPath { state.withLock { $0.path } }

    func observe(_ change: @escaping @Sendable (NetworkPath) -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0.observers[id] = change }
        return id
    }

    func removeObserver(_ id: UUID) { state.withLock { $0.observers[id] = nil } }
}

@MainActor
protocol ServerPresenceSource: AnyObject {
    func observe(_ sighting: @escaping @MainActor (ServerDiscovery.Found) -> Void) -> UUID?
    func removeObserver(_ id: UUID)
}

@MainActor
final class ServerPresence: ServerPresenceSource {
    static let shared = ServerPresence()
    private let discovery = ServerDiscovery(describeOptions: false)
    private let allowed: @MainActor () -> Bool
    private var observers: [UUID: @MainActor (ServerDiscovery.Found) -> Void] = [:]

    init(allowed: @escaping @MainActor () -> Bool = { ServerDiscovery.hasLocalNetworkAccess }) {
        self.allowed = allowed
        discovery.resolved = { [weak self] found in
            guard let self else { return }
            for observer in Array(observers.values) { observer(found) }
        }
    }

    func observe(_ sighting: @escaping @MainActor (ServerDiscovery.Found) -> Void) -> UUID? {
        guard allowed() else { return nil }
        let id = UUID()
        observers[id] = sighting
        discovery.start()
        return id
    }

    func removeObserver(_ id: UUID) {
        observers[id] = nil
        if observers.isEmpty { discovery.stop() }
    }
}
