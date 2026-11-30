import DeviceTunnel
import Foundation
import Testing
@testable import SyncKit

/// Tests for how this Mac reads the account's Syncing Enabled switches.
struct CircleTests {
    /// A configuration no other test shares.
    private let configuration = RemoteAccessConfiguration(
        keychainServicePrefix: "test.\(UUID().uuidString)",
        keychainAccessGroup: nil,
        protocolName: "sync-thing-test",
        serviceType: nil
    )

    /// Every Mac syncs until someone switches it off, and only the Macs
    /// switched off are reported.
    @Test func macsAreSwitchedOnUntilSomeoneSwitchesThemOff() throws {
        let circle = CircleOfTrust(store: InMemoryKeychainStore(), configuration: configuration)
        let studio = String(repeating: "ab", count: 32)
        let air = String(repeating: "cd", count: 32)
        #expect(try SyncController.switchedOff([studio, air], in: circle).isEmpty)

        try circle.setIncluded(false, endpointID: air)

        #expect(try SyncController.switchedOff([studio, air], in: circle) == [air])
    }

    /// A switch flipped on one Mac reaches every Mac on the account, and
    /// switching it back on there clears it everywhere.
    @Test func aSwitchFlippedOnOneMacAppliesOnAnother() throws {
        let account = InMemoryKeychainStore.SyncedStorage()
        let here = CircleOfTrust(store: InMemoryKeychainStore(synced: account), configuration: configuration)
        let there = CircleOfTrust(store: InMemoryKeychainStore(synced: account), configuration: configuration)
        let studio = String(repeating: "ef", count: 32)

        try there.setIncluded(false, endpointID: studio)
        #expect(try SyncController.switchedOff([studio], in: here) == [studio])

        try here.setIncluded(true, endpointID: studio)
        #expect(try SyncController.switchedOff([studio], in: there).isEmpty)
    }
}
