//
//  BackendAudioPlayer.swift
//  fmusicKit
//
//  Created by Maximilian Bauer on 09.03.19.
//  Copyright (c) 2019 Maximilian Bauer. All rights reserved.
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

import AudioStreaming
import AVFoundation
import Foundation
import os.log

// MARK: - BackendAudioPlayerNotifiable

@MainActor
protocol BackendAudioPlayerNotifiable {
  func didElapsedTimeChange()
  func didLyricsTimeChange(time: CMTime) // high refresh count
  func stop()
  func playPrevious()
  func playNext()
  func didItemFinishedPlaying()
  func notifyItemPreparationFinished()
  func playbackFailed(_ reason: PlaybackFailure, for item: AbstractPlayable, advance: Bool)
  func notifyErrorOccurred(error: Error)
  func didReadStreamMetadata(_ metadata: [String: String])
}

// MARK: - AudioStreamingPlayer

public class AudioStreamingPlayer: AudioStreaming.AudioPlayer {
  public func elapsedTime() -> Double {
    progress
  }

  public func getState() -> AudioStreaming.AudioPlayerState {
    state
  }
}

// MARK: - PlayType

public enum PlayType {
  case stream
  case cache
}

public typealias CreateAudioStreamingPlayerCallback = () -> AudioStreamingPlayer
public typealias TriggerReinsertPlayableCallback = @MainActor () -> ()
typealias NextPlayablePreloadCallback = () -> AbstractPlayable?

// MARK: - BackendAudioQueueType

enum BackendAudioQueueType {
  case play
  case queue
}

// MARK: - BackendAudioPlayer

@MainActor
class BackendAudioPlayer: NSObject {
  private let getPlayableDownloaderCB: GetPlayableDownloadManagerCallback
  private let cacheProxy: PlayableFileCachable
  private let getBackendApiCB: GetBackendApiCallback
  private let userStatistics: UserStatistics
  private let createAudioStreamingPlayerCB: CreateAudioStreamingPlayerCallback
  private let eventLogger: EventLogger
  private let networkMonitor: NetworkMonitorFacade
  private let updateElapsedTimeInterval = CMTime(
    seconds: 0.2,
    preferredTimescale: CMTimeScale(NSEC_PER_SEC)
  )
  private let updateLyricsTimeInterval = CMTime(
    seconds: 1.0 / 60.0,
    preferredTimescale: CMTimeScale(NSEC_PER_SEC)
  )
  private let fileManager = CacheFileManager.shared
  private var audioSessionHandler: AudioSessionHandler
  private var streamTask: Task<Void, Never>?
  private var activeEntry: UUID?
  private var queuedEntry: UUID?
  private var recoveryTask: Task<Void, Never>?
  private var failedPreload: AbstractPlayable?
  private var preloadTask: Task<Void, Never>?
  private var isTriggerReinsertPlayableAllowed = true
  private var wasPlayingBeforeErrorOccurred: Bool = false
  private var userDefinedPlaybackRate: PlaybackRate = .one
  private var currentPreparedUrl: String = ""
  private var currentPlayUrl: String = ""
  private var nextPreloadedPlayable: AbstractPlayable? {
    didSet { updateCacheProtection() }
  }
  private var nextPreloadedUrl: String = ""
  /// Duration from the server metadata, used while the player can't determine it
  private var currentMetadataDuration: Double = 0.0
  private var currentPlayable: AbstractPlayable? {
    didSet { updateCacheProtection() }
  }
  private var isPreviousPlaylableFinshed = true
  private var pausedDuringPreparation = false
  private var isAutoStartPlayback = true
  private var seekTimeWhenStarted: Double?
  private var timerElapsedTimeInterval: Timer?
  private var timerLyricsTimeInterval: Timer?
  private var volumePlayer: Float = 1.0

  private var player: AudioStreamingPlayer?
  private var equalizer: AVAudioUnitEQ?
  private var replayGainNode: AVAudioMixerNode?
  public private(set) var audioAnalyzer: AudioAnalyzer

  // ReplayGain Settings
  private var isReplayGainEnabled: Bool = true
  private var currentReplayGainValue: Float = 0.0 // ReplayGain in dB
  // EQ Settings
  private var equalizerVolumeCompensation: Float = 1.0
  private var isEqualizerEnabled: Bool = true
  private var currentEqualizerSetting: EqualizerSetting = .off

  public var isOfflineMode: Bool = false
  public var isAutoCachePlayedItems: Bool = true
  /// Crossfade duration in seconds; 0 disables crossfading.
  public var crossfadeDuration: Double = 0 {
    didSet { player?.crossfadeDuration = crossfadeDuration }
  }

