//
//  Created by Dimitrios Chatzieleftheriou on 27/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox
import AVFoundation
import Foundation
import Network
import OSLog

// MARK: - RemoteAudioSourceError

enum RemoteAudioSourceError: Error {
  case mp4NotSeekable
}

// MARK: - RemoteAudioSource

public class RemoteAudioSource: AudioStreamSource {
  public weak var delegate: AudioStreamSourceDelegate?

  public var position: Int {
    seekOffset + relativePosition
  }

  public var length: Int {
    guard let parsedHeader = parsedHeaderOutput else { return 0 }
    return parsedHeader.fileLength
  }

  var capture: StreamFileCapture?
  private let url: URL
  private let httpMethod: String?
  private let httpBody: Data?
  private let networkingClient: NetworkingClient
  private var streamRequest: NetworkDataStream?

  private var additionalRequestHeaders: [String: String]

  private var parsedHeaderOutput: HTTPHeaderParserOutput?
  private var relativePosition: Int
  private var seekOffset: Int
  private var supportsSeek: Bool

  /// Chunks that arrive after `close()` belong to a request that has already been replaced
  /// and must not reach the parser, otherwise stale audio is mixed into the new position.
  private let generationLock = NSRecursiveLock()
  private var retryCount = 0
  private var pendingRetry: UInt64?
  private var waitingForNetwork = false
  private var streamGeneration: UInt64 = 0

  var metadataStreamProcessor: MetadataStreamSource

  private var shouldTryParsingIcycastHeaders: Bool = false
  private let icycastHeadersProcessor: IcycastHeadersProcessor

  public var audioFileHint: AudioFileTypeID {
    guard let output = parsedHeaderOutput, output.typeId != 0 else {
      return audioFileType(fileExtension: url.pathExtension)
    }
    return output.typeId
  }

  private let mp4Restructure: RemoteMp4Restructure

  public let underlyingQueue: DispatchQueue
  let streamOperationQueue: OperationQueue
  let netStatusService: NetStatusProvider

  init(
    networking: NetworkingClient,
    metadataStreamSource: MetadataStreamSource,
    icycastHeadersProcessor: IcycastHeadersProcessor,
    netStatusProvider: NetStatusProvider,
    url: URL,
    httpMethod: String?,
    httpBody: Data?,
    underlyingQueue: DispatchQueue,
    httpHeaders: [String: String]
  ) {
    self.networkingClient = networking
    self.metadataStreamProcessor = metadataStreamSource
    self.url = url
    self.httpMethod = httpMethod
    self.httpBody = httpBody
    self.additionalRequestHeaders = httpHeaders
    self.relativePosition = 0
    self.seekOffset = 0
    self.supportsSeek = false
    self.netStatusService = netStatusProvider
    self.icycastHeadersProcessor = icycastHeadersProcessor
    self.underlyingQueue = underlyingQueue
    self.streamOperationQueue = OperationQueue()
    streamOperationQueue.underlyingQueue = underlyingQueue
    streamOperationQueue.maxConcurrentOperationCount = 1
    streamOperationQueue.isSuspended = true
    streamOperationQueue.name = "remote.audio.source.data.stream.queue"
    self.mp4Restructure = RemoteMp4Restructure(url: url, networking: networkingClient, lock: generationLock)
    startNetworkService()
  }

  convenience init(
    networking: NetworkingClient,
    url: URL,
    httpMethod: String?,
    httpBody: Data?,
    underlyingQueue: DispatchQueue,
    httpHeaders: [String: String]
  ) {
    let metadataParser = MetadataParser()
    let metadataProcessor = MetadataStreamProcessor(parser: metadataParser.eraseToAnyParser())
    let netStatusProvider = NetStatusService(network: NWPathMonitor())
    let icyheaderProcessor = IcycastHeadersProcessor()
    self.init(
      networking: networking,
      metadataStreamSource: metadataProcessor,
      icycastHeadersProcessor: icyheaderProcessor,
      netStatusProvider: netStatusProvider,
      url: url,
      httpMethod: httpMethod,
      httpBody: httpBody,
      underlyingQueue: underlyingQueue,
      httpHeaders: httpHeaders
    )
  }

