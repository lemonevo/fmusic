//
//  LibrarySettingsViewController.swift
//  fmusic-macOS
//
//  Native AppKit port of Catalyst `LibrarySettingsView`: library counts and
//  background-sync progress, refreshed while the page is visible.
//

import AppKit
import fmusicKit

@MainActor
final class LibrarySettingsViewController: StatisticsSettingsPage {
  private var displayedAccount: AccountInfo?
  private var values: [NSTextField] = []

  init() {
    super.init(title: L10n.tr("Library"))
  }

  required init?(coder: NSCoder) {
    nil
  }

  override func buildForm() {
    values.removeAll()
    displayedAccount = SettingsStore.activeAccount
    guard displayedAccount != nil else {
      addSection(rows: [makeTextRow(L10n.tr("You aren't logged in yet."))])
      return
    }
    let titles = ["Playlists", "Artists", "Albums", "Songs", "Initial Sync", "Progress"]
    let rows = titles.map { title in
      let label = makeValueLabel("—")
      values.append(label)
      return SettingsRowView(title: L10n.tr(title), control: label)
    }
    addSection(rows: Array(rows.prefix(5)))
    addSection(header: L10n.tr("Background song sync"), rows: [rows[5]])
  }

  override func readStatistics() async {
    if displayedAccount != SettingsStore.activeAccount { reloadForm() }
    guard let info = displayedAccount else { return }
    let storage = SettingsStore.storage
    guard let counts = try? await storage.async.performAndGet(body: { companion -> [String] in
      let library = companion.library
      guard let account = library.getAccount(ident: info.ident) else { return [] }
      let albums = library.getAlbumCount(for: account)
      let synced = library.getAlbumWithSyncedSongsCount(for: account)
      let progress = albums < 1 ? "0.0%" : String(format: "%.1f%%", Float(synced) * 100 / Float(albums))
      return [String(library.getPlaylistCount(for: account)), String(library.getArtistCount(for: account)),
              String(albums), String(library.getSongCount(for: account)), progress]
    }), !Task.isCancelled, SettingsStore.activeAccount == info, counts.count == 5 else { return }
    let status = storage.settings.accounts.getSetting(info).read.initialSyncCompletionStatus.description
    var metrics = counts
    metrics.insert(status, at: 4)
    for (label, value) in zip(values, metrics) { updateValue(label, value) }
  }
}
