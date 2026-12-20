//
//  NowPlayingViewController.swift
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

@MainActor
final class NowPlayingViewController: NSViewController, MusicPlayable {
  /// Called when the user taps the chevron (full-window overlay mode).
  var onClose: (() -> Void)?

  private let backgroundView = PlayerBlurredArtworkBackground()

  private var closePill: NSView?
  private let closeButton = GlassPillButton()
  private var volumePill: NSView?
  private let volumeIcon = NSImageView()
  private let volumeSlider = NSSlider()

  private let artworkView = LibraryCoverView()
  private let songTitleLabel = NSTextField(labelWithString: L10n.tr("No music playing"))
  private let albumLabel = NSTextField(labelWithString: "")
  private let artistLabel = NSTextField(labelWithString: "")
  private let favoriteButton = NSButton()
  private let optionsButton = NSButton()

  private let progressSlider = NSSlider()
  private let elapsedLabel = NSTextField(labelWithString: "0:00")
  private let remainingLabel = NSTextField(labelWithString: "-0:00")

  private let shuffleButton = NSButton()
  private let previousButton = NSButton()
  private let playPauseButton = NSButton()
  private let nextButton = NSButton()
  private let repeatButton = NSButton()

  private var morePill: NSView?
  private let moreButton = GlassPillButton()
  private let modeTogglePill = NowPlayingModeTogglePill()

  private let lyricsController: LyricsSidebarViewController = {
    let controller = LyricsSidebarViewController()
    controller.usesTransparentBackground = true
    controller.compactRows = true
    return controller
  }()
  private let inlineQueueView = NowPlayingQueuePaneView()
  private var isShowingQueue = false

  private var artworkWidthConstraint: NSLayoutConstraint?
  private var artworkHeightConstraint: NSLayoutConstraint?

  private var clockToken: UUID?
  private var isUpdatingProgress = false

  private var player: PlayerFacade { FmusicKit.shared.player }
  private let entityActions = PlayerEntityActions()
  private var storage: PersistentStorage { FmusicKit.shared.storage }

  // MARK: - Layout constants (scaled from the Catalyst large player)

  private let sideMargin: CGFloat = 92
  private let artworkSide: CGFloat = 350
  private let lyricsGap: CGFloat = 170
  /// Space the artwork column occupies below the cover (metadata, progress, transport)
  /// plus the bottom utility cluster. The cover is capped by the window height so the
  /// page fits a resized window instead of overflowing (the design height is 768).
  private let artworkBottomChrome: CGFloat = 296
  private let artworkMinimumSide: CGFloat = 110

  // MARK: - Lifecycle

