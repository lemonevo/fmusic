//
//  SongsViewController.swift
//  fmusic-macOS
//
//  Flat song list, single custom row cell (Catalyst `PlayableTableCell` style):
//  artwork, title, artist · album, duration and a per-row ··· menu.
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
import CoreData
import fmusicKit

/// Flat song list backed by `NSTableView` with one flexible custom row cell.
@MainActor
final class SongsViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate,
  ContentSearchable {
  private let tableView = InteractiveTableView()
  private let scrollView = NSScrollView()
  private let reviewButton = NSButton()
  private let clearButton = NSButton()
  private let actionButton = NSButton()
  private var checkTask: Task<Void, Never>?
  private var refreshCheck: Task<Void, Never>?
  private var repairTask: Task<Void, Never>?
  private var checking = false
  private var issue: LibraryHealth.Issue?
  private var matchingIDs = Set<NSManagedObjectID>()
  private var preferredGroups = [NSManagedObjectID: SongVersionGroup]()
  private let titleLabel = NSTextField(labelWithString: L10n.tr("Songs"))
  private let countLabel = NSTextField(labelWithString: "")

  private var songIDs: [NSManagedObjectID] = []
  private var pendingReload: Task<Void, Never>?
  private var filterText = ""
  private var storage: PersistentStorage { FmusicKit.shared.storage }
  private let cellIdentifier = NSUserInterfaceItemIdentifier("songListCell")
  private let columnIdentifier = NSUserInterfaceItemIdentifier("songListColumn")

  var contentSearchText: String { filterText }

  var contentSearchPlaceholder: String? {
    L10n.tr("Search in \"%@\"", L10n.tr("Songs"))
  }

  func contentSearchDidChange(text: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed != filterText else { return }
    filterText = trimmed
    scheduleReload(delay: trimmed.isEmpty ? 0 : 80)
  }

  override func loadView() {
    let root = ThemedBackgroundView()

    titleLabel.font = MacTheme.largeTitleFont
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    countLabel.font = MacTheme.secondaryFont
    countLabel.textColor = MacTheme.secondaryTextColor
    countLabel.translatesAutoresizingMaskIntoConstraints = false

    configureTableView()
    scrollView.documentView = tableView
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.drawsBackground = false
    scrollView.translatesAutoresizingMaskIntoConstraints = false

    reviewButton.title = "曲库检查"
    reviewButton.bezelStyle = .rounded
    reviewButton.target = self
    reviewButton.action = #selector(openCheck)
    clearButton.title = "全部歌曲"
    clearButton.target = self
    clearButton.action = #selector(clearCheck)
    actionButton.target = self
    actionButton.action = #selector(runAction)
    for button in [clearButton, actionButton] {
      button.bezelStyle = .rounded
      button.isHidden = true
    }
    let controls = NSStackView(views: [clearButton, actionButton, reviewButton])
    controls.spacing = 4
    controls.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(controls)
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    countLabel.lineBreakMode = .byTruncatingTail
    root.addSubview(titleLabel)
    root.addSubview(countLabel)
    root.addSubview(scrollView)

    NSLayoutConstraint.activate([
      controls.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -32),
      controls.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 8),
      countLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -24),
      controls.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
      titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 32),
      titleLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
      countLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
      countLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
      scrollView.topAnchor.constraint(equalTo: countLabel.bottomAnchor, constant: 12),
      scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
      scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
      scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
    ])

    self.view = root
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(libraryChanged),
      name: .librarySongsSynced,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(reloadSongs),
      name: .accountActiveChanged,
      object: nil
    )
    reloadSongs()
  }

  deinit {
    pendingReload?.cancel()
    refreshCheck?.cancel()
    checkTask?.cancel()
    NotificationCenter.default.removeObserver(self)
  }

  private func configureTableView() {
    let column = NSTableColumn(identifier: columnIdentifier)
    column.title = ""
    column.minWidth = 200
    column.resizingMask = .autoresizingMask
    tableView.addTableColumn(column)
    tableView.headerView = nil
    tableView.rowHeight = 44
    tableView.intercellSpacing = NSSize(width: 0, height: 0)
    tableView.style = .plain
    tableView.backgroundColor = .clear
    tableView.selectionHighlightStyle = .regular
    tableView.allowsMultipleSelection = false
    tableView.allowsEmptySelection = true
    tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    tableView.dataSource = self
    tableView.delegate = self
    tableView.target = self
    tableView.doubleAction = #selector(handleDoubleClick)
    tableView.onReturn = { [weak self] in
      guard let self else { return }
      self.play(row: self.tableView.selectedRow)
    }
    tableView.onContextMenu = { [weak self] row in
      self?.makeMenu(for: row)
    }
  }

  // MARK: - Data

  @objc
  private func libraryChanged() {
    guard issue != nil else { scheduleReload(delay: 180); return }
    guard repairTask == nil else { return }
    refreshCheck?.cancel()
    refreshCheck = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(600))
      guard !Task.isCancelled, let self, issue != nil else { return }
      scan(showMenu: false)
    }
  }

  @objc
  private func reloadSongs() {
    repairTask?.cancel()
    repairTask = nil
    actionButton.isEnabled = true
    clearCheck()
    display([])
  }

  private func scheduleReload(delay: Int) {
    pendingReload?.cancel()
    guard let accountInfo = storage.settings.accounts.active else {
      display([])
      return
    }
    let searchText = filterText
    let subset = issue == nil ? nil : matchingIDs
    pendingReload = Task { [weak self] in
      if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
      guard !Task.isCancelled, let storage = self?.storage,
            storage.settings.accounts.active == accountInfo else { return }
      let accountID = storage.main.library.getAccount(info: accountInfo).managedObject.objectID
      let result = try? await storage.async.performAndGet { companion in
        let library = companion.library
        let account = library.getAccount(managedObjectId: accountID)
        try Task.checkCancellation()
        let ids = try library.songListIDs(for: account, searchText: searchText)
        try Task.checkCancellation()
        if let subset { return (ids.filter(subset.contains), [NSManagedObjectID: SongVersionGroup]()) }
        let groups = searchText.isEmpty ? ((try? library.preferredSongGroups(for: account)) ?? [:]) : [:]
        let hidden = Set(groups.values.flatMap { $0.versions.map(\.objectID) }).subtracting(groups.keys)
        return (hidden.isEmpty ? ids : ids.filter { !hidden.contains($0) }, groups)
      }
      guard !Task.isCancelled, storage.settings.accounts.active == accountInfo, let result else { return }
      self?.preferredGroups = result.1
      self?.display(result.0)
    }
  }

  @objc private func openCheck() {
    refreshCheck?.cancel()
    if checking {
      checkTask?.cancel()
      checking = false
      reviewButton.title = "曲库检查"
      return
    }
    scan(showMenu: true)
  }

  private func scan(showMenu: Bool) {
    checkTask?.cancel()
    guard let info = storage.settings.accounts.active else { return }
    let worker = storage.async
    checking = true
    reviewButton.title = "停止检查"
    checkTask = Task { [weak self] in
      do {
        let report = try await worker.performAndGet { companion in
          guard let owner = companion.library.getAccount(ident: info.ident) else { throw CancellationError() }
          return try companion.library.checkLibrary(for: owner)
        }
        guard !Task.isCancelled, let self, storage.settings.accounts.active == info else { return }
        checking = false
        reviewButton.title = "曲库检查"
        if let issue { applyFilter(issue, report: report) }
        if showMenu && view.window != nil { presentReport(report) }
      } catch {
        guard !Task.isCancelled, let self else { return }
        checking = false
        reviewButton.title = "曲库检查"
        if view.window != nil { LibraryMenu.message(error.localizedDescription) }
      }
    }
  }

  private func presentReport(_ report: LibraryHealth) {
    let menu = NSMenu()
    menu.autoenablesItems = false
    let summary = NSMenuItem(title: "当前曲库 · 共 \(report.total) 首", action: nil, keyEquivalent: "")
    summary.isEnabled = false
    menu.addItem(summary)
    func item(_ title: String, symbol: String, enabled: Bool = true, action: @escaping () -> Void) {
      let row = LibraryCommand(title, perform: action)
      row.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
      row.isEnabled = enabled
      menu.addItem(row)
    }
    let folded = report.groups.count - report.unresolvedGroups
    let suffix = folded > 0 ? " · 已处理 \(folded)" : ""
    item("疑似重复  \(report.unresolvedGroups) 组" + suffix, symbol: "square.on.square",
         enabled: !report.groups.isEmpty) { [weak self] in self?.showVersions(report.groups) }
    for category in LibraryHealth.Issue.allCases {
      if category == .localUnavailable || category == .missingCover { menu.addItem(.separator()) }
      let count = report.ids(category).count
      item("\(category.title)  \(count)", symbol: category.symbol, enabled: count > 0) { [weak self] in
        self?.applyFilter(category, report: report)
      }
      menu.items.last?.state = issue == category ? .on : .off
    }
    menu.addItem(.separator())
    item("音乐来源与同步报告…", symbol: "arrow.triangle.2.circlepath") {
      AppDelegate.sharedAppDelegate?.showLibrarySources()
    }
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: reviewButton.bounds.maxY + 3), in: reviewButton)
  }

  private func applyFilter(_ category: LibraryHealth.Issue, report: LibraryHealth) {
    issue = category
    matchingIDs = report.ids(category)
    clearButton.isHidden = false
    actionButton.title = category.action ?? ""
    actionButton.isHidden = category.action == nil || matchingIDs.isEmpty
    actionButton.isEnabled = repairTask == nil
    titleLabel.stringValue = category.title
    countLabel.toolTip = category.hint
    scheduleReload(delay: 0)
  }

  @objc private func clearCheck() {
    refreshCheck?.cancel()
    checkTask?.cancel()
    checking = false
    reviewButton.title = "曲库检查"
    issue = nil
    matchingIDs.removeAll()
    clearButton.isHidden = true
    actionButton.isHidden = true
    titleLabel.stringValue = L10n.tr("Songs")
    countLabel.toolTip = nil
    scheduleReload(delay: 0)
  }

  @objc private func runAction() {
    guard let issue, let info = storage.settings.accounts.active else { return }
    switch issue {
    case .remoteReview, .localUnavailable:
      AppDelegate.sharedAppDelegate?.showLibrarySources()
      return
    case .missingOffline:
      let tracks = songIDs.compactMap { id -> Song? in
        guard let mo = try? storage.main.context.existingObject(with: id) as? SongMO else { return nil }
        let song = Song(managedObject: mo)
        return matchingIDs.contains(id) && song.account?.info == info && song.isSavedOffline ? song : nil
      }
      OfflineDownloads.shared.enqueue(tracks)
      return
    case .missingLyrics, .missingCover, .missingCache: break
    default: return
    }
    guard repairTask == nil else { return }
    actionButton.isEnabled = false
    actionButton.title = "处理中…"
    repairTask = Task { [weak self] in
      guard let self else { return }
      defer {
        if !Task.isCancelled {
          repairTask = nil
          actionButton.title = self.issue?.action ?? ""
          actionButton.isEnabled = true
        }
      }
      var result: String
      do {
        switch issue {
        case .missingLyrics:
          guard FmusicKit.shared.settings.user.isOnlineMode else { LibraryMenu.message("请先退出离线模式。"); return }
          let outcome = await OnlineLyricsService.shared.fillAbsentLyrics(info)
          result = "已补全 \(outcome.added) 首歌词"
        case .missingCover:
          let outcome = await MetadataBackfillService.shared.repairCovers(for: info)
          result = "本地恢复 \(outcome.local) 张，在线补全 \(outcome.online) 张"
          if !outcome.details.isEmpty { result += "\n" + outcome.details }
        case .missingCache:
          let count = try await storage.async.maintainCache(for: info, action: .repair)
          result = "已修复 \(count) 条缓存记录"
        default: return
        }
      } catch { result = error.localizedDescription }
      guard !Task.isCancelled, storage.settings.accounts.active == info else { return }
      if self.issue != nil { scan(showMenu: false) }
      if view.window != nil { LibraryMenu.message(result) }
    }
  }

  private func showVersions(_ groups: [SongVersionGroup]) {
    let panel = VersionReview(groups: groups)
    panel.didChange = { [weak self] in self?.scheduleReload(delay: 0) }
    presentAsSheet(panel)
  }

  private func display(_ ids: [NSManagedObjectID]) {
    if songIDs != ids { tableView.deselectAll(nil) }
    songIDs = ids
    tableView.reloadData()
    if let issue {
      countLabel.stringValue = "\(ids.count) 首 · " + issue.hint
      actionButton.isEnabled = repairTask == nil && !ids.isEmpty
    } else {
      countLabel.stringValue = ids.isEmpty ? "" : String(ids.count)
    }
  }

  private func song(at row: Int) -> Song? {
    guard songIDs.indices.contains(row),
          let object = storage.main.context.object(with: songIDs[row]) as? SongMO,
          !object.isDeleted else { return nil }
    return Song(managedObject: object)
  }

  private var librarySetting: AccountSetting {
    FmusicKit.shared.storage.settings.accounts.activeSetting.read
  }

  // MARK: - Actions

  @objc
  private func handleDoubleClick() {
    let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
    play(row: row)
  }

  private func play(row: Int) {
    guard songIDs.indices.contains(row) else { return }
    let context = storage.main.context
    let songs = songIDs.compactMap { id -> Song? in
      guard let object = context.object(with: id) as? SongMO, !object.isDeleted else { return nil }
      return Song(managedObject: object)
    }
    let index: Int
    if songs.count == songIDs.count {
      index = row
    } else if let updated = songs.firstIndex(where: { $0.managedObject.objectID == songIDs[row] }) {
      index = updated
    } else {
      return
    }
    let playback = PlayContext(name: L10n.tr("Songs"), index: index, playables: songs)
    FmusicKit.shared.player.play(context: playback)
  }

  private func makeMenu(for row: Int) -> NSMenu? {
    guard let song = song(at: row) else { return nil }
    let id = songIDs[row]
    let menu = LibraryMenu.track(song) { [weak self] in
      guard let self, let index = songIDs.firstIndex(of: id) else { return }
      play(row: index)
    }
    if issue != nil, !LibraryMenu.sourcePath(song).isEmpty {
      let path = LibraryMenu.sourcePath(song)
      LibraryMenu.addAction("复制来源路径", to: menu) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
      }
    }
    if let group = preferredGroups[id] {
      LibraryMenu.addAction("切换播放版本…", to: menu) { [weak self] in self?.showVersions([group]) }
    }
    return menu
  }

  @objc
  private func rowMenuPressed(_ sender: NSButton) {
    guard let menu = makeMenu(for: sender.tag) else { return }
    menu.popUp(
      positioning: nil,
      at: NSPoint(x: sender.bounds.midX, y: sender.bounds.minY - 4),
      in: sender
    )
  }

  // MARK: - NSTableViewDataSource

  func numberOfRows(in tableView: NSTableView) -> Int {
    songIDs.count
  }

  // MARK: - NSTableViewDelegate

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    let rowView = ThemedRowView()
    rowView.cornerRadius = 5
    rowView.horizontalInset = 10
    return rowView
  }

  func tableView(
    _ tableView: NSTableView,
    viewFor tableColumn: NSTableColumn?,
    row: Int
  )
    -> NSView? {
    guard let song = song(at: row) else { return nil }
    let cell = tableView.makeView(withIdentifier: cellIdentifier, owner: self) as?
      SongListCellView ?? SongListCellView()
    cell.identifier = cellIdentifier
    cell.configure(
      playable: song,
      setting: librarySetting,
      row: row,
      target: self,
      menuAction: #selector(rowMenuPressed(_:)),
      group: preferredGroups[song.objectID]
    )
    return cell
  }
}