  public var nextPlayablePreloadCB: NextPlayablePreloadCallback?
  public var triggerReinsertPlayableCB: TriggerReinsertPlayableCallback?
  public private(set) var isPlaying: Bool = false
  public private(set) var isErrorOccurred: Bool = false
  public private(set) var playType: PlayType?
  private var preloadedPlayType: PlayType?
  var responder: BackendAudioPlayerNotifiable?
  var volume: Float {
    get {
      volumePlayer
    }
    set {
      volumePlayer = newValue
      player?.volume = newValue
    }
  }

  var isStopped: Bool {
    playType == nil
  }

  var elapsedTime: Double {
    player?.elapsedTime() ?? 0.0
  }

  var duration: Double {
    guard isPlayerDurationKnown else { return currentMetadataDuration }
    return player?.duration ?? 0.0
  }

  private var isPlayerDurationKnown: Bool {
    let playerDuration = player?.duration ?? 0.0
    return playerDuration.isFinite && playerDuration > 0
  }

  var playbackRate: PlaybackRate {
    userDefinedPlaybackRate
  }

  func isRendering(_ playable: AbstractPlayable) -> Bool {
    isPlaying && player?.getState() == .playing && hasActiveClock(for: playable)
  }

  func hasActiveClock(for playable: AbstractPlayable) -> Bool {
    !currentPlayUrl.isEmpty && currentPlayable == playable
  }

  var canBeContinued: Bool {
    currentPlayUrl != "" &&
      (
        player?.getState() == .paused || player?.getState() == .playing || player?
          .getState() == .bufferring
      )
  }

  init(
    createAudioStreamingPlayerCB: @escaping CreateAudioStreamingPlayerCallback,
    audioSessionHandler: AudioSessionHandler,
    eventLogger: EventLogger,
    getBackendApiCB: @escaping GetBackendApiCallback,
    networkMonitor: NetworkMonitorFacade,
    getPlayableDownloaderCB: @escaping GetPlayableDownloadManagerCallback,
    cacheProxy: PlayableFileCachable,
    userStatistics: UserStatistics
  ) {
    self.createAudioStreamingPlayerCB = createAudioStreamingPlayerCB
    self.audioSessionHandler = audioSessionHandler
    self.getBackendApiCB = getBackendApiCB
    self.networkMonitor = networkMonitor
    self.eventLogger = eventLogger
    self.getPlayableDownloaderCB = getPlayableDownloaderCB
    self.cacheProxy = cacheProxy
    self.userStatistics = userStatistics
    self.audioAnalyzer = AudioAnalyzer()

    super.init()

    initAudioStreamingPlayerAndNodes()
  }

  private func startTimers() {
    stopTimers()
    timerElapsedTimeInterval = Timer.scheduledTimer(
      withTimeInterval: updateElapsedTimeInterval.seconds,
      repeats: true
    ) { [weak self] timer in
      MainActor.assumeIsolated {
        guard let self, self.isPlaying, !self.currentPlayUrl.isEmpty else { return }
        self.checkForPreloadNextPlayerItem()
        self.responder?.didElapsedTimeChange()
      }
    }
    timerLyricsTimeInterval = Timer.scheduledTimer(
      withTimeInterval: updateLyricsTimeInterval.seconds,
      repeats: true
    ) { [weak self] timer in
      MainActor.assumeIsolated {
        guard let self, self.isPlaying, !self.currentPlayUrl.isEmpty else { return }
        self.notifyLyricPosition()
      }
    }
    // `scheduledTimer` only registers for the default mode; keep the clocks running while
    // the user scrolls a list or holds a menu open.
    if let timer = timerElapsedTimeInterval { RunLoop.main.add(timer, forMode: .common) }
    if let timer = timerLyricsTimeInterval { RunLoop.main.add(timer, forMode: .common) }
  }

  private func stopTimers() {
    timerElapsedTimeInterval?.invalidate()
    timerLyricsTimeInterval?.invalidate()
  }

  private func updateCacheProtection() {
    let paths = [currentPlayable, nextPreloadedPlayable].compactMap { item -> URL? in
      guard let item else { return nil }
      return item.relFilePath ?? fileManager.createRelPath(for: item)
    }
    fileManager.protectPlayback(paths)
  }

  private var hasReadyPreload: Bool {
    nextPreloadedPlayable != nil && !nextPreloadedUrl.isEmpty
  }

  func refreshPreload() {
    guard failedPreload != nil || nextPreloadedPlayable != nil else { return }
    let expected = nextPlayablePreloadCB?()
    if failedPreload != expected { failedPreload = nil }
    guard let nextPreloadedPlayable, expected != nextPreloadedPlayable else { return }
    discardPreload()
  }

  private func discardPreload(alreadyRemoved: Bool = false) {
    preloadTask?.cancel()
    preloadTask = nil
    if !alreadyRemoved, let queuedEntry { player?.cancelQueuedEntry(queuedEntry) }
    queuedEntry = nil
    nextPreloadedPlayable = nil
    nextPreloadedUrl = ""
    preloadedPlayType = nil
  }

