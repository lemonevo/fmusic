//
//  PlayerMoreMenuPanel.swift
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

/// Use the same native menu tracking, keyboard navigation and appearance as library rows.
@MainActor
final class PlayerMoreMenuPanel: NSObject, NSMenuDelegate {
  private weak var button: NSButton?
  private var activeMenu: NSMenu?

  func present(_ menu: NSMenu, above anchor: NSButton) {
    guard let window = anchor.window, activeMenu == nil else { return }
    button = anchor
    activeMenu = menu
    menu.delegate = self
    defer {
      menu.delegate = nil
      setActive(false)
      activeMenu = nil
      button = nil
    }
    let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
    let size = menu.size
    let point = NSPoint(x: rect.midX - size.width / 2, y: rect.maxY + size.height + 8)
    menu.popUp(positioning: nil, at: point, in: nil)
  }

  func menuWillOpen(_ menu: NSMenu) {
    if menu === activeMenu { setActive(true) }
  }

  func menuDidClose(_ menu: NSMenu) {
    if menu === activeMenu { setActive(false) }
  }

  private func setActive(_ active: Bool) {
    guard let button else { return }
    let symbol = active ? "ellipsis.circle.fill" : "ellipsis.circle"
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
    button.contentTintColor = active ? MacTheme.accentColor : .labelColor
    button.displayIfNeeded()
  }
}

extension NSMenu {
  @MainActor
  func addPlayerAction(_ title: String, symbol: String? = nil, checked: Bool = false,
                       perform: @escaping () -> Void) {
    let item = LibraryCommand(title, perform: perform)
    if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    item.state = checked ? .on : .off
    addItem(item)
  }

  @MainActor
  func addPlayerSubmenu(_ title: String, symbol: String, menu: NSMenu) {
    guard !menu.items.isEmpty else { return }
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    item.submenu = menu
    addItem(item)
  }
}
