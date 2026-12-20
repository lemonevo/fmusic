import Foundation

public enum AudioFileState: Sendable {
  case absent, unavailable, local, cached, offline

  public var usable: Bool {
    switch self {
    case .local, .cached, .offline: return true
    case .absent, .unavailable: return false
    }
  }
}

extension AbstractPlayable {
  /// For playback decisions and individual inspectors. Avoid file I/O in bulk list predicates.
  public func audioFileState(in files: CacheFileManager = .shared) -> AudioFileState {
    guard let path = relFilePath else { return .absent }
    let remote = asSong?.id.hasPrefix("webdav_song_") == true
    guard let owner = account?.info, LibraryHealth.readable(files.getAbsolutefmusicPath(relFilePath: path, account: owner), expected: remote ? size : 0)
    else { return .unavailable }
    if isSavedOffline { return .offline }
    return asSong?.id.hasPrefix("local_song_") == true ? .local : .cached
  }


  public var isSavedOffline: Bool {
    relFilePath?.deletingLastPathComponent().lastPathComponent == "offline"
  }
}

private final class TransferObserver: NSObject, URLSessionTaskDelegate {
  let receive: @MainActor @Sendable (URLSessionTask) -> Void
  init(receive: @escaping @MainActor @Sendable (URLSessionTask) -> Void) {
    self.receive = receive
  }
  func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
    Task { @MainActor in receive(task) }
  }
}

/// Explicit downloads live alongside (never inside) the evictable songs directory.
@MainActor
public final class OfflineDownloads {
  public static let shared = OfflineDownloads()
  public static let changed = Notification.Name("fmusic.offline.changed")

  struct Job: Codable, Equatable {
    let id: String
    let info: AccountInfo
    let name: String
  }
  struct Snapshot: Codable {
    var pending: [Job]
    var failed: [Job]
    var paused: Bool
    var completed: Int
    var revision = UUID().uuidString

    mutating func advance(revision: String?, by count: Int) {
      guard revision == self.revision, count > 0, count <= pending.count else { return }
      pending.removeFirst(count)
      completed += count
    }

    mutating func retain(accounts: Set<AccountInfo>) {
      pending.removeAll { !accounts.contains($0.info) }
      failed.removeAll { !accounts.contains($0.info) }
      if pending.isEmpty { paused = false }
    }
  }

  private let key = "fmusic.offline.queue.v1"
  private var revision = ""
  private var advanced = 0
  private var restored = false
  private var pending = [Job]()
  private var failures = [(Job, String)]()
  private var worker: Task<Void, Never>?
  private var completed = 0
  private var transfer: URLSessionTask?
  public var fraction: Double? {
    guard let transfer, transfer.countOfBytesExpectedToReceive > 0 else { return nil }
    return min(1, Double(transfer.countOfBytesReceived) / Double(transfer.countOfBytesExpectedToReceive))
  }
  public private(set) var paused = false
  public var hasWork: Bool { !pending.isEmpty }
  public var hasFailures: Bool { !failures.isEmpty }
  public var errors: String { failures.map { $0.0.name + " · " + $0.1 }.joined(separator: "\n") }
  public var status: String {
    guard hasWork || hasFailures else { return "" }
    return "\(paused ? "暂停" : "已完成") \(completed)/\(completed + pending.count + failures.count) · 失败 \(failures.count)"
  }

  public func restore() {
    guard !restored else { return }
    restored = true
    guard let data = UserDefaults.standard.data(forKey: key),
          var snapshot = try? PropertyListDecoder().decode(Snapshot.self, from: data) else { return }
    if let cursor = UserDefaults.standard.dictionary(forKey: key + ".cursor") {
      snapshot.advance(revision: cursor["revision"] as? String, by: cursor["count"] as? Int ?? 0)
    }
    snapshot.retain(accounts: Set(FmusicKit.shared.storage.settings.accounts.allAccounts))
    pending = snapshot.pending
    failures = snapshot.failed.map { ($0, "上次下载未完成") }
    completed = snapshot.completed
    paused = snapshot.paused
    start()
  }

  func removeAccount(_ info: AccountInfo) {
    restore()
    if pending.first?.info == info {
      worker?.cancel()
      transfer?.cancel()
      transfer = nil
    }
    pending.removeAll { $0.info == info }
    failures.removeAll { $0.0.info == info }
    if pending.isEmpty { paused = false }
    notify()
  }

  public func enqueue(_ songs: [Song]) {
    restore()
    if !hasWork && !hasFailures { completed = 0 }
    var ids = Set(pending.map { $0.info.ident + ":" + $0.id })
    for song in songs {
      guard !song.managedObject.isDeleted, let account = song.account,
            song.id.hasPrefix("webdav_song_"), ids.insert(account.info.ident + ":" + song.id).inserted else { continue }
      if song.isSavedOffline, song.audioFileState() == .offline { continue }
      failures.removeAll { $0.0.info == account.info && $0.0.id == song.id }
      pending.append(Job(id: song.id, info: account.info, name: song.title))
    }
    start()
  }

