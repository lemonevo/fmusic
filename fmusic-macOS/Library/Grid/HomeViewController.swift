//
//  HomeViewController.swift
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
import CoreData
import fmusicKit

/// `.home` — Apple Music style start page with random, recently played and newest albums.
///
/// All three sections live in a single `NSCollectionView` (flow layout sections with a
/// title header); each tile shows the artwork with the album and artist name underneath,
/// double-click plays the album and the 随机专辑 header has a refresh button that re-rolls
/// the random selection.
@MainActor
final class HomeViewController: NSViewController {
  private struct HomeSnapshot: Sendable {
    var random: [NSManagedObjectID] = []
    var recent: [NSManagedObjectID] = []
    var newest: [NSManagedObjectID] = []
    var albumCount = 0
  }

  private struct Section {
    enum Kind: String, CaseIterable {
      case random
      case recent
      case newest
    }

    var kind: Kind
    var title: String
    var albums: [Album]
  }

  private enum SectionVisibility {
    static func key(for kind: Section.Kind) -> String { "fmusic.home." + kind.rawValue }

    static func isEnabled(_ kind: Section.Kind) -> Bool {
      let key = key(for: kind)
      if UserDefaults.standard.object(forKey: key) == nil { return true }
      return UserDefaults.standard.bool(forKey: key)
    }

    static func set(_ kind: Section.Kind, enabled: Bool) {
      UserDefaults.standard.set(enabled, forKey: key(for: kind))
    }
  }

  @objc
  private func showEditMenu() {
    let menu = NSMenu()
    let entries: [(Section.Kind, String)] = [
      (.recent, L10n.tr("Recently Played Albums")),
      (.newest, L10n.tr("Newest Albums")),
      (.random, L10n.tr("Random Albums")),
    ]
    for (kind, title) in entries {
      let item = NSMenuItem(
        title: title,
        action: #selector(toggleSection(_:)),
        keyEquivalent: ""
      )
      item.target = self
      item.representedObject = kind.rawValue
      item.state = SectionVisibility.isEnabled(kind) ? .on : .off
      menu.addItem(item)
    }
    menu.popUp(
      positioning: nil,
      at: NSPoint(x: editButton.bounds.midX, y: editButton.bounds.minY - 4),
      in: editButton
    )
  }

  @objc
  private func toggleSection(_ sender: NSMenuItem) {
    guard let value = sender.representedObject as? String, let kind = Section.Kind(rawValue: value)
    else { return }
    SectionVisibility.set(kind, enabled: sender.state == .off)
    reloadHome()
  }

  private enum Metrics {
    static let albumsPerSection = 4
    static let pageInset: CGFloat = 24
    static let targetItemWidth: CGFloat = 100
    static let maxColumns = 4
  }

  private let subtitleLabel = NSTextField(labelWithString: "")
  private let editButton = NSButton()
  private let scrollView = NSScrollView()
  private let collectionView = DoubleClickCollectionView()
  private let emptyLabel = NSTextField(labelWithString: "")

  private var sections: [Section] = []
  private var pendingLoad: Task<Void, Never>?
  private var lastLayoutWidth: CGFloat = 0

  // MARK: - Lifecycle

