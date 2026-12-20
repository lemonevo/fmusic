//
//  InteractiveTableView.swift
//  fmusic-macOS
//
//  Shared NSTableView subclass providing native keyboard activation (Return/Enter),
//  optional Delete handling, and row-aware right-click context menus.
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
import AVFoundation
import UniformTypeIdentifiers
import fmusicKit

/// `NSTableView` subclass with consistent keyboard activation, delete, and
/// right-click context menu support across library and queue lists.
@MainActor
final class InteractiveTableView: NSTableView {
  var onReturn: (() -> Void)?
  var onDelete: (() -> Void)?
  var onContextMenu: ((Int) -> NSMenu?)?

  override func keyDown(with event: NSEvent) {
    if (event.keyCode == 36 || event.keyCode == 76), selectedRow >= 0, let onReturn {
      onReturn()
      return
    }
    if (event.keyCode == 51 || event.keyCode == 117), selectedRow >= 0, let onDelete {
      onDelete()
      return
    }
    super.keyDown(with: event)
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    guard let onContextMenu else { return super.menu(for: event) }
    let point = convert(event.locationInWindow, from: nil)
    let row = self.row(at: point)
    guard row >= 0 else { return nil }
    if !selectedRowIndexes.contains(row) {
      selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }
    return onContextMenu(row)
  }
}

/// Commands capture their target instead of relying on a row number after a reload.
@MainActor
final class LibraryCommand: NSMenuItem {
  private let performCommand: () -> Void

  init(_ title: String, perform: @escaping () -> Void) {
    let account = FmusicKit.shared.storage.settings.accounts.active
    performCommand = {
      guard FmusicKit.shared.storage.settings.accounts.active == account else { return }
      perform()
    }
    super.init(title: title, action: #selector(runCommand), keyEquivalent: "")
    target = self
  }

  required init(coder: NSCoder) { fatalError("Programmatic menu item") }

  @objc private func runCommand() { performCommand() }
}

@MainActor
enum LibraryMenu {
  static func track(_ playable: AbstractPlayable, play: @escaping () -> Void) -> NSMenu {
    let menu = NSMenu()
    menu.addPlayerAction(L10n.tr("Play"), symbol: "play.fill") {
      guard !playable.playableManagedObject.isDeleted else { return }
      play()
    }
    menu.addPlayerAction("下一首播放", symbol: "text.insert") {
      guard !playable.playableManagedObject.isDeleted else { return }
      FmusicKit.shared.player.insertUserQueue(playables: [playable])
    }
    menu.addPlayerAction(L10n.tr("Add to Queue"), symbol: "text.append") {
      guard !playable.playableManagedObject.isDeleted else { return }
      FmusicKit.shared.player.appendUserQueue(playables: [playable])
    }
    if let song = playable.asSong {
      menu.addItem(.separator())
      addCollectionActions(song, to: menu)
      addNavigation(song, to: menu)
      menu.addItem(.separator())
      addDetails(song, to: menu)
      if !song.hasManualMetadata && FmusicKit.shared.settings.user.isOnlineMode {
        menu.addPlayerAction(L10n.tr("Re-match Metadata"), symbol: "arrow.clockwise") {
          guard !song.managedObject.isDeleted,
                let account = FmusicKit.shared.storage.settings.accounts.active else { return }
          Task { @MainActor in
            await MetadataBackfillService.shared.rematchMetadata(for: song, accountInfo: account)
          }
        }
      }
    }
    return menu
  }

  static func addCollectionActions(_ song: Song, to menu: NSMenu) {
    addFavoriteAction(song, to: menu)
    let entityActions = PlayerEntityActions()
    let playlists = NSMenu()
    for (index, option) in entityActions.addToPlaylistOptions(for: song).enumerated() {
      if index == 1 { playlists.addItem(.separator()) }
      playlists.addPlayerAction(option.0, symbol: index == 0 ? "plus" : nil) {
        guard !song.managedObject.isDeleted else { return }
        option.1()
      }
    }
    menu.addPlayerSubmenu(L10n.tr("Add to Playlist"), symbol: "text.badge.plus", menu: playlists)
    if song.id.hasPrefix("webdav_song_") {
      if !FmusicKit.shared.storage.settings.user.isOfflineMode && (!song.isSavedOffline || song.audioFileState() != .offline) {
        menu.addPlayerAction("保留离线副本", symbol: "arrow.down.circle") {
          guard !song.managedObject.isDeleted else { return }
          OfflineDownloads.shared.enqueue([song])
        }
      }
    } else if entityActions.canDownload(song) {
      menu.addPlayerAction(L10n.tr("Download"), symbol: "arrow.down.circle") {
        guard !song.managedObject.isDeleted else { return }
        entityActions.download(song)
      }
    }
  }

