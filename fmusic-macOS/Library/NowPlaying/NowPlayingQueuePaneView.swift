//
//  NowPlayingQueuePaneView.swift
//  fmusic-macOS
//
//  Full-window Now Playing page, ported from the Catalyst `PopupPlayerVC` /
//  `LargeCurrentlyPlayingPlayerView` (always dark, artwork coloured gradient,
//  chevron + volume chrome, artwork/details/progress/transport column, lyrics
//  column, favourite/options and the bottom-right utility cluster).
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
import CoreImage
import CoreMedia
import fmusicKit

// MARK: - NowPlayingQueuePaneView

/// Inline right-hand Queue pane inside the fullscreen Now Playing view, styled
/// after Apple Music's fullscreen Up Next / History column.
@MainActor
final class NowPlayingQueuePaneView: NSView, NSTableViewDataSource,
  NSTableViewDelegate, MusicPlayable {
  private enum Row {
    case sectionHeader(String)
    case track(AbstractPlayable, PlayerIndex)
  }

  private let headerTitleLabel = NSTextField(labelWithString: L10n.tr("Next in Queue"))
  private let clearButton = NSButton()
  private let headerDivider = NSView()
  private let scrollView = NSScrollView()
  private let tableView = NSTableView()
  private let emptyLabel = NSTextField(labelWithString: L10n.tr("No items in queue"))

  private var rows: [Row] = []
  private var hasRegisteredNotifier = false

  private let trackCellID = NSUserInterfaceItemIdentifier("npQueueTrackCell")
  private let headerCellID = NSUserInterfaceItemIdentifier("npQueueHeaderCell")
  private let columnID = NSUserInterfaceItemIdentifier("npQueueColumn")

  private var player: PlayerFacade { FmusicKit.shared.player }
  private var storage: PersistentStorage { FmusicKit.shared.storage }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    buildUI()
  }

  required init?(coder: NSCoder) {
    nil
  }

  private func buildUI() {
    wantsLayer = true

    headerTitleLabel.font = .systemFont(ofSize: 16, weight: .bold)
    headerTitleLabel.textColor = .white
    headerTitleLabel.translatesAutoresizingMaskIntoConstraints = false

    clearButton.title = L10n.tr("Clear")
    clearButton.isBordered = false
    clearButton.font = .systemFont(ofSize: 13, weight: .medium)
    clearButton.contentTintColor = MacTheme.accentColor
    clearButton.target = self
    clearButton.action = #selector(clearQueuePressed)
    clearButton.toolTip = "清空待播歌曲，保留当前歌曲和播放历史"
    headerTitleLabel.lineBreakMode = .byTruncatingTail
    headerTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    clearButton.translatesAutoresizingMaskIntoConstraints = false

    headerDivider.wantsLayer = true
    headerDivider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
    headerDivider.translatesAutoresizingMaskIntoConstraints = false

    let column = NSTableColumn(identifier: columnID)
    column.resizingMask = .autoresizingMask
    tableView.addTableColumn(column)
    tableView.headerView = nil
    tableView.backgroundColor = .clear
    tableView.style = .plain
    tableView.selectionHighlightStyle = .none
    tableView.intercellSpacing = .zero
    tableView.focusRingType = .none
    tableView.dataSource = self
    tableView.delegate = self
    tableView.target = self
    tableView.action = #selector(rowClicked)
    tableView.doubleAction = #selector(rowClicked)

    scrollView.documentView = tableView
    scrollView.drawsBackground = false
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.scrollerStyle = .overlay
    scrollView.translatesAutoresizingMaskIntoConstraints = false

    emptyLabel.font = .systemFont(ofSize: 14, weight: .medium)
    emptyLabel.textColor = NSColor.white.withAlphaComponent(0.55)
    emptyLabel.alignment = .center
    emptyLabel.translatesAutoresizingMaskIntoConstraints = false

    addSubview(headerTitleLabel)
    addSubview(clearButton)
    addSubview(headerDivider)
    addSubview(scrollView)
    addSubview(emptyLabel)

    NSLayoutConstraint.activate([
      headerTitleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
      headerTitleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 4),

      clearButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
      clearButton.centerYAnchor.constraint(equalTo: headerTitleLabel.centerYAnchor),
      headerTitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: clearButton.leadingAnchor, constant: -8),

      headerDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
      headerDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
      headerDivider.topAnchor.constraint(equalTo: headerTitleLabel.bottomAnchor, constant: 10),
      headerDivider.heightAnchor.constraint(equalToConstant: 1),

      scrollView.topAnchor.constraint(equalTo: headerDivider.bottomAnchor, constant: 4),
      scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

      emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
      emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
    ])
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil {
      if !hasRegisteredNotifier {
        hasRegisteredNotifier = true
        player.addNotifier(notifier: self)
      }
      reload()
    }
  }

  func reload() {
    clearButton.contentTintColor = MacTheme.accentColor
    var newRows: [Row] = []

    let userQueue = player.getAllUserQueueItems()
    let nextQueue = player.getAllNextQueueItems()
    let prevQueue = player.getAllPrevQueueItems()

    if !userQueue.isEmpty {
      for (index, playable) in userQueue.enumerated() {
        newRows.append(.track(playable, PlayerIndex(queueType: .user, index: index)))
      }
    }
    if !nextQueue.isEmpty {
      if !userQueue.isEmpty {
        newRows.append(.sectionHeader(L10n.tr("Next from: %@", player.contextName)))
      }
      for (index, playable) in nextQueue.enumerated() {
        newRows.append(.track(playable, PlayerIndex(queueType: .next, index: index)))
      }
    }
    if !prevQueue.isEmpty {
      if !newRows.isEmpty {
        newRows.append(.sectionHeader(L10n.tr("Previous")))
      }
      for (index, playable) in prevQueue.enumerated().reversed() {
        newRows.append(.track(playable, PlayerIndex(queueType: .prev, index: index)))
      }
    }

    let hasUpNext = !userQueue.isEmpty || !nextQueue.isEmpty
    headerTitleLabel.stringValue = hasUpNext
      ? L10n.tr("Next in Queue") + " · \(userQueue.count + nextQueue.count)"
      : (prevQueue.isEmpty ? L10n.tr("Next in Queue") : L10n.tr("Previous"))
    clearButton.isHidden = !hasUpNext

    rows = newRows
    tableView.reloadData()
    emptyLabel.isHidden = !rows.isEmpty
    scrollView.isHidden = rows.isEmpty
  }

  @objc
  private func clearQueuePressed() {
    player.clearUpcoming()
    reload()
  }

  @objc
  private func rowClicked() {
    let row = tableView.clickedRow
    guard row >= 0, row < rows.count, case .track(_, let playerIndex) = rows[row] else {
      return
    }
    player.play(playerIndex: playerIndex)
  }

  private func showRowMenu(for row: Int, relativeTo anchor: NSView) {
    guard row >= 0, row < rows.count, case .track(_, let playerIndex) = rows[row] else {
      return
    }
    let menu = NSMenu()
    let playItem = NSMenuItem(title: L10n.tr("Play"), action: #selector(menuPlayRow(_:)), keyEquivalent: "")
    playItem.target = self
    playItem.tag = row
    menu.addItem(playItem)
    LibraryMenu.addMoveNext(playerIndex, to: menu)
    if playerIndex.queueType != .prev {
      let removeItem = NSMenuItem(title: L10n.tr("Remove"), action: #selector(menuRemoveRow(_:)), keyEquivalent: "")
      removeItem.target = self
      removeItem.tag = row
      menu.addItem(removeItem)
    }
    menu.popUp(positioning: nil, at: NSPoint(x: anchor.bounds.midX, y: anchor.bounds.minY - 4), in: anchor)
  }

  @objc
  private func menuPlayRow(_ sender: NSMenuItem) {
    let row = sender.tag
    guard row >= 0, row < rows.count, case .track(_, let playerIndex) = rows[row] else { return }
    player.play(playerIndex: playerIndex)
  }

  @objc
  private func menuRemoveRow(_ sender: NSMenuItem) {
    let row = sender.tag
    guard row >= 0, row < rows.count, case .track(_, let playerIndex) = rows[row] else { return }
    player.removePlayable(at: playerIndex)
    reload()
  }

  // MARK: - NSTableViewDataSource & Delegate

  func numberOfRows(in tableView: NSTableView) -> Int {
    rows.count
  }

  func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
    guard row < rows.count else { return 56 }
    if case .sectionHeader = rows[row] { return 34 }
    return 56
  }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    guard row < rows.count else { return nil }
    switch rows[row] {
    case .sectionHeader(let title):
      let cell = tableView.makeView(withIdentifier: headerCellID, owner: self) as? NSTableCellView
        ?? {
          let view = NSTableCellView()
          let label = NSTextField(labelWithString: "")
          label.font = .systemFont(ofSize: 13, weight: .semibold)
          label.textColor = NSColor.white.withAlphaComponent(0.70)
          label.translatesAutoresizingMaskIntoConstraints = false
          view.addSubview(label)
          view.textField = label
          NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4),
          ])
          return view
        }()
      cell.identifier = headerCellID
      cell.textField?.stringValue = title
      return cell

    case .track(let playable, _):
      let cell = tableView.makeView(withIdentifier: trackCellID, owner: self) as? NowPlayingQueueRowView
        ?? NowPlayingQueueRowView()
      cell.identifier = trackCellID
      let albumName = playable.asSong?.album?.name ?? ""
      let subtitle = albumName.isEmpty
        ? playable.creatorName
        : "\(playable.creatorName) — \(albumName)"
      cell.configure(playable: playable, title: playable.title, subtitle: subtitle)
      cell.onMore = { [weak self] anchor in
        self?.showRowMenu(for: row, relativeTo: anchor)
      }
      return cell
    }
  }

  // MARK: - MusicPlayable

  func didStartPlayingFromBeginning() {}
  func didStartPlaying() { reload() }
  func didPause() {}
  func didStopPlaying() { reload() }
  func didElapsedTimeChange() {}
  func didLyricsTimeChange(time: CMTime) {}
  func didPlaylistChange() { reload() }
  func didArtworkChange() { reload() }
  func didNowPlayingInfoChange() { reload() }
  func didShuffleChange() { reload() }
  func didRepeatChange() {}
  func didPlaybackRateChange() {}
}

