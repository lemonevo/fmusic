//
//  LyricsPaneView.swift
//  fmusic-macOS
//
//  Reusable lyrics pane for the queue and now playing pages. Loads the current
//  song's lyrics the same way `LyricsOverlayController` does, tracks the current
//  line with `LyricsLineTracker` and highlights it in a read-only text view.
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

/// Small self-contained lyrics panel: follows the player's current song, shows the
/// full lyric text and highlights the line that is playing right now.
@MainActor
final class LyricsPaneView: NSView {
  private let scrollView = NSScrollView()
  private let textView = NSTextView()

  private var lyrics: StructuredLyrics?
  private var renderedSongID: String?
  private var loadedSongID: String?
  private var lastRenderedLine = -2
  private var lineLocations: [Int] = []
  private var renderedStatus: String?
  private var hasRegisteredObservers = false

  private var timeline: LyricTimeline?
  private var generation = 0

  private var player: PlayerFacade { FmusicKit.shared.player }

  // MARK: - Init

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    configure()
  }

  required init?(coder: NSCoder) {
    nil
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  private func configure() {
    wantsLayer = true

    textView.isEditable = false
    textView.isSelectable = false
    textView.drawsBackground = false
    textView.textContainerInset = NSSize(width: 6, height: 8)
    textView.minSize = NSSize(width: 0, height: 0)
    textView.maxSize = NSSize(
      width: CGFloat.greatestFiniteMagnitude,
      height: CGFloat.greatestFiniteMagnitude
    )
    textView.isVerticallyResizable = true
    textView.isHorizontallyResizable = false
    textView.autoresizingMask = [.width]
    textView.textContainer?.containerSize = NSSize(
      width: 0,
      height: CGFloat.greatestFiniteMagnitude
    )
    textView.textContainer?.widthTracksTextView = true

    scrollView.documentView = textView
    scrollView.hasVerticalScroller = true
    scrollView.drawsBackground = false
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(scrollView)
    NSLayoutConstraint.activate([
      scrollView.topAnchor.constraint(equalTo: topAnchor),
      scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])

    renderStatus(L10n.tr("Play a song to see the lyrics here."))
  }

  // MARK: - Lifecycle

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil {
      registerObserversIfNeeded()
      refreshSongIfNeeded()
      renderCurrentLine(force: true)
    }
  }

  private func registerObserversIfNeeded() {
    guard !hasRegisteredObservers else { return }
    hasRegisteredObservers = true
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(libraryChanged),
      name: .librarySongsSynced,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(libraryChanged),
      name: .accountActiveChanged,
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
      selector: #selector(onlineLyricsDidUpdate(_:)),
      name: .onlineLyricsDidUpdate,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(themeColorChanged),
      name: .macThemeColorChanged,
      object: nil
    )
  }

  func syncPlayback(at time: Double? = nil) {
    guard window != nil else { return }
    if time == nil { refreshSongIfNeeded() }
    renderCurrentLine(force: false, elapsed: time)
  }

  // MARK: - Notifications

  @objc
  private func libraryChanged() {
    // Lyrics files may have been written by the sync; reload the current song.
    loadedSongID = nil
    lyrics = nil
    refreshSongIfNeeded()
    renderCurrentLine(force: true)
  }

  @objc
  private func lyricsOffsetChanged() {
    renderCurrentLine(force: true)
  }

  @objc
  private func themeColorChanged() {
    renderCurrentLine(force: true)
  }

  @objc
  private func onlineLyricsDidUpdate(_ notification: Notification) {
    guard let songID = notification.userInfo?["songID"] as? String,
          player.currentlyPlaying?.id == songID
    else { return }
    loadedSongID = nil
    lyrics = nil
    refreshSongIfNeeded()
    renderCurrentLine(force: true)
  }

  // MARK: - Lyrics loading

  private func refreshSongIfNeeded() {
    guard let playable = player.currentlyPlaying, let song = playable.asSong else {
      loadedSongID = nil
      lyrics = nil
      renderedSongID = nil
      lastRenderedLine = -2
      renderStatus(L10n.tr("Play a song to see the lyrics here."))
      return
    }

    let songID = song.id
    guard loadedSongID != songID else { return }
    generation &+= 1
    let request = generation
    loadedSongID = songID
    lyrics = nil
    renderedSongID = nil
    lastRenderedLine = -2

    guard let account = song.account,
          let lyricsRelFilePath = song.lyricsRelFilePath
    else {
      renderStatus(L10n.tr("No Lyrics"))
      requestOnlineLyricsIfPossible(for: song)
      return
    }

    renderStatus(L10n.tr("Loading lyrics…"))
    Task { @MainActor [weak self] in
      guard let self else { return }
      guard let lyricsList = try? await FmusicKit.shared.getMeta(account.info)
        .librarySyncer.parseLyrics(relFilePath: lyricsRelFilePath),
        self.generation == request, self.loadedSongID == songID
      else { return }
      guard let structuredLyrics = lyricsList.getFirstSyncedLyricsOrUnsyncedAsDefault()
      else {
        self.renderStatus(L10n.tr("No Lyrics"))
        return
      }
      self.timeline = LyricTimeline(structuredLyrics)
      self.lyrics = structuredLyrics
      self.renderLyrics()
      if !structuredLyrics.isWordTimed {
        self.requestOnlineLyricsIfPossible(for: song)
      }
    }
  }

  private func requestOnlineLyricsIfPossible(for song: Song) {
    guard OnlineLyricsService.shared.canMatchLyrics(for: song) else { return }
    Task { @MainActor in
      _ = await OnlineLyricsService.shared.matchLyrics(for: song)
    }
  }

  // MARK: - Rendering

  private func renderStatus(_ text: String) {
    guard renderedStatus != text || textView.string != text else { return }
    renderedStatus = text
    let attributed = NSAttributedString(string: text, attributes: [
      .font: NSFont.systemFont(ofSize: 13),
      .foregroundColor: NSColor.secondaryLabelColor,
    ])
    textView.textStorage?.setAttributedString(attributed)
    renderedSongID = nil
    lastRenderedLine = -2
    lineLocations = []
  }

  private func renderLyrics(elapsed: Double? = nil) {
    guard let lyrics, !lyrics.line.isEmpty else {
      renderStatus(L10n.tr("No Lyrics"))
      return
    }

    let currentIndex = currentSyncedLineIndex(elapsed)
    let output = NSMutableAttributedString()
    lineLocations = []

    // Catalyst `LyricTableCell` sizes: 24 pt inactive, 29 pt bold active, 17 pt translation.
    let normalFont = NSFont.systemFont(ofSize: 24, weight: .semibold)
    let currentFont = NSFont.systemFont(ofSize: 29, weight: .bold)
    let translationFont = NSFont.systemFont(ofSize: 17)

    let paragraph = LyricsPresentation.paragraphStyle(lineSpacing: 34)

    for (index, line) in lyrics.line.enumerated() {
      lineLocations.append(output.length)
      let isCurrent = index == currentIndex
      let text = line.value.isEmpty ? " " : line.value
      let attributes: [NSAttributedString.Key: Any] = [
        .font: isCurrent ? currentFont : normalFont,
        .foregroundColor: isCurrent
          ? NSColor.white
          : NSColor.white.withAlphaComponent(0.72),
        .paragraphStyle: paragraph,
      ]
      output.append(NSAttributedString(string: text + "\n", attributes: attributes))

      if let translation = line.translation, !translation.isEmpty {
        output.append(NSAttributedString(
          string: translation + "\n",
          attributes: [
            .font: translationFont,
            .foregroundColor: NSColor.white.withAlphaComponent(0.45),
            .paragraphStyle: paragraph,
          ]
        ))
      }
    }

    textView.textStorage?.setAttributedString(output)
    renderedStatus = nil
    renderedSongID = player.currentlyPlaying?.id
    lastRenderedLine = currentIndex
    scrollToLine(max(0, currentIndex))
  }

  private func renderCurrentLine(force: Bool, elapsed: Double? = nil) {
    guard let lyrics, !lyrics.line.isEmpty else { return }
    let currentIndex = currentSyncedLineIndex(elapsed)
    guard !force, renderedSongID == loadedSongID, lineLocations.count == lyrics.line.count,
          let text = textView.textStorage else {
      renderLyrics(elapsed: elapsed)
      return
    }
    guard currentIndex != lastRenderedLine else { return }
    // Keep translations and paragraph layout intact when the highlight moves.
    text.beginEditing()
    for row in [lastRenderedLine, currentIndex] where lyrics.line.indices.contains(row) {
      let active = row == currentIndex
      let length = max(1, lyrics.line[row].value.utf16.count) + 1
      let range = NSRange(location: lineLocations[row], length: length)
      text.addAttributes([
        .font: NSFont.systemFont(ofSize: active ? 29 : 24, weight: active ? .bold : .semibold),
        .foregroundColor: NSColor.white.withAlphaComponent(active ? 1 : 0.72),
      ], range: range)
    }
    text.endEditing()
    lastRenderedLine = currentIndex
    scrollToLine(max(0, currentIndex))
  }

  private func currentSyncedLineIndex(_ elapsed: Double?) -> Int {
    timeline?.line(
      at: elapsed ?? player.elapsedTime,
      userOffsetMs: FmusicKit.shared.storage.settings.user.lyricsOffsetMs + TrackLyricTiming.correction(player.currentlyPlaying)
    ) ?? -1
  }

  private func scrollToLine(_ lineIndex: Int) {
    guard lineIndex >= 0, lineIndex < lineLocations.count else { return }
    let location = lineLocations[lineIndex]
    guard let string = textView.textStorage?.string, location < string.utf16.count else { return }
    let range = NSRange(location: location, length: 1)
    guard let layoutManager = textView.layoutManager,
          let container = textView.textContainer,
          let clipView = textView.enclosingScrollView?.contentView
    else {
      textView.scrollRangeToVisible(range)
      return
    }
    let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
    var lineRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: container)
    lineRect.origin.x += textView.textContainerInset.width
    lineRect.origin.y += textView.textContainerInset.height
    let centerY = lineRect.midY + textView.frame.origin.y
    let target = max(0, centerY - clipView.bounds.height / 2)
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.38
      context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      clipView.animator().setBoundsOrigin(NSPoint(x: 0, y: target))
    } completionHandler: { [weak self, weak clipView] in
      Task { @MainActor in
        guard let self, let clipView, let scroll = self.textView.enclosingScrollView,
              scroll.contentView === clipView else { return }
        scroll.reflectScrolledClipView(clipView)
      }
    }
  }
}