  static func addNavigation(_ song: Song, to menu: NSMenu) {
    if song.album != nil || song.artist != nil {
      menu.addItem(.separator())
      if let album = song.album {
        menu.addPlayerAction(L10n.tr("Show Album"), symbol: "square.stack") {
          guard !album.managedObject.isDeleted else { return }
          MainViewController.current?.openAlbum(album)
        }
      }
      if song.performers.count > 1 {
        let choices = NSMenu()
        for artist in song.performers {
          choices.addPlayerAction(artist.name, symbol: "music.mic") {
            guard !artist.managedObject.isDeleted else { return }
            MainViewController.current?.openArtist(artist)
          }
        }
        menu.addPlayerSubmenu(L10n.tr("Show Artist"), symbol: "music.mic", menu: choices)
      } else if let artist = song.artist {
        menu.addPlayerAction(L10n.tr("Show Artist"), symbol: "music.mic") {
          guard !artist.managedObject.isDeleted else { return }
          MainViewController.current?.openArtist(artist)
        }
      }
    }
  }

  static func addDetails(_ song: Song, to menu: NSMenu) {
    menu.addPlayerAction("歌曲信息…", symbol: "info.circle") { edit(song) }
    addLyricsActions(song, to: menu)
  }

  static func album(_ album: Album) -> NSMenu {
    let menu = NSMenu()
    menu.addItem(LibraryCommand(L10n.tr("Show Album")) {
      guard !album.managedObject.isDeleted else { return }
      MainViewController.current?.openAlbum(album)
    })
    menu.addItem(LibraryCommand(L10n.tr("Play")) {
      guard !album.managedObject.isDeleted else { return }
      LibraryPlayback.play(album: album)
    })
    addFavoriteAction(album, to: menu)
    addCoverActions(album, to: menu)
    return menu
  }

  static func addAction(_ title: String, to menu: NSMenu, perform: @escaping () -> Void) {
    menu.addItem(LibraryCommand(title, perform: perform))
  }
}

@MainActor
private final class SheetButton: NSButton {
  var handler: () -> Void = {}
  @objc func invoke() { handler() }
}

@MainActor
private final class LibrarySheet: NSPanel {
  private final class Surface: NSVisualEffectView {
    override var isFlipped: Bool { true }
  }

  private let surface = Surface()
  private var page: NSView?
  private var previewWork: Task<Void, Never>?

  func beginPage(_ view: NSView?) {
    page = view
    if let view { surface.addSubview(view) }
  }

  func loadPreview(_ preview: CoverDropView, path: String) {
    previewWork = Task { [weak preview] in
      let image = await ArtworkImageLoader.imageAsync(atPath: path, maxPixelSize: 384)
      guard !Task.isCancelled, preview?.dropped == nil else { return }
      preview?.image = image
    }
  }

  private let footer: CGFloat
  private let status = NSTextField(labelWithString: "")
  var work: Task<Void, Never>?
  private let account = FmusicKit.shared.storage.settings.accounts.active

  init(_ title: String, subtitle: String, entity: AbstractLibraryEntity?, bodyHeight: CGFloat) {
    footer = 80 + bodyHeight
    let rect = NSRect(x: 0, y: 0, width: 364, height: footer + 56)
    super.init(contentRect: rect, styleMask: [.titled, .fullSizeContentView],
               backing: .buffered, defer: false)
    isReleasedWhenClosed = false
    titleVisibility = .hidden
    titlebarAppearsTransparent = true
    self.title = title
    surface.frame = rect
    surface.material = .sheet
    surface.state = .active
    contentView = surface
    let cover = LibraryCoverView(frame: NSRect(x: 18, y: 16, width: 44, height: 44))
    cover.imageScaling = .scaleProportionallyUpOrDown
    cover.wantsLayer = true
    cover.layer?.cornerRadius = 8
    cover.layer?.masksToBounds = true
    cover.display(entity)
    surface.addSubview(cover)
    let heading = label(title, x: 74, y: 18, width: 272)
    heading.font = .systemFont(ofSize: 14, weight: .semibold)
    heading.textColor = .labelColor
    label(subtitle, x: 74, y: 39, width: 272)
    for y in [CGFloat(72), footer] {
      let rule = NSBox(frame: NSRect(x: 18, y: y, width: 328, height: 1))
      rule.boxType = .separator
      surface.addSubview(rule)
    }
    status.frame = NSRect(x: 18, y: footer - 24, width: 328, height: 18)
    status.font = .systemFont(ofSize: 11)
    status.lineBreakMode = .byTruncatingTail
    surface.addSubview(status)
  }