  private func checkForPreloadNextPlayerItem() {
    if playType == .stream { PlaybackBandwidth.streamingUntil = .now.advanced(by: .seconds(2)) }
    guard isAutoStartPlayback else { return }
    if nextPreloadedPlayable == nil, elapsedTime.isFinite, elapsedTime > 0, duration.isFinite,
       duration > 0 {
      let remainingTime = duration - elapsedTime
      let preloadThreshold = PlaybackBandwidth.preloadLead(crossfade: crossfadeDuration,
                                                            cellular: networkMonitor.isCellular)
      if remainingTime > 0, remainingTime < preloadThreshold {
        guard let candidate = nextPlayablePreloadCB?(), candidate.isPlayableOniOS,
              candidate != currentPlayable, candidate != failedPreload else { return }
        let cached = candidate.audioFileState(in: fileManager).usable
        guard cached || (!isOfflineMode && networkMonitor.isConnectedToNetwork) else { return }
        nextPreloadedPlayable = candidate
        os_log(.default, "Preloading: %s", candidate.displayString)
        if cached {
          insertCachedPlayable(playable: candidate, queueType: .queue)
        } else {
          preloadTask = Task { @MainActor in
            guard !Task.isCancelled else { return }
            do {
              try await insertStreamPlayable(playable: candidate, queueType: .queue)
            } catch {
              guard !Task.isCancelled else { return }
              self.discardPreload()
              if !(error is CancellationError) {
                // Avoid retrying every 200 ms. Normal playback still gets a fresh request.
                failedPreload = candidate
                eventLogger.report(topic: "Player", error: error)
              }
            }
          }
        }
      }
    }
  }

  @MainActor
  private func itemFinishedPlaying() {
    isTriggerReinsertPlayableAllowed = true
    isPreviousPlaylableFinshed = true
    refreshPreload()
    if hasReadyPreload {
      isPlaying = true
      startTimers()
    } else {
      discardPreload()
      isPlaying = false
      stopTimers()
    }
    responder?.didItemFinishedPlaying()
  }

  private func failCurrent(_ reason: PlaybackFailure) {
    guard let item = currentPlayable else { return }
    let advance = shouldPlaybackStart
    clearPlayer()
    restartPlayer()
    // Defer queue mutation until the original selection has finished updating.
    recoveryTask = Task { @MainActor [weak self] in
      guard let self, !Task.isCancelled else { return }
      self.eventLogger.info(topic: "Player", statusCode: .playerError,
        message: item.displayString + " · " + reason.localizedDescription,
        displayPopup: reason == .access || reason == .interrupted)
      guard !Task.isCancelled else { return }
      self.responder?.notifyErrorOccurred(error: reason)
      guard !Task.isCancelled else { return }
      self.responder?.playbackFailed(reason, for: item, advance: advance)
    }
  }

  private func handleError(error: AudioStreaming.AudioPlayerError) {
    let reason = PlaybackFailure.classify(error)
    if case .networkError = error {
      failCurrent(reason)
      return
    }
    if reason == .unsupported || !isTriggerReinsertPlayableAllowed {
      failCurrent(reason)
      return
    }
    let interruptedAt = currentPlayUrl.isEmpty ? seekTimeWhenStarted : elapsedTime
    isErrorOccurred = true
    let wasPlaying = isPlaying
    pause()
    wasPlayingBeforeErrorOccurred = wasPlaying
    discardPreload()
    currentPreparedUrl = ""
    currentPlayUrl = ""
    isPreviousPlaylableFinshed = true
    restartPlayer()
    eventLogger.report(topic: "Player Status", error: error)
    responder?.notifyErrorOccurred(error: error)
    if isTriggerReinsertPlayableAllowed {
      isTriggerReinsertPlayableAllowed = false
      let interruptedItem = currentPlayable
      triggerReinsertPlayableCB?()
      if let interruptedAt, interruptedAt > 0, interruptedItem == currentPlayable,
         currentPlayable?.isRadio == false {
        seek(toSecond: interruptedAt)
      }
    }
  }

  func continuePlay() {
    isPlaying = true
    player?.resume()
    startTimers()
    player?.rate = Float(userDefinedPlaybackRate.asDouble)
    audioAnalyzer.play()
  }

  func pause() {
    recoveryTask?.cancel()
    if currentPlayUrl.isEmpty { pausedDuringPreparation = true }
    isPlaying = false
    player?.pause()
    stopTimers()
    audioAnalyzer.stop()
  }

  func stop() {
    isPlaying = false
    clearPlayer()
    audioAnalyzer.stop()
  }

  func setPlaybackRate(_ newValue: PlaybackRate) {
    userDefinedPlaybackRate = newValue
    player?.rate = Float(newValue.asDouble)
  }

  func restorePositionIfNeeded(_ position: Double) {
    guard seekTimeWhenStarted == nil else { return }
    seek(toSecond: position)
  }

