//
//  NowPlayingInfoCenterHandler.swift
//  fmusicKit
//
//  Created by Maximilian Bauer on 23.11.21.
//  Copyright (c) 2021 Maximilian Bauer. All rights reserved.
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

import Foundation
import MediaPlayer
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
  import AppKit
  import CryptoKit
#endif

// MARK: - NowPlayingInfoCenterHandler

@MainActor
public class NowPlayingInfoCenterHandler {
  private let musicPlayer: AudioPlayer
  private let backendAudioPlayer: BackendAudioPlayer
  private let storage: PersistentStorage
  private var nowPlayingCenter: NowPlayingCenter
  private let getArtworkDownloaderCB: GetArtworkDownloadManagerCallback
  private var accountNotificationHandler: AccountNotificationHandler?
  /// Last position pushed to the system; the full metadata/artwork push is expensive.
  private var lastPushedElapsedTime: Double = .nan
  private var artworkTask: Task<Void, Never>?
  #if canImport(AppKit) && !targetEnvironment(macCatalyst)
    private var encodedCover: (track: UInt64, path: String?, image: PlatformImage, data: Data, identifier: String)?

    static func trackIdentifier(_ uri: String) -> UInt64 {
      SHA256.hash(data: Data(uri.utf8)).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    @concurrent
    static func encodeCover(_ pixels: CGImage) async -> (Data, String)? {
      guard !Task.isCancelled else { return nil }
      guard let data = PlatformImages.jpegData(from: pixels, quality: 0.86)
        ?? NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:]) else { return nil }
      return (data, Data(SHA256.hash(data: data)).base64EncodedString())
    }
  #endif

  init(
    musicPlayer: AudioPlayer,
    backendAudioPlayer: BackendAudioPlayer,
    nowPlayingCenter: NowPlayingCenter,
    storage: PersistentStorage,
    notificationHandler: EventNotificationHandler,
    getArtworkDownloaderCB: @escaping GetArtworkDownloadManagerCallback,
    getPlayableDownloaderCB: @escaping GetPlayableDownloadManagerCallback
  ) {
    self.musicPlayer = musicPlayer
    self.backendAudioPlayer = backendAudioPlayer
    self.nowPlayingCenter = nowPlayingCenter
    self.storage = storage
    self.getArtworkDownloaderCB = getArtworkDownloaderCB

    nowPlayingCenter.playbackState = .stopped

    self.accountNotificationHandler = AccountNotificationHandler(
      storage: storage,
      notificationHandler: notificationHandler
    )
    accountNotificationHandler?.registerCallbackForAllAccounts { [weak self] accountInfo in
      guard let self else { return }
      notificationHandler.register(
        self,
        selector: #selector(downloadFinishedSuccessful(notification:)),
        name: .downloadFinishedSuccess,
        object: getArtworkDownloaderCB(accountInfo)
      )
      notificationHandler.register(
        self,
        selector: #selector(downloadFinishedSuccessful(notification:)),
        name: .downloadFinishedSuccess,
        object: getPlayableDownloaderCB(accountInfo)
      )
    }
    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(refreshCurrentArtwork),
        name: .librarySongsSynced,
        object: nil
      )
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(refreshCurrentArtwork),
        name: Notification.Name("fmusic.mac.appIconChanged"),
        object: nil
      )
    #endif
  }

  /// MediaPlayer requests images on its own queue. Both the initial and the
  /// asynchronously decoded cover must be usable outside the main actor.
  static func systemArtwork(_ image: PlatformImage) -> MPMediaItemArtwork {
    MPMediaItemArtwork(boundsSize: image.size, requestHandler: { @Sendable _ in image })
  }

  private func updateNowPlayingInfo(playable: AbstractPlayable) {
    let albumTitle = playable.asSong?.album?.name ?? ""
    let nowPlaying = displayNowPlayingInfo(for: playable)

    artworkTask?.cancel()
    var artworkImage = PlatformImages.empty
    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
      var coverPath: String?
    #endif
    if let accountInfo = playable.account?.info {
      #if canImport(UIKit)
        artworkImage = LibraryEntityImage.getImageToDisplayImmediately(
          libraryEntity: playable,
          themePreference: storage.settings.accounts.getSetting(accountInfo).read.themePreference,
          artworkDisplayPreference: storage.settings.accounts.getSetting(accountInfo).read
            .artworkDisplayPreference,
          useCache: true
        )
      #elseif canImport(AppKit)
        let setting = storage.settings.accounts.getSetting(accountInfo).read
        coverPath = playable.imagePath(setting: setting.artworkDisplayPreference)
        if let imagePath = coverPath,
           let loaded = ArtworkImageLoader.cachedImage(atPath: imagePath, maxPixelSize: 512)
             ?? ArtworkImageLoader.cachedImage(atPath: imagePath, maxPixelSize: 160) {
          artworkImage = loaded
        } else if let appIcon = NSApp?.applicationIconImage, appIcon.size.width > 0 {
          artworkImage = appIcon
        }
      #endif
      if let artwork = playable.artwork {
        getArtworkDownloaderCB(accountInfo).download(object: artwork)
      }
    } else {
      #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        if let appIcon = NSApp?.applicationIconImage, appIcon.size.width > 0 {
          artworkImage = appIcon
        }
      #endif
    }

    let concurrentSafeArtworkImage = artworkImage
    let elapsedTime = backendAudioPlayer.elapsedTime
    var nowPlayingInfo: [String: Any] = [
      MPNowPlayingInfoPropertyMediaType: NSNumber(value: MPNowPlayingInfoMediaType.audio.rawValue),
      MPNowPlayingInfoPropertyServiceIdentifier: FmusicKit.name,

      MPMediaItemPropertyIsCloudItem: !playable.isCached,
      MPMediaItemPropertyTitle: nowPlaying.title,
      MPMediaItemPropertyAlbumTitle: albumTitle,
      MPMediaItemPropertyArtist: nowPlaying.artist,

      MPMediaItemPropertyPlaybackDuration: backendAudioPlayer.duration,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedTime,
      MPNowPlayingInfoPropertyIsLiveStream: playable.isRadio,

      MPNowPlayingInfoPropertyDefaultPlaybackRate: NSNumber(value: 1.0),
      MPNowPlayingInfoPropertyPlaybackRate: NSNumber(
        value: backendAudioPlayer.playbackRate
          .asDouble
      ),

      MPMediaItemPropertyArtwork: Self.systemArtwork(concurrentSafeArtworkImage),
    ]
    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
    // Publish timing immediately. Only merge artwork into the latest metadata,
    // since playback may have advanced while the cover was being decoded.
    let trackID = playable.objectID
    let track = Self.trackIdentifier(trackID.uriRepresentation().absoluteString)
    if !backendAudioPlayer.isPlaying {
      nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = NSNumber(value: 0)
    }
    nowPlayingInfo[MPMediaItemPropertyPersistentID] = NSNumber(value: track)
    if let cached = encodedCover, cached.track == track, cached.path == coverPath {
      nowPlayingInfo[MPMediaItemPropertyArtwork] = Self.systemArtwork(cached.image)
      nowPlayingInfo[NowPlayingInfoKey.artworkData] = cached.data
      nowPlayingInfo[NowPlayingInfoKey.artworkIdentifier] = cached.identifier
    } else {
      encodedCover = nil
      // Do not let the system cache the app icon as the new track's cover.
      if coverPath != nil { nowPlayingInfo.removeValue(forKey: MPMediaItemPropertyArtwork) }
    }
    artworkTask = Task { [weak self] in
      var image = concurrentSafeArtworkImage
      if let path = coverPath {
        guard let loaded = await ArtworkImageLoader.imageAsync(atPath: path, maxPixelSize: 512) else { return }
        image = loaded
      }
      guard !Task.isCancelled, self?.encodedCover?.image !== image,
            let pixels = image.platformCGImage,
            let (bytes, identifier) = await Self.encodeCover(pixels),
            let self, !Task.isCancelled, self.musicPlayer.currentlyPlaying?.objectID == trackID,
            var info = self.nowPlayingCenter.nowPlayingInfo,
            (info[MPMediaItemPropertyPersistentID] as? NSNumber)?.uint64Value == track else { return }
      self.encodedCover = (track, coverPath, image, bytes, identifier)
      info[MPMediaItemPropertyArtwork] = Self.systemArtwork(image)
      info[NowPlayingInfoKey.artworkData] = bytes
      info[NowPlayingInfoKey.artworkIdentifier] = identifier
      info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = self.backendAudioPlayer.elapsedTime
      self.nowPlayingCenter.nowPlayingInfo = info
    }
    #endif
    nowPlayingCenter.nowPlayingInfo = nowPlayingInfo
    lastPushedElapsedTime = elapsedTime
  }

  private func displayNowPlayingInfo(for playable: AbstractPlayable) -> RadioNowPlayingInfo {
    if playable.isRadio,
       let radioInfo = musicPlayer.currentRadioNowPlaying,
       !radioInfo.isEmpty {
      return radioInfo
    }
    return RadioNowPlayingInfo(title: playable.title, artist: playable.creatorName)
  }

  @objc
  private func downloadFinishedSuccessful(notification: Notification) {
    guard let downloadNotification = DownloadNotification.fromNotification(notification),
          let curPlayable = musicPlayer.currentlyPlaying
    else { return }
    if curPlayable.uniqueID == downloadNotification.id || curPlayable.artwork?.uniqueID == downloadNotification.id {
      updateNowPlayingInfo(playable: curPlayable)
    }
  }

  #if canImport(AppKit) && !targetEnvironment(macCatalyst)
    @objc
    private func refreshCurrentArtwork() {
      guard let curPlayable = musicPlayer.currentlyPlaying else { return }
      updateNowPlayingInfo(playable: curPlayable)
    }
  #endif
}