  @discardableResult
  func label(_ text: String, x: CGFloat = 18, y: CGFloat, width: CGFloat = 328) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.frame = NSRect(x: x, y: y, width: width, height: 19)
    label.font = .systemFont(ofSize: 12)
    label.textColor = .secondaryLabelColor
    label.lineBreakMode = .byTruncatingTail
    label.toolTip = text
    (page ?? surface).addSubview(label)
    return label
  }

  func note(_ text: String, error: Bool = false) {
    status.stringValue = text
    status.toolTip = text
    status.textColor = error ? .systemRed : .secondaryLabelColor
  }

  @discardableResult
  func button(_ title: String, x: CGFloat, y: CGFloat? = nil, width: CGFloat,
              action: @escaping () -> Void) -> SheetButton {
    let button = SheetButton(frame: NSRect(x: x, y: y ?? footer + 12, width: width, height: 30))
    button.title = title
    button.bezelStyle = .rounded
    button.handler = action
    button.target = button
    button.action = #selector(SheetButton.invoke)
    (page ?? surface).addSubview(button)
    return button
  }

  @discardableResult
  func actions(_ title: String, save: @escaping () throws -> Void) -> SheetButton {
    let cancel = button("取消", x: 172, width: 72) { [weak self] in self?.dismissSheet() }
    cancel.keyEquivalent = "\u{1b}"
    let primary = button(title, x: 246, width: 104) { [weak self] in
      guard let self else { return }
      self.commit(save)
    }
    primary.keyEquivalent = "\r"
    primary.bezelColor = MacTheme.accentColor
    return primary
  }

  func commit(_ action: () throws -> Void) {
    guard account == FmusicKit.shared.storage.settings.accounts.active else {
      note("账号已切换，请关闭后重新打开。", error: true)
      return
    }
    do {
      try action()
      dismissSheet()
    } catch {
      note(error.localizedDescription, error: true)
    }
  }

  func present(on parent: NSWindow? = nil) {
    guard let host = parent ?? NSApp.mainWindow ?? NSApp.keyWindow else { return }
    host.beginSheet(self) { [weak self] _ in self?.work?.cancel() }
  }

  override func cancelOperation(_ sender: Any?) { dismissSheet() }

  func dismissSheet() {
    work?.cancel()
    previewWork?.cancel()
    sheetParent?.endSheet(self)
  }
}

@MainActor
private final class CoverDropView: NSImageView {
  var dropped: Data?
  var changed: ((Bool) -> Void)?

  func load(_ url: URL) -> Bool {
    guard url.isFileURL, let data = try? Data(contentsOf: url, options: .mappedIfSafe),
          data.count <= 24 * 1024 * 1024, let image = NSImage(data: data), image.isValid else {
      changed?(false)
      return false
    }
    self.image = image
    dropped = data
    changed?(true)
    return true
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard let url = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self])?.first as? URL else { return false }
    return load(url)
  }
}

