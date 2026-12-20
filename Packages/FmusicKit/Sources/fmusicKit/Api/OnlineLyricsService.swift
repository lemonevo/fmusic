//
//  OnlineLyricsService.swift
//  fmusicKit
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
//  Online lookup and candidate ranking are independently implemented after studying
//  LyricsX-Next (MPL-2.0); no source code is copied from that project.
//

import CryptoKit
import Foundation
import os.log

let onlineLyricsLog = OSLog(subsystem: "fmusic", category: "OnlineLyrics")

// MARK: - ChosenLyrics

private struct ChosenLyrics {
  let source: OnlineLyricsSource
  let text: String
  let score: Int
  let isWordTimed: Bool
}

// MARK: - OnlineLyricsService

@MainActor
public final class OnlineLyricsService {
  public static let shared = OnlineLyricsService()

  private let providers: [any OnlineLyricsProvider] = [
    LRCLIBLyricsProvider(),
    NetEaseLyricsProvider(),
    QQMusicLyricsProvider(),
    KugouLyricsProvider(),
  ]
  private var inFlight = [String: Task<Bool, Never>]()
  private var retry = LyricsRetryPolicy()

  public func hasManualLyrics(for song: Song) -> Bool {
    CacheFileManager.shared.manualLyricsPath(for: song) != nil
  }

  private init() {}

  /// True when the song's cached lyrics file is already in a word-timed format
  /// (YRC, QRC, or KRC).
  public func hasWordTimedLyrics(for song: Song) -> Bool {
    guard let relFilePath = song.lyricsRelFilePath,
          let absoluteFilePath = CacheFileManager.shared
          .getAbsolutefmusicPath(relFilePath: relFilePath)
    else { return false }
    return LyricsTextParser.isWordTimed(fileURL: absoluteFilePath)
  }

  private func hasValidExistingLyrics(for song: Song) -> Bool {
    guard let relFilePath = song.lyricsRelFilePath,
          let absoluteFilePath = CacheFileManager.shared
          .getAbsolutefmusicPath(relFilePath: relFilePath),
          let data = try? Data(contentsOf: absoluteFilePath),
          !data.isEmpty
    else { return false }
    return true
  }

  /// True when an automatic lookup would actually start: either the song has no
  /// lyrics yet, or it only has line-timed LRC that can be upgraded to online
  /// word-timed lyrics (YRC/QRC/KRC), and the same metadata has not failed
  /// during the retry interval.
  public func canMatchLyrics(for song: Song) -> Bool {
    guard FmusicKit.shared.settings.user.isOnlineMode,
          !hasManualLyrics(for: song), !hasWordTimedLyrics(for: song),
          let query = makeQuery(for: song)
    else { return false }
    let key = makeKey(for: song, query: query)
    return retry.allows(key) && inFlight[key] == nil
  }

  /// Resolves online lyrics following the priority order:
  /// 1. Existing local/embedded word-timed lyrics (YRC/QRC/KRC) — kept as-is.
  /// 2. Online word-timed lyrics (YRC/QRC/KRC) — upgrades missing or LRC-only lyrics.
  /// 3. Existing local/embedded LRC — preserved when online only has LRC.
  /// 4. Online LRC — fallback when no local lyrics exist.
  @discardableResult
  public func matchLyrics(for song: Song, force: Bool = false, replacingManual: Bool = false) async -> Bool {
    guard replacingManual || !hasManualLyrics(for: song) else { return false }
    guard FmusicKit.shared.settings.user.isOnlineMode else { return false }
    guard let query = makeQuery(for: song) else { return false }
    let alreadyWordTimed = hasWordTimedLyrics(for: song)
    if !force, alreadyWordTimed { return false }
    let hasExistingLocal = hasValidExistingLyrics(for: song)
    let requireWordTimed = hasExistingLocal && !alreadyWordTimed && !replacingManual

    let key = makeKey(for: song, query: query)
    if !force, !retry.allows(key) { return false }
    if let task = inFlight[key] {
      return await task.value
    }

    let task = Task<Bool, Never> { [weak self] in
      guard let self else { return false }
      return await performMatch(
        song: song,
        query: query,
        key: key,
        replacingManual: replacingManual,
        requireWordTimed: requireWordTimed,
        startedWithWordTiming: alreadyWordTimed
      )
    }
    inFlight[key] = task
    let result = await task.value
    inFlight[key] = nil
    return result
  }

