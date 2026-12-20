//
//  NowPlaying+AppKit.swift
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

#if os(macOS)
import MediaPlayer
import Foundation

@MainActor
final class MacNowPlayingCenter: NowPlayingCenter {
  private let publicCenter: any NowPlayingCenter
  #if FMUSIC_LEGACY_MEDIA_REMOTE
  private let legacy = LegacyMediaRemote()
  #endif
  private var publishedAt: TimeInterval = 0
  private var publishedPosition: Double = 0

  // macOS extrapolates from the last published position. Republishing artwork
  // on each clock tick can restart the Control Center cover transition.
  static func canInterpolate(_ old: [String: Any], _ next: [String: Any],
                             position: Double, interval: TimeInterval) -> Bool {
    guard let rate = old[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber,
          let elapsed = next[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? NSNumber,
          abs(elapsed.doubleValue - (position + interval * rate.doubleValue)) < 0.75 else { return false }
    func identity(_ info: [String: Any]) -> NSDictionary {
      var fields = info
      fields.removeValue(forKey: MPNowPlayingInfoPropertyElapsedPlaybackTime)
      if fields[NowPlayingInfoKey.artworkIdentifier] != nil {
        fields.removeValue(forKey: MPMediaItemPropertyArtwork)
        fields.removeValue(forKey: NowPlayingInfoKey.artworkData)
      }
      return fields as NSDictionary
    }
    return identity(old).isEqual(identity(next))
  }

  private var storedInfo: [String: Any]?
  private var storedState: NowPlayingPlaybackState = .stopped

  init(publicCenter: any NowPlayingCenter = MediaPlayerNowPlayingCenter()) {
    self.publicCenter = publicCenter
  }

  // MARK: - NowPlayingCenter

  var nowPlayingInfo: [String: Any]? {
    get { storedInfo }
    set {
      let now = ProcessInfo.processInfo.systemUptime
      if let previous = storedInfo, let next = newValue,
         Self.canInterpolate(previous, next, position: publishedPosition, interval: now - publishedAt) {
        storedInfo = next
        return
      }
      publishedAt = now
      publishedPosition = (newValue?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? NSNumber)?.doubleValue ?? 0
      storedInfo = newValue
      #if FMUSIC_LEGACY_MEDIA_REMOTE
      if legacy.publish(newValue) { return }
      #endif
      var publicInfo = newValue
      publicInfo?.removeValue(forKey: NowPlayingInfoKey.artworkData)
      publicInfo?.removeValue(forKey: NowPlayingInfoKey.artworkIdentifier)
      publicCenter.nowPlayingInfo = publicInfo
    }
  }

  var playbackState: NowPlayingPlaybackState {
    get { storedState }
    set {
      storedState = newValue
      publicCenter.playbackState = newValue
      // The accompanying metadata update already includes rate and position.
    }
  }

}

#if FMUSIC_LEGACY_MEDIA_REMOTE
import Darwin

// Local compatibility builds only. Resolve the publisher before registering.
@MainActor
final class LegacyMediaRemote {
  private typealias SetBooleanFunction = @convention(c) (UInt8) -> Void
  private typealias SetInfoFunction = @convention(c) (CFDictionary?) -> Void
  private var setNowPlayingInfo: SetInfoFunction?

  init() {
    guard let handle = dlopen(
      "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",
      RTLD_LAZY
    ) else { return }

    guard let send = dlsym(handle, "MRMediaRemoteSetNowPlayingInfo"),
          let register = dlsym(handle, "MRMediaRemoteSetCanBeNowPlayingApplication") else {
      dlclose(handle)
      return
    }
    setNowPlayingInfo = unsafeBitCast(send, to: SetInfoFunction.self)
    unsafeBitCast(register, to: SetBooleanFunction.self)(1)
  }

  func publish(_ info: [String: Any]?) -> Bool {
    guard let setNowPlayingInfo else { return false }
    setNowPlayingInfo(info.map { Self.mediaRemoteInfo(from: $0) as CFDictionary })
    return true
  }

  /// Maps the MediaPlayer keys the shared core produces to the keys MediaRemote expects.
  static func mediaRemoteInfo(from info: [String: Any]) -> [String: Any] {
    var result: [String: Any] = [:]
    if let title = info[MPMediaItemPropertyTitle] as? String {
      result["kMRMediaRemoteNowPlayingInfoTitle"] = title
    }
    if let artist = info[MPMediaItemPropertyArtist] as? String {
      result["kMRMediaRemoteNowPlayingInfoArtist"] = artist
    }
    if let album = info[MPMediaItemPropertyAlbumTitle] as? String {
      result["kMRMediaRemoteNowPlayingInfoAlbum"] = album
    }
    if let duration = info[MPMediaItemPropertyPlaybackDuration] as? NSNumber {
      result["kMRMediaRemoteNowPlayingInfoDuration"] = duration
    }
    if let elapsed = info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? NSNumber {
      result["kMRMediaRemoteNowPlayingInfoElapsedTime"] = elapsed
    }
    if let rate = info[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber {
      result["kMRMediaRemoteNowPlayingInfoPlaybackRate"] = rate
    }
    if let isStreaming = info[MPNowPlayingInfoPropertyIsLiveStream] as? NSNumber {
      result["kMRMediaRemoteNowPlayingInfoIsStreaming"] = isStreaming
    }
    if let mediaType = info[MPNowPlayingInfoPropertyMediaType] as? NSNumber {
      result["kMRMediaRemoteNowPlayingInfoMediaType"] = mediaType
    }
    if let id = info[MPMediaItemPropertyPersistentID] as? NSNumber {
      result["kMRMediaRemoteNowPlayingInfoUniqueIdentifier"] = id
    }
    if let artworkData = info[NowPlayingInfoKey.artworkData] as? Data, !artworkData.isEmpty {
      if let identifier = info[NowPlayingInfoKey.artworkIdentifier] as? String {
        result["kMRMediaRemoteNowPlayingInfoArtworkIdentifier"] = identifier
      }
      result["kMRMediaRemoteNowPlayingInfoArtworkData"] = artworkData as NSData
      result["kMRMediaRemoteNowPlayingInfoArtworkMIMEType"] = artworkData.starts(with: [0xff, 0xd8]) ? "image/jpeg" : "image/png"
    }
    return result
  }
}
#endif
#endif