extension LibraryMenu {
  static func showPlayerInfo() {
    let player = FmusicKit.shared.player
    guard let track = player.currentlyPlaying else { return }
    var lines = [track.title, track.creatorName, track.asSong?.album?.name ?? ""]
    let duration = player.duration > 0 ? player.duration : Double(track.duration)
    if duration.isFinite, duration > 0, duration < Double(Int.max) {
      lines.append(String(format: "%d:%02d", Int(duration) / 60, Int(duration) % 60))
    }
    var details = [String]()
    let ext = ((track.url ?? "") as NSString).pathExtension.uppercased()
    if !ext.isEmpty, ext.count <= 8, ext.allSatisfy({ $0.isLetter || $0.isNumber }) {
      details.append(ext)
    } else if let type = track.contentType, type.hasPrefix("audio/") {
      details.append(String(type.dropFirst(6)).uppercased())
    }
    if track.bitrate > 0 { details.append("≈ \(Int((Double(track.bitrate) / 1000).rounded())) kbps") }
    if track.size > 0 {
      details.append(ByteCountFormatter.string(fromByteCount: Int64(track.size), countStyle: .file))
    }
    if !details.isEmpty { lines.append("音源  " + details.joined(separator: " · ")) }
    if let song = track.asSong, song.id.hasPrefix("webdav_song_") {
      let source = player.playType == .cache ? "本地文件" : "网络串流"
      let state = storageDescription(song, automatic: player.isAutoCachePlayedItems)
      lines.append("WebDAV · " + source + " · " + state)
    }
    let rows = lines.dropFirst().filter { !$0.isEmpty }
    let sheet = LibrarySheet(track.title, subtitle: L10n.tr("Player Information"),
                             entity: track.asSong, bodyHeight: CGFloat(22 * rows.count + 16))
    for (index, text) in rows.enumerated() {
      sheet.label(text, y: CGFloat(85 + 22 * index)).isSelectable = true
    }
    let done = sheet.button(L10n.tr("OK"), x: 246, width: 104) { [weak sheet] in sheet?.dismissSheet() }
    done.keyEquivalent = "\r"
    done.bezelColor = MacTheme.accentColor
    sheet.present()
  }

  static func addMoveNext(_ index: PlayerIndex, to menu: NSMenu) {
    let player = FmusicKit.shared.player
    guard index.queueType != .prev, let id = player.getPlayable(at: index)?.objectID else { return }
    let target = PlayerIndex(queueType: player.userQueueCount > 0 ? .user : .next, index: 0)
    guard target != index else { return }
    addAction("移到下一首", to: menu) {
      guard player.getPlayable(at: index)?.objectID == id else { return }
      let first = PlayerIndex(queueType: player.userQueueCount > 0 ? .user : .next, index: 0)
      if first != index { player.movePlayable(from: index, to: first) }
    }
  }

  static func message(_ text: String) {
    let alert = NSAlert()
    alert.messageText = text
    if let host = NSApp.mainWindow ?? NSApp.keyWindow {
      alert.beginSheetModal(for: host)
    } else {
      alert.runModal()
    }
  }

  static func addFavoriteAction(_ entity: AbstractLibraryEntity, to menu: NSMenu) {
    let title = entity.isFavorite ? L10n.tr("Remove from Favorites") : L10n.tr("Add to Favorites")
    menu.addPlayerAction(title, symbol: entity.isFavorite ? "heart.fill" : "heart") {
      guard let object = FmusicKit.shared.storage.main.context.registeredObject(for: entity.objectID),
            !object.isDeleted else { return }
      entity.isFavorite.toggle()
      FmusicKit.shared.storage.main.saveContext()
      NotificationCenter.default.post(name: .librarySongsSynced, object: nil)
    }
  }

  static func addCoverActions(_ entity: AbstractLibraryEntity, to menu: NSMenu) {
    if let album = entity as? Album, album.id.hasPrefix("webdav_album_") {
      addAction("下载整张专辑", to: menu) { OfflineDownloads.shared.enqueue(album.songs.compactMap(\.asSong)) }
    }
    addAction("查看或更换封面…", to: menu) { coverEditor(entity) }
    addAction("在线选择封面…", to: menu) { onlineCovers(entity) }
  }

  private static func coverTitle(_ entity: AbstractLibraryEntity) -> String {
    (entity as? Song)?.title ?? (entity as? Album)?.name ?? "封面"
  }

