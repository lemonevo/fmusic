//
//  MainViewController.swift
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
import fmusicKit

/// Root content controller of the main window.
///
/// Layout (Catalyst fmusic style):
///   ┌────────────┬──────────────────────┬──────────────┐
///   │ sidebar    │ content toolbar      │ lyrics pane  │
///   │ (210 pt)   ├──────────────────────┤ (optional)   │
///   │            │ page content         │              │
///   └────────────┴──────────────────────┴──────────────┘
///        ╭──────────────────────────────────────────╮
///        │ floating capsule player bar              │
///        ╰──────────────────────────────────────────╯
@MainActor
final class MainViewController: NSViewController {
  static weak var current: MainViewController?

  private enum RightInspectorMode {
    case lyrics
    case queue
  }

  private(set) var sidebarViewController = SidebarViewController()
  private(set) var contentContainerViewController = NSViewController()
  private(set) var playerBarViewController = PlayerBarViewController()
  private(set) lazy var lyricsPaneViewController = LyricsSidebarViewController()
  private(set) lazy var queuePaneViewController = QueueSidebarViewController()
  private let rightInspectorContainer = NSViewController()

  private let splitViewController = NSSplitViewController()
  private let toolbar = ContentToolbarView()
  private let pageContainer = NSViewController()
  private var rootItem: SidebarItem?
  private var pageStack: [NSViewController] = []
  private var pageTitles: [String] = []
  private var lyricsPaneItem: NSSplitViewItem?
  private var sidebarItem: NSSplitViewItem?
  private var rightInspectorMode: RightInspectorMode = .lyrics
  private(set) var isRightInspectorVisible = false
  var isLyricsPaneVisible: Bool { isRightInspectorVisible && rightInspectorMode == .lyrics }
  var isQueuePaneVisible: Bool { isRightInspectorVisible && rightInspectorMode == .queue }

  private var didApplyInitialSplitPositions = false
  private var sidebarCollapseObservation: NSKeyValueObservation?

