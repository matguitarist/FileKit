import Foundation
import Security
import Testing
@testable import FileKit

/// The real Keychain, under a service of its own that is removed after each test.
@Suite(.serialized) struct KeychainTests {
    static func service() -> String { "FileKitTests.\(UUID().uuidString)" }

    @Test func storesReadsReplacesAndRemovesAString() throws {
        let keychain = Keychain(service: Self.service(), label: "FileKit test")
        defer { try? keychain.remove(nil) }
        #expect(keychain.string(for: "api-key") == nil)
        try keychain.set("first", for: "api-key")
        #expect(keychain.string(for: "api-key") == "first")
        try keychain.set("second ✓", for: "api-key")
        #expect(keychain.string(for: "api-key") == "second ✓")
        #expect(keychain.contains("api-key"))
        try keychain.remove("api-key")
        #expect(keychain.string(for: "api-key") == nil)
        try keychain.remove("api-key")
    }

    @Test func nilOrAnEmptyStringRemoves() throws {
        let keychain = Keychain(service: Self.service())
        defer { try? keychain.remove(nil) }
        try keychain.set("x", for: "a")
        try keychain.set("", for: "a")
        #expect(!keychain.contains("a"))
        try keychain.set("x", for: "a")
        try keychain.set(nil as String?, for: "a")
        #expect(!keychain.contains("a"))
    }

    @Test func storesData() throws {
        let keychain = Keychain(service: Self.service(), accessible: .afterFirstUnlock)
        defer { try? keychain.remove(nil) }
        let key = Data((0..<32).map { UInt8($0) })
        try keychain.set(key, for: "sync-key")
        #expect(keychain.data(for: "sync-key") == key)
        try keychain.set(Data([1]), for: "sync-key")
        #expect(keychain.data(for: "sync-key") == Data([1]))
        try keychain.set(nil as Data?, for: "sync-key")
        #expect(keychain.data(for: "sync-key") == nil)
    }

    @Test func accountsAreApartAndANilAccountMeansTheWholeService() throws {
        let keychain = Keychain(service: Self.service())
        defer { try? keychain.remove(nil) }
        try keychain.set("one", for: "token-A")
        try keychain.set("two", for: "token-B")
        #expect(keychain.string(for: "token-A") == "one")
        #expect(keychain.string(for: "token-B") == "two")
        try keychain.remove(nil)
        #expect(keychain.string(for: "token-A") == nil && keychain.string(for: "token-B") == nil)
        // An item with no account, as Porthole keeps its token.
        try keychain.set("solo", for: nil)
        #expect(keychain.string(for: nil) == "solo")
    }

    @Test func adoptsASecretFromAnOldService() throws {
        let old = Keychain(service: Self.service())
        let new = Keychain(service: Self.service())
        defer { try? old.remove(nil); try? new.remove(nil) }
        try old.set("legacy", for: "user")
        #expect(try new.adopt("user", from: old))
        #expect(new.string(for: "user") == "legacy")
        #expect(old.string(for: "user") == nil)
        #expect(try !new.adopt("user", from: old))
    }

    @Test func inMemoryNeverTouchesTheKeychain() throws {
        let service = Self.service()
        let memory = Keychain.inMemory(service: service)
        defer { try? memory.remove(nil) }
        try memory.set("secret", for: "a")
        #expect(memory.string(for: "a") == "secret")
        #expect(Keychain.inMemory(service: service).string(for: "a") == "secret")
        #expect(Keychain(service: service).string(for: "a") == nil)
        #expect(Keychain.inMemory(service: Self.service()).string(for: "a") == nil)
        try memory.remove(nil)
        #expect(memory.string(for: "a") == nil)
    }

    @Test func queriesCarryWhereTheItemLives() {
        let plain = Keychain(service: "s").query("a")
        #expect(plain[kSecAttrService as String] as? String == "s")
        #expect(plain[kSecAttrAccount as String] as? String == "a")
        #expect(plain[kSecAttrSynchronizable as String] == nil)
        #expect(plain[kSecAttrAccessGroup as String] == nil)
        #expect(Keychain(service: "s").query(nil)[kSecAttrAccount as String] as? String == "")
        #expect(Keychain(service: "s").serviceQuery()[kSecAttrAccount as String] == nil)

        let shared = Keychain(service: "s", synchronizable: true, accessGroup: "TEAM.group").query("a")
        #expect(shared[kSecAttrSynchronizable as String] as? Bool == true)
        #expect(shared[kSecAttrAccessGroup as String] as? String == "TEAM.group")
        #if os(macOS)
        #expect(shared[kSecUseDataProtectionKeychain as String] as? Bool == true)
        #endif

        let written = Keychain(service: "s", label: "Hangar – Steam", accessible: .afterFirstUnlockThisDeviceOnly).attributes
        #expect(written[kSecAttrLabel as String] as? String == "Hangar – Steam")
        #expect((written[kSecAttrAccessible as String] as! CFString) == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
    }

    @Test func failuresSayWhatWentWrong() {
        let failure = Keychain.Failure(status: errSecDuplicateItem)
        #expect(failure.status == errSecDuplicateItem)
        #expect(failure.errorDescription?.isEmpty == false)
    }

    @Test func inMemoryStoresAreSharedPerServiceInTheProcess() throws {
        let service = "FileKitTests.\(UUID().uuidString)"
        let one = Keychain.inMemory(service: service)
        let two = Keychain.inMemory(service: service)
        let other = Keychain.inMemory(service: service + ".other")
        try one.set("secret", for: "a")
        #expect(two.string(for: "a") == "secret")
        #expect(other.string(for: "a") == nil)
        try one.remove(nil)
    }