  override func loadView() {
    let root = NSView()
    root.wantsLayer = true
    root.layer?.backgroundColor = NSColor.black.cgColor
    root.appearance = NSAppearance(named: .darkAqua)
    self.view = root

    backgroundView.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(backgroundView)

    buildChrome(in: root)
    buildArtworkColumn(in: root)
    buildLyricsColumn(in: root)
    buildBottomCluster(in: root)

    NSLayoutConstraint.activate([
      backgroundView.topAnchor.constraint(equalTo: root.topAnchor),
      backgroundView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      backgroundView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      backgroundView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
    ])
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    player.addNotifier(notifier: self)
    refreshAll()
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(themeColorChanged),
      name: .macThemeColorChanged,
      object: nil
    )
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
    if clockToken == nil {
      clockToken = PlaybackClock.shared.subscribe { [weak self] in
        self?.timerTick()
      }
    }
  }

  override func viewDidAppear() {
    super.viewDidAppear()
    lyricsController.setPaneVisible(!isShowingQueue)
    if isShowingQueue {
      inlineQueueView.reload()
    }
  }

  override func viewDidDisappear() {
    super.viewDidDisappear()
    lyricsController.setPaneVisible(false)
    PlaybackClock.shared.unsubscribe(clockToken)
    clockToken = nil
  }

  override func viewDidLayout() {
    super.viewDidLayout()
    // The page was designed for the fixed 1024×768 overlay; now that it fills the
    // resizable main window the cover shrinks first so the transport row stays visible.
    let available = view.bounds.height - 122 - artworkBottomChrome
    let side = min(artworkSide, max(artworkMinimumSide, available))
    if artworkWidthConstraint?.constant != side {
      artworkWidthConstraint?.constant = side
      artworkHeightConstraint?.constant = side
    }
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  // MARK: - Build

  private func makeGlassPill(cornerRadius: CGFloat = 17) -> (pill: NSView, content: NSView) {
    let pill = LiquidGlassCapsuleView(cornerRadius: cornerRadius)
    pill.translatesAutoresizingMaskIntoConstraints = false
    return (pill, pill.contentContainer)
  }

  private func buildChrome(in root: NSView) {
    let pillHeight: CGFloat = 34
    let pillRadius: CGFloat = pillHeight / 2

    let (closeGlass, closeContent) = makeGlassPill(cornerRadius: pillRadius)
    closePill = closeGlass
    configurePillButton(closeButton, symbol: "xmark", action: #selector(closePressed), size: 14, weight: .medium)
    closeContent.addSubview(closeButton)

    let (volumeGlass, volumeContent) = makeGlassPill(cornerRadius: pillRadius)
    volumePill = volumeGlass

    volumeIcon.image = NSImage(
      systemSymbolName: "speaker.wave.2.fill",
      accessibilityDescription: nil
    )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
    volumeIcon.contentTintColor = .white
    volumeIcon.translatesAutoresizingMaskIntoConstraints = false

    volumeSlider.minValue = 0
    volumeSlider.maxValue = 1
    volumeSlider.doubleValue = Double(player.volume)
    volumeSlider.controlSize = .large
    volumeSlider.isContinuous = true
    volumeSlider.target = self
    volumeSlider.action = #selector(volumeChanged)
    volumeSlider.translatesAutoresizingMaskIntoConstraints = false

    volumeContent.addSubview(volumeSlider)
    volumeContent.addSubview(volumeIcon)

    root.addSubview(closeGlass)
    root.addSubview(volumeGlass)

    NSLayoutConstraint.activate([
      // Clean gap beside the traffic lights, vertically centered with them and the volume pill.
      closeGlass.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 92),
      closeGlass.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
      closeGlass.widthAnchor.constraint(equalToConstant: 42),
      closeGlass.heightAnchor.constraint(equalToConstant: pillHeight),
      closeButton.topAnchor.constraint(equalTo: closeContent.topAnchor),
      closeButton.bottomAnchor.constraint(equalTo: closeContent.bottomAnchor),
      closeButton.leadingAnchor.constraint(equalTo: closeContent.leadingAnchor),
      closeButton.trailingAnchor.constraint(equalTo: closeContent.trailingAnchor),

      volumeGlass.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
      volumeGlass.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
      volumeGlass.widthAnchor.constraint(equalToConstant: 204),
      volumeGlass.heightAnchor.constraint(equalToConstant: pillHeight),

      volumeSlider.leadingAnchor.constraint(equalTo: volumeContent.leadingAnchor, constant: 14),
      volumeSlider.trailingAnchor.constraint(equalTo: volumeIcon.leadingAnchor, constant: -10),
      volumeSlider.centerYAnchor.constraint(equalTo: volumeContent.centerYAnchor),
      volumeSlider.heightAnchor.constraint(equalToConstant: 22),

      volumeIcon.trailingAnchor.constraint(equalTo: volumeContent.trailingAnchor, constant: -14),
      volumeIcon.centerYAnchor.constraint(equalTo: volumeContent.centerYAnchor),
    ])
  }

  private func buildArtworkColumn(in root: NSView) {
    artworkView.imageScaling = .scaleProportionallyUpOrDown
    artworkView.wantsLayer = true
    artworkView.layer?.cornerRadius = 10
    artworkView.layer?.masksToBounds = true
    artworkView.layer?.shadowColor = NSColor.black.cgColor
    artworkView.layer?.shadowOpacity = 0.35
    artworkView.layer?.shadowRadius = 30
    artworkView.layer?.shadowOffset = CGSize(width: 0, height: -12)
    artworkView.translatesAutoresizingMaskIntoConstraints = false

    songTitleLabel.font = .systemFont(ofSize: 22, weight: .bold)
    songTitleLabel.textColor = .white
    songTitleLabel.lineBreakMode = .byTruncatingTail
    albumLabel.font = .systemFont(ofSize: 15)
    albumLabel.textColor = NSColor.white.withAlphaComponent(0.85)
    albumLabel.lineBreakMode = .byTruncatingTail
    artistLabel.font = .systemFont(ofSize: 13)
    artistLabel.textColor = NSColor.white.withAlphaComponent(0.55)
    artistLabel.lineBreakMode = .byTruncatingTail
    for label in [songTitleLabel, albumLabel, artistLabel] {
      label.translatesAutoresizingMaskIntoConstraints = false
    }

    configureGlyphButton(favoriteButton, symbol: "heart", action: #selector(toggleFavorite))
    configureGlyphButton(optionsButton, symbol: "ellipsis", action: #selector(showEntityMenu))


    progressSlider.minValue = 0
    progressSlider.maxValue = 1
    progressSlider.isContinuous = false
    progressSlider.controlSize = .large
    progressSlider.target = self
    progressSlider.action = #selector(seek)
    progressSlider.translatesAutoresizingMaskIntoConstraints = false
    for label in [elapsedLabel, remainingLabel] {
      label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
      label.textColor = NSColor.white.withAlphaComponent(0.65)
      label.lineBreakMode = .byClipping
      label.maximumNumberOfLines = 1
      label.setContentCompressionResistancePriority(.required, for: .horizontal)
      label.translatesAutoresizingMaskIntoConstraints = false
    }
    remainingLabel.alignment = .right

    configureRound(shuffleButton, symbol: "shuffle", action: #selector(toggleShuffle), size: 16)
    configureRound(previousButton, symbol: "backward.fill", action: #selector(playPrevious), size: 22)
    configureRound(playPauseButton, symbol: "play.fill", action: #selector(togglePlayPause), size: 26)
    configureRound(nextButton, symbol: "forward.fill", action: #selector(playNext), size: 22)
    configureRound(repeatButton, symbol: "repeat", action: #selector(cycleRepeat), size: 16)

    for item in [
      artworkView, songTitleLabel, albumLabel, artistLabel,
      favoriteButton, optionsButton, progressSlider, elapsedLabel, remainingLabel,
      shuffleButton, previousButton, playPauseButton, nextButton, repeatButton,
    ] {
      root.addSubview(item)
    }

    let artworkWidth = artworkView.widthAnchor.constraint(equalToConstant: artworkSide)
    let artworkHeight = artworkView.heightAnchor.constraint(equalToConstant: artworkSide)
    artworkWidthConstraint = artworkWidth
    artworkHeightConstraint = artworkHeight

    NSLayoutConstraint.activate([
      artworkView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: sideMargin),
      artworkView.topAnchor.constraint(equalTo: root.topAnchor, constant: 122),
      artworkWidth,
      artworkHeight,

      songTitleLabel.leadingAnchor.constraint(equalTo: artworkView.leadingAnchor),
      songTitleLabel.topAnchor.constraint(equalTo: artworkView.bottomAnchor, constant: 26),

      albumLabel.leadingAnchor.constraint(equalTo: artworkView.leadingAnchor),
      albumLabel.topAnchor.constraint(equalTo: songTitleLabel.bottomAnchor, constant: 6),

      artistLabel.leadingAnchor.constraint(equalTo: artworkView.leadingAnchor),
      artistLabel.topAnchor.constraint(equalTo: albumLabel.bottomAnchor, constant: 3),

      // Both buttons on one horizontal line, right-aligned with the info block.
      optionsButton.trailingAnchor.constraint(equalTo: artworkView.trailingAnchor, constant: 40),
      optionsButton.centerYAnchor.constraint(equalTo: songTitleLabel.centerYAnchor),
      optionsButton.widthAnchor.constraint(equalToConstant: 36),
      optionsButton.heightAnchor.constraint(equalToConstant: 36),
      favoriteButton.trailingAnchor.constraint(equalTo: optionsButton.leadingAnchor, constant: -10),
      favoriteButton.centerYAnchor.constraint(equalTo: optionsButton.centerYAnchor),
      favoriteButton.widthAnchor.constraint(equalToConstant: 36),
      favoriteButton.heightAnchor.constraint(equalToConstant: 36),


      progressSlider.leadingAnchor.constraint(equalTo: artworkView.leadingAnchor),
      progressSlider.trailingAnchor.constraint(equalTo: artworkView.trailingAnchor, constant: 40),
      progressSlider.topAnchor.constraint(equalTo: artistLabel.bottomAnchor, constant: 40),

      elapsedLabel.leadingAnchor.constraint(equalTo: progressSlider.leadingAnchor),
      elapsedLabel.topAnchor.constraint(equalTo: progressSlider.bottomAnchor, constant: 6),
      elapsedLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),

      remainingLabel.trailingAnchor.constraint(equalTo: progressSlider.trailingAnchor),
      remainingLabel.centerYAnchor.constraint(equalTo: elapsedLabel.centerYAnchor),
      remainingLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
      remainingLabel.leadingAnchor.constraint(
        greaterThanOrEqualTo: elapsedLabel.trailingAnchor,
        constant: 12
      ),

      shuffleButton.leadingAnchor.constraint(equalTo: artworkView.leadingAnchor, constant: 20),
      shuffleButton.topAnchor.constraint(equalTo: elapsedLabel.bottomAnchor, constant: 24),
      repeatButton.leadingAnchor.constraint(equalTo: nextButton.trailingAnchor, constant: 42),
      repeatButton.centerYAnchor.constraint(equalTo: shuffleButton.centerYAnchor),

      previousButton.leadingAnchor.constraint(equalTo: shuffleButton.trailingAnchor, constant: 42),
      previousButton.centerYAnchor.constraint(equalTo: shuffleButton.centerYAnchor),
      playPauseButton.leadingAnchor.constraint(equalTo: previousButton.trailingAnchor, constant: 30),
      playPauseButton.centerYAnchor.constraint(equalTo: shuffleButton.centerYAnchor),
      nextButton.leadingAnchor.constraint(equalTo: playPauseButton.trailingAnchor, constant: 30),
      nextButton.centerYAnchor.constraint(equalTo: shuffleButton.centerYAnchor),
      repeatButton.trailingAnchor.constraint(
        lessThanOrEqualTo: progressSlider.trailingAnchor
      ),
    ])
  }

  private func buildLyricsColumn(in root: NSView) {
    addChild(lyricsController)
    let lyricsView = lyricsController.view
    lyricsView.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(lyricsView)

    inlineQueueView.translatesAutoresizingMaskIntoConstraints = false
    inlineQueueView.isHidden = true
    root.addSubview(inlineQueueView)

    NSLayoutConstraint.activate([
      lyricsView.leadingAnchor.constraint(
        equalTo: artworkView.trailingAnchor,
        constant: lyricsGap
      ),
      lyricsView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -64),
      lyricsView.topAnchor.constraint(equalTo: root.topAnchor, constant: 64),
      lyricsView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -56),

      inlineQueueView.leadingAnchor.constraint(
        equalTo: artworkView.trailingAnchor,
        constant: lyricsGap
      ),
      inlineQueueView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -56),
      inlineQueueView.topAnchor.constraint(equalTo: root.topAnchor, constant: 72),
      inlineQueueView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -66),
    ])
  }

  private func buildBottomCluster(in root: NSView) {
    let pillHeight: CGFloat = 36
    let (moreGlass, moreContent) = makeGlassPill(cornerRadius: pillHeight / 2)
    morePill = moreGlass
    configurePillButton(moreButton, symbol: "ellipsis", action: #selector(showPlayerOptionsMenu), size: 15)
    moreContent.addSubview(moreButton)

    modeTogglePill.translatesAutoresizingMaskIntoConstraints = false
    modeTogglePill.onSelectQueue = { [weak self] showQueue in
      self?.setQueueVisible(showQueue, animated: true)
    }
    modeTogglePill.setQueueSelected(isShowingQueue, animated: false)

    root.addSubview(moreGlass)
    root.addSubview(modeTogglePill)

    NSLayoutConstraint.activate([
      modeTogglePill.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
      modeTogglePill.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
      modeTogglePill.widthAnchor.constraint(equalToConstant: 74),
      modeTogglePill.heightAnchor.constraint(equalToConstant: pillHeight),

      moreGlass.trailingAnchor.constraint(equalTo: modeTogglePill.leadingAnchor, constant: -10),
      moreGlass.centerYAnchor.constraint(equalTo: modeTogglePill.centerYAnchor),
      moreGlass.widthAnchor.constraint(equalToConstant: pillHeight),
      moreGlass.heightAnchor.constraint(equalToConstant: pillHeight),

      moreButton.topAnchor.constraint(equalTo: moreContent.topAnchor),
      moreButton.bottomAnchor.constraint(equalTo: moreContent.bottomAnchor),
      moreButton.leadingAnchor.constraint(equalTo: moreContent.leadingAnchor),
      moreButton.trailingAnchor.constraint(equalTo: moreContent.trailingAnchor),
    ])
  }

  private func configurePillButton(
    _ button: GlassPillButton,
    symbol: String,
    action: Selector,
    size: CGFloat,
    weight: NSFont.Weight = .medium
  ) {
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight))
    button.isBordered = false
    button.bezelStyle = .regularSquare
    button.imagePosition = .imageOnly
    button.contentTintColor = .white
    button.target = self
    button.action = action
    button.translatesAutoresizingMaskIntoConstraints = false
  }

  private func configureGlyphButton(_ button: NSButton, symbol: String, action: Selector) {
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(scale: .medium))
    button.imagePosition = .imageOnly
    button.target = self
    button.action = action
    if #available(macOS 26.0, *) {
      // System-provided Liquid Glass bezel (same component family the Catalyst app
      // gets from UIButton.Configuration.gray()).
      button.bezelStyle = .glass
      button.isBordered = true
    } else {
      button.bezelStyle = .regularSquare
      button.isBordered = false
    }
    button.translatesAutoresizingMaskIntoConstraints = false
    button.widthAnchor.constraint(equalToConstant: 36).isActive = true
    button.heightAnchor.constraint(equalToConstant: 36).isActive = true
  }

  private func configureRound(
    _ button: NSButton,
    symbol: String,
    action: Selector,
    size: CGFloat
  ) {
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .medium))
    button.isBordered = false
    button.bezelStyle = .regularSquare
    button.imagePosition = .imageOnly
    button.contentTintColor = NSColor.white.withAlphaComponent(0.9)
    button.target = self
    button.action = action
    button.wantsLayer = true
    button.translatesAutoresizingMaskIntoConstraints = false
  }

  // MARK: - Refresh

  private func refreshAll() {
    refreshInfo()
    refreshArtwork()
    refreshPlaybackState()
    refreshModeState()
    updateProgress()
  }

  private func refreshInfo() {
    guard let playable = player.currentlyPlaying else {
      songTitleLabel.stringValue = L10n.tr("No music playing")
      albumLabel.stringValue = ""
      artistLabel.stringValue = ""
      return
    }
    songTitleLabel.stringValue = playable.title
    albumLabel.stringValue = playable.asSong?.album?.name ?? ""
    artistLabel.stringValue = playable.creatorName
  }

  private func refreshArtwork() {
    artworkView.onCoverChange = { [weak self] image in
      self?.backgroundView.apply(artwork: image, accent: MacTheme.accentColor)
    }
    artworkView.display(player.currentlyPlaying, maxPixelSize: ArtworkImageLoader.maxArtworkPixelSize)
  }

  private func refreshPlaybackState() {
    setSymbol(playPauseButton, symbol: player.isPlaying ? "pause.fill" : "play.fill", size: 26)
    volumeSlider.doubleValue = Double(player.volume)
  }

  private func refreshModeState() {
    let accent = MacTheme.accentColor
    let idle = NSColor.white.withAlphaComponent(0.85)
    shuffleButton.contentTintColor = player.isShuffle ? accent : idle
    switch player.repeatMode {
    case .off:
      repeatButton.contentTintColor = idle
      setSymbol(repeatButton, symbol: "repeat", size: 16)
    case .all:
      repeatButton.contentTintColor = accent
      setSymbol(repeatButton, symbol: "repeat", size: 16)
    case .single:
      repeatButton.contentTintColor = accent
      setSymbol(repeatButton, symbol: "repeat.1", size: 16)
    }
    let favorite = player.currentlyPlaying?.asSong?.isFavorite ?? false
    setSymbol(favoriteButton, symbol: favorite ? "heart.fill" : "heart", size: 14)
  }

  private func setSymbol(_ button: NSButton, symbol: String, size: CGFloat) {
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .medium))
  }

  @objc
  private func timerTick() {
    guard player.isPlaying else { return }
    updateProgress()
  }

  private func updateProgress() {
    guard !isUpdatingProgress else { return }
    isUpdatingProgress = true
    defer { isUpdatingProgress = false }
    let duration = player.duration
    guard duration.isFinite, duration > 0 else {
      progressSlider.doubleValue = 0
      elapsedLabel.stringValue = "0:00"
      remainingLabel.stringValue = "-0:00"
      return
    }
    let elapsed = min(max(player.elapsedTime, 0), duration)
    progressSlider.maxValue = duration
    progressSlider.doubleValue = elapsed
    elapsedLabel.stringValue = ClockTime(timeInSeconds: Int(elapsed)).asShortString()
    remainingLabel.stringValue = "-" +
      ClockTime(timeInSeconds: Int(max(0, duration - elapsed))).asShortString()
  }

  @objc
  private func themeColorChanged() {
    refreshArtwork()
    refreshModeState()
  }

  @objc
  private func libraryChanged() {
    refreshAll()
  }

  // MARK: - Actions

  override func cancelOperation(_ sender: Any?) {
    closePressed()
  }

  @objc
  private func closePressed() {
    if let onClose {
      onClose()
    } else {
      view.window?.performClose(nil)
    }
  }

  @objc
  private func volumeChanged() {
    player.volume = Float(volumeSlider.doubleValue)
  }

  @objc
  private func togglePlayPause() {
    player.togglePlayPause()
    refreshPlaybackState()
  }

  @objc
  private func playPrevious() {
    player.playPreviousOrReplay()
  }

  @objc
  private func playNext() {
    player.playNext()
  }

  @objc
  private func toggleShuffle() {
    player.toggleShuffle()
    refreshModeState()
  }

  @objc
  private func cycleRepeat() {
    player.setRepeatMode(player.repeatMode.nextMode)
    refreshModeState()
  }

  @objc
  private func seek() {
    player.seek(toSecond: progressSlider.doubleValue)
  }

  @objc
  private func toggleFavorite() {
    entityActions.toggleFavorite()
    refreshModeState()
  }

  @objc
  private func showPlayerOptionsMenu() {
    let menu = NSMenu()
    menu.addItem(headerItem(L10n.tr("Player Options")))

    menu.addItem(actionItem(L10n.tr("Clear Player"), #selector(clearPlayer)))

    let sleep = NSMenuItem(title: L10n.tr("Sleep Timer"), action: nil, keyEquivalent: "")
    sleep.submenu = sleepTimerMenu()
    menu.addItem(sleep)

    let speed = NSMenuItem(title: L10n.tr("Playback Speed"), action: nil, keyEquivalent: "")
    speed.submenu = playbackRateMenu()
    menu.addItem(speed)

    let delta = TrackLyricTiming.correction(player.currentlyPlaying)
    let offset = NSMenuItem(title: "单曲歌词偏移（\(delta) ms）", action: nil, keyEquivalent: "")
    offset.submenu = lyricsOffsetMenu()
    menu.addItem(offset)
    if let song = player.currentlyPlaying?.asSong { LibraryMenu.addDetails(song, to: menu) }

    menu.addItem(actionItem(L10n.tr("Hide Lyrics"), #selector(hideLyrics)))
    menu.addItem(actionItem(L10n.tr("Player Information"), #selector(showPlayerInfo)))

    menu.popUp(
      positioning: nil,
      at: NSPoint(x: moreButton.bounds.midX, y: moreButton.bounds.minY - 4),
      in: moreButton
    )
  }

  @objc
  private func showEntityMenu() {
    guard let song = player.currentlyPlaying?.asSong else { return }
    let menu = entityActions.playbackMenu(song: song, anchor: optionsButton)
    menu.popUp(
      positioning: nil,
      at: NSPoint(x: optionsButton.bounds.midX, y: optionsButton.bounds.minY - 4),
      in: optionsButton
    )
  }



  private func headerItem(_ title: String) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    item.isEnabled = false
    return item
  }

  private func actionItem(_ title: String, _ action: Selector) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
    item.target = self
    return item
  }

  private func sleepTimerMenu() -> NSMenu {
    let menu = NSMenu()
    for (title, seconds) in [
      (L10n.tr("Off"), 0),
      (L10n.tr("15 Minutes"), 15 * 60),
      (L10n.tr("30 Minutes"), 30 * 60),
      (L10n.tr("60 Minutes"), 60 * 60),
    ] {
      let item = NSMenuItem(title: title, action: #selector(setSleepTimer(_:)), keyEquivalent: "")
      item.target = self
      item.tag = seconds
      menu.addItem(item)
    }
    return menu
  }

  private func playbackRateMenu() -> NSMenu {
    let menu = NSMenu()
    let rates: [(String, PlaybackRate)] = [
      ("0.5×", .dot5), ("0.75×", .dot75), ("1×", .one),
      ("1.25×", .oneDot25), ("1.5×", .oneDot5), ("1.75×", .oneDot75), ("2×", .two),
    ]
    for (title, rate) in rates {
      let item = NSMenuItem(title: title, action: #selector(setPlaybackRate(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = rate.rawValue
      item.state = player.playbackRate == rate ? .on : .off
      menu.addItem(item)
    }
    return menu
  }

  private func lyricsOffsetMenu() -> NSMenu {
    let menu = NSMenu()
    for (title, delta) in [
      (L10n.tr("−0.5 s"), -500), (L10n.tr("−0.25 s"), -250),
      (L10n.tr("Reset"), 0), (L10n.tr("+0.25 s"), 250), (L10n.tr("+0.5 s"), 500),
    ] {
      let item = NSMenuItem(title: title, action: #selector(adjustLyricsOffset(_:)), keyEquivalent: "")
      item.target = self
      item.tag = delta
      item.representedObject = player.currentlyPlaying?.objectID
      menu.addItem(item)
    }
    return menu
  }

  @objc
  private func clearPlayer() {
    player.stop()
  }

  @objc
  private func setSleepTimer(_ sender: NSMenuItem) {
    if sender.tag == 0 {
      AppDelegate.sharedAppDelegate?.turnOffSleepTimer(nil)
    } else {
      AppDelegate.sharedAppDelegate?.startSleepTimer(minutes: sender.tag / 60)
    }
  }

  @objc
  private func setPlaybackRate(_ sender: NSMenuItem) {
    guard let raw = sender.representedObject as? Int,
          let rate = PlaybackRate(rawValue: raw)
    else { return }
    player.setPlaybackRate(rate)
  }

  @objc
  private func adjustLyricsOffset(_ sender: NSMenuItem) {
    guard let track = player.currentlyPlaying, track.objectID.isEqual(sender.representedObject) else { return }
    let next = sender.tag == 0 ? 0 : TrackLyricTiming.correction(track) + sender.tag
    TrackLyricTiming.set(next, for: track)
  }

  @objc
  private func hideLyrics() {
    (NSApp.delegate as? AppDelegate)?
      .mainWindowController?
      .mainViewController?
      .toggleLyricsPane()
  }

  @objc
  private func showPlayerInfo() {
    LibraryMenu.showPlayerInfo()
  }

  private func setQueueVisible(_ visible: Bool, animated: Bool) {
    guard isShowingQueue != visible else { return }
    isShowingQueue = visible
    modeTogglePill.setQueueSelected(visible, animated: animated)
    lyricsController.setPaneVisible(!visible)
    if visible {
      inlineQueueView.reload()
    }
    let lyricsView = lyricsController.view
    if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      if visible {
        inlineQueueView.alphaValue = 0
        inlineQueueView.isHidden = false
      } else {
        lyricsView.alphaValue = 0
        lyricsView.isHidden = false
      }
      NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.2
        context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        inlineQueueView.animator().alphaValue = visible ? 1 : 0
        lyricsView.animator().alphaValue = visible ? 0 : 1
      } completionHandler: { [weak self] in
        Task { @MainActor in
          guard let self else { return }
          self.inlineQueueView.isHidden = !self.isShowingQueue
          self.lyricsController.view.isHidden = self.isShowingQueue
          self.inlineQueueView.alphaValue = 1
          self.lyricsController.view.alphaValue = 1
        }
      }
    } else {
      inlineQueueView.isHidden = !visible
      lyricsView.isHidden = visible
    }
  }

  // MARK: - MusicPlayable

  func didStartPlayingFromBeginning() {}

  func didStartPlaying() { refreshAll() }

  func didPause() { refreshPlaybackState() }

  func didStopPlaying() { refreshAll() }

  func didElapsedTimeChange() { updateProgress() }

  func didLyricsTimeChange(time: CMTime) {}

  func didPlaylistChange() { refreshAll() }

  func didArtworkChange() { refreshArtwork() }

  func didNowPlayingInfoChange() { refreshInfo() }

  func didShuffleChange() { refreshModeState() }

  func didRepeatChange() { refreshModeState() }

  func didPlaybackRateChange() {}
}