  /// Looks up album & artist metadata for a song. The provider candidate must pass
  /// the same title/artist/duration identity checks used for lyrics, so a loose
  /// keyword hit cannot rename an album.
  // Smartbox has neither timing nor release data. Resolve only matching
  // recordings and recheck the actual credits before comparing releases.
  private func releaseCandidates(_ query: OnlineLyricsQuery, source: OnlineLyricsSource) async -> [ScoredCandidate] {
    let hits: [OnlineLyricsCandidate]
    do {
      hits = try await ReleaseLookup.lookup(source, query)
    } catch {
      CoverAttempt.current?.record(.service)
      return []
    }
    if !hits.isEmpty { CoverAttempt.current?.record(.unconfirmed) }
    return hits.compactMap { item -> ScoredCandidate? in
      guard let score = OnlineLyricsRanker.score(candidate: item, query: query) else { return nil }
      return ScoredCandidate(candidate: item, score: score)
    }.sorted { $0.score > $1.score }
  }

  public func matchMetadata(
    for song: Song,
    ignoreExistingAlbum: Bool = false
  ) async
    -> OnlineMetadataMatch? {
    guard FmusicKit.shared.settings.user.isOnlineMode,
          let baseQuery = makeQuery(for: song)
    else { return nil }
    let cleanAlbum = ignoreExistingAlbum ? "" : (Self.sanitizedAlbum(baseQuery.album) ?? "")
    let query = OnlineLyricsQuery(
      title: baseQuery.title,
      artist: baseQuery.artist,
      album: cleanAlbum,
      duration: baseQuery.duration
    )
    let result = await resolveRelease(query, ignoreExistingAlbum: ignoreExistingAlbum)
    guard !song.managedObject.isDeleted, makeQuery(for: song) == baseQuery else { return nil }
    return result
  }

  func resolveRelease(_ query: OnlineLyricsQuery, ignoreExistingAlbum: Bool = false) async -> OnlineMetadataMatch? {
    var combined = [ScoredCandidate]()
    for source in ReleaseLookup.order {
      guard !Task.isCancelled else { return nil }
      let hits = await releaseCandidates(query, source: source)
      combined += hits
      if let match = await resolveRelease(query, scored: hits, ignoreExistingAlbum: ignoreExistingAlbum) { return match }
    }
    return await resolveRelease(query, scored: combined, ignoreExistingAlbum: ignoreExistingAlbum)
  }

  private func resolveRelease(_ query: OnlineLyricsQuery, scored: [ScoredCandidate], ignoreExistingAlbum: Bool) async -> OnlineMetadataMatch? {
    let minScore = ignoreExistingAlbum ? 70 : 75
    let cleanAlbum = query.album
    var withAlbum = scored.compactMap { entry -> (entry: ScoredCandidate, album: String)? in
      guard let album = Self.sanitizedAlbum(entry.candidate.album),
            cleanAlbum.isEmpty || OnlineLyricsRanker.sameRelease(cleanAlbum, album) else { return nil }
      return (entry, album)
    }
    if !ignoreExistingAlbum, cleanAlbum.isEmpty,
       ScoredCandidate.ambiguousRelease(withAlbum.map(\.entry)) {
      let candidates = withAlbum.map(\.entry)
      guard let release = ScoredCandidate.preferredRelease(candidates, query: query)
        ?? ScoredCandidate.consensusRelease(candidates) else { return nil }
      withAlbum.removeAll { OnlineLyricsRanker.albumKey($0.entry.candidate.album) != release }
    }
    if let best = withAlbum.max(by: { lhs, rhs in
      if lhs.entry.identityScore != rhs.entry.identityScore { return lhs.entry.identityScore < rhs.entry.identityScore }
      return lhs.entry.candidate.source.priorityBonus <
        rhs.entry.candidate.source.priorityBonus
    }), best.entry.identityScore >= minScore {
      let urls = await artworkURLs(
        for: best.album,
        preferred: best.entry,
        in: scored,
        limit: 5
      )
      return OnlineMetadataMatch(
        album: best.album,
        artist: best.entry.candidate.artist.trimmingCharacters(in: .whitespacesAndNewlines),
        source: best.entry.candidate.source,
        score: best.entry.score,
        artworkURL: urls.first,
        artworkURLs: urls
      )
    }

    return nil
  }

