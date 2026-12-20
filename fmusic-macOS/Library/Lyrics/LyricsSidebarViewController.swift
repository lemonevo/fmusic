//
//  LyricsSidebarViewController.swift
//  fmusic-macOS
//
//  Native AppKit port of Catalyst `LyricsVC` / `LyricsView` / `LyricTableCell`:
//  - Top & bottom 20% gradient fade mask (`fadeMask`)
//  - Half-height top/bottom content insets so the active line always centers
//  - Stable row heights measured at the active 29 pt bold font (zero reflow jitter)
//  - Gaussian-blurred inactive lines (24 pt semibold) vs sharp 29 pt bold active line
//    with 60 Hz progressive syllable fill (`LyricsSyllableMaskLayer`)
//  - Critically-damped spring scrolling with 5 s manual-scroll suppression and soft
//    realignment spring, plus click-to-seek and dark/light adaptive palette.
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
import CoreMedia
import fmusicKit

/// Lyrics side pane & large-player lyrics view, ported 1:1 from Catalyst `LyricsView`.
@MainActor
final class LyricsSidebarViewController: NSViewController, MusicPlayable,
  NSTableViewDataSource, NSTableViewDelegate {
  /// The large player draws its own gradient; the pane must stay transparent there.
  var usesTransparentBackground = false
  /// The large player packs lines closer than the 30 pt inspector spacing.
  var compactRows = false

  // Catalyst `LyricsView.lineSpacing` (30 pt) and `LyricTableCell` typography.
  private var rowSpacing: CGFloat { compactRows ? 14 : 30 }
  private static let sideInset: CGFloat = 22
  private static let maxTextColumnWidth: CGFloat = 560
  private static let activeFontSize: CGFloat = 29
  private static let inactiveFontSize: CGFloat = 24
  private static let translationFontSize: CGFloat = 17
  private static let translationSpacing: CGFloat = 6
  private static let autoScrollSuppressionInterval: TimeInterval = 5.0

  private let scrollContainer = NSView()
  private let scrollView = NSScrollView()
  private let tableView = NSTableView()
  private let statusLabel = NSTextField(labelWithString: "")
  private let cellIdentifier = NSUserInterfaceItemIdentifier("lyricsSidebarCell")
  private let columnIdentifier = NSUserInterfaceItemIdentifier("lyricsSidebarColumn")

  /// Apple Music style top & bottom 20% soft fade mask (mirrors Catalyst `LyricsView.fadeMask`).
  private let fadeMask: CAGradientLayer = {
    let mask = CAGradientLayer()
    mask.colors = [
      NSColor.white.withAlphaComponent(0).cgColor,
      NSColor.white.cgColor,
      NSColor.white.cgColor,
      NSColor.white.withAlphaComponent(0).cgColor,
    ]
    // AppKit layer coordinates have y=0 at bottom, y=1 at top; symmetric [0, 0.2, 0.8, 1]
    // fades both edges smoothly regardless of flippedness.
    mask.locations = [0, 0.2, 0.8, 1]
    return mask
  }()

  private var lyrics: StructuredLyrics?
  private var loadedSongID: String?
  private var currentLine = -1
  private var timeline: LyricTimeline?
  private var loadGeneration = 0
  private var seekTarget: Double = 0
  private var seekHoldUntil: CFTimeInterval = 0
  private var syllableCache = [[LyricsSyllableTiming]]()
  private var cachedRowHeights = [CGFloat]()
  private var lastLayoutWidth: CGFloat = 0
  private var lastLayoutHeight: CGFloat = 0

  private var suppressAutoScrollUntil: Date?
  private var needsRealignAfterUserScroll = false
  private var isInitialScroll = true

  nonisolated(unsafe) private var syncTimer: Timer?
  private var isPaneVisible = false

  private var player: PlayerFacade { FmusicKit.shared.player }
  private var storage: PersistentStorage { FmusicKit.shared.storage }

  // MARK: - Lifecycle

  override func loadView() {
    let root: NSView
    if usesTransparentBackground {
      root = NSView()
      root.wantsLayer = true
    } else {
      root = LyricsPaneBackgroundView(
        frame: NSRect(x: 0, y: 0, width: 260, height: 730)
      )
    }

    scrollContainer.wantsLayer = true
    scrollContainer.layer?.mask = fadeMask
    scrollContainer.translatesAutoresizingMaskIntoConstraints = false

    tableView.headerView = nil
    tableView.backgroundColor = .clear
    tableView.rowHeight = 44
    tableView.intercellSpacing = NSSize(width: 0, height: 0)
    tableView.style = .plain
    tableView.selectionHighlightStyle = .none
    tableView.allowsEmptySelection = true
    tableView.allowsMultipleSelection = false
    tableView.focusRingType = .none
    // Explicit cached heights measured at the active font keep rows rock-steady
    // while emphasis animates in place (mirrors Catalyst `LyricTableCellModel.calcHeight`).
    tableView.usesAutomaticRowHeights = false
    tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    tableView.dataSource = self
    tableView.delegate = self
    tableView.target = self
    tableView.action = #selector(rowClicked)
    tableView.translatesAutoresizingMaskIntoConstraints = false

    let column = NSTableColumn(identifier: columnIdentifier)
    column.title = ""
    column.minWidth = 100
    column.resizingMask = .autoresizingMask
    tableView.addTableColumn(column)

    scrollView.documentView = tableView
    scrollView.hasVerticalScroller = false
    scrollView.hasHorizontalScroller = false
    scrollView.autohidesScrollers = true
    scrollView.drawsBackground = false
    scrollView.automaticallyAdjustsContentInsets = false
    scrollView.translatesAutoresizingMaskIntoConstraints = false

    statusLabel.font = .systemFont(ofSize: 22, weight: .semibold)
    statusLabel.textColor = MacTheme.secondaryTextColor
    statusLabel.alignment = .center
    statusLabel.maximumNumberOfLines = 0
    statusLabel.translatesAutoresizingMaskIntoConstraints = false

    scrollContainer.addSubview(scrollView)
    root.addSubview(scrollContainer)
    root.addSubview(statusLabel)

    NSLayoutConstraint.activate([
      scrollContainer.topAnchor.constraint(equalTo: root.topAnchor),
      scrollContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      scrollContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      scrollContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),

      scrollView.topAnchor.constraint(equalTo: scrollContainer.topAnchor),
      scrollView.leadingAnchor.constraint(equalTo: scrollContainer.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: scrollContainer.trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: scrollContainer.bottomAnchor),

      statusLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
      statusLabel.centerYAnchor.constraint(equalTo: root.centerYAnchor),
      statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 24),
      statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -24),
    ])

    self.view = root
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    player.addNotifier(notifier: self)
    loadLyrics(force: true)
    updateActiveLine(force: true)
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(themeColorChanged),
      name: .macThemeColorChanged,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onlineLyricsDidUpdate(_:)),
      name: .onlineLyricsDidUpdate,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(lyricsOffsetChanged),
      name: .lyricsOffsetChanged,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(appearanceChanged),
      name: .macAppearanceChanged,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(userWillScroll),
      name: NSScrollView.willStartLiveScrollNotification,
      object: scrollView
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(userDidEndScroll),
      name: NSScrollView.didEndLiveScrollNotification,
      object: scrollView
    )
  }

  override func viewDidLayout() {
    super.viewDidLayout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fadeMask.frame = scrollContainer.bounds
    CATransaction.commit()

    let width = scrollView.contentView.bounds.width
    let height = scrollView.contentView.bounds.height
    var needsRealign = false

    // Half-height top/bottom insets let the first and last lyric lines sit centered,
    // matching Catalyst `LyricsView.reloadInsets()`.
    let halfHeight = max(0, (height / 2).rounded())
    if abs(scrollView.contentInsets.top - halfHeight) > 0.5 ||
      abs(scrollView.contentInsets.bottom - halfHeight) > 0.5 {
      scrollView.contentInsets = NSEdgeInsets(top: halfHeight, left: 0, bottom: halfHeight, right: 0)
      needsRealign = true
    }

    if width > 0, abs(width - lastLayoutWidth) > 0.5 {
      lastLayoutWidth = width
      rebuildRowHeights()
      tableView.reloadData()
      needsRealign = true
    }
    if height > 0, abs(height - lastLayoutHeight) > 0.5 {
      lastLayoutHeight = height
      needsRealign = true
    }
    if needsRealign, currentLine >= 0 {
      scrollToRow(currentLine, animated: false)
    }
  }

  override func viewDidAppear() {
    super.viewDidAppear()
    startSyncTimerIfNeeded()
  }

  override func viewDidDisappear() {
    super.viewDidDisappear()
    stopSyncTimer()
  }

  func setPaneVisible(_ visible: Bool) {
    isPaneVisible = visible
    if visible {
      startSyncTimerIfNeeded()
      updateActiveLine(force: true)
    } else {
      stopSyncTimer()
    }
  }

  private func startSyncTimerIfNeeded() {
    guard isPaneVisible, syncTimer == nil, view.window != nil else { return }
    guard scrollTargetY != nil else { return }
    let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) {
      [weak self] _ in
      MainActor.assumeIsolated { self?.syncTick() }
    }
    RunLoop.main.add(timer, forMode: .common)
    syncTimer = timer
  }

  private func stopSyncTimer() {
    syncTimer?.invalidate()
    syncTimer = nil
  }

  deinit {
    syncTimer?.invalidate()
    NotificationCenter.default.removeObserver(self)
  }

  // MARK: - User scroll suppression

  @objc
  private func userWillScroll() {
    suppressAutoScrollUntil = Date().addingTimeInterval(Self.autoScrollSuppressionInterval)
    needsRealignAfterUserScroll = true
    scrollTargetY = nil
    scrollVelocity = 0
  }

  @objc
  private func userDidEndScroll() {
    suppressAutoScrollUntil = Date().addingTimeInterval(Self.autoScrollSuppressionInterval)
  }

  private var isAutoScrollAllowed: Bool {
    guard let until = suppressAutoScrollUntil else { return true }
    return Date() >= until
  }

  // MARK: - Lyrics loading

  private func loadLyrics(force: Bool = false) {
    guard let song = player.currentlyPlaying?.asSong else {
      loadGeneration &+= 1
      loadedSongID = nil
      lyrics = nil
      syllableCache = []
      cachedRowHeights = []
      renderStatus(L10n.tr("Play a song to see the lyrics here."))
      return
    }
    let songID = song.id
    guard force || loadedSongID != songID else { return }
    loadGeneration &+= 1
    let generation = loadGeneration
    seekHoldUntil = 0
    scrollTargetY = nil
    scrollVelocity = 0
    loadedSongID = songID
    lyrics = nil
    currentLine = -1
    syllableCache = []
    cachedRowHeights = []
    isInitialScroll = true
    suppressAutoScrollUntil = nil
    needsRealignAfterUserScroll = false
    renderStatus("")

    guard let account = song.account, let lyricsRelFilePath = song.lyricsRelFilePath else {
      requestOnlineLyrics(for: song)
      return
    }
    Task { @MainActor [weak self] in
      guard let self else { return }
      let lyricsList = try? await FmusicKit.shared.getMeta(account.info)
        .librarySyncer.parseLyrics(relFilePath: lyricsRelFilePath)
      guard self.loadGeneration == generation, self.loadedSongID == songID else { return }
      guard let structured = lyricsList?.getFirstSyncedLyricsOrUnsyncedAsDefault(),
            !structured.line.isEmpty
      else {
        self.requestOnlineLyrics(for: song)
        return
      }
      self.apply(lyrics: structured)
      if !structured.isWordTimed {
        self.requestOnlineWordTimedUpgrade(for: song)
      }
    }
  }

  private func requestOnlineWordTimedUpgrade(for song: Song) {
    guard OnlineLyricsService.shared.canMatchLyrics(for: song) else { return }
    Task { @MainActor in
      _ = await OnlineLyricsService.shared.matchLyrics(for: song)
    }
  }

  private func requestOnlineLyrics(for song: Song) {
    guard OnlineLyricsService.shared.canMatchLyrics(for: song) else {
      renderStatus(L10n.tr("No Lyrics"))
      return
    }
    let generation = loadGeneration
    renderStatus(L10n.tr("Searching online lyrics…"))
    Task { @MainActor [weak self] in
      let found = await OnlineLyricsService.shared.matchLyrics(for: song)
      guard let self, self.loadGeneration == generation, self.loadedSongID == song.id else { return }
      if !found, self.lyrics == nil {
        self.renderStatus(L10n.tr("No Lyrics"))
      }
    }
  }

  @objc
  private func onlineLyricsDidUpdate(_ notification: Notification) {
    guard let songID = notification.userInfo?["songID"] as? String,
          player.currentlyPlaying?.id == songID
    else { return }
    loadLyrics(force: true)
  }

  @objc
  private func lyricsOffsetChanged() {
    updateActiveLine(force: true)
  }

  @objc
  private func appearanceChanged() {
    tableView.reloadData()
    updateActiveLine(force: true)
  }

  @objc
  private func themeColorChanged() {
    tableView.reloadData()
  }

  // MARK: - Layout metrics

  private static func effectiveSideInset(for containerWidth: CGFloat) -> CGFloat {
    max(sideInset, (containerWidth - maxTextColumnWidth) / 2)
  }

  private func textColumnWidth() -> CGFloat {
    let containerWidth = max(scrollView.contentView.bounds.width, tableView.bounds.width)
    return max(80, containerWidth - 2 * Self.effectiveSideInset(for: containerWidth))
  }

  private func rebuildRowHeights() {
    guard let lyrics else {
      cachedRowHeights = []
      return
    }
    let width = textColumnWidth()
    let activeFont = NSFont.systemFont(ofSize: Self.activeFontSize, weight: .bold)
    let translationFont = NSFont.systemFont(ofSize: Self.translationFontSize, weight: .regular)
    let lineParagraph = LyricsPresentation.paragraphStyle(lineSpacing: 6)
    let translationParagraph = LyricsPresentation.paragraphStyle(lineSpacing: 3)

    cachedRowHeights = lyrics.line.map { line in
      let text = line.value.isEmpty ? " " : line.value
      let mainLayout = LyricsTextLayout(
        text: NSAttributedString(
          string: text,
          attributes: [.font: activeFont, .paragraphStyle: lineParagraph]
        ),
        width: width,
        maximumNumberOfLines: 6,
        lineBreakMode: .byWordWrapping
      )
      var total = rowSpacing + max(ceil(mainLayout.height), ceil(Self.activeFontSize * 1.3))
      let translation = line.translation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if !translation.isEmpty {
        let transLayout = LyricsTextLayout(
          text: NSAttributedString(
            string: translation,
            attributes: [.font: translationFont, .paragraphStyle: translationParagraph]
          ),
          width: width,
          maximumNumberOfLines: 6,
          lineBreakMode: .byWordWrapping
        )
        total += Self.translationSpacing + ceil(transLayout.height)
      }
      return max(44, ceil(total))
    }
  }

  // MARK: - Rendering

  private func apply(lyrics structuredLyrics: StructuredLyrics) {
    lyrics = structuredLyrics
    timeline = LyricTimeline(structuredLyrics)
    let durations = LyricsTimingMap.estimatedDurations(for: structuredLyrics.line)
    syllableCache = structuredLyrics.line.indices.map { index in
      LyricsTimingMap.syllables(
        for: structuredLyrics.line[index],
        estimatedDuration: durations.object(at: index) ?? 0
      )
    }
    statusLabel.isHidden = true
    currentLine = -1
    isInitialScroll = true
    suppressAutoScrollUntil = nil
    needsRealignAfterUserScroll = false
    rebuildRowHeights()
    tableView.reloadData()
    updateActiveLine(force: true)
  }

  private func renderStatus(_ text: String) {
    statusLabel.stringValue = text
    statusLabel.isHidden = text.isEmpty
    lyrics = nil
    syllableCache = []
    cachedRowHeights = []
    currentLine = -1
    tableView.reloadData()
  }

  @objc
  private func syncTick() {
    guard isPaneVisible, view.window != nil else {
      stopSyncTimer()
      return
    }
    stepScrollSpring()
    if scrollTargetY == nil { stopSyncTimer() }
  }

  private func updateActiveLine(force: Bool, elapsed: Double? = nil) {
    guard let timeline, let lyrics, lyrics.synced else { return }
    let time = elapsed ?? player.elapsedTime
    if !force, CACurrentMediaTime() < seekHoldUntil,
       abs(time - seekTarget) > 0.1 { return }
    seekHoldUntil = 0
    let offset = storage.settings.user.lyricsOffsetMs + TrackLyricTiming.correction(player.currentlyPlaying)
    let index = timeline.line(at: time, userOffsetMs: offset)
    let previous = currentLine
    let isFirst = isInitialScroll
    isInitialScroll = false

    if index != previous {
      currentLine = index
      refreshVisibleRows(animated: !isFirst)
      if index < 0, previous >= 0, isAutoScrollAllowed {
        scrollToRow(0, animated: false)
      } else if index >= 0, isAutoScrollAllowed {
        let isRealigning = needsRealignAfterUserScroll
        needsRealignAfterUserScroll = false
        let soft = isRealigning || (previous >= 0 && abs(index - previous) > 1)
        scrollToRow(
          index,
          animated: storage.settings.user.isLyricsSmoothScrolling && !isFirst,
          soft: soft
        )
      }
    } else if index >= 0 {
      if isAutoScrollAllowed, needsRealignAfterUserScroll {
        needsRealignAfterUserScroll = false
        scrollToRow(
          index,
          animated: storage.settings.user.isLyricsSmoothScrolling,
          soft: true
        )
      }
      refreshActiveFill(at: LyricsPresentation.playbackTime(
        elapsed: time, lyricsOffsetMs: lyrics.offset, userOffsetMs: offset
      ))
    }
  }

  private func refreshActiveFill(at time: Double) {
    guard let lyrics,
          lyrics.line.indices.contains(currentLine),
          let cell = tableView.view(
            atColumn: 0,
            row: currentLine,
            makeIfNecessary: false
          ) as? LyricsSidebarCellView
    else { return }
    cell.updateFill(
      syllables: syllableCache.indices.contains(currentLine)
        ? syllableCache[currentLine]
        : [],
      time: time
    )
  }

  private func refreshVisibleRows(animated: Bool) {
    guard let lyrics else { return }
    let visible = tableView.rows(in: scrollView.contentView.bounds)
    guard visible.length > 0 else { return }
    let range = max(0, visible.location) ..< min(lyrics.line.count, visible.location + visible.length)
    for row in range {
      reconfigureRow(row, animated: animated)
    }
  }

  private var isDarkAppearance: Bool {
    if usesTransparentBackground { return true }
    let appearance = view.window?.effectiveAppearance ?? NSApp.effectiveAppearance
    return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
  }

  private func reconfigureRow(_ row: Int, animated: Bool = false) {
    guard let lyrics,
          lyrics.line.indices.contains(row),
          let cell = tableView.view(
            atColumn: 0,
            row: row,
            makeIfNecessary: false
          ) as? LyricsSidebarCellView
    else { return }
    let containerWidth = max(scrollView.contentView.bounds.width, tableView.bounds.width)
    let inset = Self.effectiveSideInset(for: containerWidth)
    cell.configure(
      line: lyrics.line[row],
      isActive: row == currentLine,
      isDark: isDarkAppearance,
      syllables: syllableCache.indices.contains(row) ? syllableCache[row] : [],
      time: playbackLyricsTime(),
      inset: inset,
      contentWidth: max(80, containerWidth - 2 * inset),
      animated: animated
    )
  }

  private func playbackLyricsTime() -> TimeInterval {
    guard let lyrics else { return player.elapsedTime }
    return LyricsPresentation.playbackTime(
      elapsed: player.elapsedTime,
      lyricsOffsetMs: lyrics.offset,
      userOffsetMs: storage.settings.user.lyricsOffsetMs + TrackLyricTiming.correction(player.currentlyPlaying)
    )
  }

  // MARK: - Spring scrolling (same constants as Catalyst LyricsView)

  private var scrollTargetY: CGFloat?
  private var scrollVelocity: CGFloat = 0
  private var scrollSpringIsSoft = false
  private var lastSpringTimestamp = CACurrentMediaTime()

  private func scrollTarget(for row: Int) -> CGFloat {
    let rowRect = tableView.rect(ofRow: row)
    let visible = scrollView.contentView.bounds.height
    let lower = -scrollView.contentInsets.top
    let upper = max(
      lower,
      tableView.bounds.height - visible + scrollView.contentInsets.bottom
    )
    let target = rowRect.midY - visible / 2
    return min(max(target, lower), upper)
  }

  private func scrollToRow(_ row: Int, animated: Bool, soft: Bool = false) {
    guard let lyrics, lyrics.line.indices.contains(row) else { return }
    let target = scrollTarget(for: row)
    let clip = scrollView.contentView
    guard animated,
          view.window != nil,
          !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
          abs(target - clip.bounds.origin.y) > 1.6
    else {
      scrollTargetY = nil
      scrollVelocity = 0
      clip.scroll(to: NSPoint(x: 0, y: target))
      scrollView.reflectScrolledClipView(clip)
      return
    }
    scrollTargetY = target
    scrollSpringIsSoft = soft
    lastSpringTimestamp = CACurrentMediaTime()
    startSyncTimerIfNeeded()
  }

  private func stepScrollSpring() {
    guard let target = scrollTargetY else { return }
    let now = CACurrentMediaTime()
    let deltaTime = now - lastSpringTimestamp
    lastSpringTimestamp = now
    guard deltaTime > 0, deltaTime <= 0.1 else { return }

    let clip = scrollView.contentView
    let current = clip.bounds.origin.y
    if abs(target - current) <= 1.6, abs(scrollVelocity) < 40 {
      scrollTargetY = nil
      scrollVelocity = 0
      clip.scroll(to: NSPoint(x: 0, y: target))
      scrollView.reflectScrolledClipView(clip)
      return
    }
    // Normal line changes settle without overshoot; seeks / post-scroll realigns use the softer spring.
    let stiffness: CGFloat = scrollSpringIsSoft ? 90 : 190
    let damping: CGFloat = scrollSpringIsSoft ? 15 : 1.05 * 2 * sqrt(stiffness)
    let displacement = current - target
    scrollVelocity += (-stiffness * displacement - damping * scrollVelocity) *
      CGFloat(deltaTime)
    var newY = current + scrollVelocity * CGFloat(deltaTime)
    let lower = -scrollView.contentInsets.top
    let upper = max(
      lower,
      tableView.bounds.height - clip.bounds.height + scrollView.contentInsets.bottom
    )
    newY = min(max(newY, lower), upper)
    if abs(target - newY) < 0.35, abs(scrollVelocity) < 4 {
      scrollTargetY = nil
      scrollVelocity = 0
      newY = target
    }
    clip.scroll(to: NSPoint(x: 0, y: newY))
    scrollView.reflectScrolledClipView(clip)
  }

  @objc
  private func rowClicked() {
    let row = tableView.clickedRow
    guard row >= 0,
          let lyrics,
          lyrics.line.indices.contains(row),
          let start = lyrics.line[row].start
    else { return }
    let offsetSeconds = (
      Double(lyrics.offset) + Double(storage.settings.user.lyricsOffsetMs + TrackLyricTiming.correction(player.currentlyPlaying))
    ) / 1000.0
    let targetSecond = max(0, Double(start) / 1000.0 - offsetSeconds)
    suppressAutoScrollUntil = nil
    needsRealignAfterUserScroll = false
    seekHoldUntil = CACurrentMediaTime() + 0.45
    seekTarget = targetSecond
    currentLine = row
    refreshVisibleRows(animated: true)
    scrollToRow(row, animated: true, soft: true)
    player.seek(toSecond: targetSecond)
  }

  // MARK: - NSTableViewDataSource

  func numberOfRows(in tableView: NSTableView) -> Int {
    lyrics?.line.count ?? 0
  }

  // MARK: - NSTableViewDelegate

  func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
    if cachedRowHeights.indices.contains(row) {
      return cachedRowHeights[row]
    }
    return 44
  }

  func tableView(
    _ tableView: NSTableView,
    viewFor tableColumn: NSTableColumn?,
    row: Int
  )
    -> NSView? {
    guard let lyrics, lyrics.line.indices.contains(row) else { return nil }
    let cell = tableView.makeView(withIdentifier: cellIdentifier, owner: self) as?
      LyricsSidebarCellView ?? LyricsSidebarCellView()
    cell.identifier = cellIdentifier
    cell.forcesDarkRaster = usesTransparentBackground

    let isActive = row == currentLine
    let syllables = syllableCache.indices.contains(row) ? syllableCache[row] : []
    let containerWidth = max(scrollView.contentView.bounds.width, tableView.bounds.width)
    let inset = Self.effectiveSideInset(for: containerWidth)
    cell.configure(
      line: lyrics.line[row],
      isActive: isActive,
      isDark: isDarkAppearance,
      syllables: syllables,
      time: playbackLyricsTime(),
      inset: inset,
      contentWidth: max(80, containerWidth - 2 * inset)
    )
    return cell
  }

  // MARK: - MusicPlayable

  func didStartPlayingFromBeginning() {}

  func didStartPlaying() {
    loadLyrics()
    updateActiveLine(force: true)
    startSyncTimerIfNeeded()
  }

  func didPause() {
    if scrollTargetY == nil {
      stopSyncTimer()
    }
  }

  func didStopPlaying() {
    stopSyncTimer()
    loadLyrics(force: true)
  }

  func didElapsedTimeChange() {}
  func didLyricsTimeChange(time: CMTime) {
    guard isPaneVisible, view.window?.isMiniaturized == false, lyrics != nil else { return }
    updateActiveLine(force: false, elapsed: time.seconds)
  }

  func didPlaylistChange() {
    loadLyrics()
  }

  func didArtworkChange() {}

  func didNowPlayingInfoChange() {
    loadLyrics()
  }

  func didShuffleChange() {}
  func didRepeatChange() {}
  func didPlaybackRateChange() {}
}