// MARK: MusicPlayable

extension NowPlayingInfoCenterHandler: MusicPlayable {
  public func didStartPlayingFromBeginning() {}

  public func didStartPlaying() {
    if let curPlayable = musicPlayer.currentlyPlaying {
      updateNowPlayingInfo(playable: curPlayable)
    }
    nowPlayingCenter.playbackState = .playing
  }

  public func didPause() {
    if let curPlayable = musicPlayer.currentlyPlaying {
      updateNowPlayingInfo(playable: curPlayable)
    }
    nowPlayingCenter.playbackState = .paused
  }

  public func didStopPlaying() {
    artworkTask?.cancel()
    artworkTask = nil
    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
      encodedCover = nil
    #endif
    nowPlayingCenter.nowPlayingInfo = nil
    nowPlayingCenter.playbackState = .stopped
  }

  public func didElapsedTimeChange() {
    pushElapsedTime(force: false)
  }

  /// Updates only the position/rate keys; the system interpolates the position itself.
  private func pushElapsedTime(force: Bool) {
    guard let curPlayable = musicPlayer.currentlyPlaying else { return }
    guard var info = nowPlayingCenter.nowPlayingInfo else {
      updateNowPlayingInfo(playable: curPlayable)
      return
    }
    // Refreshing the whole metadata and artwork every tick only burns CPU
    // (MediaRemote even re-encodes the artwork image).
    let elapsed = backendAudioPlayer.elapsedTime
    guard elapsed.isFinite, force || abs(elapsed - lastPushedElapsedTime) >= 1.0 else { return }
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
    info[MPNowPlayingInfoPropertyPlaybackRate] = NSNumber(
      value: backendAudioPlayer.playbackRate.asDouble
    )
    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
      if !backendAudioPlayer.isPlaying { info[MPNowPlayingInfoPropertyPlaybackRate] = NSNumber(value: 0) }
    #endif
    nowPlayingCenter.nowPlayingInfo = info
    lastPushedElapsedTime = elapsed
  }

  public func didPlaylistChange() {}

  public func didArtworkChange() {
    if let playable = musicPlayer.currentlyPlaying, nowPlayingCenter.nowPlayingInfo != nil {
      updateNowPlayingInfo(playable: playable)
    }
  }

  public func didNowPlayingInfoChange() {
    if let curPlayable = musicPlayer.currentlyPlaying {
      updateNowPlayingInfo(playable: curPlayable)
    }
  }

  public func didShuffleChange() {}

  public func didRepeatChange() {}

  public func didPlaybackRateChange() {
    pushElapsedTime(force: true)
  }
}