  public func retry() {
    pending.append(contentsOf: failures.map { $0.0 })
    failures.removeAll()
    start()
  }

  public func togglePause() {
    paused.toggle()
    if paused { transfer?.suspend() } else { transfer?.resume() }
    start()
  }

  private func notify(advancedOne: Bool = false) {
    if !hasWork && !hasFailures {
      UserDefaults.standard.removeObject(forKey: key)
      UserDefaults.standard.removeObject(forKey: key + ".cursor")
    } else if advancedOne && !revision.isEmpty {
      // Only advance after the offline file and database transaction both succeeded.
      advanced += 1
      UserDefaults.standard.set(["revision": revision, "count": advanced], forKey: key + ".cursor")
    } else {
      let state = Snapshot(pending: pending, failed: failures.map { $0.0 }, paused: paused, completed: completed)
      if let data = try? PropertyListEncoder().encode(state) {
        revision = state.revision
        advanced = 0
        UserDefaults.standard.set(data, forKey: key)
      }
    }
    NotificationCenter.default.post(name: Self.changed, object: nil)
  }

  private func start() {
    notify()
    guard worker == nil, !paused, hasWork else { return }
    worker = Task {
      var retries = 0
      while let job = pending.first, !paused, !Task.isCancelled {
        var success = false
        do {
          try await save(job)
          success = true
          completed += 1
        } catch {
          if Task.isCancelled { break }
          if let delay = WebDAVClient.listingRetryDelay(for: error, retries: retries) {
            retries += 1
            try? await Task.sleep(for: delay)
            continue
          }
          failures.append((job, error.localizedDescription))
        }
        guard !Task.isCancelled, pending.first == job else { break }
        retries = 0
        pending.removeFirst()
        notify(advancedOne: success)
      }
      worker = nil
      if !paused && hasWork { start() }
    }
  }

  private func save(_ job: Job) async throws {
    let kit = FmusicKit.shared
    let files = CacheFileManager.shared
    let library = kit.storage.main.library
    guard let owner = library.getAccount(ident: job.info.ident),
          let song = library.getSong(for: owner, id: job.id) else { throw CocoaError(.fileNoSuchFile) }
    if song.isSavedOffline, song.audioFileState(in: files) == .offline { return }
    guard !song.managedObject.isDeleted, song.account?.info == job.info,
          let path = song.url, let base = files.getRelPath(for: job.info),
          let normal = files.createRelPath(for: song),
          let credentials = kit.storage.settings.accounts.getSetting(job.info).read.loginCredentials,
          credentials.backendApi == .webdav, let url = URL(string: credentials.activeBackendServerUrl)
    else { throw CocoaError(.fileNoSuchFile) }
    let relative = base.appendingPathComponent("offline").appendingPathComponent(normal.lastPathComponent)
    guard let destination = files.getAbsolutefmusicPath(relFilePath: relative, account: job.info) else { throw CocoaError(.fileWriteUnknown) }
    let cached = song.relFilePath.flatMap { files.getAbsolutefmusicPath(relFilePath: $0, account: job.info) }
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let expected = song.size
    if let cached, let size = try? cached.resourceValues(forKeys: [.fileSizeKey]).fileSize,
       size > 0, expected <= 0 || size == expected {
      try await Task.detached(priority: .utility) { try FileManager.default.copyItem(at: cached, to: temp) }.value
    } else {
      let loopback = ["127.0.0.1", "localhost", "[::1]"].contains(url.host ?? "")
      while !kit.settings.user.isOnlineMode || (!loopback && !kit.networkMonitor.isConnectedToNetwork) || paused {
        try await Task.sleep(for: .seconds(2))
      }
      try await PlaybackBandwidth.yieldForPlayback()
      while paused { try await Task.sleep(for: .milliseconds(250)) }
      try Task.checkCancellation()
      let observer = TransferObserver { [weak self] task in
        guard let self, pending.first == job, task.state != .completed else { return }
        task.priority = URLSessionTask.lowPriority
        transfer = task
        if paused { task.suspend() }
      }
      defer { transfer = nil }
      try await WebDAVClient(baseURL: url, credentials: credentials)
        .download(relativePath: path, to: temp, delegate: observer)
    }
    try Task.checkCancellation()
    let size = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard size > 0, expected <= 0 || size == expected else { throw URLError(.cannotDecodeContentData) }
    guard !song.managedObject.isDeleted, song.account?.info == job.info, song.url == path,
          kit.storage.settings.accounts.getSetting(job.info).read.loginCredentials != nil else {
      throw CocoaError(.fileNoSuchFile)
    }
    try files.moveExcludedFromBackupItem(at: temp, to: destination, accountInfo: job.info)
    let old = song.relFilePath
    song.relFilePath = relative
    do { try kit.storage.main.context.save() }
    catch { song.relFilePath = old; throw error }
    NotificationCenter.default.post(name: .librarySongsSynced, object: nil)
  }
}