  private static func coverEditor(_ entity: AbstractLibraryEntity) {
    let sheet = LibrarySheet(coverTitle(entity), subtitle: "封面 · 拖入图片或从本机选择", entity: entity, bodyHeight: 194)
    let preview = CoverDropView(frame: NSRect(x: 18, y: 88, width: 152, height: 152))
    preview.wantsLayer = true
    preview.layer?.cornerRadius = 10
    preview.layer?.masksToBounds = true
    preview.imageScaling = .scaleProportionallyUpOrDown
    preview.registerForDraggedTypes([.fileURL])
    sheet.contentView?.addSubview(preview)
    if let path = entity.imagePath(setting: .preferServerArtwork) {
      sheet.loadPreview(preview, path: path)
    }
    sheet.note("手动封面仅保存在本机，优先于自动匹配。")
    let save = sheet.actions("保存封面") {
      guard let data = preview.dropped else { throw CocoaError(.fileReadCorruptFile) }
      try entity.chooseCover(data)
    }
    save.isEnabled = false
    preview.changed = { [weak sheet, weak save] valid in
      save?.isEnabled = valid
      sheet?.note(valid ? "已载入新图片，保存后生效。" : "请选择有效的图片，大小不超过 24 MB。", error: !valid)
    }
    sheet.button("选择图片…", x: 186, y: entity.chosenCover == nil ? 149 : 130, width: 158) { [weak sheet] in
      guard let sheet else { return }
      let panel = NSOpenPanel()
      panel.allowedContentTypes = [.image]
      panel.beginSheetModal(for: sheet) { response in
        if response == .OK, let file = panel.url { _ = preview.load(file) }
      }
    }
    if entity.chosenCover != nil {
      sheet.button("恢复自动封面", x: 186, y: 168, width: 158) { [weak sheet] in
        sheet?.commit { try entity.chooseCover(nil) }
      }
    }
    sheet.present()
  }

  private static func onlineCovers(_ entity: AbstractLibraryEntity, parent: NSWindow? = nil,
                                   selectedImage: ((Data) -> Void)? = nil) {
    guard let song = (entity as? Song) ?? (entity as? Album)?.songs.first?.asSong else { return }
    guard FmusicKit.shared.settings.user.isOnlineMode else { message("请先退出离线模式"); return }
    let sheet = LibrarySheet(coverTitle(entity), subtitle: "在线封面 · 选择一张图片", entity: entity, bodyHeight: 200)
    sheet.note("正在查找封面…")
    var selected: Data?
    let save = sheet.actions(selectedImage == nil ? "使用封面" : "预览") {
      guard let selected else { throw CocoaError(.fileReadCorruptFile) }
      if let selectedImage { selectedImage(selected) }
      else { try entity.chooseCover(selected) }
    }
    save.isEnabled = false
    sheet.present(on: parent)
    sheet.work = Task { [weak sheet, weak save] in
      let urls = await OnlineLyricsService.shared.matchArtworkURLs(for: song, expectedAlbum: song.album?.name, manualSelection: true)
      weak var selectedTile: SheetButton?
      var count = 0
      for url in urls.prefix(8) {
        guard !Task.isCancelled, sheet != nil else { return }
        guard let data = await MetadataBackfillService.downloadArtwork(url), !Task.isCancelled,
              let image = NSImage(data: data), let sheet else { continue }
        let tile = SheetButton(frame: NSRect(x: 18 + (count % 4) * 84, y: 88 + (count / 4) * 84, width: 76, height: 76))
        tile.isBordered = false
        tile.image = image
        tile.imagePosition = .imageOnly
        tile.imageScaling = .scaleProportionallyUpOrDown
        tile.wantsLayer = true
        tile.layer?.masksToBounds = true
        tile.layer?.cornerRadius = 8
        tile.layer?.borderColor = MacTheme.accentColor.cgColor
        tile.setAccessibilityLabel("候选封面 \(count + 1)")
        tile.target = tile
        tile.action = #selector(SheetButton.invoke)
        tile.handler = { [weak tile, weak sheet, weak save] in
          selectedTile?.layer?.borderWidth = 0
          selectedTile = tile
          tile?.layer?.borderWidth = 3
          selected = data
          save?.isEnabled = true
          sheet?.note("已选中封面，确认后生效。")
        }
        sheet.contentView?.addSubview(tile)
        count += 1
      }
      if !Task.isCancelled, selected == nil {
        sheet?.note(count == 0 ? "未找到可用封面，请尝试从本机选择。" : "找到 \(count) 张封面，点击图片选择。")
      }
    }
  }

  static func sourcePath(_ song: Song) -> String {
    let raw = song.url ?? ""
    guard raw.contains("://") else { return raw }
    guard var url = URLComponents(string: raw) else { return "" }
    url.user = nil
    url.password = nil
    url.query = nil
    url.fragment = nil
    return url.string ?? ""
  }

