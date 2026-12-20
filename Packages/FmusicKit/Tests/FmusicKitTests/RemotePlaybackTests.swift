import XCTest
@testable import fmusicKit
@testable import AudioStreaming

private final class PlaybackStub: URLProtocol, @unchecked Sendable {
  static let lock = NSLock()
  nonisolated(unsafe) private static var requests = [String: Int]()
  static func count(_ path: String) -> Int { lock.withLock { requests[path, default: 0] } }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {
    if let path = request.url?.path, path.hasPrefix("/tail-") {
      NotificationCenter.default.post(name: Notification.Name(path + "-stopped"), object: nil)
    }
  }
  override func startLoading() {
    let url = request.url!
    let path = url.path
    if path.hasPrefix("/tail-") {
      NotificationCenter.default.post(name: Notification.Name(path + "-started"), object: nil)
      return
    }
    let count = Self.lock.withLock {
      Self.requests[path, default: 0] += 1
      return Self.requests[path]!
    }
    if path.contains("registry-failure") || (path.contains("timeout") && count == 1) {
      client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
      return
    }
    if path.contains("resume"), count >= 2 {
      let resumed = request.value(forHTTPHeaderField: "Range") == "bytes=4-"
      let response = HTTPURLResponse(url: url, statusCode: resumed ? 206 : 200, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "audio/mpeg", "Content-Length": resumed ? "4" : "8",
                       "Accept-Ranges": "bytes", "Content-Range": resumed ? "bytes 4-7/8" : "bytes 0-7/8"])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(repeating: resumed ? 2 : 1, count: 4))
      if resumed { client?.urlProtocolDidFinishLoading(self) }
      else {
        // Give URLSession time to deliver the first chunk before disconnecting.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
          self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        }
      }
      return
    }
    let status = path.contains("auth") ? 401 : path.contains("forbidden") ? 403 : path.contains("missing") ? 404 : path.contains("busy") ? 503 : 200
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "audio/mpeg", "Content-Length": "8", "Accept-Ranges": "bytes"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(repeating: 1, count: 8))
    client?.urlProtocolDidFinishLoading(self)
  }
}

private final class PlaybackProbe: AudioStreamSourceDelegate {
  let failure = XCTestExpectation(description: "error")
  let data = XCTestExpectation(description: "data")
  private var reason: PlaybackFailure?
  var result: PlaybackFailure? { lock.withLock { reason } }
  func errorOccurred(source: CoreAudioStreamSource, error: Error) {
    lock.withLock { reason = PlaybackFailure.classify(AudioStreaming.AudioPlayerError.networkError(.failure(error))) }
    failure.fulfill()
  }
  private let lock = NSLock()
  private var received = Data()
  var bytes: Data { lock.withLock { received } }
  func dataAvailable(source: CoreAudioStreamSource, data: Data) {
    lock.withLock { received.append(data) }
    self.data.fulfill()
  }
  func endOfFileOccurred(source: CoreAudioStreamSource) {}
  func metadataReceived(data: [String: String]) {}
}

final class RemotePlaybackTests: XCTestCase {
  private func source(_ path: String, _ probe: PlaybackProbe, capture: StreamFileCapture? = nil) -> RemoteAudioSource {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [PlaybackStub.self]
    let stream = RemoteAudioSource(networking: NetworkingClient(configuration: config),
      url: URL(string: "https://playback.invalid" + path)!, underlyingQueue: DispatchQueue(label: path))
    stream.capture = capture
    stream.delegate = probe
    stream.seek(at: 0)
    return stream
  }

  func testFailedProbeRetriesAndIgnoredRangeDoesNotReplayStart() {
    let path = "/timeout-\(UUID()).mp3"
    let probe = PlaybackProbe()
    let stream = source(path, probe)
    defer { stream.close() }
    wait(for: [probe.data], timeout: 4)
    XCTAssertEqual(PlaybackStub.count(path), 3)
    stream.seek(at: 4)
    wait(for: [probe.failure], timeout: 2)
    XCTAssertEqual(PlaybackStub.count(path), 4)
  }

  func testInterruptedTransferResumesFromConsumedBytes() {
    let path = "/resume-\(UUID()).mp3"
    let probe = PlaybackProbe()
    probe.data.expectedFulfillmentCount = 2
    let stream = source(path, probe)
    defer { stream.close() }
    wait(for: [probe.data], timeout: 4)
    XCTAssertEqual(probe.bytes, Data([1, 1, 1, 1, 2, 2, 2, 2]))
    XCTAssertEqual(PlaybackStub.count(path), 3)
  }

