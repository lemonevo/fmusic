//
//  LoginViewController.swift
//  fmusic-macOS
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  This program is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program.  If not, see <http://www.gnu.org/licenses/>.
//

import AppKit
import fmusicKit

/// Login / add-account form of the pure AppKit app.
///
/// The flow mirrors the Catalyst `LoginVC` + `SyncVC` pair:
///  1. validate the entered credentials (or ask for a local music folder),
///  2. authenticate through the shared `BackendProxy`
///     (`meta.backendApi.login(apiType:credentials:)`),
///  3. persist the account exactly like the Catalyst login does
///     (`meta.account.assignInfo`, `storage.main.saveContext()`,
///     `storage.settings.accounts.login(credentials)`),
///  4. run the initial library sync through the shared `LibraryResyncService` and show its
///     progress callbacks,
///  5. close the window and let the shared notifications refresh the app
///     (`.accountAdded`, `.accountActiveChanged`, `.librarySongsSynced`).
///
/// Never logs or prints credentials. The password only lives in the text field and in the
/// `LoginCredentials` handed to the core, which persists it exactly like the Catalyst app.
@MainActor
final class LoginViewController: NSViewController {
  static let windowSize = NSSize(width: 480, height: 420)

  /// Called when the user closes the window without logging in.
  var onCancel: (() -> Void)?
  /// Called once the account was added and the initial sync finished or was skipped.
  var onLoginFinished: (() -> Void)?

  private var fmusic: FmusicKit { FmusicKit.shared }
  private var storage: PersistentStorage { FmusicKit.shared.storage }

  private let resyncService = LibraryResyncService()

  let sourceTypes: [BackenApiType] = [.webdav, .local]

  private var selectedApiType: BackenApiType = .webdav
  private var localFolderURL: URL?
  private var localFolderBookmark: Data?
  /// Custom HTTP headers of the previously used account of the same source type. There is
  /// no header editor in the AppKit UI yet, but prefilling keeps them when an account is
  /// added again (e.g. a Cloudflare Access service token on the WebDAV server).
  private var prefilledHTTPHeaders: [String: String] = [:]

  private var loginTask: Task<Void, Never>?
  private var isBusy = false
  /// Set as soon as the credentials and the account were persisted. From that moment on a
  /// cancelled initial sync means "skip", never "login failed".
  private var hasPersistedAccount = false
  private var didFinish = false

  // MARK: - Views

  var headerStack: NSStackView!

  let cardView = LoginCardView()
  let busyView = LoginCardView()

  let iconView = NSImageView()
  let titleLabel = NSTextField(labelWithString: "fmusic")
  let subtitleLabel = NSTextField(labelWithString: L10n.tr("Sign in to your music library"))

  let sourcePopup = NSPopUpButton(frame: .zero, pullsDown: false)
  let serverUrlField = NSTextField(frame: .zero)
  let usernameField = NSTextField(frame: .zero)
  let passwordField = NSSecureTextField(frame: .zero)
  let folderPathLabel = NSTextField(labelWithString: "")
  let chooseFolderButton = NSButton()
  var sourceRow: NSStackView!
  var serverUrlRow: NSStackView!
  var usernameRow: NSStackView!
  var passwordRow: NSStackView!
  var folderRow: NSStackView!

  let busyTitleLabel = NSTextField(labelWithString: "")
  let busyStatusLabel = NSTextField(labelWithString: "")
  let busyDetailLabel = NSTextField(labelWithString: "")
  let progressIndicator = NSProgressIndicator()

  let loginButton = NSButton()
  let cancelButton = NSButton()

  // MARK: - Lifecycle

  override func loadView() {
    let root = NSView(frame: NSRect(origin: .zero, size: Self.windowSize))
    root.wantsLayer = true
    self.view = root

    buildHeader()
    buildFormCard()
    buildBusyCard()
    buildButtons()

    updateFormVisibility()
    prefillCredentialsIfNeeded()
  }

  override func viewDidAppear() {
    super.viewDidAppear()
    if selectedApiType == .local {
      view.window?.makeFirstResponder(chooseFolderButton)
    } else {
      view.window?.makeFirstResponder(serverUrlField)
    }
  }

  // MARK: - Form state

  @objc
  func sourceTypeChanged() {
    guard sourceTypes.indices.contains(sourcePopup.indexOfSelectedItem) else { return }
    selectedApiType = sourceTypes[sourcePopup.indexOfSelectedItem]
    updateFormVisibility()
    if selectedApiType == .local {
      view.window?.makeFirstResponder(chooseFolderButton)
    } else {
      view.window?.makeFirstResponder(serverUrlField)
    }
  }

