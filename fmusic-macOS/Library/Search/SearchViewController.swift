//
//  SearchViewController.swift
//  fmusic-macOS
//
//  Library search page, modelled on the Catalyst `SearchVC`: the search field lives
//  in the content toolbar, the body shows search history / a content-unavailable
//  empty state, and results are grouped into artist / album / song / playlist
//  sections with artwork rows.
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

@MainActor
final class SearchViewController: NSViewController, NSTableViewDataSource,
  NSTableViewDelegate {
  private enum Row {
    case header(String)
    case history(String)
    case artist(Artist)
    case album(Album)
    case song(Song)
    case playlist(Playlist)
  }

  private let tableView = InteractiveTableView()
  private let scrollView = NSScrollView()
  private let emptyIconView = NSImageView()
  private let emptyLabel = NSTextField(labelWithString: "")
  private let emptyDetailLabel = NSTextField(wrappingLabelWithString: "")

  private var query = ""
  private var rows: [Row] = []
  private var pendingSearch: Task<Void, Never>?
  private var lyricsTask: Task<Void, Never>?

  private struct LyricCandidate: Sendable {
    let objectID: NSManagedObjectID
    let path: String
  }

  private struct SearchResultIDs: Sendable {
    var artists: [NSManagedObjectID] = []
    var albums: [NSManagedObjectID] = []
    var playlists: [NSManagedObjectID] = []
    var songs: [NSManagedObjectID] = []
  }

  private var player: PlayerFacade { FmusicKit.shared.player }
  private var storage: PersistentStorage { FmusicKit.shared.storage }

  // MARK: - Lifecycle

  override func loadView() {
    // Same warm grey page surface as the other library pages (Catalyst paints the
    // whole window body with the base background; only the toolbar is white).
    let root = ThemedBackgroundView()

    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("search"))
    column.resizingMask = .autoresizingMask
    tableView.addTableColumn(column)
    tableView.headerView = nil
    tableView.rowHeight = 56
    tableView.backgroundColor = .clear
    tableView.selectionHighlightStyle = .regular
    tableView.dataSource = self
    tableView.delegate = self
    tableView.target = self
    tableView.doubleAction = #selector(rowDoubleClicked)
    tableView.onReturn = { [weak self] in
      guard let self else { return }
      self.openRow(at: self.tableView.selectedRow)
    }
    tableView.onContextMenu = { [weak self] row in
      self?.makeMenu(for: row)
    }

    scrollView.documentView = tableView
    scrollView.hasVerticalScroller = true
    scrollView.drawsBackground = false
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    scrollView.isHidden = true

    // UIContentUnavailableConfiguration.empty() uses title2 (22 pt semibold) for the
    // text and the body style for the secondary text.
    emptyLabel.font = .systemFont(ofSize: 22, weight: .semibold)
    emptyLabel.textColor = MacTheme.secondaryTextColor
    emptyLabel.alignment = .center
    emptyLabel.translatesAutoresizingMaskIntoConstraints = false

    emptyDetailLabel.font = .systemFont(ofSize: 13)
    emptyDetailLabel.textColor = MacTheme.secondaryTextColor
    emptyDetailLabel.alignment = .center
    emptyDetailLabel.translatesAutoresizingMaskIntoConstraints = false

    emptyIconView.image = NSImage(
      systemSymbolName: "clock",
      accessibilityDescription: nil
    )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 36, weight: .regular))
    emptyIconView.contentTintColor = MacTheme.secondaryTextColor
    emptyIconView.translatesAutoresizingMaskIntoConstraints = false

    root.addSubview(scrollView)
    root.addSubview(emptyIconView)
    root.addSubview(emptyLabel)
    root.addSubview(emptyDetailLabel)

    NSLayoutConstraint.activate([
      scrollView.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
      scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

      // Catalyst centres the whole block (icon + title + detail) slightly above the
      // content centre: title centre −13.5 pt, icon ink 30 pt above the title and the
      // detail ink 17.5 pt below it (measured from the original window).
      emptyIconView.centerXAnchor.constraint(equalTo: root.centerXAnchor),
      emptyIconView.bottomAnchor.constraint(equalTo: emptyLabel.topAnchor, constant: -28),

      emptyLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
      emptyLabel.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: -14),
      emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 460),

      emptyDetailLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
      emptyDetailLabel.topAnchor.constraint(equalTo: emptyLabel.bottomAnchor, constant: 14),
      emptyDetailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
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
      selector: #selector(accountChanged),
      name: .accountActiveChanged,
      object: nil
    )
    reloadResults()
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  // MARK: - Searching

  @objc
  private func libraryChanged() {
    scheduleSearch()
  }

  @objc
  private func accountChanged() {
    show(rows: [])
    reloadResults()
  }

  private func scheduleSearch() {
    reloadResults(delay: query.isEmpty ? 0 : 180)
  }

  private func reloadResults(delay: Int = 0) {
    pendingSearch?.cancel()
    lyricsTask?.cancel()
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let accountInfo = storage.settings.accounts.active else {
      showEmptyState(
        L10n.tr("No Search History"),
        detail: L10n.tr("Your search history will appear here.")
      )
      return
    }
    let account = storage.main.library.getAccount(info: accountInfo)
    let library = storage.main.library

    guard !trimmed.isEmpty else {
      var seen = Set<String>()
      let history = library.getSearchHistory(for: account).compactMap { item -> Row? in
        guard let containable = item.searchedPlayableContainable else { return nil }
        let text = ((containable as? AbstractPlayable)?.title ?? containable.name)
          .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, seen.insert(text).inserted else { return nil }
        return .history(text)
      }
      if history.isEmpty {
        showEmptyState(
          L10n.tr("No Search History"),
          detail: L10n.tr("Your search history will appear here.")
        )
      } else {
        show(rows: [.header(L10n.tr("Recent Searches"))] + history)
      }
      return
    }

    let accountID = account.managedObject.objectID

    pendingSearch = Task { [weak self] in
      if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
      guard !Task.isCancelled, let storage = self?.storage,
            storage.settings.accounts.active == accountInfo else { return }
      let ids = try? await storage.async.performAndGet { companion
        -> SearchResultIDs in
        let asyncAccount = companion.library.getAccount(managedObjectId: accountID)
        let artists = companion.library.searchArtists(
          for: asyncAccount,
          searchText: trimmed,
          onlyCached: false,
          displayFilter: .all
        )
        let albums = companion.library.searchAlbums(
          for: asyncAccount,
          searchText: trimmed,
          onlyCached: false,
          displayFilter: .all
        )
        let songs = companion.library.searchSongs(
          for: asyncAccount,
          searchText: trimmed,
          onlyCached: false,
          displayFilter: .all
        )
        let playlists = companion.library.searchPlaylists(
          for: asyncAccount,
          searchText: trimmed,
          playlistSearchCategory: .all
        )
        return SearchResultIDs(
          artists: artists.map(\.managedObject.objectID),
          albums: albums.map(\.managedObject.objectID),
          playlists: playlists.map(\.managedObject.objectID),
          songs: songs.map(\.managedObject.objectID)
        )
      }
      guard !Task.isCancelled, let self, storage.settings.accounts.active == accountInfo,
            self.query == trimmed else { return }
      self.applySearchResults(
        ids ?? SearchResultIDs(),
        query: trimmed,
        accountInfo: accountInfo
      )
    }
  }

  private func applySearchResults(
    _ ids: SearchResultIDs,
    query: String,
    accountInfo: AccountInfo
  ) {
    let context = storage.main.context
    let library = storage.main.library
    let artists = ids.artists
      .compactMap { context.object(with: $0) as? ArtistMO }
      .compactMap { Artist(managedObject: $0) }
    let albums = ids.albums
      .compactMap { context.object(with: $0) as? AlbumMO }
      .compactMap { Album(managedObject: $0) }
    let songs = ids.songs
      .compactMap { context.object(with: $0) as? SongMO }
      .compactMap { Song(managedObject: $0) }
    let playlists = ids.playlists
      .compactMap { context.object(with: $0) as? PlaylistMO }
      .compactMap { Playlist(library: library, managedObject: $0) }

    var rows: [Row] = []
    if !artists.isEmpty {
      rows.append(.header(L10n.tr("Artists")))
      rows += artists.map(Row.artist)
    }
    if !albums.isEmpty {
      rows.append(.header(L10n.tr("Albums")))
      rows += albums.map(Row.album)
    }
    if !playlists.isEmpty {
      rows.append(.header(L10n.tr("Playlists")))
      rows += playlists.map(Row.playlist)
    }
    if !songs.isEmpty {
      rows.append(.header(L10n.tr("Songs")))
      rows += songs.map(Row.song)
    }
    if rows.isEmpty {
      showEmptyState(L10n.tr("No Results"))
    } else {
      show(rows: rows)
    }

    // Lyrics are stored as sidecar files, so they cannot be part of the Core Data
    // predicate. Scan them off the main thread and append a "Lyrics" section.
    let knownSongIDs = Set(ids.songs)
    lyricsTask = Task { [weak self] in
      await self?.searchLyrics(
        query: query,
        accountInfo: accountInfo,
        excluding: knownSongIDs
      )
    }
  }

  /// Scans every song's lyric sidecar for `query`, then appends matching songs
  /// under a "Lyrics" header (ignoring stale results once the query changed).
  private func searchLyrics(
    query: String,
    accountInfo: AccountInfo,
    excluding knownSongIDs: Set<NSManagedObjectID>
  ) async {
    guard !Task.isCancelled, let accountID = storage.settings.accounts.active == accountInfo
      ? storage.main.library.getAccount(info: accountInfo).managedObject.objectID
      : nil
    else { return }

    let candidates = (try? await storage.async.performAndGet { companion
      -> [LyricCandidate] in
      let account = companion.library.getAccount(managedObjectId: accountID)
      return try companion.library.songsWithLyrics(for: account).compactMap { song in
        guard !knownSongIDs.contains(song.managedObject.objectID),
              let rel = song.lyricsRelFilePath,
              let absolute = CacheFileManager.shared.getAbsolutefmusicPath(
                relFilePath: rel
              )
        else { return nil }
        return LyricCandidate(
          objectID: song.managedObject.objectID,
          path: absolute.path
        )
      }
    }) ?? []
    guard !Task.isCancelled, !candidates.isEmpty else { return }

    let needle = query.folding(
      options: [.caseInsensitive, .diacriticInsensitive],
      locale: .current
    )
    let scan = Task.detached(priority: .utility) { () -> [LyricCandidate] in
      var result = [LyricCandidate]()
      for candidate in candidates {
        guard !Task.isCancelled else { return [] }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: candidate.path)),
              let text = String(data: data, encoding: .utf8)
              ?? String(data: data, encoding: .utf16)
        else { continue }
        let folded = text.folding(
          options: [.caseInsensitive, .diacriticInsensitive],
          locale: .current
        )
        if folded.contains(needle) {
          result.append(candidate)
          if result.count >= 50 { break }
        }
      }
      return result
    }
    let matched = await withTaskCancellationHandler {
      await scan.value
    } onCancel: {
      scan.cancel()
    }
    guard !Task.isCancelled, !matched.isEmpty, self.query == query,
          storage.settings.accounts.active == accountInfo else { return }
    let context = storage.main.context
    let matchedSongs = matched.compactMap { candidate
      -> Song? in
      guard let songMO = context.object(with: candidate.objectID) as? SongMO else {
        return nil
      }
      return Song(managedObject: songMO)
    }
    guard !matchedSongs.isEmpty else { return }
    let additions: [Row] = [.header(L10n.tr("Lyrics"))] + matchedSongs.map(Row.song)
    if rows.isEmpty {
      show(rows: additions)
    } else {
      let start = rows.count
      rows += additions
      tableView.insertRows(at: IndexSet(integersIn: start ..< rows.count), withAnimation: [])
    }
  }

  private func show(rows: [Row]) {
    self.rows = rows
    scrollView.isHidden = false
    hideEmptyState()
    tableView.reloadData()
  }

  private func showEmptyState(_ text: String, detail: String? = nil) {
    rows = []
    tableView.reloadData()
    scrollView.isHidden = true
    emptyIconView.isHidden = false
    emptyIconView.image = NSImage(
      systemSymbolName: text == L10n.tr("No Results") ? "magnifyingglass" : "clock",
      accessibilityDescription: nil
    )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 36, weight: .regular))
    emptyLabel.stringValue = text
    emptyDetailLabel.stringValue = detail ?? ""
    emptyDetailLabel.isHidden = (detail ?? "").isEmpty
  }

  private func hideEmptyState() {
    emptyIconView.isHidden = true
    emptyLabel.isHidden = true
    emptyDetailLabel.isHidden = true
  }

  // MARK: - Actions

  @objc
  private func rowDoubleClicked() {
    openRow(at: tableView.clickedRow)
  }

  private func openRow(at index: Int) {
    guard rows.indices.contains(index) else { return }
    switch rows[index] {
    case .header:
      return
    case let .history(text):
      query = text.trimmingCharacters(in: .whitespacesAndNewlines)
      MainViewController.current?.refreshSearchText(for: self)
      reloadResults()
    case let .song(song):
      player.play(context: PlayContext(name: L10n.tr("Songs"), playables: [song]))
    case let .album(album):
      MainViewController.current?.openAlbum(album)
    case let .artist(artist):
      MainViewController.current?.openArtist(artist)
    case let .playlist(playlist):
      MainViewController.current?.push(PlaylistDetailViewController(playlist: playlist), title: playlist.name)
    }
  }

  private func makeMenu(for row: Int) -> NSMenu? {
    guard rows.indices.contains(row) else { return nil }
    switch rows[row] {
    case .header, .history:
      return nil
    case let .artist(artist):
      let menu = NSMenu()
      LibraryMenu.addAction(L10n.tr("Show Artist"), to: menu) {
        guard !artist.managedObject.isDeleted else { return }
        MainViewController.current?.openArtist(artist)
      }
      LibraryMenu.addAction(L10n.tr("Play"), to: menu) {
        guard !artist.managedObject.isDeleted else { return }
        LibraryPlayback.play(artist: artist)
      }
      return menu
    case let .album(album):
      return LibraryMenu.album(album)
    case let .song(song):
      return LibraryMenu.track(song) {
        FmusicKit.shared.player.play(context: PlayContext(name: L10n.tr("Songs"), playables: [song]))
      }
    case let .playlist(playlist):
      let menu = NSMenu()
      LibraryMenu.addAction(L10n.tr("Show Playlist"), to: menu) {
        guard !playlist.managedObject.isDeleted else { return }
        MainViewController.current?.push(PlaylistDetailViewController(playlist: playlist), title: playlist.name)
      }
      LibraryMenu.addAction(L10n.tr("Play"), to: menu) {
        guard !playlist.managedObject.isDeleted else { return }
        LibraryPlayback.play(playlist: playlist)
      }
      return menu
    }
  }

  // MARK: - Table

  func numberOfRows(in tableView: NSTableView) -> Int {
    rows.count
  }

  func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
    if case .header = rows[row] { return 40 }
    // Catalyst PlayableTableCell/GenericTableCell: 48 pt content + 9 pt top/bottom
    // margins; PlaylistTableCell is taller (70 pt content) for its two-line layout.
    if case .playlist = rows[row] { return 88 }
    return 66
  }

  func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
    if case .header = rows[row] { return true }
    return false
  }

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    guard rows.indices.contains(row) else { return nil }
    if case .header = rows[row] { return nil }
    let rowView = ThemedRowView()
    rowView.cornerRadius = 8
    rowView.horizontalInset = 10
    return rowView
  }

  func tableView(
    _ tableView: NSTableView,
    viewFor tableColumn: NSTableColumn?,
    row: Int
  )
    -> NSView? {
    switch rows[row] {
    case let .header(title):
      let label = NSTextField(labelWithString: title)
      label.font = .systemFont(ofSize: 13, weight: .semibold)
      label.textColor = MacTheme.secondaryTextColor
      let container = NSView()
      label.translatesAutoresizingMaskIntoConstraints = false
      container.addSubview(label)
      NSLayoutConstraint.activate([
        label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
        label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4),
      ])
      return container
    case let .history(text):
      return makeRowView(
        artwork: nil,
        title: text,
        subtitle: L10n.tr("Search History"),
        symbol: "clock.arrow.circlepath"
      )
    case let .artist(artist):
      return makeRowView(
        artwork: artist,
        title: artist.name,
        subtitle: L10n.tr("Artist")
      )
    case let .album(album):
      return makeRowView(
        artwork: album,
        title: album.name,
        subtitle: album.artist?.name ?? L10n.tr("Album")
      )
    case let .playlist(playlist):
      return makeRowView(
        artwork: nil,
        title: playlist.name,
        subtitle: L10n.tr("Playlist"),
        symbol: "music.note.list"
      )
    case let .song(song):
      let subtitle = [song.artistDisplay, song.album?.name]
        .compactMap { $0 }
        .joined(separator: " · ")
      return makeRowView(
        artwork: song,
        title: song.title,
        subtitle: subtitle,
        duration: song.duration
      )
    }
  }

  private func makeRowView(
    artwork: AbstractLibraryEntity?,
    title: String,
    subtitle: String,
    symbol: String? = nil,
    duration: Int? = nil
  )
    -> NSView {
    let id = NSUserInterfaceItemIdentifier(duration == nil ? "libraryResult" : "librarySongResult")
    let cell = tableView.makeView(withIdentifier: id, owner: self) as? SearchResultCell
      ?? SearchResultCell(showsDuration: duration != nil)
    cell.identifier = id
    cell.configure(artwork: artwork, title: title, subtitle: subtitle, symbol: symbol, duration: duration)
    return cell
  }
}

