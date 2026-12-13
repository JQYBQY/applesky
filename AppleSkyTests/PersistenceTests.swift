import Testing
import Foundation
@testable import AppleSky

/// Offline tests for the file-backed backups that must outlive a re-signed sideload
/// update — the install where the new signing can't read the old team's Keychain items:
/// the DeepL key's container copy, and the session vault. The simulator's Keychain
/// behaves like a same-team install would on a device, which is exactly what these need.

struct DeepLKeyBackupTests {

    @Test func keySurvivesKeychainLossAndRehomes() {
        DeepL.saveKey(nil)
        DeepL.saveKey("test-key:fx")
        #expect(DeepL.loadKey() == "test-key:fx")

        // The re-sign case: the new install's Keychain simply has no copy of the key.
        DeepL.loseKeychainCopyForTesting()
        #expect(DeepL.loadKey() == "test-key:fx", "the container backup must stand in")

        // Having stood in once, it re-homes itself in the Keychain, so the file stops
        // being the only copy.
        DeepL.loseKeychainCopyForTesting()
        #expect(DeepL.loadKey() == "test-key:fx")

        // Removing the key clears both homes.
        DeepL.saveKey(nil)
        DeepL.loseKeychainCopyForTesting()
        #expect(DeepL.loadKey() == nil)
    }

    @Test func keyChangeRewritesTheBackup() {
        DeepL.saveKey(nil)
        DeepL.saveKey("first-key")
        DeepL.saveKey("second-key")
        DeepL.loseKeychainCopyForTesting()
        #expect(DeepL.loadKey() == "second-key", "the backup must hold the latest key")
        DeepL.saveKey(nil)
    }
}

struct SessionBackupTests {

    private var vaultURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appending(path: "session-vault.json")
    }

    @Test func vaultWritesKeepBothHalves() throws {
        guard let url = vaultURL else { return }
        try? FileManager.default.removeItem(at: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let account = Account(did: "did:plc:vault", handle: "vault.bsky.social",
                              pds: URL(string: "https://pds.example")!,
                              accessJwt: "access", refreshJwt: "refresh")
        SessionBackup.write(accounts: [account])
        #expect(SessionBackup.read()?.accounts.map(\.did) == ["did:plc:vault"])

        // The activeDid half is written separately and often — it must never clobber
        // the accounts half of the same file.
        SessionBackup.write(activeDid: "did:plc:vault")
        var vault = SessionBackup.read()
        #expect(vault?.accounts.first?.refreshJwt == "refresh")
        #expect(vault?.activeDid == "did:plc:vault")

        // Signing out of the last account clears activeDid and keeps the rest.
        SessionBackup.write(clearActiveDid: true)
        vault = SessionBackup.read()
        #expect(vault?.activeDid == nil)
        #expect(vault?.accounts.isEmpty == false)

        // OAuth fields ride along — a vault-restored account has to be able to refresh.
        var oauth = account
        oauth.authType = .oauth
        oauth.dpopKey = Data([1, 2, 3])
        SessionBackup.write(accounts: [oauth])
        let restored = SessionBackup.read()?.accounts.first
        #expect(restored?.isOAuth == true)
        #expect(restored?.dpopKey == Data([1, 2, 3]))
    }
}