  private func updateFormVisibility() {
    let isLocal = selectedApiType == .local
    serverUrlRow?.isHidden = isLocal
    usernameRow?.isHidden = isLocal
    passwordRow?.isHidden = isLocal
    folderRow?.isHidden = !isLocal

    if isLocal {
      let path = localFolderURL?.path
      folderPathLabel.stringValue = path ?? L10n.tr("No music folder selected.")
      folderPathLabel.toolTip = path
    }
  }

  private func prefillCredentialsIfNeeded() {
    let accounts = storage.settings.accounts
    guard let credentials = accounts.getSetting(nil).read.loginCredentials else { return }
    // Like the Catalyst login: prefill only for the first account or for a second account
    // of the same source type, so a local folder path never leaks into the WebDAV form.
    guard accounts.allAccounts.isEmpty || credentials.backendApi == selectedApiType else {
      return
    }

    if accounts.allAccounts.isEmpty,
       credentials.backendApi == .webdav || credentials.backendApi == .local {
      selectedApiType = credentials.backendApi
      if let index = sourceTypes.firstIndex(of: selectedApiType) {
        sourcePopup.selectItem(at: index)
      }
      updateFormVisibility()
    }

    guard credentials.backendApi != .local else { return }
    serverUrlField.stringValue = credentials.serverUrl
    usernameField.stringValue = credentials.username
    prefilledHTTPHeaders = credentials.httpHeaders
  }

  // MARK: - Login

  @objc
  func chooseFolderPressed() {
    chooseLocalFolder(autoLogin: false)
  }

  @objc
  func submitPressed() {
    guard !isBusy else { return }
    startLogin()
  }

  @objc
  func cancelPressed() {
    if isBusy {
      if hasPersistedAccount {
        finishLogin()
        return
      }
      loginTask?.cancel()
    }
    onCancel?()
  }

  private func startLogin() {
    let apiType = selectedApiType
    guard let credentials = makeCredentials(for: apiType) else { return }

    let accountInfo = Account.createInfo(credentials: credentials)
    guard !storage.settings.accounts.allAccounts.contains(accountInfo) else {
      showError(message: L10n.tr("Account already added!"))
      return
    }

    beginBusy()
    loginTask?.cancel()
    loginTask = Task { @MainActor [weak self] in
      guard let self else { return }
      await self.performLogin(credentials: credentials, apiType: apiType)
    }
  }

  private func makeCredentials(for apiType: BackenApiType) -> LoginCredentials? {
    if apiType == .local {
      guard let url = localFolderURL, let bookmark = localFolderBookmark else {
        // Catalyst parity: pressing Login without a folder opens the folder picker and
        // starts the login right after the user selected one.
        chooseLocalFolder(autoLogin: true)
        return nil
      }
      var credentials = LoginCredentials(
        serverUrl: url.path,
        username: "Local",
        password: ""
      )
      credentials.backendApi = .local
      credentials.localFolderBookmark = bookmark
      credentials.localFolderPath = url.path
      return credentials
    }

    let serverUrl = serverUrlField.stringValue
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !serverUrl.isEmpty else {
      showError(message: L10n.tr("No server URL given!"))
      return nil
    }
    guard serverUrl.hasHTTPProtocolPrefix else {
      showError(
        message: L10n
          .tr("Please provide either 'https://' or 'http://' in your server URL.")
      )
      return nil
    }
    let username = usernameField.stringValue
    guard !username.isEmpty else {
      showError(message: L10n.tr("No username given!"))
      return nil
    }
    let password = passwordField.stringValue
    guard !password.isEmpty else {
      showError(message: L10n.tr("No password given!"))
      return nil
    }

    var credentials = LoginCredentials(
      serverUrl: serverUrl,
      username: username,
      password: password
    )
    credentials.httpHeaders = prefilledHTTPHeaders
    return credentials
  }

