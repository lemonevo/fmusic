//
//  PlaybackSettingsViewController.swift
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

/// 播放: crossfade and player behaviour options.
@MainActor
final class PlaybackSettingsViewController: SettingsPageViewController {
  init() {
    super.init(title: L10n.tr("Playback"))
  }

  required init?(coder: NSCoder) {
    nil
  }

  override func buildForm() {
    let user = SettingsStore.user

    // MARK: Audio & transitions

    let crossfadeValues = [0, 3, 5, 8]
    let crossfadeTitles = crossfadeValues.map { seconds in
      seconds == 0 ? L10n.tr("Off") : L10n.tr("%d seconds", seconds)
    }
    let crossfadeIndex = crossfadeValues.firstIndex(of: user.crossfadeSeconds) ?? 0
    let crossfadeRow = makePopupRow(
      title: L10n.tr("Crossfade"),
      subtitle: L10n.tr("Crossfade Footer"),
      titles: crossfadeTitles,
      selectedIndex: crossfadeIndex
    ) { index in
      guard index >= 0, index < crossfadeValues.count else { return }
      let seconds = crossfadeValues[index]
      SettingsStore.updateUser { $0.crossfadeSeconds = seconds }
      SettingsStore.player.updateCrossfadeDuration(seconds: seconds)
    }

    let replayGainRow = makeSwitchRow(
      title: L10n.tr("Enable ReplayGain"),
      subtitle: L10n.tr(
        "Automatically normalize track volume based on replay gain information for consistent loudness."
      ),
      isOn: user.isReplayGainEnabled
    ) { isOn in
      SettingsStore.updateUser { $0.isReplayGainEnabled = isOn }
      SettingsStore.player.updateReplayGainEnabled(isEnabled: isOn)
    }
    addSection(
      header: L10n.tr("Audio"),
      rows: [crossfadeRow, replayGainRow]
    )

    // MARK: Playback behaviour

    let resumeRow = makeSwitchRow(
      title: L10n.tr("Song Playback Resume"),
      subtitle: L10n.tr(
        "Keeps track of song progress so playback continues from the previously saved position."
      ),
      isOn: user.isPlayerSongPlaybackResumeEnabled
    ) { isOn in
      SettingsStore.updateUser { $0.isPlayerSongPlaybackResumeEnabled = isOn }
    }

    let manualPlaybackRow = makeSwitchRow(
      title: L10n.tr("Manual Playback"),
      subtitle: L10n.tr("Enable to start playback only when the Play button is pressed."),
      isOn: user.isPlaybackStartOnlyOnPlay
    ) { isOn in
      SettingsStore.updateUser { $0.isPlaybackStartOnlyOnPlay = isOn }
    }

    let autoplayRow = makeSwitchRow(
      title: L10n.tr("Autoplay After End"),
      subtitle: L10n.tr(
        "When the queue ends, automatically continue playback using Instant Mix to find similar songs."
      ),
      isOn: user.isAutoplayEnabled
    ) { isOn in
      SettingsStore.updateUser { $0.isAutoplayEnabled = isOn }
    }
    addSection(
      header: L10n.tr("Playback Behavior"),
      rows: [resumeRow, manualPlaybackRow, autoplayRow]
    )
  }
}