  nonisolated static func seekPosition(_ requested: Double, duration: Double) -> Double? {
    guard requested.isFinite else { return nil }
    let position = max(0, requested)
    return duration.isFinite && duration > 0 ? min(position, duration) : position
  }

  func seek(toSecond: Double) {
    let limit = currentPlayUrl.isEmpty ? currentMetadataDuration : duration
    guard let toSecond = Self.seekPosition(toSecond, duration: limit) else { return }
    // before the stream has started, the seek is applied in didStartPlaying
    if !currentPlayUrl.isEmpty, let state = player?.getState(),
       state == .playing || state == .paused || state == .bufferring {
      seekTimeWhenStarted = nil
      if playType == .stream { PlaybackBandwidth.reserve(seconds: 2) }
      player?.seek(to: toSecond)
      // The player reports the requested position as soon as the seek is requested, so the bar
      // and the lyrics (which share this clock) can move now instead of on the next tick.
      notifyCurrentTime()
    } else {
      seekTimeWhenStarted = toSecond
    }
  }

  private func notifyCurrentTime() {
    responder?.didElapsedTimeChange()
    notifyLyricPosition()
  }

  private func notifyLyricPosition() {
    let time = elapsedTime
    guard time.isFinite, time >= 0 else { return }
    responder?.didLyricsTimeChange(time: CMTime(seconds: time, preferredTimescale: 1_000_000))
  }

  private func restartPlayer() {
    player?.delegate = nil
    player = nil
    initAudioStreamingPlayerAndNodes()
  }

  private func initAudioStreamingPlayerAndNodes() {
    guard player == nil else { return }
    player = createAudioStreamingPlayerCB()

    equalizer = AVAudioUnitEQ(numberOfBands: 10)
    replayGainNode = AVAudioMixerNode()
    audioAnalyzer = AudioAnalyzer()

    guard let player,
          let eq = equalizer,
          let replayGain = replayGainNode
    else { return }

    player.volume = volumePlayer
    player.crossfadeDuration = crossfadeDuration
    player.delegate = self

    player.attach(nodes: [eq, replayGain])

    audioAnalyzer.install(on: equalizer!)

    setupEqualizerBands()
    applyEqualizerSetting(eqSetting: currentEqualizerSetting)
    applyReplayGain()
    os_log(.debug, "Player setup completed with EQ and ReplayGain support")
  }

  var shouldPlaybackStart: Bool {
    !pausedDuringPreparation && (isErrorOccurred ? wasPlayingBeforeErrorOccurred : isAutoStartPlayback)
  }

  func requestToPlay(
    playable: AbstractPlayable,
    playbackRate: PlaybackRate,
    autoStartPlayback: Bool
  ) {
    userDefinedPlaybackRate = playbackRate
    player?.rate = Float(userDefinedPlaybackRate.asDouble)
    pausedDuringPreparation = false
    isAutoStartPlayback = autoStartPlayback
    handleRequest(playable: playable)
  }

  private func handleRequest(playable: AbstractPlayable) {
    recoveryTask?.cancel()
    activeEntry = nil
    failedPreload = nil
    streamTask?.cancel()
    streamTask = nil
    seekTimeWhenStarted = nil
    currentPreparedUrl = ""
    if currentPlayable != playable || !isErrorOccurred {
      isErrorOccurred = false
      isTriggerReinsertPlayableAllowed = true
    }
    currentMetadataDuration = Double(playable.duration)
    let fileState = playable.audioFileState(in: fileManager)
    if fileState == .unavailable,
       let library = cacheProxy as? LibraryStorage, library.repairMissingFile(playable, files: fileManager) {
      library.saveContext()
    }
    currentPlayable = playable
    if isPreviousPlaylableFinshed, hasReadyPreload, let nextPreloadedPlayable = nextPreloadedPlayable,
       nextPreloadedPlayable == playable {
      // Do nothing next preloaded playable has already been queued to player
      os_log(.default, "Play Preloaded: %s", nextPreloadedPlayable.displayString)
      currentPreparedUrl = ""
      activeEntry = queuedEntry
      queuedEntry = nil
      currentPlayUrl = nextPreloadedUrl
      playType = preloadedPlayType
      if playable.isSong { userStatistics.playedSong(isPlayedFromCache: playType == .cache) }
      if playType == .stream, isAutoCachePlayedItems, !playable.usesWebDAVPlayback, playable.isDownloadAvailable,
         !playable.isRadio, let accountInfo = playable.account?.info {
        getPlayableDownloaderCB(accountInfo).download(object: playable)
      }
      preloadedPlayType = nil
      isPreviousPlaylableFinshed = false
      currentReplayGainValue = nextPreloadedPlayable.replayGainTrackGain
      applyReplayGain()
      self.nextPreloadedPlayable = nil
      nextPreloadedUrl = ""
      responder?.notifyItemPreparationFinished()
    } else if fileState.usable {
      currentPlayUrl = ""
      discardPreload()
      isPreviousPlaylableFinshed = false
      guard playable.isPlayableOniOS else {
        failCurrent(.unsupported)
        return
      }
      currentReplayGainValue = playable.replayGainTrackGain
      applyReplayGain()
      insertCachedPlayable(playable: playable)
      guard currentPlayable == playable else { return }
      isPlaying = shouldPlaybackStart
      responder?.notifyItemPreparationFinished()
    } else if !isOfflineMode {
      currentPlayUrl = ""
      discardPreload()
      isPreviousPlaylableFinshed = false
      guard playable.isPlayableOniOS else {
        failCurrent(.unsupported)
        return
      }
      if let radio = playable.asRadio {
        // radios must have a valid URL
        guard let urlString = radio.url,
              URL(string: urlString) != nil
        else {
          reactToInvalidRadioUrl(playableDisplayTitle: playable.displayString)
          return
        }
      }

      player?.pause()
      stopTimers()
      isPlaying = shouldPlaybackStart
      streamTask = Task { @MainActor in
        guard !Task.isCancelled else { return }
        do {
          currentReplayGainValue = playable.replayGainTrackGain
          applyReplayGain()
          try await insertStreamPlayable(playable: playable)
          isPlaying = shouldPlaybackStart
          if self.isAutoCachePlayedItems, !playable.usesWebDAVPlayback, !playable.isRadio,
             let accountInfo = playable.account?.info {
            self.getPlayableDownloaderCB(accountInfo).download(object: playable)
          }
          self.responder?.notifyItemPreparationFinished()
        } catch {
          guard !Task.isCancelled else { return }
          failCurrent(PlaybackFailure.classify(error))
        }
      }
    } else {
      failCurrent(.offline)
    }
  }

