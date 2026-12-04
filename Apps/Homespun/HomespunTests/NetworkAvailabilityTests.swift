// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import Homespun

struct NetworkAvailabilityTests {
    @MainActor @Test func backupPresenceDoesNotBrowseWithoutSetupPermission() {
        let presence = ServerPresence(allowed: { false })
        #expect(presence.observe { _ in Issue.record("Backup must not start discovery without prior permission") } == nil)
    }

    @Test(arguments: [
        Set<NetworkPath.Interface>([.cellular]), [.cellular, .other], [.cellular, .wifi],
        [.wifi], [.wired], [.other], []
    ]) func onlyCellularWithoutAVPNBlocksLocalAddresses(_ interfaces: Set<NetworkPath.Interface>) throws {
        let path = NetworkPath(satisfied: true, interfaces: interfaces)
        #expect(path.canReach(try #require(URL(string: "https://192.168.1.20"))) == (interfaces != [.cellular]))
        #expect(path.canReach(try #require(URL(string: "https://photos.example.com"))))
    }

    @Test(arguments: [
        "10.0.0.1", "172.16.0.1", "172.31.255.255", "192.168.1.1",
        "100.64.0.1", "100.127.255.255", "169.254.1.2",
        "[fc00::1]", "[fd12::1]", "[fe80::1%en0]", "[febf::1]",
        "[::ffff:192.168.1.2]", "polonium.local", "POLONIUM.LOCAL."
    ]) func localAddressesWaitOnCellular(_ host: String) throws {
        #expect(NetworkPath.isLocalAddress(host))
        let url = try #require(URL(string: "https://\(host.replacingOccurrences(of: "%", with: "%25")):8890"))
        #expect(!NetworkPath(satisfied: true, cellularOnly: true).canReach(url))
        #expect(NetworkPath(satisfied: true).canReach(url))
        #expect(!NetworkPath(satisfied: false).canReach(url))
    }

    @Test(arguments: ["172.15.255.255", "172.32.0.1", "100.63.255.255", "100.128.0.1",
                      "8.8.8.8", "[2001:4860:4860::8888]", "[fec0::1]", "photos.example.com",
                      "notlocal.example.com", "polonium.local.example.com"])
    func publicAddressesRemainAvailableOnCellular(_ host: String) throws {
        #expect(!NetworkPath.isLocalAddress(host))
        let url = try #require(URL(string: "https://\(host)"))
        #expect(NetworkPath(satisfied: true, cellularOnly: true).canReach(url))
    }
}