  private func performLogin(credentials: LoginCredentials, apiType: BackenApiType) async {
    var credentials = credentials
    let initialAccountInfo = Account.createInfo(credentials: credentials)
    var accountInfo = initialAccountInfo
    let meta = fmusic.getMeta(initialAccountInfo)

    do {
      // Step 1: authenticate with the selected backend (WebDAV or local folder). This is
      // exactly the call the Catalyst login uses; it also activates the folder bookmark.
      let authenticatedApiType = try await meta.backendApi.login(
        apiType: apiType,
        credentials: credentials
      )
      try Task.checkCancellation()

      // Step 2: persist the account the same way the Catalyst login does.
      credentials.backendApi = authenticatedApiType
      accountInfo = Account.createInfo(credentials: credentials)
      meta.backendApi.selectedApi = authenticatedApiType
      meta.account.assignInfo(info: accountInfo)
      storage.main.saveContext()
      try storage.settings.persistLogin(credentials)
      meta.backendApi.provideCredentials(credentials: credentials)
      hasPersistedAccount = true

      // The account switcher / sidebar footer and the account settings listen to these.
      fmusic.notificationHandler.post(name: .accountAdded, object: nil, userInfo: nil)
      fmusic.notificationHandler.post(name: .accountActiveChanged, object: nil, userInfo: nil)
    } catch {
      fmusic.resetMeta(initialAccountInfo)
      handleLoginFailure(error)
      return
    }

    // Step 3: initial full library sync with progress (reused from the shared core).
    await runInitialSync(accountInfo: accountInfo)
  }

  private func runInitialSync(accountInfo: AccountInfo) async {
    beginSyncProgress()
    Self.setImportStatus("正在扫描…", for: accountInfo)
    defer { Self.setImportStatus(nil, for: accountInfo) }
    do {
      try await resyncService.resyncLibrary(accountInfo: accountInfo, batchSaved: { [weak self] in
        self?.finishLogin()
      }) { [weak self] progress in
        guard let self else { return }
        if !self.didFinish { self.updateSyncProgress(progress) }
        if progress.totalCount > 0 {
          Self.setImportStatus("同步中 \(progress.parsedObjectCount)/\(progress.totalCount)", for: accountInfo)
        } else if progress.parsedObjectCount > 0 {
          Self.setImportStatus("已扫描 \(progress.parsedObjectCount) 首", for: accountInfo)
        }
      }
      finishLogin()
    } catch is CancellationError {
      finishLogin()
    } catch {
      if didFinish {
        if storage.settings.accounts.active == accountInfo {
          LibraryMenu.message("后台同步未完成，已保留导入的歌曲。\n" + error.localizedDescription)
        }
        return
      }
      endBusy()
      presentSyncFailedAlert(error)
    }
  }

  static let importChanged = Notification.Name("fmusic.initialImportChanged")
  private(set) static var importStatus: [AccountInfo: String] = [:]

  static func setImportStatus(_ text: String?, for account: AccountInfo) {
    importStatus[account] = text
    NotificationCenter.default.post(name: importChanged, object: nil)
  }

  private func finishLogin() {
    guard !didFinish else { return }
    didFinish = true
    loginTask = nil
    // The library lists reload from `.librarySongsSynced`; this also updates the sidebar
    // footer and the title independent of whether the indexer already finished.
    fmusic.notificationHandler.post(name: .accountActiveChanged, object: nil, userInfo: nil)
    DispatchQueue.main.async { [weak self] in
      self?.onLoginFinished?()
    }
  }

  // MARK: - Failure handling

  private func handleLoginFailure(_ error: Error) {
    endBusy()
    guard !(error is CancellationError), !Task.isCancelled else { return }
    showError(message: Self.localizedLoginErrorMessage(for: error))
  }

  private static func localizedLoginErrorMessage(for error: Error) -> String {
    if let localizedError = error as? LocalizedError,
       let description = localizedError.errorDescription,
       !description.isEmpty {
      return description
    }
    return L10n.tr("Not able to login!")
  }

  private func presentSyncFailedAlert(_ error: Error) {
    guard let window = view.window else {
      finishLogin()
      return
    }
    let alert = NSAlert()
    alert.messageText = L10n.tr("Initial Sync")
    alert.informativeText = error.localizedDescription
    alert.alertStyle = .warning
    alert.addButton(withTitle: L10n.tr("OK"))
    alert.beginSheetModal(for: window) { [weak self] _ in
      self?.finishLogin()
    }
  }

  private func showError(message: String) {
    guard let window = view.window else { return }
    let alert = NSAlert()
    alert.messageText = L10n.tr("Login failed")
    alert.informativeText = message
    alert.alertStyle = .warning
    alert.addButton(withTitle: L10n.tr("OK"))
    alert.beginSheetModal(for: window) { [weak self] _ in
      guard let self else { return }
      DispatchQueue.main.async {
        self.view.window?.makeFirstResponder(self.passwordField)
      }
    }
  }