  private static func storageDescription(_ song: Song, automatic: Bool = true) -> String {
    switch song.audioFileState() {
    case .local: return "本机文件"
    case .cached: return "已完整缓存"
    case .offline: return "已保留离线副本"
    case .unavailable: return "文件不可用或不完整"
    case .absent: return automatic ? "尚无完整缓存" : "自动缓存已关闭"
    }
  }

  static func edit(_ song: Song) {
    guard !song.managedObject.isDeleted else { return }
    var details = [(song.contentType ?? "").replacingOccurrences(of: "audio/", with: "").uppercased()]
    if song.bitrate > 0 { details.append("\(song.bitrate / 1000) kbps") }
    if song.size > 0 { details.append(ByteCountFormatter.string(fromByteCount: Int64(song.size), countStyle: .file)) }
    let sheet = LibrarySheet(song.title, subtitle: details.filter { !$0.isEmpty }.joined(separator: " · "),
                             entity: song, bodyHeight: 234)
    let pages = (0..<3).map { _ in
      SettingsFlippedView(frame: NSRect(x: 0, y: 116, width: 364, height: 172))
    }
    let tabs = SettingsSegmentedControl(labels: ["简介", "封面", "文件"], selectedIndex: 0) { [weak sheet] index in
      sheet?.makeFirstResponder(nil)
      for (i, page) in pages.enumerated() { page.isHidden = i != index }
    }
    tabs.frame = NSRect(x: 18, y: 81, width: 328, height: 28)
    tabs.segmentDistribution = .fillEqually
    sheet.contentView?.addSubview(tabs)
    for (index, page) in pages.enumerated() { page.isHidden = index != 0 }
    sheet.beginPage(pages[0])
    let values = [song.title, song.artistDisplay ?? "", song.album?.name ?? "", song.year > 0 ? String(song.year) : ""]
    let fields = values.enumerated().map { index, value in
      let y = CGFloat(5 + index * 32)
      let title = ["歌名", "艺人", "专辑", "年份"][index]
      sheet.label(title, y: y + 3, width: 40)
      let field = NSTextField(string: value)
      field.frame = NSRect(x: 60, y: y, width: index == 3 ? 98 : 286, height: 24)
      field.bezelStyle = .roundedBezel
      field.font = .systemFont(ofSize: 13)
      field.usesSingleLineMode = true
      field.cell?.isScrollable = true
      field.setAccessibilityLabel(title)
      pages[0].addSubview(field)
      return field
    }
    sheet.initialFirstResponder = fields[0]
    sheet.label("来源 · " + song.metadataSource, x: 166, y: 104, width: 180)
    let read = sheet.button("读取原文件标签", x: 14, y: 136, width: 132) {}
    let unlock = SheetButton(frame: .zero)
    unlock.setButtonType(.switch)
    unlock.title = "解锁并恢复原信息"
    unlock.target = unlock
    unlock.action = #selector(SheetButton.invoke)
    unlock.handler = { [weak unlock, weak sheet, weak read] in
      let restoring = unlock?.state == .on
      fields.forEach { $0.isEnabled = !restoring }
      read?.isEnabled = !restoring
      sheet?.note(restoring ? "保存后恢复原信息，并允许自动匹配。" : "修改简介后将锁定歌曲信息。")
    }
    unlock.frame = NSRect(x: 184, y: 139, width: 165, height: 23)
    if song.hasManualMetadata { pages[0].addSubview(unlock) }

    sheet.beginPage(pages[1])
    let preview = CoverDropView(frame: NSRect(x: 18, y: 7, width: 152, height: 152))
    preview.wantsLayer = true
    preview.layer?.cornerRadius = 10
    preview.layer?.masksToBounds = true
    preview.imageScaling = .scaleProportionallyUpOrDown
    preview.registerForDraggedTypes([.fileURL])
    pages[1].addSubview(preview)
    if let path = song.imagePath(setting: .preferServerArtwork) {
      sheet.loadPreview(preview, path: path)
    }
    let restore = NSButton(checkboxWithTitle: "恢复自动封面", target: nil, action: nil)
    restore.frame = NSRect(x: 201, y: 131, width: 145, height: 24)
    if song.chosenCover != nil { pages[1].addSubview(restore) }
    preview.changed = { [weak sheet] valid in
      if valid { restore.state = .off }
      sheet?.note(valid ? "已载入新封面，保存后生效。" : "请选择有效的图片，大小不超过 24 MB。", error: !valid)
    }
    sheet.label("可直接拖入图片", x: 202, y: 15, width: 140)
    sheet.button("选择图片…", x: 188, y: 45, width: 156) { [weak sheet] in
      guard let sheet else { return }
      let panel = NSOpenPanel()
      panel.allowedContentTypes = [.image]
      panel.beginSheetModal(for: sheet) { response in
        if response == .OK, let file = panel.url { _ = preview.load(file) }
      }
    }
    if FmusicKit.shared.settings.user.isOnlineMode {
      sheet.button("在线选图…", x: 188, y: 83, width: 156) { [weak sheet] in
        guard let sheet, !song.managedObject.isDeleted else { return }
        onlineCovers(song, parent: sheet) { data in
          preview.image = NSImage(data: data)
          preview.dropped = data
          preview.changed?(true)
        }
      }
    }

    sheet.beginPage(pages[2])
    let state = storageDescription(song)
    let seconds = max(0, Int(song.duration))
    let path = sourcePath(song)
    let rows = [("音源", details.filter { !$0.isEmpty }.joined(separator: " · ")),
                ("时长", String(format: "%d:%02d", seconds / 60, seconds % 60)),
                ("存储", state), ("路径", path)]
    for (i, row) in rows.enumerated() {
      let y = CGFloat(8 + i * 31)
      sheet.label(row.0, y: y, width: 52)
      let value = sheet.label(row.1.isEmpty ? "—" : row.1, x: 75, y: y, width: 271)
      value.textColor = .labelColor
      value.isSelectable = true
      value.lineBreakMode = .byTruncatingMiddle
      if i == 0, let file = song.relFilePath.flatMap({ CacheFileManager.shared.getAbsolutefmusicPath(relFilePath: $0) }) {
        Task { [weak value] in
          let format = await Task.detached(priority: .utility) { () -> String? in
            guard let audio = try? AVAudioFile(forReading: file) else { return nil }
            let bits = audio.fileFormat.streamDescription.pointee.mBitsPerChannel
            return "\(audio.fileFormat.sampleRate / 1000) kHz" + (bits > 0 ? " · \(bits) bit" : "")
          }.value
          guard let format, let value else { return }
          value.stringValue = [row.1, format].filter { !$0.isEmpty }.joined(separator: " · ")
          value.toolTip = value.stringValue
        }
      }
    }
    if !path.isEmpty {
      sheet.button("复制来源路径", x: 14, y: 135, width: 125) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
      }
    }
    sheet.beginPage(nil)
    sheet.note("修改仅保存在本机。修改简介后将锁定歌曲信息。")
    let save = sheet.actions("保存") {
      guard !song.managedObject.isDeleted else { throw CocoaError(.fileNoSuchFile) }
      let text = fields.map { $0.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
      let year = text[3].isEmpty ? 0 : Int(text[3]) ?? -1
      let editing = unlock.state != .on && text != values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      if editing && (text.prefix(3).contains("") || !(0...9999).contains(year)) {
        throw NSError(domain: "fmusic", code: 1, userInfo: [NSLocalizedDescriptionKey: "请填写歌名、艺人和专辑，并检查年份。"])
      }
      if restore.state == .on { try song.chooseCover(nil) }
      else if let data = preview.dropped { try song.chooseCover(data) }
      if unlock.state == .on {
        try MetadataBackfillService.shared.editTrack(song, fields: nil)
      } else if editing {
        try MetadataBackfillService.shared.editTrack(song, fields: TrackFields(
          title: text[0], artist: text[1], album: text[2], year: year))
      }
    }
    read.handler = { [weak read, weak save, weak sheet] in
      unlock.isEnabled = false
      read?.isEnabled = false
      save?.isEnabled = false
      fields.forEach { $0.isEditable = false }
      sheet?.note("正在读取原文件标签…")
      sheet?.work = Task { [weak sheet, weak read, weak save] in
        defer {
          fields.forEach { $0.isEditable = true }
          unlock.isEnabled = true
          read?.isEnabled = true
          save?.isEnabled = true
        }
        do {
          let source = try await song.originalFields()
          guard !Task.isCancelled else { return }
          let updated = [source.title, source.artist, source.album, source.year > 0 ? String(source.year) : ""]
          for (field, value) in zip(fields, updated) { field.stringValue = value }
          sheet?.note("已读取原标签，保存后生效。")
        } catch { sheet?.note("读取失败，请检查文件或网络连接。", error: true) }
      }
    }
    sheet.present()
  }

}