// MARK: - NowPlayingQueueRowView

@MainActor
private final class NowPlayingQueueRowView: NSTableCellView {
  var onMore: ((NSView) -> Void)?

  private let artworkView = LibraryCoverView()
  private let titleLabel = NSTextField(labelWithString: "")
  private let subtitleLabel = NSTextField(labelWithString: "")
  private let moreButton = NSButton()
  private let divider = NSView()
  private var isHovered = false

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.cornerRadius = 8

    artworkView.imageScaling = .scaleProportionallyUpOrDown
    artworkView.wantsLayer = true
    artworkView.layer?.cornerRadius = 6
    artworkView.layer?.masksToBounds = true
    artworkView.translatesAutoresizingMaskIntoConstraints = false

    titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
    titleLabel.textColor = .white
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    subtitleLabel.font = .systemFont(ofSize: 12, weight: .regular)
    subtitleLabel.textColor = NSColor.white.withAlphaComponent(0.62)
    subtitleLabel.lineBreakMode = .byTruncatingTail
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

    moreButton.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil)?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
    moreButton.isBordered = false
    moreButton.bezelStyle = .regularSquare
    moreButton.imagePosition = .imageOnly
    moreButton.contentTintColor = NSColor.white.withAlphaComponent(0.65)
    moreButton.target = self
    moreButton.action = #selector(morePressed)
    moreButton.translatesAutoresizingMaskIntoConstraints = false

    divider.wantsLayer = true
    divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
    divider.translatesAutoresizingMaskIntoConstraints = false

    addSubview(artworkView)
    addSubview(titleLabel)
    addSubview(subtitleLabel)
    addSubview(moreButton)
    addSubview(divider)

    NSLayoutConstraint.activate([
      artworkView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
      artworkView.centerYAnchor.constraint(equalTo: centerYAnchor),
      artworkView.widthAnchor.constraint(equalToConstant: 40),
      artworkView.heightAnchor.constraint(equalToConstant: 40),

      titleLabel.leadingAnchor.constraint(equalTo: artworkView.trailingAnchor, constant: 12),
      titleLabel.trailingAnchor.constraint(equalTo: moreButton.leadingAnchor, constant: -8),
      titleLabel.bottomAnchor.constraint(equalTo: centerYAnchor, constant: -1),

      subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
      subtitleLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
      subtitleLabel.topAnchor.constraint(equalTo: centerYAnchor, constant: 2),

      moreButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
      moreButton.centerYAnchor.constraint(equalTo: centerYAnchor),
      moreButton.widthAnchor.constraint(equalToConstant: 26),
      moreButton.heightAnchor.constraint(equalToConstant: 26),

      divider.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
      divider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
      divider.bottomAnchor.constraint(equalTo: bottomAnchor),
      divider.heightAnchor.constraint(equalToConstant: 0.5),
    ])
  }

  required init?(coder: NSCoder) {
    nil
  }

  func configure(playable: AbstractPlayable, title: String, subtitle: String) {
    artworkView.display(playable)
    titleLabel.stringValue = title
    subtitleLabel.stringValue = subtitle
  }

  @objc
  private func morePressed() {
    onMore?(moreButton)
  }

  private static weak var activeHoveredRow: NowPlayingQueueRowView?

  private func setHovered(_ hovered: Bool) {
    if hovered {
      if let previous = Self.activeHoveredRow, previous !== self {
        previous.setHovered(false)
      }
      Self.activeHoveredRow = self
    } else if Self.activeHoveredRow === self {
      Self.activeHoveredRow = nil
    }
    guard isHovered != hovered else { return }
    isHovered = hovered
    layer?.backgroundColor = hovered
      ? NSColor.white.withAlphaComponent(0.08).cgColor
      : NSColor.clear.cgColor
    moreButton.contentTintColor = hovered ? .white : NSColor.white.withAlphaComponent(0.65)
  }

  override func prepareForReuse() {
    super.prepareForReuse()
    setHovered(false)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      setHovered(false)
    }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(NSTrackingArea(
      rect: .zero,
      options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
      owner: self,
      userInfo: nil
    ))
    if isHovered {
      guard let window, window.isKeyWindow else {
        setHovered(false)
        return
      }
      let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
      if !visibleRect.contains(point) {
        setHovered(false)
      }
    }
  }

  override func mouseEntered(with event: NSEvent) {
    setHovered(true)
  }

  override func mouseExited(with event: NSEvent) {
    setHovered(false)
  }
}