@MainActor
private final class SearchResultCell: NSTableCellView {
  private let artworkView = LibraryCoverView()
  private let titleLabel = NSTextField(labelWithString: "")
  private let subtitleLabel = NSTextField(labelWithString: "")
  private let durationLabel = NSTextField(labelWithString: "")

  init(showsDuration: Bool) {
    super.init(frame: .zero)
    let container = self
    artworkView.imageScaling = .scaleProportionallyUpOrDown
    artworkView.wantsLayer = true
    artworkView.layer?.cornerRadius = 5
    artworkView.layer?.masksToBounds = true
    artworkView.translatesAutoresizingMaskIntoConstraints = false
    titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    subtitleLabel.font = .systemFont(ofSize: 11)
    subtitleLabel.textColor = MacTheme.secondaryTextColor
    subtitleLabel.lineBreakMode = .byTruncatingTail
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

    container.addSubview(artworkView)
    container.addSubview(titleLabel)
    container.addSubview(subtitleLabel)

    NSLayoutConstraint.activate([
      // Catalyst cells use a 20 pt horizontal margin (CommonScreenOperations.defaultMarginCellX).
      artworkView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
      artworkView.centerYAnchor.constraint(equalTo: container.centerYAnchor),
      artworkView.widthAnchor.constraint(equalToConstant: 48),
      artworkView.heightAnchor.constraint(equalToConstant: 48),

      titleLabel.leadingAnchor.constraint(equalTo: artworkView.trailingAnchor, constant: 12),
      titleLabel.trailingAnchor.constraint(
        lessThanOrEqualTo: container.trailingAnchor,
        constant: -20
      ),
      titleLabel.topAnchor.constraint(equalTo: artworkView.topAnchor, constant: 2),

      subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
      subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -20),
      subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
    ])

