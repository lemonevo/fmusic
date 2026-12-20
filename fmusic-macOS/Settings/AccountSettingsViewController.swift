//
//  AccountSettingsViewController.swift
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
import UniformTypeIdentifiers
import fmusicKit

/// 账户: information about the active account plus the two destructive account actions.
///
/// Both actions are shared with the Catalyst app through `LibraryResyncService`, so the
/// AppKit app does not reimplement any of the sync/logout logic:
/// - Resync runs the backend's full indexer behind a modal progress sheet. It keeps the
///   library, the downloaded songs and the playback data; only library metadata is refreshed.
/// - Logout removes the account's login credentials and its downloaded files and returns the
///   app to the "not logged in" state.
@MainActor
final class AccountSettingsViewController: SettingsPageViewController {
  var transferring = false
  private let service = LibraryResyncService()
  private var resyncTask: Task<Void, Never>?
  private var resyncProgressViewController: LibraryResyncProgressViewController?

  init() {
    super.init(title: L10n.tr("Account"))
  }

  required init?(coder: NSCoder) {
    nil
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(accountDidChange),
      name: .accountActiveChanged,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(accountDidChange),
      name: .accountDeleted,
      object: nil
    )
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  @objc
  private func accountDidChange() {
    reloadForm()
  }

  override func buildForm() {
    let storage = SettingsStore.storage
    let accountInfo = storage.settings.accounts.active
    let credentials = storage.settings.accounts.getSetting(accountInfo).read.loginCredentials

    guard let credentials,
          let accountInfo = SettingsStore.activeAccount
    else {
      addSection(rows: [makeTextRow(L10n.tr("You aren't logged in yet."))])
      addButton(title: L10n.tr("Add Account")) {
        LoginWindowController.presentLogin()
      }
      return
    }

    var rows: [NSView] = []
    if credentials.backendApi == .local {
      let folderPath = credentials.localFolderPath ?? credentials.displayServerUrl
      rows.append(makeValueRow(title: L10n.tr("Local Folder"), value: folderPath))
    } else {
      rows.append(makeValueRow(title: L10n.tr("Username"), value: credentials.username))
      rows.append(makeValueRow(title: L10n.tr("URL"), value: credentials.displayServerUrl))
    }
    rows.append(
      makeValueRow(
        title: L10n.tr("Backend API"),
        value: L10n.tr(credentials.backendApi.description)
      )
    )
    addSection(
      header: L10n.tr("Account"),
      footer: L10n.tr(
        "Use \"Add Account\" to add a Local Folder or another WebDAV source, and switch between sources from the sidebar footer."
      ),
      rows: rows
    )

    var sourceActions = [SettingsButton(title: L10n.tr("Add Account")) {
      LoginWindowController.presentLogin()
    }]
    if credentials.backendApi == .local {
      sourceActions.append(SettingsButton(title: L10n.tr("Choose Folder…")) { [weak self] in
        self?.chooseLocalFolder(accountInfo: accountInfo, credentials: credentials)
      })
    }
    addActions(sourceActions)
    var syncRows = [NSView]()
    if credentials.backendApi == .webdav {
      let key = WebDAVSchedule.key(accountInfo)
      let selection = UserDefaults.standard.integer(forKey: key)
      syncRows.append(makePopupRow(title: "自动同步", titles: ["关闭", "启动时", "每小时", "每天"],
                                   selectedIndex: selection) { value in
        UserDefaults.standard.set(value, forKey: key)
      })
      if let date = WebDAVReport.lastSuccess(accountInfo) {
        syncRows.append(makeValueRow(title: "上次完整同步", value: date.formatted()))
      }
      if let report = WebDAVReport.latest(accountInfo) {
        let summary = report.failures.isEmpty ? "最近一次同步无失败项" : "最近一次同步有 \(report.failures.count) 项失败"
        syncRows.append(actionRow("同步报告", subtitle: summary, button: "查看…") { [weak self] in
          self?.showReport(report, info: accountInfo)
        })
      }
    }
    syncRows.append(actionRow(L10n.tr("Resync Library"), button: "同步…") { [weak self] in
      self?.confirmResync()
    })
    syncRows.append(actionRow("修复缺失封面", subtitle: "优先读取本机封面，再在线补全。", button: "修复") {
      Task { @MainActor in
        let count = await MetadataBackfillService.shared.repairCovers(for: accountInfo)
        LibraryMenu.message("本机恢复 \(count.local) 张封面，在线补全 \(count.online) 张封面" + (count.details.isEmpty ? "" : "\n" + count.details))
      }
    })
    addSection(header: "同步与维护", rows: syncRows)
    let export = actionRow("导出曲库备份", button: "导出…") { [weak self] in
      self?.transfer(accountInfo, importing: false)
    }
    let restore = actionRow("恢复曲库备份", button: "恢复…") { [weak self] in
      self?.transfer(accountInfo, importing: true)
    }
    for case let row as SettingsRowView in [export, restore] {
      (row.control as? NSButton)?.isEnabled = !transferring
    }
    addSection(header: transferring ? "正在处理备份…" : "备份与恢复",
               footer: "仅包含当前来源的收藏、普通歌单和歌曲播放记录。JSON 文件为明文，不包含密码、音频、封面、歌词或设置。恢复前请先同步曲库。",
               rows: [export, restore])
    addSection(rows: [actionRow(L10n.tr("Logout"), subtitle: "将移除此账号的本机下载和登录凭据。", button: "退出…",
                                destructive: true) { [weak self] in self?.confirmLogout() }])
  }

