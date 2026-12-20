//
//  WebDAVSchedule.swift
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

@MainActor
enum WebDAVSchedule {
  static func key(_ info: AccountInfo) -> String { "fmusic.schedule." + info.ident }
  static func run() async {
    let kit = FmusicKit.shared
    var started = Set<AccountInfo>()
    var last = [AccountInfo: Date]()
    var interrupted = Set<AccountInfo>()
    var recovered = Set<AccountInfo>()
    var attempts = [AccountInfo: Int]()
    while !Task.isCancelled {
      if let info = kit.storage.settings.accounts.active,
         !LibraryResyncService.isSyncing(info),
         LibraryResyncService.needsResume(info),
         let api = kit.storage.settings.accounts.getSetting(info).read.loginCredentials?.backendApi,
         api == .local || (kit.settings.user.isOnlineMode && kit.networkMonitor.isConnectedToNetwork),
         attempts[info, default: 0] < 3,
         Date().timeIntervalSince(last[info] ?? .distantPast) >= 60 {
        attempts[info, default: 0] += 1
        started.insert(info)
        last[info] = Date()
        LoginViewController.setImportStatus("正在恢复同步…", for: info)
        defer { LoginViewController.setImportStatus(nil, for: info) }
        do {
          try await LibraryResyncService().resyncLibrary(accountInfo: info, batchSaved: {}, recovering: true) { progress in
            if progress.totalCount > 0 {
              LoginViewController.setImportStatus("恢复中 \(progress.parsedObjectCount)/\(progress.totalCount)", for: info)
            }
          }
          attempts[info] = nil
        } catch {
          // The service records the error. Do not retry an unavailable source in a tight loop.
        }
      } else if let info = kit.storage.settings.accounts.active,
         !LibraryResyncService.isSyncing(info), !LibraryResyncService.needsResume(info),
         kit.storage.settings.accounts.getSetting(info).read.loginCredentials?.backendApi == .webdav,
         kit.settings.user.isOnlineMode, kit.networkMonitor.isConnectedToNetwork {
        let mode = UserDefaults.standard.integer(forKey: key(info))
        let interval: TimeInterval = mode == 2 ? 3600 : 86400
        let elapsed = Date().timeIntervalSince(max(last[info] ?? .distantPast, WebDAVReport.lastSuccess(info) ?? .distantPast))
        if (mode == 1 && !started.contains(info)) || (mode >= 2 && elapsed >= interval)
          || (mode > 0 && interrupted.contains(info) && elapsed >= 300) {
          started.insert(info)
          last[info] = Date()
          do {
            let previous = WebDAVReport.latest(info)
            let retry = interrupted.contains(info) && previous?.failures.isEmpty == false ? previous : nil
            try await WebDAVReport.$retry.withValue(retry) {
              try await kit.getMeta(info).librarySyncer.syncInitial(statusNotifyier: nil)
            }
            interrupted.remove(info)
            NotificationCenter.default.post(name: .librarySongsSynced, object: nil)
          } catch is URLError {
            interrupted.insert(info)
          } catch {
            if !recovered.contains(info), WebDAVReport.latest(info)?.failures.isEmpty == false {
              interrupted.insert(info)
              recovered.insert(info)
            } else { interrupted.remove(info) }
          }
        }
      }
      try? await Task.sleep(for: .seconds(60))
    }
  }
}
