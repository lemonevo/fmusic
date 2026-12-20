//
//  PlayerBarTrackInfo.swift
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
import CoreMedia
import fmusicKit

extension PlayerBarViewController {
  func refreshInfo() {
    if let playable = player.currentlyPlaying {
      titleLabel.stringValue = playable.title
      artistLabel.stringValue = playable.creatorName
    } else {
      titleLabel.stringValue = L10n.tr("No music playing")
      artistLabel.stringValue = ""
    }
  }

  func refreshArtwork() {
    artworkView.fadesCover = true
    artworkView.display(player.currentlyPlaying)
    coverPrefetch?.cancel()
    guard player.isPlaying, player.repeatMode != .single else { return }
    coverPrefetch = Task { [weak self] in
      // Let rapid skips settle before resolving the next local thumbnail.
      do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
      guard let self, self.player.isPlaying else { return }
      let next = PlayerIndex(queueType: self.player.userQueueCount > 0 ? .user : .next, index: 0)
      let setting = self.storage.settings.accounts.activeSetting.read
      guard let path = self.player.getPlayable(at: next)?.imagePath(setting: setting.artworkDisplayPreference) else { return }
      _ = await ArtworkImageLoader.imageAsync(atPath: path, maxPixelSize: 160)
    }
  }
}