  private func reactToInvalidRadioUrl(playableDisplayTitle: String) {
    clearPlayer()
    eventLogger.info(
      topic: "Player Info",
      statusCode: .playerError,
      message: L10n.tr("Radio \"%@\" has an invalid stream URL.", playableDisplayTitle),
      displayPopup: true
    )
    responder?.notifyItemPreparationFinished()
  }

  private func clearPlayer() {
    recoveryTask?.cancel()
    activeEntry = nil
    queuedEntry = nil
    failedPreload = nil
    streamTask?.cancel()
    streamTask = nil
    preloadTask?.cancel()
    preloadTask = nil
    isErrorOccurred = false
    isTriggerReinsertPlayableAllowed = true
    isPreviousPlaylableFinshed = true
    currentPreparedUrl = ""
    currentPlayUrl = ""
    nextPreloadedPlayable = nil
    nextPreloadedUrl = ""
    currentMetadataDuration = 0.0
    currentPlayable = nil
    playType = nil
    preloadedPlayType = nil
    seekTimeWhenStarted = nil
    isPlaying = false

    stopTimers()
    audioAnalyzer.stop()
    player?.stop()
  }

  private func insertCachedPlayable(
    playable: AbstractPlayable,
    queueType: BackendAudioQueueType = .play
  ) {
    guard let fileURL = cacheProxy.getFileURL(forPlayable: playable) else {
      if queueType == .queue {
        discardPreload()
        failedPreload = playable
      } else {
        failCurrent(.missing)
      }
      return
    }
    if queueType == .play {
      playType = .cache
      preloadedPlayType = nil
      os_log(.default, "Play Cache")
    } else {
      preloadedPlayType = .cache
      os_log(.default, "Insert Cache")
    }
    if queueType == .play, playable.isSong { userStatistics.playedSong(isPlayedFromCache: true) }
    insert(playable: playable, withUrl: fileURL, queueType: queueType)
  }

  @MainActor
  private func insertStreamPlayable(
    playable: AbstractPlayable,
    queueType: BackendAudioQueueType = .play
  ) async throws {
    var httpHeaders: [String: String] = [:]
    @MainActor
    func provideUrl() async throws -> URL {
      if let radio = playable.asRadio {
        guard let streamUrlString = radio.url,
              let streamUrl = URL(string: streamUrlString)
        else {
          throw BackendError.invalidUrl
        }
        playType = .stream
        return streamUrl
      } else {
        if queueType == .play {
          playType = .stream
          preloadedPlayType = nil
        } else {
          preloadedPlayType = .stream
        }
        guard let accountInfo = playable.account?.info else {
          throw BackendError.noCredentials
        }
        let backendApi = getBackendApiCB(accountInfo)
        httpHeaders = backendApi.httpHeaders
        return try await backendApi.generateUrl(forStreamingPlayable: playable.info)
      }
    }
    PlaybackBandwidth.reserve(seconds: queueType == .play ? 4 : 2)
    let streamUrl = try await provideUrl()
    try Task.checkCancellation()
    if streamUrl.isFileURL {
      let accessible = await Task.detached(priority: .userInitiated) {
        FileManager.default.fileExists(atPath: streamUrl.path)
      }.value
      try Task.checkCancellation()
      guard accessible else { throw PlaybackFailure.missing }
    }
    if queueType == .queue, nextPlayablePreloadCB?() != playable {
      throw CancellationError()
    }

    os_log(
      .default,
      "%s Stream: %s",
      queueType == .play ? "Play" : "Insert",
      playable.displayString
    )
    if queueType == .play, playable.isSong { userStatistics.playedSong(isPlayedFromCache: false) }
    insert(playable: playable, withUrl: streamUrl, queueType: queueType, httpHeaders: httpHeaders)
  }