  override func loadView() {
    let root = ThemedBackgroundView()

    subtitleLabel.font = MacTheme.secondaryFont
    subtitleLabel.textColor = MacTheme.secondaryTextColor
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

    scrollView.documentView = collectionView
    configureCollectionView()
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.drawsBackground = false
    scrollView.translatesAutoresizingMaskIntoConstraints = false

    emptyLabel.font = MacTheme.bodyFont
    emptyLabel.textColor = MacTheme.secondaryTextColor
    emptyLabel.alignment = .center
    emptyLabel.maximumNumberOfLines = 2
    emptyLabel.isHidden = true
    emptyLabel.translatesAutoresizingMaskIntoConstraints = false

    editButton.title = L10n.tr("Edit Home")
    editButton.font = .systemFont(ofSize: 12, weight: .medium)
    editButton.isBordered = false
    editButton.bezelStyle = .regularSquare
    editButton.contentTintColor = MacTheme.accentColor
    editButton.target = self
    editButton.action = #selector(showEditMenu)
    editButton.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(editButton)

    root.addSubview(subtitleLabel)
    root.addSubview(scrollView)
    root.addSubview(emptyLabel)

    NSLayoutConstraint.activate([
      subtitleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Metrics.pageInset),
      subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: editButton.leadingAnchor, constant: -12),
      subtitleLabel.centerYAnchor.constraint(equalTo: editButton.centerYAnchor),
      editButton.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
      editButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Metrics.pageInset),
      scrollView.topAnchor.constraint(equalTo: editButton.bottomAnchor, constant: 8),
      scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

      emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
      emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
      emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 24),
      emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -24),
    ])

    self.view = root
  }

  override func viewDidLoad() {
    super.viewDidLoad()

    collectionView.dataSource = self
    collectionView.delegate = self

    let center = NotificationCenter.default
    center.addObserver(
      self,
      selector: #selector(reloadHome),
      name: .librarySongsSynced,
      object: nil
    )
    center.addObserver(
      self,
      selector: #selector(reloadHome),
      name: .accountActiveChanged,
      object: nil
    )
    center.addObserver(
      self,
      selector: #selector(themeDidChange),
      name: .macThemeColorChanged,
      object: nil
    )
    reloadHome()
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  override func viewDidLayout() {
    super.viewDidLayout()
    let width = collectionView.bounds.width
    if abs(width - lastLayoutWidth) > 0.5 {
      lastLayoutWidth = width
      collectionView.collectionViewLayout?.invalidateLayout()
    }
  }

  // MARK: - Configuration

  private func configureCollectionView() {
    let layout = NSCollectionViewFlowLayout()
    layout.minimumInteritemSpacing = GridMetrics.itemSpacing
    layout.minimumLineSpacing = GridMetrics.lineSpacing
    layout.headerReferenceSize = NSSize(width: 0, height: GridMetrics.sectionHeaderHeight)
    layout.sectionInset = NSEdgeInsets(
      top: 0,
      left: Metrics.pageInset,
      bottom: Metrics.pageInset,
      right: Metrics.pageInset
    )
    collectionView.collectionViewLayout = layout
    collectionView.register(
      AlbumTileItem.self,
      forItemWithIdentifier: AlbumTileItem.reuseIdentifier
    )
    collectionView.register(
      AlbumSectionHeaderView.self,
      forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
      withIdentifier: AlbumSectionHeaderView.reuseIdentifier
    )
    collectionView.isSelectable = true
    collectionView.allowsEmptySelection = true
    collectionView.backgroundColors = [.clear]
    collectionView.onItemDoubleClick = { [weak self] indexPath in
      self?.playItem(at: indexPath)
    }
    collectionView.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      collectionView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
      collectionView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
      collectionView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
    ])
  }

  // MARK: - Data

  @objc
  private func reloadHome() {
    loadSections(randomOnly: false)
  }

  private func loadSections(randomOnly: Bool) {
    let storage = FmusicKit.shared.storage
    pendingLoad?.cancel()
    guard Section.Kind.allCases.contains(where: SectionVisibility.isEnabled) else {
      sections = []
      collectionView.reloadData()
      subtitleLabel.stringValue = ""
      emptyLabel.stringValue = L10n.tr("All sections are hidden. Choose Edit Home to show them.")
      emptyLabel.isHidden = false
      return
    }
    guard let accountInfo = storage.settings.accounts.active else {
      sections = []
      collectionView.reloadData()
      subtitleLabel.stringValue = ""
      emptyLabel.stringValue = L10n.tr("No %@", L10n.tr("Albums"))
      emptyLabel.isHidden = false
      return
    }
    let accountID = storage.main.library.getAccount(info: accountInfo).managedObject.objectID
    let showRandom = SectionVisibility.isEnabled(.random)
    let showRecent = SectionVisibility.isEnabled(.recent)
    let showNewest = SectionVisibility.isEnabled(.newest)
    let perSection = Metrics.albumsPerSection
    let retained = Set(sections.filter { $0.kind != .random }.flatMap { $0.albums.map(\.managedObject.objectID) })
    let previous = Set(sections.first { $0.kind == .random }?.albums.map(\.managedObject.objectID) ?? [])

    pendingLoad = Task { [weak self] in
      guard !Task.isCancelled else { return }
      let fetched = try? await storage.async.performAndGet { companion -> HomeSnapshot in
        let account = companion.library.getAccount(managedObjectId: accountID)
        var result = HomeSnapshot()
        var used = randomOnly ? retained : []
        if !randomOnly, showRecent {
          result.recent = companion.library.getRecentAlbums(
            for: account, offset: 0, count: perSection
          ).map(\.managedObject.objectID)
          used.formUnion(result.recent)
        }
        if !randomOnly, showNewest {
          let candidates = companion.library.getNewestAlbums(
            for: account, offset: 0, count: perSection + used.count
          ).map(\.managedObject.objectID)
          result.newest = Array(candidates.filter { !used.contains($0) }.prefix(perSection))
          used.formUnion(result.newest)
        }
        if showRandom {
          let candidates = companion.library.getRandomAlbums(
            for: account, count: perSection + used.count + previous.count, onlyCached: false
          ).map(\.managedObject.objectID).filter { !used.contains($0) }
          let fresh = candidates.filter { !previous.contains($0) }
          result.random = Array((fresh + candidates.filter(previous.contains)).prefix(perSection))
        }
        if randomOnly { return result }
        result.albumCount = companion.library.getAlbumCount(for: account)
        return result
      }
      guard !Task.isCancelled, let self, storage.settings.accounts.active == accountInfo else { return }
      self.pendingLoad = nil
      let context = storage.main.context
      func albums(_ ids: [NSManagedObjectID]) -> [Album] {
        ids.compactMap { context.object(with: $0) as? AlbumMO }
          .compactMap { Album(managedObject: $0) }
      }
      let snapshot = fetched ?? HomeSnapshot()
      var newSections = [Section]()
      let random = albums(snapshot.random)
      if randomOnly {
        guard !random.isEmpty, let index = sections.firstIndex(where: { $0.kind == .random }) else { return }
        sections[index].albums = random
        collectionView.reloadSections(IndexSet(integer: index))
        return
      }
      let recent = albums(snapshot.recent)
      if !recent.isEmpty {
        newSections.append(Section(
          kind: .recent,
          title: L10n.tr("Recently Played Albums"),
          albums: recent
        ))
      }
      let newest = albums(snapshot.newest)
      if !newest.isEmpty {
        newSections.append(Section(
          kind: .newest,
          title: L10n.tr("Newest Albums"),
          albums: newest
        ))
      }
      if !random.isEmpty {
        newSections.append(Section(
          kind: .random,
          title: L10n.tr("Random Albums"),
          albums: random
        ))
      }
      self.sections = newSections
      self.collectionView.reloadData()
      self.subtitleLabel.stringValue = snapshot.albumCount > 0
        ? LibraryCountText.albums(snapshot.albumCount)
        : ""
      self.emptyLabel.stringValue = snapshot.albumCount > 0
        ? L10n.tr("No albums in the selected sections. Choose Edit Home to show more.")
        : L10n.tr("No %@", L10n.tr("Albums"))
      self.emptyLabel.isHidden = !newSections.isEmpty
    }
  }

  /// Re-rolls only the 随机专辑 section without touching the other sections.
  private func shuffleRandomAlbums() {
    guard pendingLoad == nil else { return }
    loadSections(randomOnly: true)
  }

  @objc
  private func themeDidChange() {
    collectionView.reloadData()
  }

  // MARK: - Actions

  private func playItem(at indexPath: IndexPath) {
    guard indexPath.section >= 0, indexPath.section < sections.count else { return }
    let albums = sections[indexPath.section].albums
    guard indexPath.item >= 0, indexPath.item < albums.count else { return }
    LibraryPlayback.play(album: albums[indexPath.item])
  }

  // MARK: - Layout

  private func itemWidth(for collectionWidth: CGFloat) -> CGFloat {
    let available = max(160, collectionWidth - Metrics.pageInset * 2)
    let spacing = GridMetrics.itemSpacing
    let columns = max(
      2,
      min(Metrics.maxColumns, Int((available + spacing) / (Metrics.targetItemWidth + spacing)))
    )
    return floor((available - CGFloat(columns - 1) * spacing) / CGFloat(columns))
  }
}

