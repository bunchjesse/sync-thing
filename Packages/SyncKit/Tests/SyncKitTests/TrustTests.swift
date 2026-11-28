import DeviceTunnel
import Foundation
import Testing
@testable import SyncKit

/// Tests for which of the account's Macs this Mac trusts.
struct TrustTests {
    /// A store and configuration no other test shares.
    private let configuration = RemoteAccessConfiguration(
        keychainServicePrefix: "test.\(UUID().uuidString)",
        keychainAccessGroup: nil,
        protocolName: "sync-thing-test",
        serviceType: nil
    )
    private let store = InMemoryKeychainStore()

    /// A Mac record with `endpointID`.
    private func mac(_ endpointID: String) -> DeviceRecord {
        DeviceRecord(
            endpointID: endpointID,
            gateKey: Data(repeating: 7, count: 32),
            name: "Studio",
            platform: .macOS,
            canHost: true,
            directAddresses: []
        )
    }

    /// Every Mac on the account is trusted the first time it's seen.
    @Test func accountMacsAreTrusted() throws {
        let trustedHosts = TrustedHosts(store: store, configuration: configuration)
        let studio = mac(String(repeating: "ab", count: 32))

        try SyncController.trustAccountMacs([studio], in: trustedHosts, revocations: [])

        #expect(try trustedHosts.decision(for: studio.endpointID) == .approved)
    }

    /// A revoked Mac stays distrusted after its revocation is deleted and
    /// it publishes its record again, and even one trusted before.
    @Test func revokedMacsStayDistrusted() throws {
        let trustedHosts = TrustedHosts(store: store, configuration: configuration)
        let studio = mac(String(repeating: "cd", count: 32))
        try SyncController.trustAccountMacs([studio], in: trustedHosts, revocations: [])

        let revocation = DeviceRevocation(endpointID: studio.endpointID, deviceName: studio.name)
        try SyncController.trustAccountMacs([], in: trustedHosts, revocations: [revocation])
        try SyncController.trustAccountMacs([studio], in: trustedHosts, revocations: [])

        #expect(try trustedHosts.decision(for: studio.endpointID) == .denied)
    }

    /// Revoking a Mac writes the account's revocation, hides its record, and
    /// denies it as both host and client here, for good.
    @Test func revokingDeniesTheMacLocallyAndOnTheAccount() throws {
        let registry = DeviceRegistry(store: store, configuration: configuration)
        let approvals = DeviceApprovals(store: store, configuration: configuration)
        let trustedHosts = TrustedHosts(store: store, configuration: configuration)
        let studio = mac(String(repeating: "ef", count: 32))
        try registry.publish(studio)
        try SyncController.trustAccountMacs([studio], in: trustedHosts, revocations: [])

        let revocation = DeviceRevocation(endpointID: studio.endpointID, deviceName: studio.name)
        try SyncController.revoke(revocation, in: registry, approvals: approvals, trustedHosts: trustedHosts)

        #expect(try registry.revocation(for: studio.endpointID)?.deviceName == "Studio")
        #expect(try registry.record(for: studio.endpointID) == nil)
        #expect(try approvals.decision(for: studio.endpointID) == .denied)
        #expect(try trustedHosts.decision(for: studio.endpointID) == .denied)
    }

    /// A revoked Mac stays denied here after its revocation is withdrawn and
    /// it publishes its record again.
    @Test func revocationOutlivesItsWithdrawal() throws {
        let registry = DeviceRegistry(store: store, configuration: configuration)
        let approvals = DeviceApprovals(store: store, configuration: configuration)
        let trustedHosts = TrustedHosts(store: store, configuration: configuration)
        let studio = mac(String(repeating: "12", count: 32))
        try SyncController.revoke(
            DeviceRevocation(endpointID: studio.endpointID, deviceName: studio.name),
            in: registry,
            approvals: approvals,
            trustedHosts: trustedHosts
        )

        try registry.unrevoke(endpointID: studio.endpointID)
        try registry.publish(studio)
        try SyncController.trustAccountMacs([studio], in: trustedHosts, revocations: registry.revocations())

        #expect(try approvals.decision(for: studio.endpointID) == .denied)
        #expect(try trustedHosts.decision(for: studio.endpointID) == .denied)
    }
}
