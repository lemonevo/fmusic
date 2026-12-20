import Foundation

/// Only changed attachments are downloaded. Stage covers on disk so a large
/// collection does not retain every compressed image until the database commit.
struct WebDAVAttachments: Sendable {
  struct Job: Sendable {
    let key: String
    let candidates: [WebDAVEntry]
    let cover: Bool
  }

  struct File: Sendable {
    let stamp: WebDAVScanIndex.Attachment
    let url: URL
  }

  var lyrics = [String: File]()
  var covers = [String: File]()
  var removedLyrics = Set<String>()
  var removedCovers = Set<String>()
  var failures = [WebDAVReport.Failure]()
  var failed: Int { failures.count }

  var changed: Bool {
    !lyrics.isEmpty || !covers.isEmpty || !removedLyrics.isEmpty || !removedCovers.isEmpty
  }

  static func fetch(
    _ job: Job, client: WebDAVClient, staging: URL
  ) async -> File? {
    for entry in job.candidates {
      guard !Task.isCancelled else { return nil }
      do {
        let raw = try await client.fetchData(
          relativePath: entry.relativePath,
          maximumBytes: (job.cover ? 12 : 2) * 1024 * 1024
        )
        let data: Data
        if job.cover {
          guard ArtworkImageEncoder.isDecodable(raw) else { continue }
          data = ArtworkImageEncoder.compressedData(from: raw)
        } else {
          guard let text = LyricsSidecarReader.text(from: raw), !text.isEmpty else { continue }
          data = Data(text.utf8)
        }
        let url = staging.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        return File(stamp: .init(entry, data: data), url: url)
      } catch { continue }
    }
    return nil
  }

  mutating func download(_ jobs: [Job], client: WebDAVClient, staging: URL) async throws {
    var start = 0
    while start < jobs.count {
      let width = try await PlaybackBandwidth.batchSize(4)
      let batch = jobs[start ..< min(start + width, jobs.count)]
      start += batch.count
      await withTaskGroup(of: (Job, File?).self) { group in
        for job in batch {
          group.addTask { (job, await Self.fetch(job, client: client, staging: staging)) }
        }
        for await (job, file) in group {
          guard let file else {
            failures.append(.init(path: job.candidates.first?.relativePath ?? job.key,
                                  reason: job.cover ? "封面下载或解析失败" : "歌词下载或解析失败",
                                  key: job.key, kind: job.cover ? "cover" : "lyrics"))
            continue
          }
          if job.cover { covers[job.key] = file }
          else { lyrics[job.key] = file }
        }
      }
    }
  }

  func apply(
    previous: WebDAVScanIndex, next: inout WebDAVScanIndex, account: Account,
    library: LibraryStorage, files: CacheFileManager, reread: Set<String>
  ) throws {
    guard changed else { return }
    var updatedAlbums = Set<String>()
    let songs = library.getSongs(for: account)
    let embeddedAlbums = Set(songs.compactMap { song -> String? in
      guard let path = song.url, next.embeddedCovers.contains(path) else { return nil }
      return song.album?.id
    })
    for song in songs {
      guard let path = song.url, next.audio[path] != nil else { continue }
      if let file = lyrics[path] {
        if !reread.contains(path) {
          let text = try LyricsSidecarReader.read(file.url)
          let owned = song.lyricsRelFilePath.flatMap { files.getAbsolutefmusicPath(relFilePath: $0, account: account.info) }
            .map { previous.lyrics[path]?.owns($0) == true } ?? false
          guard FileSourceLibraryWriter.writeLyrics(
            text, for: song, accountInfo: account.info, files: files, replacingSidecar: owned
          ) else { throw CocoaError(.fileWriteUnknown) }
        }
        next.lyrics[path] = file.stamp
      } else if next.complete, removedLyrics.contains(path) {
        if files.manualLyricsPath(for: song) == nil, let rel = song.lyricsRelFilePath,
           let url = files.getAbsolutefmusicPath(relFilePath: rel, account: account.info), previous.lyrics[path]?.owns(url) == true {
          try files.removeItem(at: url, accountInfo: account.info)
          song.lyricsRelFilePath = nil
        }
        next.lyrics[path] = nil
      }
      let directory = (path as NSString).deletingLastPathComponent
      guard let album = song.album, !next.embeddedCovers.contains(path) else { continue }
      if let image = covers[path] {
        let wasAlbumCover = album.artwork?.managedObject == song.artwork?.managedObject
        let data = try Data(contentsOf: image.url)
        guard FileSourceLibraryWriter.writeTrackCover(data, song: song, account: account, library: library, files: files)
        else { throw CocoaError(.fileWriteUnknown) }
        if !embeddedAlbums.contains(album.id), album.artwork?.remoteInfo.type != "trackCover" || wasAlbumCover {
          album.artwork = song.artwork
        }
        continue
      }
      if removedCovers.contains(path), let url = song.artwork?.imagePath, previous.covers[path]?.owns(URL(fileURLWithPath: url)) == true {
        if album.artwork?.managedObject == song.artwork?.managedObject { album.artwork = nil }
        song.artwork = nil
      }
      if previous.covers[path] != nil && !removedCovers.contains(path) { continue }
      if embeddedAlbums.contains(album.id) || album.artwork?.remoteInfo.type == "trackCover" {
        if let image = covers[directory] {
          guard try FileSourceLibraryWriter.writeTrackCover(Data(contentsOf: image.url), song: song, account: account,
                                                            library: library, files: files)
          else { throw CocoaError(.fileWriteUnknown) }
        } else if next.complete, removedCovers.contains(directory), let url = song.artwork?.imagePath,
                  previous.covers[directory]?.owns(URL(fileURLWithPath: url)) == true {
          song.artwork = nil
        }
        continue
      }
      if let file = covers[directory] {
        if updatedAlbums.insert(album.id).inserted {
          guard try FileSourceLibraryWriter.writeCover(
            Data(contentsOf: file.url), for: album, account: account, library: library, files: files
          ) else { throw CocoaError(.fileWriteUnknown) }
        }
        song.artwork = album.artwork
        song.artist?.artwork = album.artwork
      } else if next.complete, removedCovers.contains(directory), let artwork = album.artwork,
                let rel = artwork.relFilePath, let url = files.getAbsolutefmusicPath(relFilePath: rel, account: account.info),
                previous.covers[directory]?.owns(url) == true {
        try files.removeItem(at: url, accountInfo: account.info)
        artwork.relFilePath = nil
        artwork.status = .NotChecked
      }
    }
    for (directory, file) in covers { next.covers[directory] = file.stamp }
    if next.complete {
      for directory in removedCovers { next.covers[directory] = nil }
    }
  }
}
