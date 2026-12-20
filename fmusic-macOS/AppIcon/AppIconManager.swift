//
//  AppIconManager.swift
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

/// Applies and persists the app icon chosen in the display settings.
///
/// macOS has no `UIApplication.setAlternateIconName` equivalent, so switching the icon
/// means assigning `NSApp.applicationIconImage`; the Dock and the app switcher pick the new
/// image up immediately. The choice is stored in `UserDefaults` and restored on the next
/// launch by calling `applySavedIcon()` from the app delegate once `NSApp` exists.
///
@MainActor
enum AppIconManager {
  private static let userDefaultsKey = "fmusic.mac.appIconID"

  static var selectedIconID: String {
    let stored = UserDefaults.standard.string(forKey: userDefaultsKey) ?? ""
    return (MacAppIconOption(rawValue: stored) ?? .waveform).id
  }

  static func previewImage(for option: MacAppIconOption) -> NSImage? {
    option.image()
  }

  static func applySavedIcon() {
    apply(iconID: selectedIconID)
  }

  static func apply(iconID: String) {
    guard let option = MacAppIconOption(rawValue: iconID) else { return }
    NSApp.applicationIconImage = previewImage(for: option)

    UserDefaults.standard.set(option.id, forKey: userDefaultsKey)
    NotificationCenter.default.post(
      name: Notification.Name("fmusic.mac.appIconChanged"),
      object: nil
    )
  }

}