// MARK: - SongListCellView

/// One song row: artwork, title, artist · album, duration and the ··· menu.
@MainActor
final class SongListCellView: NSTableCellView {
  private let artworkView = LibraryCoverView()
  private let titleLabel = NSTextField(labelWithString: "")
  private let detailLabel = NSTextField(labelWithString: "")
  private let durationLabel = NSTextField(labelWithString: "")
  private let menuButton = NSButton()

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)

    artworkView.imageScaling = .scaleProportionallyUpOrDown
    artworkView.wantsLayer = true
    artworkView.layer?.cornerRadius = 5
    artworkView.layer?.masksToBounds = true
    artworkView.translatesAutoresizingMaskIntoConstraints = false

    titleLabel.font = .systemFont(ofSize: 13.5)
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.maximumNumberOfLines = 1
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    detailLabel.font = .systemFont(ofSize: 11)
    detailLabel.textColor = MacTheme.secondaryTextColor
    detailLabel.lineBreakMode = .byTruncatingTail
    detailLabel.maximumNumberOfLines = 1
    detailLabel.translatesAutoresizingMaskIntoConstraints = false

    durationLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    durationLabel.textColor = MacTheme.secondaryTextColor
    durationLabel.alignment = .right
    durationLabel.translatesAutoresizingMaskIntoConstraints = false
    durationLabel.setContentHuggingPriority(.required, for: .horizontal)
    durationLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

    menuButton.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil)
    menuButton.isBordered = false
    menuButton.bezelStyle = .regularSquare
    menuButton.imagePosition = .imageOnly
    menuButton.contentTintColor = .secondaryLabelColor
    menuButton.translatesAutoresizingMaskIntoConstraints = false

    addSubview(artworkView)
    addSubview(titleLabel)
    addSubview(detailLabel)
    addSubview(durationLabel)
    addSubview(menuButton)

    NSLayoutConstraint.activate([
      artworkView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
      artworkView.centerYAnchor.constraint(equalTo: centerYAnchor),
      artworkView.widthAnchor.constraint(equalToConstant: 36),
      artworkView.heightAnchor.constraint(equalToConstant: 36),

      menuButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
      menuButton.centerYAnchor.constraint(equalTo: centerYAnchor),
      menuButton.widthAnchor.constraint(equalToConstant: 24),
      menuButton.heightAnchor.constraint(equalToConstant: 24),

      durationLabel.trailingAnchor.constraint(equalTo: menuButton.leadingAnchor, constant: -8),
      durationLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

      titleLabel.leadingAnchor.constraint(equalTo: artworkView.trailingAnchor, constant: 10),
      titleLabel.trailingAnchor.constraint(
        lessThanOrEqualTo: durationLabel.leadingAnchor,
        constant: -12
      ),
      titleLabel.bottomAnchor.constraint(equalTo: centerYAnchor, constant: -1),

      detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
      detailLabel.trailingAnchor.constraint(equalTo: durationLabel.leadingAnchor, constant: -12),
      detailLabel.topAnchor.constraint(equalTo: centerYAnchor, constant: 1),
    ])
  }

  required init?(coder: NSCoder) {
    nil
  }

  func configure(
    playable: AbstractPlayable,
    setting: AccountSetting,
    row: Int,
    target: AnyObject,
    menuAction: Selector,
    group: SongVersionGroup? = nil
  ) {
    titleLabel.stringValue = playable.title
    let artist = playable.creatorName
    let album = playable.asSong?.album?.name ?? ""
    detailLabel.stringValue = album.isEmpty ? artist : "\(artist) · \(album)"
    if let group {
      detailLabel.stringValue += " · \(group.versions.count) 个版本 · 共播放 \(group.plays) 次" + (group.favorite ? " ♥" : "")
    }
    durationLabel.stringValue = ClockTime(timeInSeconds: playable.duration).asShortString()
    artworkView.display(playable, setting: setting)
    menuButton.target = target
    menuButton.action = menuAction
    menuButton.tag = row
  }
}