  convenience init(
    networking: NetworkingClient,
    url: URL,
    underlyingQueue: DispatchQueue,
    httpHeaders: [String: String]
  ) {
    self.init(
      networking: networking,
      url: url,
      httpMethod: nil,
      httpBody: nil,
      underlyingQueue: underlyingQueue,
      httpHeaders: httpHeaders
    )
  }

  convenience init(
    networking: NetworkingClient,
    url: URL,
    underlyingQueue: DispatchQueue
  ) {
    self.init(
      networking: networking,
      url: url,
      underlyingQueue: underlyingQueue,
      httpHeaders: [:]
    )
  }

  public func close() {
    generationLock.lock()
    defer { generationLock.unlock() }
    streamGeneration &+= 1
    pendingRetry = nil
    waitingForNetwork = false
    streamOperationQueue.isSuspended = false
    streamOperationQueue.cancelAllOperations()
    if let streamTask = streamRequest {
      streamTask.cancel()
    }
    streamRequest = nil
    mp4Restructure.clear()
  }

  private func currentGeneration() -> UInt64 {
    generationLock.lock()
    defer { generationLock.unlock() }
    return streamGeneration
  }

  public func seek(at offset: Int) {
    generationLock.lock()
    defer { generationLock.unlock() }
    retryCount = 0
    open(at: offset)
  }

  private func open(at offset: Int) {
    close()

    relativePosition = 0
    seekOffset = offset

    if !supportsSeek, offset != relativePosition {
      os_log(
        .error,
        "RemoteAudioSource seek ignored: supportsSeek=false offset=%d length=%d",
        offset,
        length
      )
      return
    }
    os_log(
      .debug,
      "RemoteAudioSource seek: offset=%d supportsSeek=%d length=%d",
      offset,
      supportsSeek ? 1 : 0,
      length
    )

    metadataStreamProcessor.reset()
    icycastHeadersProcessor.reset()
    shouldTryParsingIcycastHeaders = false

    performOpen(seek: offset)
  }

  public func suspend() {
    streamOperationQueue.isSuspended = true
  }

  public func resume() {
    streamOperationQueue.isSuspended = false
  }

  // MARK: Private

  private func startNetworkService() {
    netStatusService.start { [weak self] connection in
      guard let self = self else { return }
      guard connection.isConnected else { return }
      generationLock.lock()
      defer { generationLock.unlock() }
      if waitingForNetwork, let pendingRetry { retry(generation: pendingRetry) }
    }
  }

