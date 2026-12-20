//
//  PlaylistDetailViewController.swift
//  fmusic-macOS
//
//  Playlist detail page in the Catalyst fmusic style: large artwork, name,
//  song count / duration with play & shuffle buttons, then the playlist songs.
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

/// Detail page pushed by `PlaylistsViewController` for one playlist.
@MainActor
final class PlaylistDetailViewController: NSViewController, NSTableViewDataSource,
  NSTableViewDelegate {
  var onBack: (() -> Void)?

  private let playlist: Playlist
  private let artworkView = NSImageView()
  private let nameLabel = NSTextField(labelWithString: "")
  private let infoLabel = NSTextField(labelWithString: "")
  private let playButton = NSButton()
  private let shuffleButton = NSButton()
  private let emptyLabel = NSTextField(wrappingLabelWithString: "")
  private let tableView = InteractiveTableView()
  private let scrollView = NSScrollView()
  private let headerView = NSView()

  private var entries: [PlaylistItem] = []
  private var playables: [AbstractPlayable] = []

  init(playlist: Playlist) {
    self.playlist = playlist
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) {
    nil
  }

  // MARK: - Lifecycle

  override func loadView() {
    let root = ThemedBackgroundView()

    artworkView.imageScaling = .scaleProportionallyUpOrDown
    artworkView.wantsLayer = true
    artworkView.layer?.cornerRadius = 12
    artworkView.layer?.masksToBounds = true
    artworkView.translatesAutoresizingMaskIntoConstraints = false

    nameLabel.font = .systemFont(ofSize: 26, weight: .bold)
    nameLabel.lineBreakMode = .byTruncatingTail
    nameLabel.translatesAutoresizingMaskIntoConstraints = false

    infoLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
    infoLabel.textColor = MacTheme.secondaryTextColor
    infoLabel.translatesAutoresizingMaskIntoConstraints = false

    configurePlayButton(
      playButton,
      title: L10n.tr("Play"),
      symbol: "play.fill",
      filled: true
    )
    playButton.target = self
    playButton.action = #selector(playAll)
    configurePlayButton(
      shuffleButton,
      title: L10n.tr("Shuffle"),
      symbol: "shuffle",
      filled: false
    )
    shuffleButton.target = self
    shuffleButton.action = #selector(playShuffled)

    emptyLabel.font = .systemFont(ofSize: MacTheme.bodyFontSize)
    emptyLabel.textColor = MacTheme.secondaryTextColor
    emptyLabel.alignment = .center
    emptyLabel.translatesAutoresizingMaskIntoConstraints = false

    configureTableView()
    scrollView.documentView = tableView
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.drawsBackground = false
    scrollView.translatesAutoresizingMaskIntoConstraints = false

    headerView.translatesAutoresizingMaskIntoConstraints = false
    headerView.addSubview(artworkView)
    headerView.addSubview(nameLabel)
    headerView.addSubview(infoLabel)
    headerView.addSubview(playButton)
    headerView.addSubview(shuffleButton)

    root.addSubview(headerView)
    root.addSubview(scrollView)
    root.addSubview(emptyLabel)

    NSLayoutConstraint.activate([
      headerView.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
      headerView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      headerView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      headerView.heightAnchor.constraint(equalToConstant: 200),

      artworkView.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 36),
      artworkView.topAnchor.constraint(equalTo: headerView.topAnchor),
      artworkView.widthAnchor.constraint(equalToConstant: 180),
      artworkView.heightAnchor.constraint(equalToConstant: 180),

      nameLabel.leadingAnchor.constraint(equalTo: artworkView.trailingAnchor, constant: 28),
      nameLabel.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -36),
      nameLabel.bottomAnchor.constraint(equalTo: artworkView.centerYAnchor, constant: -8),

      infoLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
      infoLabel.trailingAnchor.constraint(equalTo: nameLabel.trailingAnchor),
      infoLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 6),

      playButton.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
      playButton.topAnchor.constraint(equalTo: infoLabel.bottomAnchor, constant: 18),

      shuffleButton.leadingAnchor.constraint(equalTo: playButton.trailingAnchor, constant: 12),
      shuffleButton.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),

      scrollView.topAnchor.constraint(equalTo: headerView.bottomAnchor, constant: 16),
      scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

      emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
      emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
      emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
    ])

    self.view = root
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(reloadSongs),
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
    NotificationCenter.default.removeObserver(self)
  }

  private func configurePlayButton(
    _ button: NSButton,
    title: String,
    symbol: String,
    filled: Bool
  ) {
    let accent = MacTheme.accentColor
    button.title = title
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    button.imagePosition = .imageLeading
    button.imageHugsTitle = true
    button.isBordered = false
    button.bezelStyle = .regularSquare
    button.attributedTitle = NSAttributedString(
      string: title,
      attributes: [
        .foregroundColor: filled ? NSColor.white : accent,
        .font: NSFont.systemFont(ofSize: 13, weight: .medium),
      ]
    )
    button.contentTintColor = filled ? .white : accent
    button.wantsLayer = true
    button.layer?.backgroundColor = (filled ? accent : accent.withAlphaComponent(0.18))
      .cgColor
    button.layer?.cornerRadius = 17
    button.translatesAutoresizingMaskIntoConstraints = false
    button.heightAnchor.constraint(equalToConstant: 34).isActive = true
    button.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
  }

  private let cellIdentifier = NSUserInterfaceItemIdentifier("playlistSongCell")
  private let columnIdentifier = NSUserInterfaceItemIdentifier("playlistSongColumn")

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
    tableView.allowsMultipleSelection = true
    tableView.allowsEmptySelection = true
    tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    tableView.dataSource = self
    tableView.delegate = self
    tableView.doubleAction = #selector(handleDoubleClick)
    tableView.target = self
    tableView.onReturn = { [weak self] in
      guard let self else { return }
      self.play(row: self.tableView.selectedRow)
    }
    tableView.onContextMenu = { [weak self] row in
      self?.makeMenu(for: row)
    }
  }

  private var librarySetting: AccountSetting {
    FmusicKit.shared.storage.settings.accounts.activeSetting.read
  }

  // MARK: - Data

  @objc
  private func reloadSongs() {
    let library = FmusicKit.shared.storage.main.library
    let items = library.getPlaylistItems(playlist: playlist)
    entries = items.map { PlaylistItem(library: library, managedObject: $0) }
    playables = entries.map(\.playable)

    nameLabel.stringValue = playlist.name
    let totalDuration = playables.reduce(0) { $0 + Int($1.duration) }
    let durationText = ClockTime(timeInSeconds: totalDuration).asShortString()
    infoLabel.stringValue = "\(playlist.songCount) \(L10n.tr("Songs")) · \(durationText)"
    artworkView.image = LMLibraryArtwork.image(for: playlist, setting: librarySetting)

    tableView.reloadData()
    playButton.isEnabled = !playables.isEmpty
    shuffleButton.isEnabled = !playables.isEmpty
    emptyLabel.stringValue = L10n.tr("This playlist is empty.")
    emptyLabel.isHidden = !playables.isEmpty
  }

  // MARK: - Actions

  @objc
  private func goBack() {
    onBack?()
  }

  @objc
  private func handleDoubleClick() {
    let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
    play(row: row)
  }

  @objc
  private func playAll() {
    guard !playables.isEmpty else { return }
    FmusicKit.shared.player.play(context: PlayContext(containable: playlist))
  }

  @objc
  private func playShuffled() {
    guard !playables.isEmpty else { return }
    FmusicKit.shared.player.playShuffled(
      context: PlayContext(containable: playlist, index: 0, playables: playables)
    )
  }

  private func play(row: Int) {
    guard row >= 0, row < playables.count else { return }
    FmusicKit.shared.player.play(context: PlayContext(
      containable: playlist,
      index: row,
      playables: playables
    ))
  }

  private func makeMenu(for row: Int) -> NSMenu? {
    guard entries.indices.contains(row) else { return nil }
    let entry = entries[row]
    let menu = LibraryMenu.track(playables[row]) { [weak self] in
      guard let self, let index = entries.firstIndex(where: { $0.objectID == entry.objectID }) else { return }
      play(row: index)
    }
    menu.addItem(.separator())
    LibraryMenu.addAction(L10n.tr("Remove from Playlist"), to: menu) { [weak self] in
      guard let self, !entry.managedObject.isDeleted,
            let index = playlist.getFirstIndex(item: entry) else { return }
      playlist.remove(at: index)
      FmusicKit.shared.notificationHandler.post(name: .librarySongsSynced, object: nil, userInfo: nil)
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
    playables.count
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
    guard row >= 0, row < playables.count else { return nil }
    let cell = tableView.makeView(withIdentifier: cellIdentifier, owner: self) as?
      SongListCellView ?? SongListCellView()
    cell.identifier = cellIdentifier
    cell.configure(
      playable: playables[row],
      setting: librarySetting,
      row: row,
      target: self,
      menuAction: #selector(rowMenuPressed(_:))
    )
    return cell
  }
}