extension LibraryMenu {
  static func addLyricsActions(_ song: Song, to menu: NSMenu) {
    let service = OnlineLyricsService.shared
    let item = NSMenuItem(title: "歌词管理", action: nil, keyEquivalent: "")
    let sub = NSMenu()
    item.image = NSImage(systemSymbolName: "quote.bubble", accessibilityDescription: nil)
    item.submenu = sub
    menu.addItem(item)
    let locked = service.hasManualLyrics(for: song)
    let status = NSMenuItem(title: service.origin(for: song) + (locked ? " · 已锁定" : ""), action: nil, keyEquivalent: "")
    status.isEnabled = false
    sub.addItem(status)
    if FmusicKit.shared.settings.user.isOnlineMode {
      addAction(L10n.tr("Match Online Lyrics"), to: sub) {
        guard !song.managedObject.isDeleted else { return }
        PlayerEntityActions().matchOnlineLyrics(for: song)
      }
    }
    addAction(L10n.tr("Lyrics Search"), to: sub) {
      MainViewController.current?.select(item: .lyricsSearch)
    }
    addAction("导入歌词…", to: sub) {
      let panel = NSOpenPanel()
      panel.allowedContentTypes = ["lrc", "yrc", "qrc", "krc", "txt"].compactMap { UTType(filenameExtension: $0) }
      guard let host = NSApp.mainWindow ?? NSApp.keyWindow else { return }
      let account = FmusicKit.shared.storage.settings.accounts.active
      panel.beginSheetModal(for: host) { response in
        guard response == .OK, let file = panel.url, !song.managedObject.isDeleted,
              account == FmusicKit.shared.storage.settings.accounts.active else { return }
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              let match = OnlineLyricsService.importedMatch(data, suffix: file.pathExtension) else {
          message("无法解析歌词，请检查格式和编码。文件上限为 2 MB。")
          return
        }
        let preview = match.lines.prefix(6)
        let sheet = LibrarySheet(song.title, subtitle: "导入歌词 · " + file.lastPathComponent,
                                 entity: song, bodyHeight: CGFloat(21 * preview.count + 38))
        for (index, line) in preview.enumerated() {
          let time = line.startMilliseconds.map { String(format: "%02d:%02d  ", $0 / 60000, $0 / 1000 % 60) } ?? ""
          sheet.label(time + line.text, y: CGFloat(86 + 21 * index)).textColor = .labelColor
        }
        sheet.note("导入后将锁定歌词，自动匹配不会覆盖。")
        sheet.actions("导入并锁定") {
          guard !song.managedObject.isDeleted, service.apply(match, to: song, source: "文件导入") else {
            throw CocoaError(.fileWriteUnknown)
          }
        }
        sheet.present(on: host)
      }
    }
    guard song.lyricsRelFilePath != nil || locked else { return }
    addAction(locked ? "解锁并保留当前歌词" : "锁定当前歌词", to: sub) {
      if !service.setLocked(!locked, for: song) { message("无法更改歌词锁定状态") }
    }
    addAction("导出歌词…", to: sub) {
      guard let text = service.currentText(for: song),
            let output = OnlineLyricsService.exportLyrics(text) else { message("没有可导出的歌词"); return }
      let panel = NSSavePanel()
      panel.message = "同步歌词导出为逐行 LRC，纯文本导出为 TXT。保留原文和翻译。"
      panel.nameFieldStringValue = song.title.replacingOccurrences(of: "/", with: "-") + "." + output.suffix
      guard let host = NSApp.mainWindow ?? NSApp.keyWindow else { return }
      panel.beginSheetModal(for: host) { response in
        guard response == .OK, let file = panel.url else { return }
        do { try output.text.write(to: file, atomically: true, encoding: .utf8) }
        catch { message(error.localizedDescription) }
      }
    }
  }
}