  private func retry(generation: UInt64, offlineChecks: Int = 0) {
    generationLock.lock()
    defer { generationLock.unlock() }
    guard generation == streamGeneration, pendingRetry == generation else { return }
    // Do not spend the request retry budget while the machine is offline.
    // Path changes wake this immediately. The timer also covers missed callbacks.
    if !netStatusService.isConnected, offlineChecks < 60 {
      waitingForNetwork = true
      networkingClient.networkQueue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
        self?.retry(generation: generation, offlineChecks: offlineChecks + 1)
      }
      return
    }
    pendingRetry = nil
    waitingForNetwork = false
    // Drain accepted chunks before calculating the restart offset. A parser may
    // still be waiting for room in the playback buffer when the request fails.
    addCompletionOperation { [weak self] in
      guard let self else { return }
      generationLock.lock()
      defer { generationLock.unlock() }
      guard generation == streamGeneration else { return }
      guard supportsSeek || position == 0 else {
        delegate?.errorOccurred(source: self, error: URLError(.networkConnectionLost))
        return
      }
      open(at: position)
    }
  }

  private func performOpen(seek seekOffset: Int) {
    if seekOffset == 0 {
      initialRequest { [weak self] in
        guard let self else { return }
        if parsedHeaderOutput?.isMp4 == true {
          handleMp4Files()
        } else {
          doPerfomOpen(seek: 0)
        }
      }
    } else {
      if mp4Restructure.dataOptimized {
        let adjustedOffset = mp4Restructure.seekAdjusted(offset: seekOffset)
        doPerfomOpen(seek: adjustedOffset)
      } else {
        doPerfomOpen(seek: seekOffset)
      }
    }
  }

  private func doPerfomOpen(seek seekOffset: Int) {
    let urlRequest = buildUrlRequest(with: url, seekIfNeeded: seekOffset)
    let generation = currentGeneration()
    let task = networkingClient.stream(request: urlRequest)
    streamRequest = task
    task.responseStream { [weak self] event in
      guard let self else { return }
      generationLock.lock()
      defer { generationLock.unlock() }
      guard generation == streamGeneration else { return }
      guard pendingRetry == nil else { return }
      if case let .response(response) = event {
        guard accept(response, offset: seekOffset) else { return }
        capture?.begin(response, at: seekOffset)
      }
      handleResponse(event: event)
    }.resume()

    metadataStreamProcessor.delegate = self
  }

  private func initialRequest(completion: @escaping () -> ()) {
    let urlRequest = fetchUrlForPartialContent(with: url)
    let task: NetworkDataStream = networkingClient.stream(request: urlRequest)
    let generation = currentGeneration()
    streamRequest = task
    task.responseStream { [weak self, weak task] event in
      guard let self, let task else { return }
      generationLock.lock()
      defer { generationLock.unlock() }
      guard generation == streamGeneration, pendingRetry == nil, task === streamRequest else { return }
      switch event {
      case let .response(response):
        task.cancel()
        streamRequest = nil
        guard accept(response, offset: 0) else { return }
        parseResponseHeader(response: response)
        completion()
      case let .stream(.failure(error)):
        handleFailedStreamEvent(error: error)
      case .complete:
        delegate?.errorOccurred(source: self, error: NetworkError.missingData)
      default: break
      }
    }.resume()
  }

  private func accept(_ response: HTTPURLResponse?, offset: Int) -> Bool {
    guard let response else {
      close()
      delegate?.errorOccurred(source: self, error: NetworkError.missingData)
      return false
    }
    let code = response.statusCode
    if (200..<300).contains(code), offset == 0 { return true }
    if code == 206, let range = response.value(forHTTPHeaderField: "Content-Range"),
       range.lowercased().hasPrefix("bytes \(offset)-") { return true }
    // Never append an entire file to an existing decoder when Range was ignored.
    guard [408, 500, 502, 503, 504].contains(code) else {
      close()
      if code == 416, offset > 0, length > 0, offset >= length {
        delegate?.endOfFileOccurred(source: self)
      } else {
        delegate?.errorOccurred(source: self, error: StreamHTTPFailure(status: code))
      }
      return false
    }
    handleFailedStreamEvent(error: URLError(.badServerResponse))
    return false
  }

  private func handleMp4Files() {
    let generation = currentGeneration()
    mp4Restructure.optimizeIfNeeded { [weak self] result in
      guard let self else { return }
      generationLock.lock()
      defer { generationLock.unlock() }
      guard generation == streamGeneration else { return }
      switch result {
      case let .success(value):
        if let value {
          addStreamOperation {
            guard self.currentGeneration() == generation else { return }
            let audioCount = self.processAudio(data: value.initialData)
            self.recordBytes(audioCount, generation: generation)
          }
          doPerfomOpen(seek: value.mdatOffset)
        } else {
          doPerfomOpen(seek: 0)
        }
      case let .failure(failure):
        delegate?.errorOccurred(source: self, error: failure)
      }
    }
  }

  // MARK: - Network Handle Methods

  private func handleResponse(event: NetworkDataStream.ResponseEvent) {
    switch event {
    case let .response(urlResponse):
      parseResponseHeader(response: urlResponse)
      streamOperationQueue.isSuspended = false
    case let .stream(.success(response)):
      if let bytes = response.data { capture?.append(bytes) }
      handleSuccessfulStreamEvent(response: response)
    case let .stream(.failure(error)):
      handleFailedStreamEvent(error: error)
    case let .complete(event):
      if let error = event.error {
        delegate?.errorOccurred(source: self, error: error)
      } else {
        capture?.finish()
        let generation = currentGeneration()
        addCompletionOperation { [weak self] in
          guard let self, currentGeneration() == generation else { return }
          delegate?.endOfFileOccurred(source: self)
        }
      }
    }
  }

  private func handleSuccessfulStreamEvent(response: NetworkDataStream.Response) {
    guard let audioData = response.data else {
      delegate?.errorOccurred(source: self, error: NetworkError.missingData)
      return
    }
    let generation = currentGeneration()
    addStreamOperation { [weak self] in
      guard let self = self, currentGeneration() == generation else { return }
      if shouldTryParsingIcycastHeaders {
        let (header, extractedAudio) = icycastHeadersProcessor.process(data: audioData)
        if let header = header {
          shouldTryParsingIcycastHeaders = false
          let parser = IcycastHeaderParser()
          parsedHeaderOutput = parser.parse(input: header)
          if let metadataStep = parsedHeaderOutput?.metadataStep {
            metadataStreamProcessor.metadataAvailable(step: metadataStep)
          }
        }
        let audioCount = processAudio(data: extractedAudio)
        recordBytes(audioCount, generation: generation)
        return
      }
      let audioCount = processAudio(data: audioData)
      recordBytes(audioCount, generation: generation)
    }
  }

  private func recordBytes(_ count: Int, generation: UInt64) {
    generationLock.lock()
    defer { generationLock.unlock() }
    if streamGeneration == generation { relativePosition += count }
  }

  private func handleFailedStreamEvent(error: Error) {
    let transient: Set<URLError.Code> = [
      .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
      .dnsLookupFailed, .notConnectedToInternet, .badServerResponse,
    ]
    guard let failure = error as? URLError, transient.contains(failure.code),
          retryCount < 3, position == 0 || supportsSeek else {
      delegate?.errorOccurred(source: self, error: error)
      return
    }
    let delay = 1 << retryCount
    retryCount += 1
    let generation = streamGeneration
    pendingRetry = generation
    waitingForNetwork = !netStatusService.isConnected
    networkingClient.networkQueue.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in
      self?.retry(generation: generation)
    }
  }

  private func processAudio(data: Data) -> Int {
    if metadataStreamProcessor.canProcessMetadata {
      let extractedAudioData = metadataStreamProcessor.processMetadata(data: data)
      delegate?.dataAvailable(source: self, data: extractedAudioData)
      return extractedAudioData.count
    } else {
      delegate?.dataAvailable(source: self, data: data)
      return data.count
    }
  }

  private func parseResponseHeader(response: HTTPURLResponse?) {
    guard let response = response else { return }
    let httpStatusCode = response.statusCode
    let parser = HTTPHeaderParser()
    parsedHeaderOutput = parser.parse(input: response)

    if parsedHeaderOutput == nil {
      shouldTryParsingIcycastHeaders = true
      return
    }

    if httpStatusCode == 206 {
      supportsSeek = true
    } else if let acceptRanges = parser.value(
      forHTTPHeaderField: HeaderField.acceptRanges,
      in: response
    ) {
      supportsSeek = acceptRanges != "none"
    }

    // check to see if we have metadata to process
    if let metadataStep = parsedHeaderOutput?.metadataStep {
      metadataStreamProcessor.metadataAvailable(step: metadataStep)
    }
  }

  private func buildUrlRequest(with url: URL, seekIfNeeded seekOffset: Int) -> URLRequest {
    var urlRequest = URLRequest(url: url)
    urlRequest.networkServiceType = .avStreaming
    urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
    urlRequest.timeoutInterval = 12
    urlRequest.httpMethod = httpMethod
    urlRequest.httpBody = httpBody

    for header in additionalRequestHeaders {
      urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
    }
    urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
    urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
    urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")

    if supportsSeek, seekOffset > 0 {
      urlRequest.addValue("bytes=\(seekOffset)-", forHTTPHeaderField: "Range")
    }
    return urlRequest
  }

  private func fetchUrlForPartialContent(with url: URL) -> URLRequest {
    var urlRequest = URLRequest(url: url)
    urlRequest.networkServiceType = .avStreaming
    urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
    urlRequest.timeoutInterval = 12
    urlRequest.httpMethod = httpMethod
    urlRequest.httpBody = httpBody

    for header in additionalRequestHeaders {
      urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
    }
    urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
    urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
    urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")
    urlRequest.addValue("bytes=0-1", forHTTPHeaderField: "Range")
    return urlRequest
  }

  // MARK: - Network Stream Operation Queue

  /// Schedules the given block on the stream operation queue
  ///
  /// - Parameter block: A closure to be executed
  private func addStreamOperation(_ block: @escaping () -> ()) {
    let operation = BlockOperation(block: block)
    operation.qualityOfService = .userInitiated
    streamOperationQueue.addOperation(operation)
  }

  /// Schedules the given block on the stream operation queue as a completion
  ///
  /// - Parameter block: A closure to be executed
  private func addCompletionOperation(_ block: @escaping () -> ()) {
    let operation = BlockOperation(block: block)
    operation.queuePriority = .veryLow
    streamOperationQueue.addOperation(operation)
  }
}