@MainActor
private final class VersionReview: NSViewController {
  private let groups: [SongVersionGroup]
  private var visible = [SongVersionGroup]()
  private let recordings = NSPopUpButton()
  private let versions = NSPopUpButton()
  private let details = NSTextField(wrappingLabelWithString: "")
  private let includeIgnored = NSButton(checkboxWithTitle: "显示已忽略", target: nil, action: nil)
  private let ignore = NSButton()
  private let prefer = NSButton()
  private let listen = NSButton()
  var didChange: (() -> Void)?

  init(groups: [SongVersionGroup]) {
    self.groups = groups
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { nil }

  private var group: SongVersionGroup? {
    let index = recordings.indexOfSelectedItem
    return visible.indices.contains(index) ? visible[index] : nil
  }

  private var selected: SongVersion? {
    guard let group, group.versions.indices.contains(versions.indexOfSelectedItem) else { return nil }
    return group.versions[versions.indexOfSelectedItem]
  }

  override func loadView() {
    let root = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 348))
    let title = NSTextField(labelWithString: "检查重复歌曲")
    title.font = .systemFont(ofSize: 18, weight: .semibold)
    let hint = NSTextField(wrappingLabelWithString: "按歌名、艺人和时长筛选，音质排序仅供参考。首选版本只折叠「歌曲」列表，搜索、专辑和歌单仍保留所有文件。")
    hint.textColor = .secondaryLabelColor
    details.isSelectable = true
    details.maximumNumberOfLines = 5
    details.lineBreakMode = .byTruncatingMiddle
    details.font = .systemFont(ofSize: 12)
    recordings.target = self
    recordings.action = #selector(changeGroup)
    versions.target = self
    versions.action = #selector(changeVersion)
    includeIgnored.target = self
    includeIgnored.action = #selector(filterGroups)
    if let account = groups.first?.account {
      let choices = SongVersionGroup.Selection(for: account)
      includeIgnored.state = groups.allSatisfy { choices.isIgnored($0) } ? .on : .off
    }
    let done = NSButton(title: "完成", target: self, action: #selector(close))
    for (button, label, action) in [(listen, "播放此版本", #selector(play)), (ignore, "忽略此组", #selector(ignoreGroup)),
                                   (prefer, "设为首选", #selector(choose))] {
      button.title = label
      button.bezelStyle = .rounded
      button.target = self
      button.action = action
    }
    done.keyEquivalent = "\r"
    let header = NSStackView(views: [title, NSView(), includeIgnored])
    let actions = NSStackView(views: [listen, ignore, prefer, NSView(), done])
    let stack = NSStackView(views: [header, hint, recordings, versions, details, actions])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 13
    stack.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
      stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
      stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
      stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -22),
      details.heightAnchor.constraint(greaterThanOrEqualToConstant: 86),
    ])
    for row in stack.arrangedSubviews {
      row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
      row.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    view = root
    filterGroups()
  }