  private func insert(
    playable: AbstractPlayable,
    withUrl url: URL,
    queueType: BackendAudioQueueType,
    httpHeaders: [String: String] = [:]
  ) {
    if queueType == .play {
      player?.pause()
      audioSessionHandler.configureBackgroundPlayback()
    }

    var asset: AVURLAsset?
    if let mimeType = playable.iOsCompatibleContentType {
      asset = AVURLAsset(url: url, options: ["AVURLAssetOutOfBandMIMETypeKey": mimeType])
    } else {
      asset = AVURLAsset(url: url)
    }
    let capture = url.isFileURL ? nil : streamCapture(for: playable)
    playInPlayer(asset: asset, queueType: queueType, httpHeaders: httpHeaders, capture: capture)
  }

  private func streamCapture(for playable: AbstractPlayable) -> StreamFileCapture? {
    guard isAutoCachePlayedItems, playable.usesWebDAVPlayback, let song = playable.asSong,
          !song.isSavedOffline, let info = song.account?.info, let path = song.url, song.size > 0
    else { return nil }
    let size = song.size
    let id = song.id
    let modified = song.addedDate
    let objectID = song.objectID
    let limit = FmusicKit.shared.storage.settings.user.cacheLimit
    guard limit <= 0 || size <= limit else { return nil }
    return StreamFileCapture(size: size) { [weak self] temporary in
      Task { @MainActor in
        defer { try? FileManager.default.removeItem(at: temporary) }
        let storage = FmusicKit.shared.storage
        guard let self, self.isAutoCachePlayedItems, storage.settings.accounts.allAccounts.contains(info),
              let owner = storage.main.library.getAccount(ident: info.ident),
              let track = storage.main.library.getSong(for: owner, id: id),
              track.objectID == objectID, !track.managedObject.isDeleted,
              track.url == path, track.size == size, track.addedDate == modified,
              !track.isSavedOffline, !track.audioFileState(in: self.fileManager).usable,
              let relative = self.fileManager.createRelPath(for: track),
              let destination = self.fileManager.getAbsolutefmusicPath(relFilePath: relative)
        else { return }
        let limit = Int64(storage.settings.user.cacheLimit)
        let fits = self.fileManager.getPlayableCacheSize(for: info) + Int64(size) <= limit
        guard limit <= 0 || fits || (size <= limit && UserDefaults.standard.bool(
          forKey: CacheFileManager.automaticEvictionDefaultsKey
        )) else { return }
        let old = track.relFilePath
        do {
          try self.fileManager.moveExcludedFromBackupItem(at: temporary, to: destination, accountInfo: info)
          track.relFilePath = relative
          do { try storage.main.context.save() }
          catch {
            track.relFilePath = old
            try? self.fileManager.removeItem(at: destination, accountInfo: info)
            throw error
          }
          self.updateCacheProtection()
          NotificationCenter.default.post(name: .librarySongsSynced, object: nil)
          if limit > 0 && !fits { try await storage.async.maintainCache(for: info, action: .evict(limitBytes: limit)) }
        } catch { os_log(.error, "WebDAV playback cache failed (%ld)", (error as NSError).code) }
      }
    }
  }

  private func playInPlayer(
    asset: AVURLAsset?,
    queueType: BackendAudioQueueType,
    httpHeaders: [String: String], capture: StreamFileCapture?
  ) {
    guard let asset = asset else {
      clearPlayer()
      return
    }

    switch queueType {
    case .play:
      currentPreparedUrl = asset.url.absoluteString
      activeEntry = player?.play(url: asset.url, headers: httpHeaders, capture: capture)
    case .queue:
      nextPreloadedUrl = asset.url.absoluteString
      queuedEntry = player?.queue(url: asset.url, headers: httpHeaders, capture: capture)
    }
  }

  // MARK: - EQ Implementation

  func updateEqualizerEnabled(isEnabled: Bool) {
    isEqualizerEnabled = isEnabled
    os_log(.debug, "Equalizer enabled: %s", isEnabled.description)
    applyEqualizerToActiveContent()
  }

  func updateEqualizerSetting(eqSetting: EqualizerSetting) {
    let oldSetting = currentEqualizerSetting
    currentEqualizerSetting = eqSetting
    os_log(
      .debug,
      "Equalizer changed from %s to %s",
      oldSetting.description,
      eqSetting.description
    )
    applyEqualizerToActiveContent()
  }