// MARK: - HomeViewController + NSCollectionViewDataSource

extension HomeViewController: NSCollectionViewDataSource {
  func numberOfSections(in collectionView: NSCollectionView) -> Int {
    sections.count
  }

  func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int)
    -> Int {
    guard section >= 0, section < sections.count else { return 0 }
    return sections[section].albums.count
  }

  func collectionView(
    _ collectionView: NSCollectionView,
    itemForRepresentedObjectAt indexPath: IndexPath
  )
    -> NSCollectionViewItem {
    let item = collectionView.makeItem(
      withIdentifier: AlbumTileItem.reuseIdentifier,
      for: indexPath
    )
    if let tile = item as? AlbumTileItem,
       indexPath.section >= 0, indexPath.section < sections.count {
      let albums = sections[indexPath.section].albums
      if indexPath.item >= 0, indexPath.item < albums.count {
        tile.configure(album: albums[indexPath.item])
      }
    }
    return item
  }

  func collectionView(
    _ collectionView: NSCollectionView,
    viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
    at indexPath: IndexPath
  )
    -> NSView {
    guard kind == NSCollectionView.elementKindSectionHeader,
          indexPath.section >= 0,
          indexPath.section < sections.count else {
      return NSView()
    }
    let header = collectionView.makeSupplementaryView(
      ofKind: kind,
      withIdentifier: AlbumSectionHeaderView.reuseIdentifier,
      for: indexPath
    )
    guard let sectionHeader = header as? AlbumSectionHeaderView else { return header }
    let section = sections[indexPath.section]
    sectionHeader.configure(title: section.title, showsRefresh: section.kind == .random)
    if section.kind == .random {
      sectionHeader.onRefresh = { [weak self] in
        self?.shuffleRandomAlbums()
      }
    } else {
      sectionHeader.onRefresh = nil
    }
    return sectionHeader
  }
}

// MARK: - HomeViewController + NSCollectionViewDelegateFlowLayout

extension HomeViewController: NSCollectionViewDelegateFlowLayout {

  func collectionView(
    _ collectionView: NSCollectionView,
    didSelectItemsAt indexPaths: Set<IndexPath>
  ) {
    guard let indexPath = indexPaths.first,
          indexPath.section >= 0,
          indexPath.section < sections.count else { return }
    let albums = sections[indexPath.section].albums
    guard indexPath.item >= 0, indexPath.item < albums.count else { return }
    MainViewController.current?.openAlbum(albums[indexPath.item])
    collectionView.deselectItems(at: indexPaths)
  }
  func collectionView(
    _ collectionView: NSCollectionView,
    layout collectionViewLayout: NSCollectionViewLayout,
    sizeForItemAt indexPath: IndexPath
  )
    -> NSSize {
    let width = itemWidth(for: collectionView.bounds.width)
    return NSSize(width: width, height: width + GridMetrics.labelHeight)
  }
}