  // MARK: - Local folder

  private func chooseLocalFolder(autoLogin: Bool) {
    guard let window = view.window else { return }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = false
    panel.directoryURL = localFolderURL
    panel.beginSheetModal(for: window) { [weak self] response in
      guard let self, response == .OK, let url = panel.url else { return }
      self.setLocalFolder(url)
      if autoLogin {
        self.startLogin()
      }
    }
  }

  private func setLocalFolder(_ url: URL) {
    do {
      let bookmark = try LocalFolderAccess.createBookmark(for: url)
      localFolderURL = url
      localFolderBookmark = bookmark
      updateFormVisibility()
    } catch {
      showError(message: error.localizedDescription)
    }
  }

  // MARK: - Busy state / progress

  private func beginBusy() {
    isBusy = true
    cardView.isHidden = true
    busyView.isHidden = false
    loginButton.isHidden = true
    cancelButton.title = L10n.tr("Cancel")
    cancelButton.isEnabled = true
    busyTitleLabel.stringValue = L10n.tr("Login")
    busyStatusLabel.stringValue = ""
    busyDetailLabel.stringValue = ""
    progressIndicator.isIndeterminate = true
    progressIndicator.doubleValue = 0
    progressIndicator.startAnimation(nil)
    view.window?.makeFirstResponder(nil)
  }

  private func beginSyncProgress() {
    busyTitleLabel.stringValue = L10n.tr("Initial Sync")
    busyStatusLabel.stringValue = L10n.tr("Initial Sync")
    busyDetailLabel.stringValue = ""
    progressIndicator.isIndeterminate = true
    progressIndicator.startAnimation(nil)
    cancelButton.title = "后台同步"
    cancelButton.isEnabled = true
  }

  private func endBusy() {
    isBusy = false
    cardView.isHidden = false
    busyView.isHidden = true
    loginButton.isHidden = false
    cancelButton.title = L10n.tr("Cancel")
    cancelButton.isEnabled = true
    progressIndicator.stopAnimation(nil)
    progressIndicator.isIndeterminate = true
    progressIndicator.doubleValue = 0
  }

  private func updateSyncProgress(_ progress: LibrarySyncProgress) {
    switch progress.phase {
    case .preparing:
      busyStatusLabel.stringValue = L10n.tr("Initial Sync")
    case .artist:
      busyStatusLabel.stringValue = L10n.tr("Syncing artists ...")
    case .album:
      busyStatusLabel.stringValue = L10n.tr("Syncing albums ...")
    case .song:
      busyStatusLabel.stringValue = L10n.tr("Syncing songs ...")
    case .playlist:
      busyStatusLabel.stringValue = L10n.tr("Syncing playlists ...")
    case .genre:
      busyStatusLabel.stringValue = L10n.tr("Syncing genres ...")
    case .podcast:
      busyStatusLabel.stringValue = L10n.tr("Syncing podcasts ...")
    case .cache:
      busyStatusLabel.stringValue = L10n.tr("Applying cache ...")
    case .finished:
      busyStatusLabel.stringValue = L10n.tr("Done")
      cancelButton.isEnabled = false
    }

    if let fraction = progress.fractionCompleted {
      progressIndicator.stopAnimation(nil)
      progressIndicator.isIndeterminate = false
      progressIndicator.doubleValue = fraction
      busyDetailLabel.stringValue = String(
        format: "%d / %d",
        progress.parsedObjectCount,
        progress.totalCount
      )
    } else {
      progressIndicator.isIndeterminate = true
      progressIndicator.startAnimation(nil)
      busyDetailLabel.stringValue = ""
    }
  }

  /// Stop authentication only. A persisted account continues importing without the window.
  func cancelPendingWork() {
    if hasPersistedAccount { didFinish = true } else { loginTask?.cancel() }
    loginTask = nil
  }
}

// MARK: - NSTextFieldDelegate

extension LoginViewController: NSTextFieldDelegate {
  func control(
    _ control: NSControl,
    textView: NSTextView,
    doCommandBy commandSelector: Selector
  ) -> Bool {
    // Esc cancels the window (or skips a running sync) even while a text field is edited;
    // the field editor would otherwise swallow the first Esc to end editing.
    if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
      cancelPressed()
      return true
    }
    return false
  }
}

// MARK: - String

private extension String {
  var hasHTTPProtocolPrefix: Bool {
    hasPrefix("https://") || hasPrefix("http://")
  }
}