// MARK: MetadataStreamSourceDelegate

extension RemoteAudioSource: MetadataStreamSourceDelegate {
  func didReceiveMetadata(metadata: Result<[String: String], MetadataParsingError>) {
    guard case let .success(data) = metadata else { return }
    delegate?.metadataReceived(data: data)
  }
}

/// Copies an unmodified HTTP media response off the playback thread. The file
/// belongs to the receiver only after a successful EOF with the expected size.
public final class StreamFileCapture: @unchecked Sendable {
  private let writer = DispatchQueue(label: "fmusic.stream.cache", qos: .utility)
  private let file = FileManager.default.temporaryDirectory.appendingPathComponent("fmusic-" + UUID().uuidString)
  private let size: Int
  private let completed: @Sendable (URL) -> Void
  // Accessed only on writer. Queued writes retain the capture through cancellation.
  private var output: FileHandle?
  private var offset = 0
  private var handedOff = false

  public init(size: Int, completed: @escaping @Sendable (URL) -> Void) {
    self.size = size
    self.completed = completed
  }

  deinit {
    try? output?.close()
    if !handedOff { try? FileManager.default.removeItem(at: file) }
  }

  func begin(_ response: HTTPURLResponse?, at position: Int) {
    writer.async { [self] in
      guard !handedOff else { return }
      do {
        guard let response, size > 0, position >= 0, position < size,
              response.mimeType != "text/html",
              response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity" == "identity",
              response.expectedContentLength < 0 || response.expectedContentLength == Int64(size - position),
              (response.statusCode == 200 && position == 0) ||
              (response.statusCode == 206 && response.value(forHTTPHeaderField: "Content-Range")?.lowercased()
                == "bytes \(position)-\(size - 1)/\(size)")
        else { discard(); return }
        if position == 0 {
          discard()
          guard FileManager.default.createFile(atPath: file.path, contents: nil) else { return }
          output = try FileHandle(forWritingTo: file)
        } else {
          // A seek beyond received bytes would create a hole. Never cache that tail.
          guard position <= offset, let output else { discard(); return }
          try output.truncate(atOffset: UInt64(position))
          try output.seek(toOffset: UInt64(position))
          offset = position
        }
      } catch { discard() }
    }
  }

  func append(_ data: Data) {
    writer.async { [self] in
      guard let output else { return }
      guard data.count <= size - offset else { discard(); return }
      do {
        try output.write(contentsOf: data)
        offset += data.count
      } catch { discard() }
    }
  }

  func finish() {
    writer.async { [self] in
      guard let output, !handedOff else { return }
      guard offset == size else { discard(); return }
      do { try output.close() } catch { discard(); return }
      self.output = nil
      handedOff = true
      completed(file)
    }
  }

  private func discard() {
    try? output?.close()
    output = nil
    offset = 0
    try? FileManager.default.removeItem(at: file)
  }
}

public struct StreamHTTPFailure: LocalizedError {
  public let status: Int
  public var errorDescription: String? { "HTTP " + String(status) }
}
