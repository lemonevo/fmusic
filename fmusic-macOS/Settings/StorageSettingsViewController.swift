//
//  StorageSettingsViewController.swift
//  fmusic-macOS
//
//  Native AppKit port of Catalyst `StorageSettingsView`. Cache statistics come from
//  the shared `CacheFileManager`; the cache-limit popup writes the same
//  `UserSettings.cacheLimit` binding the Catalyst settings screen writes.
//

import AppKit
import fmusicKit

@MainActor
final class StorageSettingsViewController: StatisticsSettingsPage, NSTextFieldDelegate {
  private var limitField: NSTextField?
  private var selectedUnit: CacheLimitUnit = .gb
  private var cachedLabel = NSTextField()
  private var sizeLabel = NSTextField()
  private var displayedAccount: AccountInfo?
  private var clearCacheButton: SettingsButton?

  init() {
    super.init(title: L10n.tr("Storage"))
  }

  required init?(coder: NSCoder) {
    nil
  }

  override func buildForm() {
    displayedAccount = SettingsStore.activeAccount
    let limit = SettingsStore.user.cacheLimit
    let initialUnit: CacheLimitUnit = limit == 0 || limit >= 1_000_000_000 ? .gb : .mb
    let initialText = initialUnit.text(for: limit)
    selectedUnit = initialUnit

    let field = NSTextField(string: initialText)
    field.placeholderString = L10n.tr("No Limit")
    field.alignment = .right
    field.bezelStyle = .roundedBezel
    field.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
    field.usesSingleLineMode = true
    field.lineBreakMode = .byTruncatingTail
    field.delegate = self
    field.target = self
    field.action = #selector(limitFieldCommitted)
    field.translatesAutoresizingMaskIntoConstraints = false
    field.widthAnchor.constraint(equalToConstant: 124).isActive = true
    limitField = field

    let unitControl = SettingsSegmentedControl(
      labels: ["MB", "GB"],
      selectedIndex: initialUnit.rawValue
    ) { [weak self] index in
      guard let self, let unit = CacheLimitUnit(rawValue: index) else { return }
      self.commitLimitInput()
      self.selectedUnit = unit
      self.limitField?.stringValue = unit.text(for: SettingsStore.user.cacheLimit)
    }

    let limitControl = NSStackView(views: [field, unitControl])
    limitControl.orientation = .horizontal
    limitControl.alignment = .centerY
    limitControl.spacing = 8
    limitControl.translatesAutoresizingMaskIntoConstraints = false

    let limitRow = makeRow(
      title: L10n.tr("Cache Size Limit"),
      subtitle: "每个账号单独计算。留空或填 0 表示不限，切换单位会自动换算。",
      control: limitControl
    )

    cachedLabel = makeValueLabel("—")
    sizeLabel = makeValueLabel("—")
    let cachedRow = SettingsRowView(title: L10n.tr("Cached Songs"), control: cachedLabel)
    let sizeRow = SettingsRowView(title: L10n.tr("Complete Cache Size"), control: sizeLabel)

    let autoCleanupRow = makeSwitchRow(
      title: L10n.tr("Automatically Clean Cache"),
      subtitle: L10n.tr(
        "Remove the least recently used cached audio, artwork and lyrics files when the cache limit is exceeded. The currently playing file and files touched in the last 15 minutes are protected."
      ),
      isOn: UserDefaults.standard.bool(
        forKey: CacheFileManager.automaticEvictionDefaultsKey
      )
    ) { [weak self] isOn in
      UserDefaults.standard.set(
        isOn,
        forKey: CacheFileManager.automaticEvictionDefaultsKey
      )
      if isOn {
        self?.evictCacheIfNeeded()
      }
    }

    let clearButton = SettingsButton(
      title: "清理…",
      isEnabled: false
    ) { [weak self] in
      self?.confirmClearAudioCache()
    }
    clearButton.hasDestructiveAction = true
    clearCacheButton = clearButton
    let clearCacheRow = makeRow(
      title: L10n.tr("Clear Audio Cache"),
      subtitle: L10n.tr(
        "Remove cached audio and embedded artwork for this account. Keep playing and preloaded audio, original files, online covers and lyrics."
      ),
      control: clearButton
    )

    addSection(
      header: L10n.tr("Cache"),
      rows: [cachedRow, sizeRow, limitRow, autoCleanupRow, clearCacheRow]
    )
    let path = CacheFileManager.shared.getfmusicPath() ?? "—"
    var locations = [makeValueRow(title: "缓存与离线文件", value: path)]
    if SettingsStore.activeAccount != nil {
      locations.append(actionRow(L10n.tr("Open Artwork Cache Folder"), button: "打开") { [weak self] in
        guard let account = SettingsStore.activeAccount,
              let url = CacheFileManager.shared.getOrCreateAbsoluteArtworksDirectory(for: account)
        else {
          self?.showSettingsError("无法打开封面缓存", message: "请确认当前账号已登录，且缓存目录可以写入。")
          return
        }
        self?.openSettingsFolder(url)
      })
    }
    if let pending = CacheFileManager.requestedLocation {
      locations.append(actionRow("待切换目录", subtitle: pending.path, button: "取消切换") { [weak self] in
        CacheFileManager.requestLocation(nil)
        self?.reloadForm()
      })
    } else {
      locations.append(actionRow("更改缓存目录…", subtitle: "下次启动时迁移，原目录保留。", button: "选择…") { [weak self] in
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "下次启动时将所有账号的缓存与离线文件复制到所选目录的新子文件夹。原目录保留，请预留足够空间。"
        guard let window = self?.view.window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
          guard response == .OK, let folder = panel.url else { return }
          CacheFileManager.requestLocation(folder)
          self?.reloadForm()
        }
      })
    }
    addSection(header: "文件位置", footer: "离线副本不计入缓存限额，清理播放缓存时会保留。退出账号仍会移除该账号的本机文件。",
               rows: locations)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    if let account = SettingsStore.activeAccount {
      Task {
        do { try await SettingsStore.storage.async.maintainCache(for: account, action: .repair) }
        catch {
          if let window = self.view.window { _ = await NSAlert(error: error).beginSheetModal(for: window) }
        }
      }
    }
  }

  private func evictCacheIfNeeded() {
    guard let accountInfo = SettingsStore.activeAccount else { return }
    let limit = SettingsStore.user.cacheLimit
    guard limit > 0,
          UserDefaults.standard.bool(forKey: CacheFileManager.automaticEvictionDefaultsKey)
    else { return }
    Task {
      guard SettingsStore.user.cacheLimit == limit else { return }
      do {
        try await SettingsStore.storage.async.maintainCache(for: accountInfo, action: .evict(limitBytes: Int64(limit)))
      } catch {
        NSAlert(error: error).runModal()
      }
    }
  }

  override func viewWillDisappear() {
    super.viewWillDisappear()
    commitLimitInput()
  }

  @objc
  private func limitFieldCommitted() {
    commitLimitInput()
  }

  func controlTextDidEndEditing(_ obj: Notification) {
    commitLimitInput()
  }

  private func commitLimitInput() {
    guard let field = limitField else { return }
    guard let bytes = selectedUnit.bytes(from: field.stringValue) else {
      field.stringValue = selectedUnit.text(for: SettingsStore.user.cacheLimit)
      showSettingsError("未更改缓存上限", message: "请输入 0 至 10000 GB 之间的数值，小数请用点号。留空表示不限。")
      return
    }
    applyCacheLimit(bytes)
    field.stringValue = selectedUnit.text(for: bytes)
  }

  private func applyCacheLimit(_ bytes: Int) {
    guard SettingsStore.user.cacheLimit != bytes else { return }
    SettingsStore.updateUser { $0.cacheLimit = bytes }
    evictCacheIfNeeded()
  }

  override func readStatistics() async {
    if displayedAccount != SettingsStore.activeAccount { reloadForm() }
    guard let info = displayedAccount else {
      clearCacheButton?.isEnabled = false
      return
    }
    guard let count = try? await SettingsStore.storage.async.performAndGet(body: { companion -> Int in
      let library = companion.library
      guard let account = library.getAccount(ident: info.ident) else { return 0 }
      return max(0, library.getCachedSongCount(for: account) - library.offlineCount(for: account))
    }), !Task.isCancelled, SettingsStore.activeAccount == info else { return }
    let bytes = CacheFileManager.shared.getPlayableCacheSize(for: info)
    updateValue(cachedLabel, String(count))
    updateValue(sizeLabel, bytes.asByteString)
    clearCacheButton?.isEnabled = count > 0 || bytes > 0
  }

  private func confirmClearAudioCache() {
    guard let accountInfo = SettingsStore.activeAccount else { return }
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = L10n.tr("Clear Audio Cache")
    alert.informativeText = L10n.tr(
      "Remove cached audio and embedded artwork for this account. Keep playing and preloaded audio, original files, online covers and lyrics."
    )
    let confirmButton = alert.addButton(withTitle: L10n.tr("Clear Audio Cache"))
    confirmButton.hasDestructiveAction = true
    alert.addButton(withTitle: L10n.tr("Cancel"))

    let performClear: () -> Void = {
      Task {
        do {
          try await SettingsStore.storage.async.maintainCache(for: accountInfo, action: .clearAudio)
        } catch {
          NSAlert(error: error).runModal()
        }
      }
    }

    if let window = view.window {
      alert.beginSheetModal(for: window) { response in
        guard response == .alertFirstButtonReturn else { return }
        Task { @MainActor in
          performClear()
        }
      }
    } else if alert.runModal() == .alertFirstButtonReturn {
      performClear()
    }
  }
}