  private func applyEqualizerToActiveContent() {
    if isEqualizerEnabled {
      applyEqualizerSetting(eqSetting: currentEqualizerSetting)
    } else {
      applyEqualizerSetting(eqSetting: .off)
    }
    applyReplayGain()
  }

  private func setupEqualizerBands() {
    guard let equalizer else { return }

    for (index, frequency) in EqualizerSetting.frequencies.enumerated() {
      guard index < equalizer.bands.count else { break }

      let band = equalizer.bands[index]
      band.frequency = frequency
      band.bandwidth = 1.0
      band.filterType = .parametric
      band.gain = 0.0
      band.bypass = false
    }
  }

  private func applyEqualizerSetting(eqSetting: EqualizerSetting) {
    guard let equalizer else { return }

    // EQ band gains
    for (index, gain) in eqSetting.gains.enumerated() {
      guard index < equalizer.bands.count else { break }

      let band = equalizer.bands[index]

      band.filterType = .parametric
      band.bandwidth = 1.0
      band.gain = gain
      band.bypass = false
    }

    equalizerVolumeCompensation = isEqualizerEnabled ? eqSetting.compensatedVolume : 1.0

    os_log(.debug, "   EQ '%s'", eqSetting.description)
    os_log(
      .debug,
      "   EQ Gains: [%@] dB",
      eqSetting.gains.map { String(format: "%.1f", $0) }.joined(separator: ", ")
    )
    os_log(.debug, "   EQ Gain Compensation: %.1f dB", eqSetting.gainCompensation)
    os_log(.debug, "   EQ linear Volume Compensation: %.2f", eqSetting.compensatedVolume)
    os_log(.debug, "   Active EQ linear Volume Compensation: %.2f", equalizerVolumeCompensation)
  }

  // MARK: - ReplayGain Implementation

  func updateReplayGainEnabled(isEnabled: Bool) {
    isReplayGainEnabled = isEnabled
    applyReplayGain()
  }

  private func applyReplayGain() {
    guard let replayGain = replayGainNode else { return }

    let eqCompensation = isEqualizerEnabled ? equalizerVolumeCompensation : 1.0

    if isReplayGainEnabled, currentReplayGainValue != 0.0 {
      // Convert dB to linear scale: gain = pow(10, dB / 20)
      let linearGain = pow(10.0, currentReplayGainValue / 20.0)
      replayGain.outputVolume = linearGain * eqCompensation
      os_log(
        .debug,
        "ReplayGain: %.2f dB → %.3f linear gain (EQ Compensation: %.2f)",
        currentReplayGainValue,
        linearGain,
        eqCompensation
      )
    } else {
      replayGain.outputVolume = eqCompensation
      os_log(
        .debug,
        "ReplayGain: disabled or no gain data (EQ Compensation: %.2f)",
        eqCompensation
      )
    }
  }
}

// MARK: AudioStreaming.AudioPlayerDelegate

extension BackendAudioPlayer: AudioStreaming.AudioPlayerDelegate {
  nonisolated func audioPlayerDidStartPlaying(
    player: AudioStreaming.AudioPlayer,
    with entryId: AudioStreaming.AudioEntryId
  ) {
    let token = entryId.unique
    let entryID = entryId.id
    let source = ObjectIdentifier(player)
    Task { @MainActor in
      guard self.player.map(ObjectIdentifier.init) == source, activeEntry == token else { return }
      didStartPlaying(url: entryID)
    }
  }

  @MainActor
  public func didStartPlaying(url: String) {
    if currentPreparedUrl == url {
      if let sampleRate = player?.mainMixerNode.outputFormat(forBus: 0).sampleRate {
        audioAnalyzer.playing(sampleRate: Float(sampleRate))
      }

      currentPreparedUrl = ""
      currentPlayUrl = url
      let pendingSeekTime = seekTimeWhenStarted
      if shouldPlaybackStart {
        continuePlay()
        audioAnalyzer.play()
      } else {
        pause()
        audioAnalyzer.stop()
      }

      isErrorOccurred = false
      if let seekTimeWhenStarted {
        self.seekTimeWhenStarted = nil
        if let target = Self.seekPosition(seekTimeWhenStarted, duration: duration) {
          player?.seek(to: target)
        }
      }
      // the bar and lyrics share the player clock; push the landed position right away
      if pendingSeekTime != nil { notifyCurrentTime() }
    }
  }

  nonisolated func audioPlayerDidFinishBuffering(
    player: AudioStreaming.AudioPlayer,
    with entryId: AudioStreaming.AudioEntryId
  ) {}