    /// A Keychain that is locked (or a prompt the person cancelled) is not "no secret": the throwing read says which.
    @Test func aLockedKeychainIsToldApartFromAMissingSecret() throws {
        #expect(try Keychain.found(status: errSecItemNotFound, result: nil) == nil)
        #expect(try Keychain.found(status: errSecSuccess, result: Data([1, 2]) as CFData) == Data([1, 2]))
        #expect { try Keychain.found(status: errSecInteractionNotAllowed, result: nil) } throws: {
            ($0 as? Keychain.Failure)?.isLocked == true
        }
        #expect { try Keychain.found(status: errSecUserCanceled, result: nil) } throws: {
            ($0 as? Keychain.Failure).map { !$0.isLocked && $0.status == errSecUserCanceled } == true
        }
    }

    @Test func theThrowingReadFindsWhatIsThereAndNilForWhatIsnt() throws {
        let keychain = Keychain(service: Self.service())
        defer { try? keychain.remove(nil) }
        #expect(try keychain.readData(for: "token") == nil)
        #expect(try keychain.readString(for: "token") == nil)
        try keychain.set("abc", for: "token")
        #expect(try keychain.readString(for: "token") == "abc")
        #expect(try keychain.readData(for: "token") == Data("abc".utf8))
        let memory = Keychain.inMemory(service: Self.service())
        defer { try? memory.remove(nil) }
        #expect(try memory.readString(for: "token") == nil)
        try memory.set("xyz", for: "token")
        #expect(try memory.readString(for: "token") == "xyz")
    }

    @Test func nilAccountDoesNotClobberNamedAccounts() throws {
        let memory = Keychain.inMemory(service: Self.service())
        defer { try? memory.remove(nil) }
        try memory.set("one", for: "token-A")
        try memory.set("two", for: "token-B")
        try memory.set("solo", for: nil)
        #expect(memory.string(for: "token-A") == "one")
        #expect(memory.string(for: "token-B") == "two")
        #expect(memory.string(for: nil) == "solo")
        #expect(memory.contains("token-A"))
        #expect(memory.contains(nil))
        // Removing nil via set(nil, for: nil) removes only the account-less item, not named accounts.
        try memory.set(nil as String?, for: nil)
        #expect(!memory.contains(nil))
        #expect(memory.string(for: "token-A") == "one")
        #expect(memory.string(for: "token-B") == "two")
        // remove(nil) removes every item under the service.
        try memory.remove(nil)
        #expect(!memory.contains("token-A") && !memory.contains("token-B"))

        let real = Keychain(service: Self.service())
        defer { try? real.remove(nil) }
        try real.set("one", for: "token-A")
        try real.set("two", for: "token-B")
        try real.set("solo", for: nil)
        #expect(real.string(for: "token-A") == "one")
        #expect(real.string(for: "token-B") == "two")
        #expect(real.string(for: nil) == "solo")
        #expect(real.contains("token-A"))
        #expect(real.contains(nil))
        try real.set(nil as String?, for: nil)
        #expect(!real.contains(nil))
        #expect(real.string(for: "token-A") == "one")
        #expect(real.string(for: "token-B") == "two")
    }

    @Test func accountsListsAllStoredAccountsSorted() throws {
        let memory = Keychain.inMemory(service: Self.service())
        defer { try? memory.remove(nil) }
        #expect(try memory.accounts() == [])
        try memory.set("b", for: "beta")
        try memory.set("a", for: "alpha")
        try memory.set("s", for: nil)
        #expect(try memory.accounts() == ["", "alpha", "beta"])
        try memory.remove("alpha")
        #expect(try memory.accounts() == ["", "beta"])

        let real = Keychain(service: Self.service())
        defer { try? real.remove(nil) }
        #expect(try real.accounts() == [])
        try real.set("b", for: "beta")
        try real.set("a", for: "alpha")
        #expect(try real.accounts() == ["alpha", "beta"])
    }

    @Test func forCurrentRunUsesInMemoryWhenAppStoreIsInTmp() throws {
        let service = Self.service()
        let inTmp = Keychain.forCurrentRun(service: service, environment: ["APP_STORE": "/tmp/TestApp"])
        let inPrivateTmp = Keychain.forCurrentRun(service: service, environment: ["APP_STORE": "/private/tmp/TestApp"])
        let outside = Keychain.forCurrentRun(service: service, environment: ["APP_STORE": "/Users/someone/Library"])
        let traversal = Keychain.forCurrentRun(service: service, environment: ["APP_STORE": "/tmp/../Users/someone"])
        let unset = Keychain.forCurrentRun(service: service, environment: [:])

        #expect(inTmp == Keychain.inMemory(service: service))
        #expect(inPrivateTmp == Keychain.inMemory(service: service))
        #expect(outside == Keychain(service: service))
        #expect(traversal == Keychain(service: service))
        #expect(unset == Keychain(service: service))
    }

    @Test func failureErrorDescriptionFormatsOSStatus() {
        let locked = Keychain.Failure(status: errSecInteractionNotAllowed)
        #expect(locked.isLocked)
        #expect(locked.errorDescription?.isEmpty == false)
        let unknown = Keychain.Failure(status: 999_999)
        #expect(unknown.errorDescription?.isEmpty == false)
    }
}
