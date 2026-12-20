//
//  ArtworkImageLoader.swift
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

import CoreGraphics
import Foundation
import ImageIO
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#endif

/// Share work while it is running. Cancelling one cell must not cancel another cell's image.
@MainActor
final class ArtworkRequests<Key: Hashable & Sendable, Value: Sendable> {
  private var consumers = [Key: Set<UUID>]()
  private let limit: Int
  private var running = 0
  private var waiting = [CheckedContinuation<Void, Never>]()

  init(limit: Int = 4) { self.limit = max(1, limit) }

  private func acquire() async {
    if running < limit { running += 1; return }
    await withCheckedContinuation { waiting.append($0) }
  }

  private func release() {
    if waiting.isEmpty { running -= 1 }
    else { waiting.removeFirst().resume() }
  }

  private func drop(_ id: UUID, for key: Key) {
    guard consumers[key]?.remove(id) != nil, consumers[key]?.isEmpty == true else { return }
    consumers[key] = nil
    pending.removeValue(forKey: key)?.cancel()
  }

  private var pending: [Key: Task<Value?, Never>] = [:]
  private var generation = 0

  func value(for key: Key, load: @escaping @MainActor () async -> Value?) async -> Value? {
    guard !Task.isCancelled else { return nil }
    let started = generation
    let id = UUID()
    consumers[key, default: []].insert(id)
    let task: Task<Value?, Never>
    if let existing = pending[key] {
      task = existing
    } else {
      task = Task {
        guard !Task.isCancelled else { return nil }
        await acquire()
        defer { release() }
        guard !Task.isCancelled else { return nil }
        return await load()
      }
      pending[key] = task
    }
    let result = await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      Task { @MainActor in self.drop(id, for: key) }
    }
    drop(id, for: key)
    guard !Task.isCancelled, generation == started else { return nil }
    return result
  }

  func cancelAll() {
    generation += 1
    for task in pending.values { task.cancel() }
    pending.removeAll()
    consumers.removeAll()
  }
}

/// Platform-neutral artwork loading shared by the UIKit and AppKit front-ends.
///
/// Both apps render the same cached artwork files and the same generated placeholders,
/// so the decode/downsample/cache logic lives in the core and only returns
/// `PlatformImage` values.
@MainActor
public enum ArtworkImageLoader {
  private static let requests = ArtworkRequests<String, PlatformImage>()
  private static let cache: NSCache<NSString, PlatformImage> = {
    let cache = NSCache<NSString, PlatformImage>()
    cache.countLimit = 300
    cache.totalCostLimit = 32 * 1024 * 1024
    return cache
  }()

  nonisolated public static let maxArtworkPixelSize = 1024

  /// Generated placeholder artwork from the package asset catalog (theme + entity type).
  public static func generatedImage(
    theme: ThemePreference,
    artworkType: ArtworkType
  )
    -> PlatformImage {
    if let asset = PlatformImages.asset(named: "\(theme.description)\(artworkType.description)") {
      return asset
    }
    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
      if let rendered = renderedGeneratedImage(theme: theme, artworkType: artworkType) {
        return rendered
      }
    #endif
    return PlatformImages.empty
  }

  #if canImport(AppKit) && !targetEnvironment(macCatalyst)
    private static var generatedImageCache: [String: PlatformImage] = [:]

