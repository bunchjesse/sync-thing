import DeviceTunnel
import Foundation
import Testing
@testable import SyncKit

/// Tests for how this Mac reads the account's sync switches.
struct CircleTests {
    /// A configuration no other test shares.
    private let configuration = RemoteAccessConfiguration(
        keychainServicePrefix: "test.\(UUID().uuidString)",
        keychainAccessGroup: nil,
        protocolName: "sync-thing-test",
        serviceType: nil
    )

    /// Every Mac syncs until someone switches it off, and only the Macs
    /// switched off are reported in the shared snapshot.
    @Test func macsAreSwitchedOnUntilSomeoneSwitchesThemOff() async throws {
        let circle = CircleOfTrust(store: InMemoryKeychainStore(), configuration: configuration)
        let studio = String(repeating: "ab", count: 32)
        let air = String(repeating: "cd", count: 32)
        #expect(try await circle.readSnapshot().excludedIDs.isEmpty)

        try await circle.updateIncluded(false, endpointID: air)

        let snapshot = try await circle.readSnapshot()
        #expect(snapshot.excludedIDs == [air])
        #expect(snapshot.includes(studio))
        #expect(!snapshot.includes(air))
    }

    /// A switch flipped on one Mac reaches every Mac on the account, and
    /// switching it back on there clears it everywhere.
    @Test func aSwitchFlippedOnOneMacAppliesOnAnother() async throws {
        let account = InMemoryKeychainStore.SyncedStorage()
        let here = CircleOfTrust(store: InMemoryKeychainStore(synced: account), configuration: configuration)
        let there = CircleOfTrust(store: InMemoryKeychainStore(synced: account), configuration: configuration)
        let studio = String(repeating: "ef", count: 32)

        try await there.updateIncluded(false, endpointID: studio)
        #expect(try await here.readExcludedIDs() == [studio])

        try await here.updateIncluded(true, endpointID: studio)
        #expect(try await there.readExcludedIDs().isEmpty)
    }
}
