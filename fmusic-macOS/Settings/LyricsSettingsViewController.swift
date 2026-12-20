//
//  LyricsSettingsViewController.swift
//  fmusic-macOS
//
//  Native AppKit port of Catalyst `LyricsSettingsView`. Reuses the same
//  `UserSettings` bindings as the previous combined Display page.
//

import AppKit
import fmusicKit

@MainActor
final class LyricsSettingsViewController: SettingsPageViewController {
  private var fillTask: Task<Void, Never>?

  init() {
    super.init(title: L10n.tr("Lyrics"))
  }

  required init?(coder: NSCoder) {
    nil
  }

  override func buildForm() {
    let user = SettingsStore.user

    let smoothScrollingRow = makeSwitchRow(
      title: L10n.tr("Lyrics Smooth Scrolling"),
      subtitle: L10n.tr(
        "Lyrics are smoothly scrolled to next line. Deactivating will result in jumping from line to line."
      ),
      isOn: user.isLyricsSmoothScrolling
    ) { isOn in
      SettingsStore.updateUser { $0.isLyricsSmoothScrolling = isOn }
    }
    // MARK: Lyrics sync

    let lyricsOffsetRow = makeSliderRow(
      title: L10n.tr("Lyrics Offset"),
      subtitle: L10n.tr(
        "Positive values show the lyrics earlier, negative values later. 0 ms keeps the lyrics in sync."
      ),
      value: Double(user.lyricsOffsetMs),
      range: -500 ... 500,
      step: 50,
      sliderWidth: 180,
      valueWidth: 100,
      valueFormatter: { value in
        Self.lyricsOffsetDescription(Int(value.rounded()))
      }
    ) { value in
      let offset = min(500, max(-500, Int(value.rounded())))
      guard offset != SettingsStore.user.lyricsOffsetMs else { return }
      // Copy-mutate-assign like every other settings control so the packaged settings
      // observer encodes the new value exactly once.
      SettingsStore.updateUser { $0.lyricsOffsetMs = offset }
      // Lyrics pages, the sidebar lyrics pane and the desktop lyrics overlay cache the
      // offset and re-read it when this core notification arrives.
      FmusicKit.shared.notificationHandler.post(
        name: .lyricsOffsetChanged,
        object: nil,
        userInfo: nil
      )
    }
    let fillRow = actionRow("批量补全缺失歌词", button: fillTask == nil ? "开始" : "停止") { [weak self] in
      guard let self else { return }
      if let task = self.fillTask { task.cancel(); return }
      guard let info = SettingsStore.activeAccount, SettingsStore.user.isOnlineMode else {
        LibraryMenu.message("请先选择音乐来源并退出离线模式")
        return
      }
      self.fillTask = Task { @MainActor [weak self] in
        let result = await OnlineLyricsService.shared.fillAbsentLyrics(info)
        self?.fillTask = nil
        self?.reloadForm()
        guard !Task.isCancelled, SettingsStore.activeAccount == info else { return }
        LibraryMenu.message("检查了 \(result.total) 首缺词歌曲，补全 \(result.added) 首。")
      }
      self.reloadForm()
    }

    addSection(rows: [smoothScrollingRow, lyricsOffsetRow, fillRow])

    let desktopLyricsRow = makeSwitchRow(
      title: L10n.tr("Desktop Lyrics"),
      subtitle: L10n.tr(
        "Show the current lyric line in a floating window above all other windows. Drag it to move it."
      ),
      isOn: user.isDesktopLyricsEnabled
    ) { isOn in
      SettingsStore.updateUser { $0.isDesktopLyricsEnabled = isOn }
    }

    let lockRow = makeSwitchRow(
      title: L10n.tr("Lock Desktop Lyrics"),
      subtitle: L10n.tr("Lock the desktop lyrics in place and let mouse clicks pass through."),
      isOn: user.isDesktopLyricsLocked
    ) { isOn in
      SettingsStore.updateUser { $0.isDesktopLyricsLocked = isOn }
    }

    let fontSizes = DesktopLyricsFontSize.allCases
    let fontSizeRow = makePopupRow(
      title: L10n.tr("Desktop Lyrics Font Size"),
      titles: fontSizes.map(\.description),
      selectedIndex: fontSizes.firstIndex(of: user.desktopLyricsFontSize) ?? 0
    ) { index in
      guard index >= 0, index < fontSizes.count else { return }
      SettingsStore.updateUser { $0.desktopLyricsFontSize = fontSizes[index] }
    }

    let alignments = DesktopLyricsAlignment.allCases
    let alignmentRow = makePopupRow(
      title: L10n.tr("Alignment"),
      titles: alignments.map(\.description),
      selectedIndex: alignments.firstIndex(of: user.desktopLyricsAlignment) ?? 0
    ) { index in
      guard index >= 0, index < alignments.count else { return }
      SettingsStore.updateUser { $0.desktopLyricsAlignment = alignments[index] }
    }

    let opacityRow = makeSliderRow(
      title: L10n.tr("Background Opacity"),
      subtitle: L10n.tr("At 0% the background is fully transparent and only the lyrics remain."),
      value: Double(user.desktopLyricsBackgroundOpacity),
      range: 0 ... 100,
      step: 1,
      sliderWidth: 160,
      valueFormatter: { value in
        let percent = Int(value.rounded())
        return percent == 0 ? L10n.tr("Transparent") : "\(percent)%"
      }
    ) { value in
      SettingsStore.updateUser { $0.desktopLyricsBackgroundOpacity = Int(value.rounded()) }
    }

    let nextLineRow = makeSwitchRow(
      title: L10n.tr("Show Next Line"),
      isOn: user.isDesktopLyricsNextLineShown
    ) { isOn in
      SettingsStore.updateUser { $0.isDesktopLyricsNextLineShown = isOn }
    }

    let alwaysOnTopRow = makeSwitchRow(
      title: L10n.tr("Always on Top"),
      isOn: user.isDesktopLyricsAlwaysOnTop
    ) { isOn in
      SettingsStore.updateUser { $0.isDesktopLyricsAlwaysOnTop = isOn }
    }
    addSection(
      header: L10n.tr("Desktop Lyrics"),
      rows: [
        desktopLyricsRow,
        lockRow,
        fontSizeRow,
        alignmentRow,
        opacityRow,
        nextLineRow,
        alwaysOnTopRow,
      ]
    )

    let menuBarLyricsRow = makeSwitchRow(
      title: L10n.tr("Menu Bar Lyrics"),
      subtitle: L10n.tr(
        "Show the current lyric line in the menu bar. When the menu bar is full, macOS keeps the item in the overflow area."
      ),
      isOn: user.isMenuBarLyricsEnabled
    ) { isOn in
      SettingsStore.updateUser { $0.isMenuBarLyricsEnabled = isOn }
    }
    addSection(rows: [menuBarLyricsRow])
  }

  /// Mirrors the wording used by the lyrics page and the desktop lyrics offset controls.
  private static func lyricsOffsetDescription(_ milliseconds: Int) -> String {
    guard milliseconds != 0 else { return L10n.tr("Synced") }
    let seconds = String(format: "%.2fs", abs(Double(milliseconds)) / 1_000)
    let direction = milliseconds > 0
      ? L10n.tr("Lyrics ahead by")
      : L10n.tr("Lyrics behind by")
    return "\(direction) \(seconds)"
  }
}
