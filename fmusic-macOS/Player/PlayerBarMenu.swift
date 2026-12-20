//
//  PlayerBarMenu.swift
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
  @objc
  func showMoreMenu() {
    let menu = entityActions.playbackMenu(song: player.currentlyPlaying?.asSong, anchor: moreButton)
    menu.addPlayerSubmenu(L10n.tr("Audio Output"), symbol: "airplayaudio", menu: makeAudioOutputMenu())
    if player.currentlyPlaying != nil {
      menu.addPlayerAction(L10n.tr("Player Information"), symbol: "info.circle") {
        LibraryMenu.showPlayerInfo()
      }
    }
    playerMoreMenuPanel.present(menu, above: moreButton)
  }

  private func makeAudioOutputMenu() -> NSMenu {
    let menu = NSMenu()
    let current = AudioOutputDevices.defaultOutputDevice()
    for device in AudioOutputDevices.outputDevices() {
      menu.addPlayerAction(device.name, checked: device.id == current) {
        AudioOutputDevices.setDefaultOutputDevice(device.id)
      }
    }
    if !menu.items.isEmpty { menu.addItem(.separator()) }
    menu.addPlayerAction(L10n.tr("Open System Sound Settings")) { [weak self] in
      self?.openSoundSettings()
    }
    return menu
  }
}