  func testStatusControlsQueueRecovery() {
    for (pathName, expected) in [("missing", PlaybackFailure.missing), ("auth", .access), ("forbidden", .access)] {
      let path = "/" + pathName + "-" + UUID().uuidString + ".mp3"
      let probe = PlaybackProbe()
      let stream = source(path, probe)
      defer { stream.close() }
      wait(for: [probe.failure], timeout: 2)
      XCTAssertEqual(PlaybackStub.count(path), 1)
      XCTAssertEqual(probe.result, expected)
      var recovery = PlaybackRecovery<String>()
      XCTAssertEqual(recovery.shouldAdvance(probe.result ?? .interrupted, current: "A", next: "B"), expected == .missing)
    }
  }

  func testPermanentFailureStopsAtProbe() {
    let path = "/missing-\(UUID()).mp3"
    let probe = PlaybackProbe()
    let stream = source(path, probe)
    defer { stream.close() }
    wait(for: [probe.failure], timeout: 2)
    XCTAssertEqual(PlaybackStub.count(path), 1)
  }

  func testBusyServerStopsAfterThreeRetries() {
    let path = "/busy-\(UUID()).mp3"
    let probe = PlaybackProbe()
    let stream = source(path, probe)
    defer { stream.close() }
    wait(for: [probe.failure], timeout: 11)
    XCTAssertEqual(PlaybackStub.count(path), 4)
  }

  func testLeavingTrackCancelsMP4TailRequest() {
    let path = "/tail-\(UUID()).m4a"
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [PlaybackStub.self]
    let client = NetworkingClient(configuration: config)
    let reader = RemoteMp4Restructure(url: URL(string: "https://playback.invalid" + path)!,
                                      networking: client, lock: NSRecursiveLock())
    let started = expectation(forNotification: Notification.Name(path + "-started"), object: nil)
    let stopped = expectation(forNotification: Notification.Name(path + "-stopped"), object: nil)
    reader.fetchAndRestructureMoovAtom(offset: 512) { _ in XCTFail("Stale MP4 result") }
    wait(for: [started], timeout: 2)
    reader.clear()
    wait(for: [stopped], timeout: 2)
    client.networkQueue.sync {}
  }

  func testStreamRegistryReleasesRequestsAcrossRepeatedBatches() {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [PlaybackStub.self]
    let client = NetworkingClient(configuration: config)
    for batch in 0..<10 {
      let done = expectation(description: "terminal callbacks, batch \(batch)")
      done.expectedFulfillmentCount = 100
      for i in 0..<200 {
        let fails = i % 4 == 3
        let path = fails ? "registry-failure" : "registry"
        let request = URLRequest(url: URL(string: "https://playback.invalid/\(path)-\(i)")!)
        let stream = client.stream(request: request)
        if i.isMultiple(of: 2) {
          stream.cancel()
          stream.cancel()
        } else {
          stream.responseStream { event in
            switch event {
            case .complete:
              XCTAssertFalse(fails)
              done.fulfill()
            case .stream(.failure):
              XCTAssertTrue(fails)
              done.fulfill()
            default: break
            }
          }.resume()
        }
      }
      wait(for: [done], timeout: 8)
      client.networkQueue.sync {}
      let remaining = client.tasksLock.withLock(body: { client.tasks.leftValues.count })
      XCTAssertEqual(remaining, 0, "Batch \(batch)")
    }
  }

  func testClosingCancelsRetry() {
    let path = "/timeout-\(UUID()).mp3"
    let probe = PlaybackProbe()
    let stream = source(path, probe)
    Thread.sleep(forTimeInterval: 0.2)
    stream.close()
    probe.data.isInverted = true
    wait(for: [probe.data], timeout: 1.3)
    XCTAssertEqual(PlaybackStub.count(path), 1)
  }
}

private final class PlaybackNetworkFixture: NetStatusProvider {
  private let lock = NSLock()
  private var online = false
  private var callback: ((NetConnectionType) -> Void)?
  var isConnected: Bool { lock.withLock { online } }
  var connectionType: NetConnectionType { .wifi(connected: isConnected) }
  func start(connectionChange: @escaping (NetConnectionType) -> Void) {
    lock.withLock { callback = connectionChange }
  }
  func stop() { lock.withLock { callback = nil } }
  func reconnect() {
    let notify = lock.withLock { online = true; return callback }
    notify?(.wifi(connected: true))
  }
}