  @objc private func filterGroups() {
    let previous = group?.key
    let index = max(0, recordings.indexOfSelectedItem)
    guard let account = groups.first?.account else { return }
    let choices = SongVersionGroup.Selection(for: account)
    visible = groups.filter { includeIgnored.state == .on || !choices.isIgnored($0) }
    recordings.removeAllItems()
    for (i, group) in visible.enumerated() {
      let first = group.versions[0]
      let mark = choices.isIgnored(group) ? " · 已忽略" : (choices.preferredID(group) == nil ? "" : " · 已折叠")
      recordings.addItem(withTitle: "\(i + 1)/\(visible.count)  \(first.title) — \(first.artist)\(mark)")
    }
    if !visible.isEmpty {
      recordings.selectItem(at: visible.firstIndex { $0.key == previous } ?? min(index, visible.count - 1))
    }
    changeGroup()
  }

  @objc private func changeGroup() {
    versions.removeAllItems()
    for control in [ignore, listen, prefer] { control.isEnabled = group != nil }
    guard let group else { details.stringValue = "已忽略所有候选，可勾选「显示已忽略」恢复。"; return }
    let chosen = group.preferredID
    for (i, track) in group.versions.enumerated() {
      let quality = track.bitrate > 0 ? " · \(track.bitrate / 1000) kbps" : ""
      let mark = chosen == track.id ? " · 首选" : ""
      let size = ByteCountFormatter.string(fromByteCount: Int64(track.size), countStyle: .file)
      versions.addItem(withTitle: "\(i + 1).  \(track.format)\(quality) · \(size)\(mark) · \(track.album)")
    }
    versions.selectItem(at: group.versions.firstIndex { $0.id == chosen } ?? 0)
    changeVersion()
  }

