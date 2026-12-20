//
//  PlayerEntityActions.swift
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

/// Shared actions for the currently playing entity. The capsule and the Now Playing
/// page keep their own menu layouts, but availability checks and effects live here.
@MainActor
final class PlayerEntityActions {
  private var player: PlayerFacade { FmusicKit.shared.player }
  private var storage: PersistentStorage { FmusicKit.shared.storage }
  private var sharingPicker: NSSharingServicePicker?

  var currentSong: Song? { player.currentlyPlaying?.asSong }

  /// Capture the displayed song once so a track change cannot redirect an open menu.
  func playbackMenu(song: Song?, anchor: NSView) -> NSMenu {
    let menu = NSMenu()
    if let song {
      LibraryMenu.addCollectionActions(song, to: menu)
      menu.addPlayerAction(L10n.tr("Share"), symbol: "square.and.arrow.up") { [weak self, weak anchor] in
        guard let anchor, !song.managedObject.isDeleted else { return }
        self?.share(song, relativeTo: anchor)
      }
      LibraryMenu.addNavigation(song, to: menu)
      menu.addItem(.separator())
      LibraryMenu.addDetails(song, to: menu)
    }
    menu.addPlayerAction(L10n.tr("Desktop Lyrics"), symbol: "text.bubble",
                         checked: storage.settings.user.isDesktopLyricsEnabled) { [weak self] in
      self?.toggleDesktopLyrics()
    }
    menu.addItem(.separator())
    if song != nil {
      menu.addPlayerAction(L10n.tr("Instant Mix"), symbol: "sparkles") { [weak self] in
        self?.instantMix()
      }
    }
    return menu
  }

  func instantMix() {
    if let url = URL(string: "fmusic://x-callback-url/playRandomSongs") {
      NSWorkspace.shared.open(url)
    }
  }

  func toggleDesktopLyrics() {
    AppDelegate.sharedAppDelegate?.toggleDesktopLyrics(nil)
  }

  func matchOnlineLyrics(for target: Song? = nil) {
    guard let song = target ?? currentSong else { return }
    let service = OnlineLyricsService.shared
    let manual = service.hasManualLyrics(for: song)
    if manual {
      let alert = NSAlert()
      alert.messageText = L10n.tr("Replace manually selected lyrics?")
      alert.informativeText = L10n.tr("Automatic matching will resume only if a new match is saved.")
      alert.addButton(withTitle: L10n.tr("Match Online Lyrics"))
      alert.addButton(withTitle: L10n.tr("Cancel"))
      guard alert.runModal() == .alertFirstButtonReturn else { return }
    }
    Task { @MainActor in
      let matched = await service.matchLyrics(for: song, force: true, replacingManual: manual)
      if !matched {
        let alert = NSAlert()
        alert.messageText = L10n.tr("Lyrics were not replaced.")
        alert.informativeText = L10n.tr("Check your connection or select a recording in Lyrics Search.")
        alert.runModal()
      }
    }
  }

  func toggleFavorite() {
    guard let song = currentSong else { return }
    song.isFavorite.toggle()
    storage.main.saveContext()
  }

  func canDownload(_ song: Song) -> Bool {
    guard song.account != nil,
          !storage.settings.user.isOfflineMode,
          song.isDownloadAvailable
    else { return false }
    return !song.audioFileState().usable && !song.id.hasPrefix("local_song_")
  }

  func download(_ song: Song) {
    guard canDownload(song), let account = song.account else { return }
    FmusicKit.shared.getMeta(account.info).playableDownloadManager.download(object: song)
  }

  func addToPlaylistOptions(for song: Song) -> [(String, () -> Void)] {
    guard let accountInfo = storage.settings.accounts.active else { return [] }
    let library = storage.main.library
    let account = library.getAccount(info: accountInfo)
    var options: [(String, () -> Void)] = library.getPlaylists(for: account).map { playlist in
      (playlist.name, { playlist.append(playable: song) })
    }
    options.insert((L10n.tr("New Playlist"), {
      let playlist = library.createPlaylist(account: account)
      playlist.name = L10n.tr("New Playlist")
      playlist.append(playable: song)
      library.saveContext()
      FmusicKit.shared.notificationHandler.post(
        name: .librarySongsSynced,
        object: nil,
        userInfo: nil
      )
    }), at: 0)
    return options
  }

  func share(_ song: Song, relativeTo anchor: NSView) {
    let text = "\(song.title) — \(song.creatorName)"
    let picker = NSSharingServicePicker(items: [text])
    sharingPicker = picker
    picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
  }
}