  nonisolated func audioPlayerStateChanged(
    player: AudioStreaming.AudioPlayer,
    with newState: AudioStreaming.AudioPlayerState,
    previous: AudioStreaming.AudioPlayerState
  ) {
    guard newState == .bufferring else { return }
    let source = ObjectIdentifier(player)
    Task { @MainActor [weak self] in
      guard let self, self.player.map(ObjectIdentifier.init) == source, playType == .stream,
            self.player?.getState() == .bufferring else { return }
      PlaybackBandwidth.reserve(seconds: 3)
    }
  }

  nonisolated static func shouldAdvance(
    current: String, finished: String, reason: AudioStreaming.AudioPlayerStopReason
  ) -> Bool {
    // Gapless transitions report .none when another entry is already playing.
    !current.isEmpty && current == finished && (reason == .eof || reason == .none)
  }

  nonisolated func audioPlayerDidFinishPlaying(
    player: AudioStreaming.AudioPlayer,
    entryId: AudioStreaming.AudioEntryId,
    stopReason: AudioStreaming.AudioPlayerStopReason,
    progress: Double,
    duration: Double
  ) {
    let token = entryId.unique
    let entryID = entryId.id
    let source = ObjectIdentifier(player)
    Task { @MainActor in
      guard self.player.map(ObjectIdentifier.init) == source,
            activeEntry == token,
            Self.shouldAdvance(current: currentPlayUrl, finished: entryID, reason: stopReason)
      else { return }
      currentPlayUrl = ""
      itemFinishedPlaying()
    }
  }

  nonisolated func audioPlayerUnexpectedError(
    player: AudioStreaming.AudioPlayer,
    error: AudioStreaming.AudioPlayerError
  ) {
    audioPlayerUnexpectedError(player: player, error: error, entry: nil)
  }

  nonisolated func audioPlayerUnexpectedError(
    player: AudioStreaming.AudioPlayer, error: AudioStreaming.AudioPlayerError, entry: UUID?
  ) {
    let source = ObjectIdentifier(player)
    Task { @MainActor in
      guard self.player.map(ObjectIdentifier.init) == source,
            entry == nil || entry == activeEntry,
            !currentPlayUrl.isEmpty || !currentPreparedUrl.isEmpty else { return }
      self.handleError(error: error)
    }
  }

  nonisolated func audioPlayerPreloadFailed(
    player: AudioStreaming.AudioPlayer,
    entry: AudioStreaming.AudioEntryId
  ) {
    let source = ObjectIdentifier(player)
    let token = entry.unique
    let url = entry.id
    Task { @MainActor in
      guard self.player.map(ObjectIdentifier.init) == source, hasReadyPreload,
            queuedEntry == token, url == nextPreloadedUrl else { return }
      failedPreload = nextPreloadedPlayable
      discardPreload(alreadyRemoved: true)
    }
  }

  nonisolated func audioPlayerDidCancel(
    player: AudioStreaming.AudioPlayer,
    queuedItems: [AudioStreaming.AudioEntryId]
  ) {
    // A seek can flush pending entries while the current track keeps playing.
    let source = ObjectIdentifier(player)
    let cancelled = queuedItems.map(\.unique)
    Task { @MainActor in
      guard self.player.map(ObjectIdentifier.init) == source, hasReadyPreload,
            let queuedEntry, cancelled.contains(queuedEntry) else { return }
      discardPreload(alreadyRemoved: true)
    }
  }

  nonisolated func audioPlayerDidReadMetadata(
    player: AudioStreaming.AudioPlayer,
    metadata: [String: String]
  ) {
    let source = ObjectIdentifier(player)
    Task { @MainActor in
      guard self.player.map(ObjectIdentifier.init) == source else { return }
      self.responder?.didReadStreamMetadata(metadata)
    }
  }
}

/// A short head start for stream preparation, then limit background concurrency.
/// Leases expire automatically on pause, cancellation or a failed request.
@MainActor
enum PlaybackBandwidth {
  static var streamingUntil = ContinuousClock.now
  private static var reservedUntil = ContinuousClock.now

  static func reserve(seconds: Int) {
    reservedUntil = max(reservedUntil, .now.advanced(by: .seconds(seconds)))
  }

  static func yieldForPlayback() async throws {
    // Repeated seeks may extend the lease. Permit one background unit after six seconds.
    let deadline = ContinuousClock.now.advanced(by: .seconds(6))
    while reservedUntil > .now && deadline > .now {
      try await Task.sleep(until: min(deadline, reservedUntil), clock: .continuous)
    }
    try Task.checkCancellation()
  }

  static func batchSize(_ maximum: Int) async throws -> Int {
    try await yieldForPlayback()
    if reservedUntil > .now { return 1 }
    return streamingUntil > .now ? min(2, maximum) : maximum
  }

  nonisolated static func preloadLead(crossfade: Double, cellular: Bool) -> Double {
    max(cellular ? 18 : 12, crossfade + (cellular ? 12 : 8))
  }
}

extension AbstractPlayable {
  var usesWebDAVPlayback: Bool { asSong?.id.hasPrefix("webdav_song_") == true }
}