  @objc private func changeVersion() {
    guard let group, let track = selected else { return }
    prefer.title = group.preferredID == track.id ? "展开全部版本" : "设为首选"
    ignore.title = group.ignored ? "取消忽略" : "忽略此组"
    let last = group.lastPlayed.map { " · 最近播放 " + $0.formatted() } ?? ""
    let state = (track.favorite ? " · 已收藏" : "") + (track.offline ? " · 已离线" : "")
    details.stringValue = "共 \(group.versions.count) 个版本 · 累计播放 \(group.plays) 次\(last)\n"
      + "此版本 · \(ClockTime(timeInSeconds: track.duration).asShortString()) · 播放 \(track.plays) 次\(state)\n"
      + track.path
    details.toolTip = track.path
  }

  @objc private func choose() {
    guard let group, let track = selected else { return }
    group.choose(group.preferredID == track.id ? nil : track.id)
    didChange?()
    filterGroups()
  }

  @objc private func ignoreGroup() {
    guard let group else { return }
    group.choose(nil, ignore: !group.ignored)
    didChange?()
    filterGroups()
  }

  @objc private func play() {
    let kit = FmusicKit.shared
    guard let track = selected, group?.account == kit.storage.settings.accounts.active,
          let object = try? kit.storage.main.context.existingObject(with: track.objectID) as? SongMO,
          !object.isDeleted else { close(); return }
    let song = Song(managedObject: object)
    if kit.player.currentlyPlaying == nil {
      kit.player.play(context: PlayContext(name: track.title, index: 0, playables: [song]))
    } else {
      kit.player.insertUserQueue(playables: [song])
      if kit.player.getAllUserQueueItems().first?.objectID == song.objectID {
        kit.player.play(playerIndex: PlayerIndex(queueType: .user, index: 0))
      }
    }
  }

