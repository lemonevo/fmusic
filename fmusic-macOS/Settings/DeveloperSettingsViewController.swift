//
//  DeveloperSettingsViewController.swift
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

@MainActor
final class DeveloperSettingsViewController: SettingsPageViewController {

  init() {
    super.init(title: L10n.tr("Developer"))
  }

  required init?(coder: NSCoder) {
    nil
  }

  private var storage: PersistentStorage { FmusicKit.shared.storage }
  private var library: LibraryStorage { storage.main.library }
  private var cacheFileManager: CacheFileManager { .shared }

  private var activeAccountInfo: AccountInfo? { storage.settings.accounts.active }

  // MARK: - Form

  override func buildForm() {
    addButton(title: L10n.tr("Copy Diagnostics")) { [weak self] in
      self?.copyDiagnostics()
    }
    addButton(title: L10n.tr("Open Data Folder")) { [weak self] in
      self?.openDataFolder()
    }

    addSection(
      header: L10n.tr("Diagnostics"),
      footer: L10n.tr("The diagnostics contain the account, library counts, player state and the latest events."),
      rows: makeDiagnosticsRows()
    )

  }

  // MARK: - Diagnostics

  private func makeDiagnosticsRows() -> [NSView] {
    var rows = [NSView]()

    let credentials = storage.settings.accounts.activeSetting.read.loginCredentials
    rows.append(makeValueRow(
      title: L10n.tr("Account"),
      value: credentials?.username ?? L10n.tr("No account is signed in.")
    ))
    rows.append(makeValueRow(
      title: L10n.tr("Server"),
      value: credentials?.displayServerUrl ?? "—"
    ))

    if let accountInfo = activeAccountInfo {
      let account = library.getAccount(info: accountInfo)
      let counts: [(String, Int)] = [
        (L10n.tr("Songs"), library.getSongCount(for: account)),
        (L10n.tr("Albums"), library.getAlbumCount(for: account)),
        (L10n.tr("Artists"), library.getArtistCount(for: account)),
        (L10n.tr("Genres"), library.getGenreCount(for: account)),
        (L10n.tr("Playlists"), library.getPlaylistCount(for: account)),
      ]
      for (title, count) in counts {
        rows.append(makeValueRow(title: title, value: String(count)))
      }
    }

    let version = Bundle.main.object(
      forInfoDictionaryKey: "CFBundleShortVersionString"
    ) as? String ?? "—"
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    rows.append(makeValueRow(title: L10n.tr("Version"), value: version))
    rows.append(makeValueRow(title: L10n.tr("Build Number"), value: build))
    rows.append(makeValueRow(
      title: L10n.tr("Data Folder"),
      value: CoreDataPersistentManager.storeDirectoryURL.path
    ))
    rows.append(makeValueRow(
      title: L10n.tr("Database Path"),
      value: CoreDataPersistentManager.storeURL.path
    ))
    if let accountInfo = activeAccountInfo,
       let artworkPath = cacheFileManager
       .getOrCreateAbsoluteArtworksDirectory(for: accountInfo)?.path {
      rows.append(makeValueRow(title: L10n.tr("Artwork Cache"), value: artworkPath))
    }
    return rows
  }

  // MARK: - Actions

  private func copyDiagnostics() {
    let json = LogData.collectInformation(fmusicData: FmusicKit.shared).asJSONString()
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    guard pasteboard.setString(json, forType: .string) else {
      showSettingsError(L10n.tr("Copy Diagnostics"), message: "未能写入剪贴板，请重试。")
      return
    }
    presentAlert(
      title: L10n.tr("Copy Diagnostics"),
      message: L10n.tr("Diagnostic information copied to the clipboard.")
    )
  }

  private func openDataFolder() {
    let folderURL = CoreDataPersistentManager.storeDirectoryURL
    do {
      try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
      openSettingsFolder(folderURL)
    } catch {
      showSettingsError(L10n.tr("Open Data Folder"), message: error.localizedDescription)
    }
  }

  private func presentAlert(
    title: String,
    message: String,
    style: NSAlert.Style = .informational
  ) {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.alertStyle = style
    alert.addButton(withTitle: L10n.tr("OK"))
    if let window = view.window {
      alert.beginSheetModal(for: window)
    } else {
      alert.runModal()
    }
  }
}