  /// Finds a high-confidence cover URL for an existing album whose files lacked
  /// embedded or folder artwork.
  public func matchArtwork(for song: Song, expectedAlbum: String?) async -> URL? {
    await matchArtworkURLs(for: song, expectedAlbum: expectedAlbum).first
  }

  /// Finds ranked high-confidence cover URLs across providers so the caller can
  /// fall back if the top provider's CDN fails to download or returns a bad image.
  public func matchArtworkURLs(for song: Song, expectedAlbum: String?, manualSelection: Bool = false, onlySource: OnlineLyricsSource? = nil) async -> [URL] {
    guard FmusicKit.shared.settings.user.isOnlineMode,
          let baseQuery = makeQuery(for: song)
    else { return [] }
    // Strip placeholder/downloader album tags (e.g. "NetMusic") so they never
    // penalize legitimate online matches.
    let cleanAlbum = Self.sanitizedAlbum(baseQuery.album) ?? ""
    let query = OnlineLyricsQuery(
      title: baseQuery.title,
      artist: baseQuery.artist,
      album: cleanAlbum,
      duration: baseQuery.duration
    )
    let album = expectedAlbum.flatMap(Self.sanitizedAlbum) ?? cleanAlbum
    var results = [URL]()
    for source in onlySource.map({ [$0] }) ?? ReleaseLookup.order {
      guard !Task.isCancelled else { return [] }
      let scored = await releaseCandidates(query, source: source)
      let urls = await covers(scored, query: query, album: album, song: song, manualSelection: manualSelection)
      guard !song.managedObject.isDeleted, makeQuery(for: song) == baseQuery else { return [] }
      for url in urls where !results.contains(url) { results.append(url) }
      if !manualSelection && !results.isEmpty || results.count >= 8 { break }
    }
    return Array(results.prefix(8))
  }

  private func covers(_ scored: [ScoredCandidate], query: OnlineLyricsQuery, album: String, song: Song,
                      manualSelection: Bool) async -> [URL] {
    guard !song.managedObject.isDeleted else { return [] }
    let pool: [ScoredCandidate]
    if !manualSelection, album.isEmpty, ScoredCandidate.ambiguousRelease(scored) {
      guard song.album?.songs.count == 1 else { return [] }
      pool = ScoredCandidate.recordingCovers(scored, query: query)
    } else {
      pool = scored
    }
    guard let best = pool.first(where: { $0.identityScore >= 75 && $0.candidate.source != .lrclib })
    else { return [] }
    let urls = await artworkURLs(for: album, preferred: best, in: pool, limit: manualSelection ? 8 : 5,
                                 manualSelection: manualSelection)
    return urls
  }

  private func artworkURLs(
    for album: String,
    preferred: ScoredCandidate,
    in scored: [ScoredCandidate],
    limit: Int,
    manualSelection: Bool = false
  ) async -> [URL] {
    var entries = [ScoredCandidate]()
    let eligible = scored.filter { $0.permitsArtwork(expectedAlbum: album, manual: manualSelection) }
    if !album.isEmpty {
      if preferred.permitsArtwork(expectedAlbum: album, manual: false) {
        entries.append(preferred)
      }
      entries += eligible.filter {
        guard let name = Self.sanitizedAlbum($0.candidate.album) else { return false }
        return OnlineLyricsRanker.sameRelease(name, album)
      }
    }
    if album.isEmpty || manualSelection { entries += eligible }
    var seenCandidates = Set<String>()
    var seenURLs = Set<String>()
    var urls = [URL]()
    for entry in entries.prefix(12) {
      let key = "\(entry.candidate.source.rawValue)|\(entry.candidate.identifier)"
      guard seenCandidates.insert(key).inserted else { continue }
      let candidate = entry.candidate
      let image: URL?
      if let provider = provider(for: candidate.source) {
        image = await provider.artworkURL(for: candidate)
      } else { image = candidate.artworkURL }
      if let url = image,
         seenURLs.insert(url.absoluteString).inserted {
        urls.append(url)
        if urls.count >= limit { break }
      }
    }
    return urls
  }