    if showsDuration {
      durationLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
      durationLabel.textColor = MacTheme.secondaryTextColor
      durationLabel.translatesAutoresizingMaskIntoConstraints = false
      container.addSubview(durationLabel)
      NSLayoutConstraint.activate([
        durationLabel.trailingAnchor.constraint(
          equalTo: container.trailingAnchor,
          constant: -20
        ),
        subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: durationLabel.leadingAnchor, constant: -12),
        durationLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        titleLabel.trailingAnchor.constraint(
          lessThanOrEqualTo: durationLabel.leadingAnchor,
          constant: -12
        ),
      ])
    }
  }

  required init?(coder: NSCoder) { nil }

  func configure(artwork: AbstractLibraryEntity?, title: String, subtitle: String, symbol: String?, duration: Int?) {
    titleLabel.stringValue = title
    subtitleLabel.stringValue = subtitle
    durationLabel.stringValue = duration.map { ClockTime(timeInSeconds: $0).asShortString() } ?? ""
    artworkView.contentTintColor = nil
    if let artwork {
      artworkView.display(artwork)
    } else if let symbol {
      artworkView.resetCover()
      artworkView.image = NSImage(
        systemSymbolName: symbol,
        accessibilityDescription: nil
      )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .regular))
      artworkView.contentTintColor = MacTheme.secondaryTextColor
    }
  }
}

// MARK: - ContentSearchable

extension SearchViewController: ContentSearchable {
  var contentSearchText: String { query }

  var contentSearchPlaceholder: String? {
    L10n.tr("Search Library")
  }

  func contentSearchDidChange(text: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed != query else { return }
    query = trimmed
    scheduleSearch()
  }
}
