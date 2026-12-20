//
//  AccountBackupActions.swift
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

extension AccountSettingsViewController {
  func transfer(_ info: AccountInfo, importing: Bool) {
    guard !transferring, let window = view.window, SettingsStore.activeAccount == info else { return }
    let panel: NSSavePanel = importing ? NSOpenPanel() : NSSavePanel()
    panel.allowedContentTypes = [.json]
    if !importing {
      panel.nameFieldStringValue = "fmusic-\(Date().ISO8601Format().prefix(10)).json"
    }
    panel.beginSheetModal(for: window) { [weak self] response in
      guard response == .OK, let url = panel.url, let self, !self.transferring,
            SettingsStore.activeAccount == info else { return }
      self.transferring = true
      self.reloadForm()
      Task { @MainActor in
        defer {
          self.transferring = false
          self.reloadForm()
        }
        do {
          let storage = SettingsStore.storage
          if storage.main.context.hasChanges { try storage.main.context.save() }
          let message: String
          if importing {
            let backup = try await Task.detached(priority: .userInitiated) {
              try ListeningBackup.read(from: url, info: info)
            }.value
            guard SettingsStore.activeAccount == info, self.view.window === window else { return }
            let alert = NSAlert()
            alert.messageText = "合并到当前音乐来源？"
            alert.informativeText = backup.summary + "\n\n保留当前收藏、较高的播放次数和较新的播放时间。同名歌单内容不同时另建副本，缺少曲目的歌单将跳过。"
            alert.addButton(withTitle: "合并恢复")
            alert.addButton(withTitle: "取消")
            guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn,
                  SettingsStore.activeAccount == info else { return }
            message = try await storage.async.performAndGet { db in
              try backup.merge(into: db, info: info)
            }
            NotificationCenter.default.post(name: .librarySongsSynced, object: nil)
          } else {
            let backup = try await storage.async.performAndGet { db in
              try ListeningBackup.capture(db, info: info)
            }
            try await Task.detached(priority: .userInitiated) {
              try backup.write(to: url, info: info)
            }.value
            message = "已导出到 \(url.lastPathComponent)\n" + backup.summary
          }
          guard self.view.window === window else { return }
          let done = NSAlert()
          done.messageText = importing ? "恢复完成" : "备份完成"
          done.informativeText = message
          done.addButton(withTitle: "好")
          _ = await done.beginSheetModal(for: window)
        } catch {
          self.showSettingsError(importing ? "无法恢复备份" : "无法导出备份", message: error.localizedDescription)
        }
      }
    }
  }
}