extension RemotePlaybackTests {
  func testOfflineWaitDoesNotSpendRetriesAndReconnectResumesOnce() {
    let network = PlaybackNetworkFixture()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [PlaybackStub.self]
    let path = "/timeout-\(UUID()).mp3"
    let stream = RemoteAudioSource(
      networking: NetworkingClient(configuration: config),
      metadataStreamSource: MetadataStreamProcessor(parser: MetadataParser().eraseToAnyParser()),
      icycastHeadersProcessor: IcycastHeadersProcessor(), netStatusProvider: network,
      url: URL(string: "https://playback.invalid" + path)!, httpMethod: nil,
      httpBody: nil, underlyingQueue: DispatchQueue(label: path), httpHeaders: [:]
    )
    let probe = PlaybackProbe()
    stream.delegate = probe
    defer { stream.close() }
    stream.seek(at: 0)
    let offline = expectation(description: "No request until connectivity returns")
    DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { offline.fulfill() }
    wait(for: [offline], timeout: 3)
    XCTAssertEqual(PlaybackStub.count(path), 1)
    network.reconnect()
    network.reconnect()
    wait(for: [probe.data], timeout: 3)
    XCTAssertEqual(PlaybackStub.count(path), 3)
  }
}

extension RemotePlaybackTests {
  func testPlaybackCacheUsesExistingRequestAndPublishesOnlyAtEOF() {
    let path = "/cache-\(UUID()).mp3"
    let probe = PlaybackProbe()
    let written = expectation(description: "received exact stream")
    let stream = source(path, probe, capture: StreamFileCapture(size: 8) { file in
      defer { try? FileManager.default.removeItem(at: file) }
      XCTAssertEqual(try? Data(contentsOf: file), Data(repeating: 1, count: 8))
      written.fulfill()
    })
    defer { stream.close() }
    wait(for: [written, probe.data], timeout: 3)
    XCTAssertEqual(PlaybackStub.count(path), 2, "one header probe, one audio transfer")
  }

  func testPlaybackCacheResumesWithoutDuplicatingBytes() {
    let path = "/resume-cache-\(UUID()).mp3"
    let probe = PlaybackProbe()
    probe.data.expectedFulfillmentCount = 2
    let written = expectation(description: "recovered")
    let stream = source(path, probe, capture: StreamFileCapture(size: 8) { file in
      defer { try? FileManager.default.removeItem(at: file) }
      XCTAssertEqual(try? Data(contentsOf: file), Data([1,1,1,1,2,2,2,2]))
      written.fulfill()
    })
    defer { stream.close() }
    wait(for: [written, probe.data], timeout: 5)
    XCTAssertEqual(PlaybackStub.count(path), 3)
  }

  func testPlaybackCacheRejectsTruncationAndSeekHoles() {
    let invalid = expectation(description: "invalid cache must not publish")
    invalid.isInverted = true
    let url = URL(string: "https://playback.invalid/partial")!
    let sink = StreamFileCapture(size: 8) { file in
      try? FileManager.default.removeItem(at: file)
      invalid.fulfill()
    }
    let full = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length":"8"])
    sink.begin(full, at: 0)
    sink.append(Data([1,2]))
    sink.finish()
    sink.begin(full, at: 0)
    sink.append(Data([1,2]))
    sink.begin(HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1",
                               headerFields: ["Content-Range":"bytes 4-7/8","Content-Length":"4"]), at: 4)
    sink.append(Data([5,6,7,8]))
    sink.finish()
    wait(for: [invalid], timeout: 0.3)
  }
}

extension RemotePlaybackTests {
  func testSeekWhileDecoderIsBusyDoesNotLoseLastTarget() throws {
    let seek = SeekRequest()
    XCTAssertTrue(seek.submit(1))
    let first = try XCTUnwrap(seek.pending)
    XCTAssertFalse(seek.submit(6))
    XCTAssertFalse(seek.submit(2))
    XCTAssertTrue(seek.finish(version: first.version))
    let final = try XCTUnwrap(seek.pending)
    XCTAssertEqual(final.time, 2)
    XCTAssertFalse(seek.finish(version: final.version))
    XCTAssertFalse(seek.requested)
    XCTAssertTrue(seek.submit(0))
    seek.clear()
    XCTAssertNil(seek.pending)
  }
}