  /// LRCLIB carries user-contributed metadata; a few entries embed Swift's
  /// debug description of an optional, e.g. `Optional("不良少年")`.
  private static func sanitizedAlbum(_ raw: String) -> String? {
    var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    for wrapper in ["Optional(\"", "Some(\""] {
      if value.hasPrefix(wrapper), value.hasSuffix("\")") {
        value = String(value.dropFirst(wrapper.count).dropLast(2))
          .trimmingCharacters(in: .whitespacesAndNewlines)
        break
      }
    }
    value = FileSourceLibraryWriter.strippedReleaseSuffix(value)
    guard !value.isEmpty else { return nil }
    if value.hasPrefix("Optional(") || value.hasPrefix("Some(") { return nil }
    switch value.lowercased() {
    case "未知专辑", "未知專輯", "n/a", "nil", "none", "null", "unknown album",
         "netmusic", "netease", "qqmusic", "kugou", "kuwo", "single", "单曲":
      return nil
    default:
      return value
    }
  }

  // MARK: Manual search

  /// Free text search across all providers for the lyrics search page. The results
  /// are not filtered against the current song: the user picks the version to apply.
  public func searchLyrics(keyword: String) async -> [OnlineLyricsSearchResult] {
    let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count >= 2 else { return [] }
    let query = OnlineLyricsQuery(title: trimmed, artist: "", album: "", duration: 0)

    var candidates = [(source: OnlineLyricsSource, index: Int, candidate: OnlineLyricsCandidate)]()
    await withTaskGroup(of: (OnlineLyricsSource, [OnlineLyricsCandidate]).self) { group in
      for provider in providers {
        group.addTask {
          (provider.source, (try? await provider.search(query)) ?? [])
        }
      }
      for await (source, list) in group {
        for (index, candidate) in list.enumerated() {
          candidates.append((source, index, candidate))
        }
      }
    }

    let key = Self.searchKey(trimmed)
    candidates.sort { lhs, rhs in
      let lhsRank = Self.searchRank(lhs.candidate, key: key)
      let rhsRank = Self.searchRank(rhs.candidate, key: key)
      if lhsRank != rhsRank { return lhsRank < rhsRank }
      if lhs.source != rhs.source {
        return Self.manualSourceRank(lhs.source) < Self.manualSourceRank(rhs.source)
      }
      return lhs.index < rhs.index
    }

    // Keep one entry per source: the same title/artist often exists in several
    // providers and the UI filter should still have something to show.
    var seen = Set<String>()
    var results = [OnlineLyricsSearchResult]()
    for entry in candidates {
      let candidate = entry.candidate
      let dedupeKey = [
        entry.source.rawValue,
        Self.searchKey(candidate.title),
        Self.searchKey(candidate.artist),
      ].joined(separator: "|")
      guard seen.insert(dedupeKey).inserted else { continue }
      results.append(OnlineLyricsSearchResult(
        id: "\(entry.source.rawValue):\(candidate.identifier)",
        title: candidate.title,
        artist: candidate.artist,
        album: candidate.album,
        duration: candidate.duration,
        source: entry.source,
        candidate: candidate
      ))
      if results.count >= 40 { break }
    }
    return results
  }

  /// Word timed providers first, plain LRC last.
  private static func manualSourceRank(_ source: OnlineLyricsSource) -> Int {
    switch source {
    case .netease: 0
    case .qqmusic: 1
    case .kugou: 2
    case .lrclib: 3
    case .kuwo, .musicBrainz: 4
    }
  }

  /// Fetches and converts the lyrics of a search result for the preview page.
  public func preview(_ result: OnlineLyricsSearchResult) async -> OnlineLyricsMatch? {
    guard let provider = provider(for: result.candidate.source),
          let payload = try? await provider.lyrics(for: result.candidate),
          let text = OnlineLyricsCacheBuilder.build(from: payload)
    else { return nil }
    return Self.makeMatch(text: text, format: Self.detectFormat(payload.text))
  }