    /// Draws the placeholder exactly like the Catalyst `UIImage.generateArtwork` helper:
    /// grey light/dark background plus the theme tinted artwork type symbol, or the
    /// inverted colours for playlists. The imagesets in the package catalog only ship
    /// 3x renditions, which `actool` drops for the macOS SDK, so AppKit renders them.
    private static func renderedGeneratedImage(
      theme: ThemePreference,
      artworkType: ArtworkType
    )
      -> PlatformImage? {
      let appearance = NSApp?.effectiveAppearance ?? NSApplication.shared.effectiveAppearance
      let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
      let key = "\(theme.rawValue)-\(artworkType.description)-\(isDark)"
      if let cached = generatedImageCache[key] {
        return cached
      }

      let side = CGFloat(ArtworkIconSizeType.defaultSize)
      guard side > 0 else { return nil }
      let largeIconTypes: [ArtworkType] = [.album, .artist, .folder, .genre, .podcast, .radio]
      let iconSizeType: ArtworkIconSizeType = largeIconTypes.contains(artworkType) ? .big : .small
      let switchColors = artworkType == .playlist
      let grayScale: CGFloat = isDark ? 0.15 : 0.85
      let grayColor = NSColor(white: grayScale, alpha: 1)
      let backgroundColor = switchColors ? theme.asColor : grayColor
      let iconTintColor = switchColors ? grayColor : theme.asColor
      let iconInset = iconSizeType.rawValue
      let icon = artworkType.image.asPlatformImage.platformTinted(with: iconTintColor)

      let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
        backgroundColor.setFill()
        rect.fill()
        icon.draw(
          in: rect.insetBy(dx: iconInset, dy: iconInset),
          from: .zero,
          operation: .sourceOver,
          fraction: 1
        )
        return true
      }
      generatedImageCache[key] = image
      return image
    }
  #endif

  /// The image to display for a library entity: the cached artwork file when available,
  /// otherwise the generated placeholder for the entity's type.
  public static func image(
    for libraryEntity: AbstractLibraryEntity,
    themePreference: ThemePreference,
    artworkDisplayPreference: ArtworkDisplayPreference,
    maxPixelSize: Int = maxArtworkPixelSize,
    useCache: Bool = true
  )
    -> PlatformImage {
    let entityImagePath = libraryEntity.imagePath(setting: artworkDisplayPreference)
    if let entityImagePath,
       let loaded = image(atPath: entityImagePath, maxPixelSize: maxPixelSize, useCache: useCache) {
      return loaded
    }
    return generatedImage(
      theme: themePreference,
      artworkType: libraryEntity.getDefaultArtworkType()
    )
  }

  /// The image for a raw artwork file path (no generated fallback).
  public static func image(
    atPath path: String,
    maxPixelSize: Int = maxArtworkPixelSize,
    useCache: Bool = true
  )
    -> PlatformImage? {
    guard maxPixelSize > 0 else { return nil }
    let cacheKey = "\(path)#\(maxPixelSize)" as NSString
    if useCache, let cached = cache.object(forKey: cacheKey) {
      return cached
    }
    guard let loaded = downsampledImage(atPath: path, maxPixelSize: maxPixelSize) else { return nil }
    if useCache {
      cache.setObject(loaded, forKey: cacheKey, cost: decodedCost(of: loaded))
    }
    return loaded
  }

  /// Memory-only lookup for reusable cells. A miss never touches disk.
  public static func cachedImage(atPath path: String, maxPixelSize: Int) -> PlatformImage? {
    cache.object(forKey: "\(path)#\(maxPixelSize)" as NSString)
  }

  /// Loads an artwork file off the main thread (for image views that can update later).
  public static func imageAsync(
    atPath path: String,
    maxPixelSize: Int = maxArtworkPixelSize,
    useCache: Bool = true
  ) async
    -> PlatformImage? {
    guard !Task.isCancelled, maxPixelSize > 0 else { return nil }
    if !useCache {
      let image = await loadDownsampledImage(atPath: path, maxPixelSize: maxPixelSize)
      return Task.isCancelled ? nil : image
    }
    if let cached = cachedImage(atPath: path, maxPixelSize: maxPixelSize) { return cached }
    let key = "\(path)#\(maxPixelSize)"
    return await requests.value(for: key) {
      guard let image = await loadDownsampledImage(atPath: path, maxPixelSize: maxPixelSize),
            !Task.isCancelled else { return nil }
      cache.setObject(image, forKey: key as NSString, cost: decodedCost(of: image))
      return image
    }
  }

  /// Clears the shared artwork cache (memory pressure / account switch).
  public static func clearCache() {
    requests.cancelAll()
    cache.removeAllObjects()
    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
      generatedImageCache.removeAll()
    #endif
  }

  // MARK: - Decoding

  @concurrent
  private static func loadDownsampledImage(
    atPath path: String,
    maxPixelSize: Int
  ) async
    -> PlatformImage? {
    downsampledImage(atPath: path, maxPixelSize: maxPixelSize)
  }

  nonisolated private static func downsampledImage(
    atPath path: String,
    maxPixelSize: Int
  )
    -> PlatformImage? {
    let url = URL(fileURLWithPath: path)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
      return nil
    }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    guard let downsampled = CGImageSourceCreateThumbnailAtIndex(
      source,
      0,
      options as CFDictionary
    ) else {
      return nil
    }
    return PlatformImages.bitmap(cgImage: downsampled)
  }

  nonisolated private static func decodedCost(of image: PlatformImage) -> Int {
    guard let cgImage = image.platformCGImage else { return 0 }
    return cgImage.bytesPerRow * cgImage.height
  }
}