  private func chooseLocalFolder(accountInfo: AccountInfo, credentials: LoginCredentials) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = L10n.tr("Select")
    if let currentPath = credentials.localFolderPath {
      panel.directoryURL = URL(fileURLWithPath: currentPath, isDirectory: true)
    }

    let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
      guard response == .OK, let url = panel.url else { return }
      do {
        let bookmark = try LocalFolderAccess.createBookmark(for: url)
        var updated = credentials
        LocalFolderAccess.shared.deactivate(key: credentials.serverUrl)
        updated.localFolderBookmark = bookmark
        updated.localFolderPath = url.path
        SettingsStore.storage.settings.accounts.updateSetting(accountInfo) { setting in
          setting.loginCredentials = updated
        }
        self?.reloadForm()
        LocalMusicWatcher.shared.restart()
        self?.startResync(accountInfo: accountInfo)
      } catch {
        self?.presentResyncError(error)
      }
    }

    if let window = view.window {
      panel.beginSheetModal(for: window, completionHandler: handler)
    } else {
      handler(panel.runModal())
    }
  }

  // MARK: - Alerts

  private func present(
    _ alert: NSAlert,
    completion: @escaping (NSApplication.ModalResponse) -> Void
  ) {
    guard let window = view.window else {
      completion(alert.runModal())
      return
    }
    alert.beginSheetModal(for: window, completionHandler: completion)
  }

  // MARK: - Resync

  private func confirmResync() {
    guard let accountInfo = SettingsStore.activeAccount else { return }

    let alert = NSAlert()
    alert.messageText = L10n.tr("Resync Library")
    alert.informativeText = L10n.tr(
      "This will rescan your music source and pick up added, changed, or removed files. Unchanged files are skipped, and your downloads and playback data stay on this device.\n\nDo you want to resync your library?"
    )
    alert.alertStyle = .warning
    alert.addButton(withTitle: L10n.tr("Resync"))
    alert.addButton(withTitle: L10n.tr("Cancel"))

    present(alert) { [weak self] response in
      guard response == .alertFirstButtonReturn else { return }
      // Start after the confirmation sheet finished its dismissal animation so the
      // progress sheet can be attached without a sheet transition conflict.
      DispatchQueue.main.async {
        self?.startResync(accountInfo: accountInfo)
      }
    }
  }

  private func showReport(_ report: WebDAVReport, info: AccountInfo) {
    let alert = NSAlert()
    alert.messageText = report.partialRetry ? "重试结果" : "WebDAV 同步报告"
    var lines = [report.finished.formatted(),
                 "新增 \(report.added) · 更新 \(report.updated) · 移除 \(report.removed) · 跳过 \(report.skipped)",
                 "歌词 \(report.lyrics) · 封面 \(report.covers) · 失败 \(report.failures.count)"]
    if report.truncated { lines.append("目录超出扫描上限，请选择更小的音乐目录") }
    if report.cleanupSkipped { lines.append("本次保留了旧曲库记录") }
    if !report.heldPaths.isEmpty { lines.append("有 \(report.heldPaths.count) 首歌曲已不在来源中，确认后将重新检查并移除失效记录。") }
    alert.informativeText = lines.joined(separator: "\n")
    alert.addButton(withTitle: "关闭")
    if !report.failures.isEmpty || !report.heldPaths.isEmpty {
      let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 410, height: 160))
      let text = NSTextView(frame: scroll.bounds)
      text.isEditable = false
      text.isVerticallyResizable = true
      text.string = (report.failures.map { $0.path + " · " + $0.reason } + report.heldPaths.sorted()).joined(separator: "\n")
      scroll.documentView = text
      scroll.hasVerticalScroller = true
      alert.accessoryView = scroll
      alert.addButton(withTitle: report.failures.isEmpty ? "确认并重新同步" : "仅重试失败项")
    }
    present(alert) { [weak self] result in
      guard result == .alertSecondButtonReturn, SettingsStore.activeAccount == info else { return }
      self?.startResync(accountInfo: info, retry: report.failures.isEmpty ? nil : report, approved: report.heldPaths)
    }
  }

  private func startResync(accountInfo: AccountInfo, retry: WebDAVReport? = nil, approved: Set<String> = []) {
    guard resyncTask == nil else { return }

    let progressViewController = LibraryResyncProgressViewController()
    progressViewController.onCancel = { [weak self] in
      // Cancelling is safe: `LibraryResyncService` restarts the background managers before
      // it returns and lets the indexer finish in the background (like the Catalyst app's
      // "Skip Sync"), so no library, download or playback data is affected.
      self?.resyncTask?.cancel()
    }
    resyncProgressViewController = progressViewController
    presentAsSheet(progressViewController)

    let service = service
    let started = Date()
    resyncTask = Task { @MainActor [weak self] in
      let result: Result<Void, Error>
      do {
        try await WebDAVReport.$approved.withValue(approved) {
          try await WebDAVReport.$retry.withValue(retry) {
            try await service.resyncLibrary(accountInfo: accountInfo) { [weak self] progress in
              self?.resyncProgressViewController?.update(progress)
            }
          }
        }
        result = .success(())
      } catch {
        result = .failure(error)
      }
      self?.resyncDidFinish(result, info: accountInfo, started: started)
    }
  }

  private func resyncDidFinish(_ result: Result<Void, Error>, info: AccountInfo, started: Date) {
    resyncTask = nil

    if let progressViewController = resyncProgressViewController {
      resyncProgressViewController = nil
      if progressViewController.presentingViewController != nil {
        dismiss(progressViewController)
      }
    }

    // The library lists in the main window reload from the
    // `.librarySongsSynced` notification the service posts.
    reloadForm()

    if let report = WebDAVReport.latest(info), report.finished >= started,
       SettingsStore.activeAccount == info {
      DispatchQueue.main.async { [weak self] in self?.showReport(report, info: info) }
      return
    }
    switch result {
    case .success:
      break
    case .failure(let error):
      // A cancelled resync is not an error: the service restored the app state already.
      guard !(error is CancellationError) else { return }
      // Wait for the sheet dismissal before presenting the error as another sheet.
      DispatchQueue.main.async { [weak self] in
        self?.presentResyncError(error)
      }
    }
  }

  private func presentResyncError(_ error: Error) {
    let alert = NSAlert()
    alert.messageText = L10n.tr("Resync Library")
    alert.informativeText = error.localizedDescription
    alert.alertStyle = .warning
    alert.addButton(withTitle: L10n.tr("OK"))
    present(alert) { _ in }
  }

  // MARK: - Logout

  private func confirmLogout() {
    guard let accountInfo = SettingsStore.activeAccount else { return }

    let alert = NSAlert()
    alert.messageText = L10n.tr("Logout")
    alert.informativeText = L10n.tr(
      "Logging out will sign you out of the current account. Your login credentials will be removed, and all downloaded files for this account will be deleted.\n\nDo you want to log out?"
    )
    alert.alertStyle = .critical
    alert.addButton(withTitle: L10n.tr("Logout")).hasDestructiveAction = true
    alert.addButton(withTitle: L10n.tr("Cancel"))

    present(alert) { [weak self] response in
      guard response == .alertFirstButtonReturn else { return }
      self?.performLogout(accountInfo: accountInfo)
    }
  }

  private func performLogout(accountInfo: AccountInfo) {
    // Removes the credentials and the account's downloaded/cached files, stops the
    // background managers, detaches the player and posts `.accountActiveChanged` /
    // `.accountDeleted`, so the main window (song list, sidebar footer) updates itself.
    do { try service.logout(accountInfo: accountInfo) }
    catch {
      showSettingsError("未能退出账号", message: error.localizedDescription)
      return
    }
    // The page now has to show the "not logged in" state.
    reloadForm()
  }
}
