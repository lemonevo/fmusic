import Foundation
import XCTest
@testable import fmusicKit

final class AccountVaultTests: XCTestCase {
  private final class Vault: CredentialVault, @unchecked Sendable {
    var items = [UUID: Data]()
    var denyRead = false
    var denyWrite = false
    var denyDelete = false
    func insert(_ data: Data, id: UUID) throws {
      guard !denyWrite else { throw CredentialError.inaccessible }
      items[id] = data
    }
    func read(_ id: UUID) throws -> Data {
      guard !denyRead, let data = items[id] else { throw CredentialError.inaccessible }
      return data
    }
    func remove(_ id: UUID) throws {
      guard !denyDelete else { throw CredentialError.cleanup }
      items[id] = nil
    }
  }

  private let key = PersistentStorage.UserDefaultsKey.SettingsAccount.rawValue
  private let suite = "fmusic.test.\(UUID())"
  private lazy var defaults = UserDefaults(suiteName: suite)!
  private let vault = Vault()
  private var store: AccountStore { AccountStore(defaults: defaults, vault: vault) }
  private func login(_ name: String) -> LoginCredentials {
    var login = LoginCredentials(serverUrl: "https://example.invalid/music", username: name,
                                 password: "test-marker-\(name)", backendApi: .webdav)
    login.httpHeaders = ["Authorization": "test-header-\(name)"]
    return login
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: suite)
    super.tearDown()
  }

  func testMultipleAccountsMigrateAndReadBackWithoutSecrets() throws {
    var legacy = AccountSettings()
    legacy.login(login("first"))
    legacy.login(login("second"))
    defaults.set(try JSONEncoder().encode(legacy), forKey: key)
    try store.prepare()
    try store.prepare()
    XCTAssertEqual(vault.items.count, 2)
    let json = String(decoding: try XCTUnwrap(defaults.data(forKey: key)), as: UTF8.self)
    for marker in ["test-marker", "test-header", "Authorization", "example.invalid"] {
      XCTAssertFalse(json.contains(marker))
    }
    var saved = store.load()
    for account in saved.allAccounts {
      let c = try XCTUnwrap(saved.getSetting(account).read.loginCredentials)
      XCTAssertEqual(c.password, login(c.username).password)
      XCTAssertEqual(c.httpHeaders, login(c.username).httpHeaders)
    }
    saved.logout(try XCTUnwrap(saved.active))
    try store.save(saved)
    XCTAssertEqual(vault.items.count, 1)
    XCTAssertEqual(store.load().activeSetting.read.loginCredentials?.username, "first")
  }

  func testMigrationFailurePreservesOldData() throws {
    var legacy = AccountSettings()
    legacy.login(login("legacy"))
    let original = try JSONEncoder().encode(legacy)
    defaults.set(original, forKey: key)
    vault.denyRead = true
    XCTAssertThrowsError(try store.prepare())
    XCTAssertEqual(defaults.data(forKey: key), original)
    XCTAssertTrue(vault.items.isEmpty)
    vault.denyRead = false
    try store.prepare()
    XCTAssertEqual(store.load().activeSetting.read.loginCredentials?.password, "test-marker-legacy")
  }

  func testDeniedWriteDoesNotReplaceWorkingLogin() throws {
    var settings = AccountSettings()
    settings.login(login("stable"))
    try store.save(settings)
    var changed = login("stable")
    changed.changePasswordAndHash(password: "replacement")
    settings.login(changed)
    vault.denyWrite = true
    XCTAssertThrowsError(try store.save(settings))
    XCTAssertEqual(store.load().activeSetting.read.loginCredentials?.password, "test-marker-stable")
    vault.denyWrite = false
    try store.save(settings)
    XCTAssertEqual(vault.items.count, 1)
    XCTAssertEqual(store.load().activeSetting.read.loginCredentials?.password, "replacement")
  }

  func testLogoutRetriesFailedDeletionAndRejectsStalePreferences() throws {
    var original = AccountSettings()
    original.login(login("remote"))
    try store.save(original)
    let stale = store.load()
    var signedOut = stale
    signedOut.logout(try XCTUnwrap(stale.active))
    vault.denyDelete = true
    try store.save(signedOut)
    XCTAssertEqual(vault.items.count, 1)
    XCTAssertNil(store.load().active)
    vault.denyDelete = false
    try store.prepare()
    XCTAssertTrue(vault.items.isEmpty)
    XCTAssertThrowsError(try store.save(stale))
    XCTAssertNil(store.load().active)
  }

  func testWebDAVDisplayHidesAuthentication() {
    var account = login("test")
    account.serverUrl = "https://user:secret@example.invalid:443/music?token=hidden#fragment"
    XCTAssertEqual(account.displayServerUrl, "https://example.invalid:443/music")
  }

  func testLockedReferenceSurvivesLocalAccountUpdate() throws {
    var settings = AccountSettings()
    settings.login(login("remote"))
    let remote = try XCTUnwrap(settings.active)
    try store.save(settings)
    vault.denyRead = true
    XCTAssertThrowsError(try store.prepare())
    var loaded = store.load()
    XCTAssertNil(loaded.activeSetting.read.loginCredentials)
    loaded.login(LoginCredentials(serverUrl: "/fixture", username: "Local", password: "", backendApi: .local))
    try store.save(loaded)
    XCTAssertEqual(vault.items.count, 1)
    vault.denyRead = false
    XCTAssertEqual(store.load().getSetting(remote).read.loginCredentials?.username, "remote")
  }
}