  @objc private func close() { dismiss(nil) }
}

private extension LibraryHealth.Issue {
  var title: String {
    switch self {
    case .localUnavailable: "本地文件不可用"
    case .remoteReview: "远端文件待核实"
    case .missingCache: "缓存文件缺失"
    case .missingOffline: "离线副本不可用"
    case .missingCover: "缺少封面"
    case .missingLyrics: "缺少歌词"
    case .unknownArtist: "未知艺人"
    case .unknownAlbum: "未知专辑"
    case .uncertainMetadata: "匹配待核对"
    }
  }
  var symbol: String {
    switch self {
    case .localUnavailable: "folder.badge.questionmark"
    case .remoteReview: "icloud.slash"
    case .missingCache: "internaldrive"
    case .missingOffline: "arrow.down.circle"
    case .missingCover: "photo"
    case .missingLyrics: "quote.bubble"
    case .unknownArtist: "music.mic"
    case .unknownAlbum: "square.stack"
    case .uncertainMetadata: "questionmark.circle"
    }
  }
  var hint: String {
    switch self {
    case .localUnavailable: "请检查磁盘连接和文件夹权限，再重新同步"
    case .remoteReview: "上次同步未找到或读取失败，原记录已保留"
    case .missingCache: "修复记录后可重新串流"
    case .missingOffline: "重新下载当前列表中的离线副本"
    case .missingCover: "可右键选封面，或修复全库缺失封面"
    case .missingLyrics: "可右键导入歌词，或补全全库缺失歌词"
    default: "右键显示简介可核对、修改并锁定"
    }
  }
  var action: String? {
    switch self {
    case .localUnavailable, .remoteReview: "查看来源…"
    case .missingCache: "全库修复缓存"
    case .missingOffline: "重新下载"
    case .missingCover: "全库修复封面"
    case .missingLyrics: "全库补全歌词"
    default: nil
    }
  }
}