  override func loadView() {
    let root = NSView(frame: NSRect(x: 0, y: 0, width: 1024, height: 768))
    root.wantsLayer = true

    // Sidebar | content | optional lyrics pane.
    // NOTE: plain `NSSplitViewItem(viewController:)`, not `sidebarWithViewController:`.
    // The sidebar variant wraps the column in an NSVisualEffectView (vibrancy) whose
    // glass material downsamples everything drawn inside it — the titlebar 编辑 / 边栏
    // controls came out blurred. We paint our own opaque sidebar colour instead, which
    // keeps the top-bar controls crisp at native resolution.
    let sidebarItem = NSSplitViewItem(viewController: sidebarViewController)
    sidebarItem.minimumThickness = 210
    sidebarItem.maximumThickness = 210
    sidebarItem.canCollapse = true
    sidebarItem.holdingPriority = NSLayoutConstraint.Priority(280)
    self.sidebarItem = sidebarItem

    let contentItem = NSSplitViewItem(viewController: contentContainerViewController)
    contentItem.minimumThickness = 380
    contentItem.holdingPriority = NSLayoutConstraint.Priority(240)

    let inspectorRoot = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 730))
    inspectorRoot.wantsLayer = true
    rightInspectorContainer.view = inspectorRoot
    rightInspectorContainer.addChild(lyricsPaneViewController)
    rightInspectorContainer.addChild(queuePaneViewController)
    lyricsPaneViewController.view.translatesAutoresizingMaskIntoConstraints = false
    queuePaneViewController.view.translatesAutoresizingMaskIntoConstraints = false
    queuePaneViewController.view.isHidden = true
    inspectorRoot.addSubview(lyricsPaneViewController.view)
    inspectorRoot.addSubview(queuePaneViewController.view)
    NSLayoutConstraint.activate([
      lyricsPaneViewController.view.topAnchor.constraint(equalTo: inspectorRoot.topAnchor),
      lyricsPaneViewController.view.leadingAnchor.constraint(equalTo: inspectorRoot.leadingAnchor),
      lyricsPaneViewController.view.trailingAnchor.constraint(equalTo: inspectorRoot.trailingAnchor),
      lyricsPaneViewController.view.bottomAnchor.constraint(equalTo: inspectorRoot.bottomAnchor),

      queuePaneViewController.view.topAnchor.constraint(equalTo: inspectorRoot.topAnchor),
      queuePaneViewController.view.leadingAnchor.constraint(equalTo: inspectorRoot.leadingAnchor),
      queuePaneViewController.view.trailingAnchor.constraint(equalTo: inspectorRoot.trailingAnchor),
      queuePaneViewController.view.bottomAnchor.constraint(equalTo: inspectorRoot.bottomAnchor),
    ])

    let lyricsItem = NSSplitViewItem(viewController: rightInspectorContainer)
    lyricsItem.minimumThickness = 260
    lyricsItem.maximumThickness = 260
    lyricsItem.canCollapse = true
    lyricsItem.isCollapsed = true
    lyricsItem.holdingPriority = NSLayoutConstraint.Priority(270)
    lyricsPaneItem = lyricsItem

    splitViewController.addSplitViewItem(sidebarItem)
    splitViewController.addSplitViewItem(contentItem)
    splitViewController.addSplitViewItem(lyricsItem)
    splitViewController.splitView.dividerStyle = .thin

    addChild(splitViewController)
    splitViewController.view.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(splitViewController.view)

    // Content column: toolbar on top, pushed pages below, floating capsule on top.
    addChild(pageContainer)
    contentContainerViewController.view.wantsLayer = true
    toolbar.translatesAutoresizingMaskIntoConstraints = false
    pageContainer.view.translatesAutoresizingMaskIntoConstraints = false
    contentContainerViewController.view.addSubview(toolbar)
    contentContainerViewController.view.addSubview(pageContainer.view)

    addChild(playerBarViewController)
    let capsuleView = playerBarViewController.view
    // Manual frame layout: the floating capsule must never contribute to the content
    // column's minimum size (otherwise opening the lyrics pane grows the window).
    capsuleView.translatesAutoresizingMaskIntoConstraints = true
    root.addSubview(capsuleView)

    NSLayoutConstraint.activate([
      splitViewController.view.topAnchor.constraint(equalTo: root.topAnchor),
      splitViewController.view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      splitViewController.view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      splitViewController.view.bottomAnchor.constraint(equalTo: root.bottomAnchor),

      toolbar.topAnchor.constraint(equalTo: contentContainerViewController.view.topAnchor),
      toolbar.leadingAnchor.constraint(equalTo: contentContainerViewController.view.leadingAnchor),
      toolbar.trailingAnchor.constraint(equalTo: contentContainerViewController.view.trailingAnchor),
      toolbar.heightAnchor.constraint(equalToConstant: ContentToolbarView.height),

      pageContainer.view.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
      pageContainer.view.leadingAnchor.constraint(equalTo: contentContainerViewController.view.leadingAnchor),
      pageContainer.view.trailingAnchor.constraint(equalTo: contentContainerViewController.view.trailingAnchor),
      pageContainer.view.bottomAnchor.constraint(equalTo: contentContainerViewController.view.bottomAnchor),
    ])

    self.view = root
    Self.current = self
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    sidebarViewController.onSelectionChanged = { [weak self] item in
      self?.showRoot(item: item)
    }
    playerBarViewController.onToggleLyricsPane = { [weak self] in
      self?.toggleLyricsPane()
    }
    playerBarViewController.onToggleQueuePane = { [weak self] in
      self?.toggleQueuePane()
    }
    sidebarViewController.onToggleSidebar = { [weak self] in
      self?.toggleSidebar()
    }
    sidebarViewController.onOpenSettings = {
      AppDelegate.sharedAppDelegate?.showSettings(nil)
    }
    toolbar.onBack = { [weak self] in
      self?.pop()
    }
    toolbar.onSearchChange = { [weak self] text in
      self?.currentPageDidChangeSearch(text: text)
    }
    toolbar.onToggleSidebar = { [weak self] in
      self?.toggleSidebar()
    }
    // Catalyst's toolbar owns the sidebar toggle, so collapsing the primary column
    // moves it next to the traffic lights. Reproduce that: the sidebar's own button
    // disappears with its column, and the content toolbar takes over the slot.
    sidebarCollapseObservation = sidebarItem?.observe(
      \.isCollapsed,
      options: [.initial, .new]
    ) { [weak self] item, _ in
      let collapsed = item.isCollapsed
      DispatchQueue.main.async {
        self?.toolbar.setSidebarCollapsed(collapsed)
      }
    }

    // Dev hooks: `--songs` or `--page <sidebar-item-raw-value>` open a page directly.
    let arguments = ProcessInfo.processInfo.arguments
    splitViewController.splitView.autosaveName = "fmusic.mainSplit"
    var initialItem: SidebarItem = .home
    if let saved = UserDefaults.standard.string(forKey: "fmusic.lastSidebarItem"),
       let item = SidebarItem(rawValue: saved) {
      initialItem = item
    }
    if initialItem != .search, initialItem != .home,
       !SidebarConfiguration.visibleItems().contains(initialItem) {
      initialItem = .home
    }
    if let pageIndex = arguments.firstIndex(of: "--page"),
       pageIndex + 1 < arguments.count,
       let item = SidebarItem(rawValue: arguments[pageIndex + 1]) {
      initialItem = item
    } else if arguments.contains("--songs") {
      initialItem = .songs
    }
    sidebarViewController.select(item: initialItem)
    showRoot(item: initialItem)

    // Dev hook: `--album <name>` pushes an album detail page directly.
    if let index = arguments.firstIndex(of: "--album"), index + 1 < arguments.count {
      let name = arguments[index + 1]
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
        guard let self,
              let accountInfo = FmusicKit.shared.storage.settings.accounts.active
        else { return }
        let library = FmusicKit.shared.storage.main.library
        let account = library.getAccount(info: accountInfo)
        if let album = library.getAlbums(for: account)
          .first(where: { $0.name.contains(name) }) {
          self.openAlbum(album)
        }
      }
    }

    // Dev hook: `--artist <name>` pushes an artist detail page directly.
    if let index = arguments.firstIndex(of: "--artist"), index + 1 < arguments.count {
      let name = arguments[index + 1]
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
        guard let self,
              let accountInfo = FmusicKit.shared.storage.settings.accounts.active
        else { return }
        let library = FmusicKit.shared.storage.main.library
        let account = library.getAccount(info: accountInfo)
        if let artist = library.getArtists(for: account)
          .first(where: { $0.name.contains(name) }) {
          self.openArtist(artist)
        }
      }
    }

    if let index = arguments.firstIndex(of: "--playlist"), index + 1 < arguments.count {
      let name = arguments[index + 1]
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
        guard let self,
              let accountInfo = FmusicKit.shared.storage.settings.accounts.active
        else { return }
        let library = FmusicKit.shared.storage.main.library
        let account = library.getAccount(info: accountInfo)
        if let playlist = library.getPlaylists(for: account)
          .first(where: { $0.name.contains(name) }) {
          let detail = PlaylistDetailViewController(playlist: playlist)
          self.push(detail, title: playlist.name)
        }
      }
    }

    if ProcessInfo.processInfo.arguments.contains("--toggle-lyrics-demo") {
      DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
        self?.toggleLyricsPane()
      }
    }

    // Restore the lyrics side pane from the shared setting.
    setLyricsPaneVisible(
      FmusicKit.shared.storage.settings.user.isPlayerLyricsDisplayed,
      persist: false
    )
  }

  override func viewDidLayout() {
    super.viewDidLayout()
    layoutPlayerCapsule()
  }

  override func viewDidAppear() {
    super.viewDidAppear()
    guard !didApplyInitialSplitPositions else { return }
    didApplyInitialSplitPositions = true
    let splitView = splitViewController.splitView
    splitView.setPosition(210, ofDividerAt: 0)
    if isRightInspectorVisible, splitView.subviews.count > 2 {
      splitView.setPosition(splitView.bounds.width - 260, ofDividerAt: 1)
    }
  }

  private func layoutPlayerCapsule() {
    // Catalyst `SplitVC` keeps a fixed 700 x 54 glass capsule, centred in the
    // secondary column with 24 pt breathing space on each side. It shrinks only
    // when that column cannot fit width + margins; it never fills the window.
    let sidebarWidth: CGFloat = (sidebarItem?.isCollapsed ?? false) ? 0 : 210
    let lyricsWidth: CGFloat = (lyricsPaneItem?.isCollapsed ?? true) ? 0 : 260
    let contentWidth = max(0, view.bounds.width - sidebarWidth - lyricsWidth)
    guard contentWidth > 0 else { return }
    let height = PlayerBarViewController.capsuleHeight
    let width = min(PlayerBarViewController.capsuleWidth, max(320, contentWidth - 48))
    let barView = playerBarViewController.view
    barView.frame = NSRect(
      x: sidebarWidth + (contentWidth - width) / 2,
      y: 10,
      width: width,
      height: height
    )
    // The frame is set during the window's layout pass, so the capsule's own Auto
    // Layout would otherwise solve against the previous width and its trailing
    // cluster would lag one resize behind (long empty gap on the right).
    barView.needsLayout = true
    barView.layoutSubtreeIfNeeded()
  }

  // MARK: - Now Playing overlay

  /// Full-window Now Playing page, shown as a child view controller covering the
  /// window content like the Catalyst `PopupPlayerVC` presented full screen.
  /// Living inside the window (instead of a borderless child window) keeps resize,
  /// full screen, key-window focus and the traffic lights working.
  private var nowPlayingController: NowPlayingViewController?
  private var nowPlayingOverlayView: NowPlayingOverlayContainerView?

  override func cancelOperation(_ sender: Any?) {
    if nowPlayingController != nil {
      dismissNowPlayingOverlay(animated: true)
    } else {
      super.cancelOperation(sender)
    }
  }

  func presentNowPlayingOverlay() {
    guard nowPlayingController == nil else { return }
    let controller = NowPlayingViewController()
    controller.onClose = { [weak self] in
      self?.dismissNowPlayingOverlay(animated: true)
    }

    // The overlay and the page are laid out by frame, not Auto Layout: the page's
    // fitting size is 1000 pt (its Catalyst design size) and AppKit would grow the
    // main window to it. Frame layout keeps the overlay at the window size, so it
    // follows resizes and full screen.
    let container = NowPlayingOverlayContainerView()
    container.wantsLayer = true
    container.layer?.backgroundColor = NSColor.black.cgColor
    container.layer?.cornerRadius = 12
    container.layer?.cornerCurve = .continuous
    container.layer?.masksToBounds = true
    container.autoresizingMask = [.width, .height]
    container.frame = view.bounds

    let page = controller.view
    page.autoresizingMask = [.width, .height]
    page.frame = container.bounds
    container.addSubview(page)
    // Added last so it sits above the split view, pushed pages and the floating
    // capsule, which are all ordered to the front of `view` elsewhere.
    view.addSubview(container)
    addChild(controller)

    nowPlayingController = controller
    nowPlayingOverlayView = container

    // Focus the overlay so Escape reaches `cancelOperation` instead of whatever
    // was focused in the page behind it (e.g. the toolbar search field).
    view.window?.makeFirstResponder(container)

    if let layer = container.layer {
      let slide = CABasicAnimation(keyPath: "transform.translation.y")
      slide.fromValue = -container.bounds.height
      slide.toValue = 0
      slide.duration = 0.32
      slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
      layer.add(slide, forKey: "coverVertical")
    }
  }

  func dismissNowPlayingOverlay(animated: Bool) {
    guard let container = nowPlayingOverlayView,
          let controller = nowPlayingController
    else { return }
    nowPlayingOverlayView = nil
    nowPlayingController = nil
    let finish = { [weak self] in
      container.removeFromSuperview()
      controller.removeFromParent()
      self?.view.window?.makeFirstResponder(nil)
    }
    guard animated, let layer = container.layer else {
      finish()
      return
    }
    CATransaction.begin()
    CATransaction.setCompletionBlock(finish)
    let slide = CABasicAnimation(keyPath: "transform.translation.y")
    slide.fromValue = 0
    slide.toValue = -container.bounds.height
    slide.duration = 0.26
    slide.timingFunction = CAMediaTimingFunction(name: .easeIn)
    slide.fillMode = .forwards
    slide.isRemovedOnCompletion = false
    layer.add(slide, forKey: "coverVerticalDismiss")
    CATransaction.setDisableActions(true)
    layer.transform = CATransform3DMakeTranslation(0, -container.bounds.height, 0)
    CATransaction.commit()
  }

  /// Selects a sidebar entry programmatically (used by menu shortcuts) and shows its page.
  /// Focuses the content toolbar's search field.
  func focusToolbarSearch() {
    toolbar.focusSearchField()
  }

  func select(item: SidebarItem) {
    sidebarViewController.select(item: item)
    showRoot(item: item)
  }

  // MARK: - Navigation

  private func showRoot(item: SidebarItem) {
    guard rootItem != item || pageStack.count != 1 else { return }
    rootItem = item
    UserDefaults.standard.set(item.rawValue, forKey: "fmusic.lastSidebarItem")
    let controller: NSViewController
    switch item {
    case .home: controller = HomeViewController()
    case .songs: controller = SongsViewController()
    case .artists: controller = ArtistsViewController()
    case .albums: controller = AlbumsViewController()
    case .newestAlbums: controller = NewestAlbumsViewController()
    case .recentlyPlayed: controller = RecentlyPlayedViewController()
    case .search: controller = SearchViewController()
    case .favoriteSongs: controller = FavoriteSongsViewController()
    case .favoriteAlbums: controller = FavoriteAlbumsViewController()
    case .favoriteArtists: controller = FavoriteArtistsViewController()
    case .playlists: controller = PlaylistsViewController()
    case .genres: controller = GenresViewController()
    case .directories: controller = DirectoriesViewController()
    case .downloads: controller = DownloadsViewController()
    case .lyricsSearch: controller = LyricsSearchViewController()
    }
    let previousPages = pageStack
    let topOutgoing = previousPages.last
    for page in previousPages.dropLast() {
      removePage(page)
    }
    pageStack = [controller]
    pageTitles = [item.title]
    attach(controller)
    updateToolbar(title: item.title, showsBack: false)

    guard let topOutgoing,
          view.window != nil,
          !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    else {
      if let topOutgoing { removePage(topOutgoing) }
      return
    }
    controller.view.wantsLayer = true
    topOutgoing.view.wantsLayer = true
    controller.view.alphaValue = 0
    NSAnimationContext.runAnimationGroup({ context in
      context.duration = 0.15
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      controller.view.animator().alphaValue = 1
      topOutgoing.view.animator().alphaValue = 0
    }, completionHandler: { [weak self] in
      Task { @MainActor [weak self] in
        self?.removePage(topOutgoing)
      }
    })
  }

  /// Pushes a detail page over the current one (back button appears in the toolbar).
  func push(_ controller: NSViewController, title: String) {
    pageStack.append(controller)
    pageTitles.append(title)
    attach(controller)
    updateToolbar(title: title, showsBack: true)

    guard view.window != nil,
          !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    else { return }
    controller.view.wantsLayer = true
    controller.view.alphaValue = 0
    if let layer = controller.view.layer {
      let slide = CABasicAnimation(keyPath: "transform.translation.x")
      slide.fromValue = 22
      slide.toValue = 0
      slide.duration = 0.20
      slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
      layer.add(slide, forKey: "pagePushSlide")
    }
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.18
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      controller.view.animator().alphaValue = 1
    }
  }

  func pop() {
    guard pageStack.count > 1 else { return }
    let controller = pageStack.removeLast()
    pageTitles.removeLast()
    updateToolbar(
      title: pageTitles.last ?? "",
      showsBack: pageStack.count > 1
    )

    guard view.window != nil,
          !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    else {
      removePage(controller)
      return
    }
    controller.view.wantsLayer = true
    if let layer = controller.view.layer {
      let slide = CABasicAnimation(keyPath: "transform.translation.x")
      slide.fromValue = 0
      slide.toValue = 22
      slide.duration = 0.18
      slide.timingFunction = CAMediaTimingFunction(name: .easeIn)
      layer.add(slide, forKey: "pagePopSlide")
    }
    NSAnimationContext.runAnimationGroup({ context in
      context.duration = 0.18
      context.timingFunction = CAMediaTimingFunction(name: .easeIn)
      controller.view.animator().alphaValue = 0
    }, completionHandler: { [weak self] in
      Task { @MainActor [weak self] in
        self?.removePage(controller)
      }
    })
  }

  func openAlbum(_ album: Album) {
    push(AlbumDetailViewController(album: album), title: album.name)
  }

  /// Collapses/expands the library sidebar (View > Show Sidebar).
  func toggleSidebar() {
    guard let sidebarItem else { return }
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.2
      sidebarItem.animator().isCollapsed.toggle()
    }
    // Flip the toolbar in the same runloop turn as the animation starts, so the
    // toggle/title hand-off looks like the Catalyst toolbar reconfiguring.
    toolbar.setSidebarCollapsed(sidebarItem.isCollapsed)
    DispatchQueue.main.async { [weak self] in
      self?.layoutPlayerCapsule()
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
      self?.layoutPlayerCapsule()
    }
  }

  func openArtist(_ artist: Artist) {
    push(ArtistDetailViewController(artist: artist), title: artist.name)
  }

  private func attach(_ controller: NSViewController) {
    controller.view.translatesAutoresizingMaskIntoConstraints = false
    pageContainer.view.addSubview(controller.view)
    NSLayoutConstraint.activate([
      controller.view.topAnchor.constraint(equalTo: pageContainer.view.topAnchor),
      controller.view.leadingAnchor.constraint(equalTo: pageContainer.view.leadingAnchor),
      controller.view.trailingAnchor.constraint(equalTo: pageContainer.view.trailingAnchor),
      controller.view.bottomAnchor.constraint(equalTo: pageContainer.view.bottomAnchor),
    ])
    pageContainer.addChild(controller)
    applyCapsuleContentInset(to: controller.view)
    view.addSubview(playerBarViewController.view, positioned: .above, relativeTo: nil)
  }

  private func removePage(_ controller: NSViewController) {
    controller.view.removeFromSuperview()
    controller.removeFromParent()
  }

  private func updateToolbar(title: String, showsBack: Bool) {
    let searchable = pageStack.last as? ContentSearchable
    toolbar.configure(
      title: title,
      showsBack: showsBack,
      searchPlaceholder: searchable?.contentSearchPlaceholder
    )
    if let searchable { toolbar.displaySearchText(searchable.contentSearchText) }
  }

  func refreshSearchText(for page: ContentSearchable) {
    guard pageStack.last === page else { return }
    toolbar.displaySearchText(page.contentSearchText)
  }

  private func currentPageDidChangeSearch(text: String) {
    (pageStack.last as? ContentSearchable)?.contentSearchDidChange(text: text)
  }

  // MARK: - Right inspector pane (Lyrics / Queue)

  func toggleLyricsPane() {
    if isRightInspectorVisible, rightInspectorMode == .lyrics {
      setRightInspectorVisible(false, mode: .lyrics, persistLyrics: true)
    } else {
      setRightInspectorVisible(true, mode: .lyrics, persistLyrics: true)
    }
  }

  func toggleQueuePane() {
    if isRightInspectorVisible, rightInspectorMode == .queue {
      setRightInspectorVisible(false, mode: .queue, persistLyrics: false)
    } else {
      setRightInspectorVisible(true, mode: .queue, persistLyrics: false)
    }
  }

  private func setLyricsPaneVisible(_ visible: Bool, persist: Bool) {
    setRightInspectorVisible(visible, mode: .lyrics, persistLyrics: persist)
  }

  private func setRightInspectorVisible(
    _ visible: Bool,
    mode: RightInspectorMode,
    persistLyrics: Bool
  ) {
    let wasVisible = isRightInspectorVisible
    let window = view.window
    let sizeBeforeToggle = window?.contentLayoutRect.size

    isRightInspectorVisible = visible
    rightInspectorMode = mode

    let showingLyrics = visible && mode == .lyrics
    let showingQueue = visible && mode == .queue
    lyricsPaneViewController.view.isHidden = !showingLyrics
    queuePaneViewController.view.isHidden = !showingQueue
    lyricsPaneViewController.setPaneVisible(showingLyrics)
    queuePaneViewController.setPaneVisible(showingQueue)

    playerBarViewController.isLyricsPaneVisible = showingLyrics
    playerBarViewController.isQueuePaneVisible = showingQueue

    if persistLyrics {
      SettingsStore.updateUser { $0.isPlayerLyricsDisplayed = showingLyrics }
    }

    guard wasVisible != visible else { return }

    // Animate the inspector column like UIKit's splitViewController.show(.inspector):
    // the right inspector slides in/out instead of snapping.
    if let item = lyricsPaneItem {
      NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.34
        context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        item.animator().isCollapsed = !visible
      }
    }

    // Opening/closing the pane changes the middle column width: re-centre the capsule.
    DispatchQueue.main.async { [weak self] in self?.layoutPlayerCapsule() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) { [weak self] in
      self?.layoutPlayerCapsule()
    }
    // Opening/closing the pane only shrinks/grows the middle column, the window keeps
    // its size (restore it explicitly in case AppKit grew it to satisfy constraints).
    if let window, let sizeBeforeToggle {
      DispatchQueue.main.async {
        var frame = window.frame
        let currentContent = window.contentLayoutRect.size
        let deltaHeight = currentContent.height - sizeBeforeToggle.height
        let deltaWidth = currentContent.width - sizeBeforeToggle.width
        if abs(deltaHeight) > 0.5 || abs(deltaWidth) > 0.5 {
          frame.size.width -= deltaWidth
          frame.size.height -= deltaHeight
          window.setFrame(frame, display: true)
        }
      }
    }
    guard visible else { return }
    let splitView = splitViewController.splitView
    DispatchQueue.main.async { [weak self, weak splitView] in
      guard self != nil, let splitView, splitView.subviews.count > 2 else { return }
      splitView.setPosition(
        max(260, splitView.bounds.width - 260),
        ofDividerAt: 1
      )
    }
  }

  /// Reserves space under the floating capsule so the last rows can scroll above it.
  private func applyCapsuleContentInset(to view: NSView) {
    let extra = PlayerBarViewController.capsuleHeight + 26
    for scrollView in allScrollViews(in: view) {
      var insets = scrollView.contentInsets
      insets.bottom = max(insets.bottom, extra)
      scrollView.contentInsets = insets
    }
  }

  private func allScrollViews(in view: NSView) -> [NSScrollView] {
    var result: [NSScrollView] = []
    if let scrollView = view as? NSScrollView {
      result.append(scrollView)
    }
    for subview in view.subviews {
      result.append(contentsOf: allScrollViews(in: subview))
    }
    return result
  }
}

/// Hosts the Now Playing page as a window-content overlay. It accepts first
/// responder so Escape reaches `MainViewController.cancelOperation` even when the
/// page behind it (toolbar search field, table) was focused before.
private final class NowPlayingOverlayContainerView: NSView {
  override var acceptsFirstResponder: Bool { true }

  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53 {
      nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil)
      return
    }
    super.keyDown(with: event)
  }
}