  /// Fetches the lyrics of a search result just far enough to know its native
  /// suffix, so the result list can show YRC/QRC/KRC/LRC before applying.
  public func probeFormat(_ result: OnlineLyricsSearchResult) async -> OnlineLyricsFormat? {
    guard let provider = provider(for: result.candidate.source),
          let payload = try? await provider.lyrics(for: result.candidate)
    else { return nil }
    return Self.detectFormat(payload.text)
  }

  private static func detectFormat(_ text: String) -> OnlineLyricsFormat {
    if QRCFileParser.isQRC(text) { return .qrc }
    if KRCFileParser.isKRC(text) { return .krc }
    if YRCFileParser.isYRC(text) { return .yrc }
    if lrcTimestampPattern?.firstMatch(
      in: text,
      range: NSRange(text.startIndex..., in: text)
    ) != nil {
      return .lrc
    }
    return .txt
  }

  private static let lrcTimestampPattern = try? NSRegularExpression(
    pattern: "^\\[\\d{1,3}:\\d{2}([.:]\\d{1,3})?\\]",
    options: [.anchorsMatchLines]
  )

  /// Writes the lyrics into the fmusic cache and points the song at the new file.
  @discardableResult
  public func apply(_ match: OnlineLyricsMatch, to song: Song, source: String = "手动选择") -> Bool {
    guard store(match.text, for: song, manual: true, source: source) else { return false }
    if let query = makeQuery(for: song) {
      let key = makeKey(for: song, query: query)
      inFlight[key]?.cancel()
      retry.clear(key)
    }
    return true
  }

  private static func makeMatch(
    text: String,
    format: OnlineLyricsFormat, minimumLines: Int = 2
  )
    -> OnlineLyricsMatch? {
    let parsed = LyricsTextParser.parse(text)
    guard let lyrics = parsed.getFirstSyncedLyricsOrUnsyncedAsDefault() else { return nil }

    var rows = [OnlineLyricsMatch.Line]()
    var lineCount = 0
    var isWordTimed = false
    var hasTranslation = false
    for line in lyrics.line {
      let value = line.value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !value.isEmpty else { continue }
      lineCount += 1
      if !line.words.isEmpty { isWordTimed = true }
      rows.append(.init(text: value, isTranslation: false, startMilliseconds: line.start))
      if let translation = line.translation?
        .trimmingCharacters(in: .whitespacesAndNewlines), !translation.isEmpty {
        hasTranslation = true
        rows.append(.init(text: translation, isTranslation: true, startMilliseconds: nil))
      }
    }
    guard lineCount >= minimumLines else { return nil }

    return OnlineLyricsMatch(
      text: text,
      lines: rows,
      isWordTimed: isWordTimed,
      hasTranslation: hasTranslation,
      lineCount: lineCount,
      format: format
    )
  }

  private static func searchKey(_ text: String) -> String {
    text.folding(
      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
      locale: .current
    )
    .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func searchRank(_ candidate: OnlineLyricsCandidate, key: String) -> Int {
    let title = searchKey(candidate.title)
    let artist = searchKey(candidate.artist)
    let tokens = key.split(whereSeparator: \.isWhitespace)
      .map(String.init)
      .filter { $0.count >= 2 }
    if title == key { return 0 }
    // A single-token query is a plain title search; with an artist token the
    // title alone must not outrank the recording the user asked for.
    if tokens.count <= 1 {
      if title.contains(key) || key.contains(title) { return 1 }
    } else if title.contains(key) {
      return 1
    }

    let titleMatches = tokens.contains { title.contains($0) }
    let artistMatches = tokens.contains { artist.contains($0) }
    if titleMatches {
      return artistMatches ? 1 : 2
    }
    if artistMatches { return 3 }
    return 4
  }

  // MARK: Query

  nonisolated static func queryArtist(_ raw: String, title: String) -> String {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    for (left, right) in [("[", "]"), ("【", "】"), ("(", ")"), ("（", "）")] {
      guard text.hasSuffix(right), let start = text.range(of: left, options: .backwards) else { continue }
      let suffix = text[start.upperBound...].dropLast().trimmingCharacters(in: .whitespaces)
      let name = text[..<start.lowerBound].trimmingCharacters(in: .whitespaces)
      if !name.isEmpty && suffix.caseInsensitiveCompare(title) == .orderedSame { return name }
    }
    return text
  }

  private func makeQuery(for song: Song) -> OnlineLyricsQuery? {
    let title = Self.meaningful(
      song.playableManagedObject.title,
      placeholder: "Unknown Title"
    )
    guard !title.isEmpty else { return nil }
    let artist = Self.meaningful(
      song.artistDisplay,
      placeholder: "Unknown Artist"
    )
    let album = Self.meaningful(
      song.album?.managedObject.name,
      placeholder: "Unknown Album"
    )
    let seconds = song.duration > 0 ? song.duration : song.remoteDuration
    let duration = min(Int.max / 1000, max(0, seconds)) * 1000
    return OnlineLyricsQuery(
      title: title,
      artist: Self.queryArtist(artist, title: title),
      album: LibraryHealth.unknown(album, artist: false) ? "" : album,
      duration: duration
    )
  }

  private static func meaningful(_ value: String?, placeholder: String) -> String {
    let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed == placeholder ? "" : trimmed
  }

  private func makeKey(for song: Song, query: OnlineLyricsQuery) -> String {
    [
      song.account?.info.ident ?? "",
      song.id,
      query.title,
      query.artist,
      query.album,
      String(query.duration),
    ].map { "\($0.utf8.count):\($0)" }.joined()
  }

  // MARK: Matching

  private func performMatch(
    song: Song,
    query: OnlineLyricsQuery,
    key: String,
    replacingManual: Bool,
    requireWordTimed: Bool,
    startedWithWordTiming: Bool
  ) async -> Bool {
    let search = await searchResult(for: query)
    guard !Task.isCancelled else { return false }
    let pool = ScoredCandidate.automaticPool(search.candidates)
    let selection = await chooseLyrics(from: pool, requireWordTimed: requireWordTimed)
    guard !Task.isCancelled, !song.managedObject.isDeleted,
          let current = makeQuery(for: song), makeKey(for: song, query: current) == key,
          replacingManual || !hasManualLyrics(for: song) else { return false }
    guard let best = selection.best else {
      retry.record(key, transient: search.failed || selection.failed)
      return false
    }
    // Local indexing may have completed while the provider requests were in flight.
    if !replacingManual {
      if !startedWithWordTiming && hasWordTimedLyrics(for: song) { return false }
      if !best.isWordTimed && hasValidExistingLyrics(for: song) { return false }
    }
    guard store(best.text, for: song, manual: false, source: best.source.displayName) else {
      retry.record(key, transient: true)
      return false
    }
    retry.clear(key)
    return true
  }

  private func searchResult(for query: OnlineLyricsQuery) async
    -> (candidates: [ScoredCandidate], failed: Bool) {
    await withTaskGroup(of: [ScoredCandidate]?.self) { group in
      for provider in providers {
        group.addTask {
          let candidates: [OnlineLyricsCandidate]
          do {
            candidates = try await provider.search(query)
          } catch {
            return nil
          }
          return candidates.compactMap { candidate in
            guard let score = OnlineLyricsRanker.score(candidate: candidate, query: query)
            else { return nil }
            return ScoredCandidate(candidate: candidate, score: score)
          }
        }
      }

      var results = [ScoredCandidate]()
      var failed = false
      for await partial in group {
        guard let partial else { failed = true; continue }
        results.append(contentsOf: partial)
      }
      // Keep each source represented: one provider can return dozens of near-identical
      // results and crowd the others out before their lyrics are ever fetched.
      var kept = [ScoredCandidate]()
      for source in OnlineLyricsSource.allCases {
        kept.append(
          contentsOf: results
            .filter { $0.candidate.source == source }
            .sorted {
              if $0.score != $1.score { return $0.score > $1.score }
              return $0.candidate.identifier < $1.candidate.identifier
            }
            .prefix(6)
        )
      }
      let sorted = kept.sorted {
        if $0.score != $1.score { return $0.score > $1.score }
        if $0.candidate.source == $1.candidate.source { return $0.candidate.identifier < $1.candidate.identifier }
        return $0.candidate.source.rawValue < $1.candidate.source.rawValue
      }
      return (sorted, failed)
    }
  }

  private func chooseLyrics(
    from scored: [ScoredCandidate],
    requireWordTimed: Bool
  ) async
    -> (best: ChosenLyrics?, failed: Bool) {
    guard !scored.isEmpty else { return (nil, false) }

    var inline = [(ScoredCandidate, OnlineLyricsPayload)]()
    var pending = [ScoredCandidate]()
    for candidate in scored {
      if let payload = candidate.candidate.inlineLyrics {
        inline.append((candidate, payload))
      } else {
        pending.append(candidate)
      }
    }

    var fetchTargets = [ScoredCandidate]()
    for source in OnlineLyricsSource.allCases {
      fetchTargets.append(
        contentsOf: pending.filter { $0.candidate.source == source }.prefix(2)
      )
    }

    var fetched = [(ScoredCandidate, OnlineLyricsPayload)]()
    var failed = false
    await withTaskGroup(of: (ScoredCandidate, OnlineLyricsPayload?, Bool).self) { group in
      for candidate in fetchTargets {
        guard let provider = provider(for: candidate.candidate.source) else { continue }
        group.addTask {
          do { return (candidate, try await provider.lyrics(for: candidate.candidate), false) }
          catch { return (candidate, nil, true) }
        }
      }
      for await (candidate, payload, error) in group {
        if error { failed = true }
        if let payload { fetched.append((candidate, payload)) }
      }
    }

    // Evaluate in search order so equal scores never depend on network timing.
    var best: ChosenLyrics?
    for candidate in scored {
      guard let payload = (inline + fetched).first(where: {
        $0.0.candidate.source == candidate.candidate.source &&
          $0.0.candidate.identifier == candidate.candidate.identifier
      })?.1 else { continue }
      guard let chosen = evaluate(payload: payload, candidate: candidate) else { continue }
      if requireWordTimed, !chosen.isWordTimed { continue }
      if chosen.score > (best?.score ?? Int.min) { best = chosen }
    }
    return (best, failed)
  }

  private func evaluate(payload: OnlineLyricsPayload, candidate: ScoredCandidate) -> ChosenLyrics? {
    guard let text = OnlineLyricsCacheBuilder.build(from: payload) else { return nil }
    let lyricsList = LyricsTextParser.parse(text)
    guard let lyrics = lyricsList.getFirstSyncedLyricsOrUnsyncedAsDefault() else { return nil }
    let lineCount = lyrics.line
      .filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      .count
    guard lineCount >= 2 else { return nil }

    var score = candidate.score
    score += lyrics.synced ? 12 : -8
    let wordTimed = lyrics.line.contains(where: { !$0.words.isEmpty })
    if wordTimed {
      score += 18
    }
    let translated = lyrics.line.contains(where: {
      !($0.translation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    })
    if translated {
      score += 8
    }
    os_log(
      "candidate %{public}@ %{public}@ base=%d final=%d lines=%d word=%d trans=%d",
      log: onlineLyricsLog,
      type: .info,
      candidate.candidate.source.rawValue,
      candidate.candidate.title,
      candidate.score,
      score,
      lyrics.line.count,
      wordTimed ? 1 : 0,
      translated ? 1 : 0
    )
    return ChosenLyrics(source: candidate.candidate.source, text: text, score: score, isWordTimed: wordTimed)
  }

  private func provider(for source: OnlineLyricsSource) -> (any OnlineLyricsProvider)? {
    providers.first { $0.source == source }
  }

  // MARK: Storage

  private static func digest(_ text: String) -> String {
    Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
  }

  public func currentText(for song: Song) -> String? {
    let cache = CacheFileManager.shared
    guard let path = cache.manualLyricsPath(for: song) ?? song.lyricsRelFilePath,
          let url = cache.getAbsolutefmusicPath(relFilePath: path),
          let data = try? Data(contentsOf: url, options: .mappedIfSafe),
          data.count <= 2 * 1024 * 1024 else { return nil }
    return LyricsSidecarReader.text(from: data)
  }

  public func origin(for song: Song) -> String {
    guard let text = currentText(for: song), let account = song.account else { return "暂无歌词" }
    let key = LibraryPreferences.key(account.info, "lyricsOrigin", song.id)
    let record = UserDefaults.standard.dictionary(forKey: key)
    if record?["digest"] as? String == Self.digest(text), let name = record?["source"] as? String {
      return name
    }
    return hasManualLyrics(for: song) ? "手动选择" : "本地或历史缓存"
  }

  public static func importedMatch(_ data: Data, suffix: String) -> OnlineLyricsMatch? {
    guard data.count <= 2 * 1024 * 1024, let format = OnlineLyricsFormat(rawValue: suffix.uppercased()),
          let text = LyricsSidecarReader.text(from: data), !text.contains("\0") else { return nil }
    let clean = text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
    return makeMatch(text: clean, format: format, minimumLines: 1)
  }

  public func setLocked(_ locked: Bool, for song: Song) -> Bool {
    guard let text = currentText(for: song), !song.managedObject.isDeleted else { return false }
    let name = origin(for: song)
    if let query = makeQuery(for: song) {
      let key = makeKey(for: song, query: query)
      inFlight[key]?.cancel()
      retry.clear(key)
    }
    return store(text, for: song, manual: locked, source: name)
  }

  public static func exportLyrics(_ text: String) -> (text: String, suffix: String)? {
    guard let lyrics = LyricsTextParser.parse(text).getFirstSyncedLyricsOrUnsyncedAsDefault() else { return nil }
    var rows = [String]()
    if lyrics.offset != 0 { rows.append("[offset:\(lyrics.offset)]") }
    var synced = false
    for line in lyrics.line where !line.value.isEmpty {
      var prefix = ""
      if let ms = line.start {
        synced = true
        prefix = String(format: "[%02d:%02d.%03d]", ms / 60000, ms / 1000 % 60, ms % 1000)
      }
      var row = prefix + line.value
      if let translation = line.translation, !translation.isEmpty { row += "\t" + translation }
      rows.append(row)
    }
    guard !rows.isEmpty else { return nil }
    return (rows.joined(separator: "\n"), synced ? "lrc" : "txt")
  }

  public func fillAbsentLyrics(_ info: AccountInfo) async -> (added: Int, total: Int) {
    let library = FmusicKit.shared.storage.main.library
    let songs = library.getSongs(for: library.getAccount(info: info))
    var total = 0
    var added = 0
    for (index, song) in songs.enumerated() {
      if index.isMultiple(of: 32) { await Task.yield() }
      if Task.isCancelled || !FmusicKit.shared.settings.user.isOnlineMode ||
        FmusicKit.shared.storage.settings.accounts.active != info { break }
      guard !song.managedObject.isDeleted, !hasManualLyrics(for: song),
            !hasValidExistingLyrics(for: song) else { continue }
      total += 1
      if await matchLyrics(for: song, force: true) { added += 1 }
      await Task.yield()
    }
    return (added, total)
  }

  private func store(_ text: String, for song: Song, manual: Bool, source: String) -> Bool {
    guard !song.managedObject.isDeleted,
          text.utf8.count <= 2 * 1024 * 1024,
          let account = song.account,
          let relFilePath = CacheFileManager.shared.createRelPath(forLyricsOf: song, manual: manual),
          let absoluteFilePath = CacheFileManager.shared
          .getAbsolutefmusicPath(relFilePath: relFilePath)
    else { return false }

    let fileManager = CacheFileManager.shared
    fileManager.createDirectoryIfNeeded(at: absoluteFilePath.deletingLastPathComponent())
    do {
      try fileManager.writeDataExcludedFromBackup(
        data: Data(text.utf8),
        to: absoluteFilePath,
        accountInfo: account.info
      )
    } catch {
      os_log(
        "Online lyrics: write failed: %{public}@",
        log: FmusicKit.shared.log,
        type: .error,
        error.localizedDescription
      )
      return false
    }

    if !manual, let old = fileManager.manualLyricsPath(for: song),
       let url = fileManager.getAbsolutefmusicPath(relFilePath: old) {
      do { try fileManager.removeItem(at: url, accountInfo: account.info) }
      catch { return false }
    }
    let key = LibraryPreferences.key(account.info, "lyricsOrigin", song.id)
    UserDefaults.standard.set(["source": source, "digest": Self.digest(text)], forKey: key)
    song.lyricsRelFilePath = relFilePath
    FmusicKit.shared.storage.main.saveContext()
    FmusicKit.shared.notificationHandler.post(
      name: .onlineLyricsDidUpdate,
      object: nil,
      userInfo: ["songID": song.id]
    )
    return true
  }
}
