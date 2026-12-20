//
//  Created by Dimitrios Chatzieleftheriou on 22/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

// MARK: - NetworkDataStream

final class NetworkDataStream {
  typealias StreamResult = Result<Response, Error>
  typealias StreamCompletion = (_ event: NetworkDataStream.ResponseEvent) -> ()

  enum State {
    case initialised
    case resumed
    case suspended
    case cancelled
    case finished
  }

  struct Response {
    let response: HTTPURLResponse?
    let data: Data?
  }

  enum ResponseEvent {
    case stream(StreamResult)
    case complete(Completion)
    case response(HTTPURLResponse?)
  }

  struct Completion {
    let response: HTTPURLResponse?
    let error: Error?
  }

  private var streamCallback: StreamCompletion?

  /// The serial queue for all internal async actions.
  private let underlyingQueue: DispatchQueue
  private let id: UUID

  private let lock = NSLock()
  private let onFinish: (NetworkDataStream) -> Void
  private var state: State = .initialised
  private var task: URLSessionTask?

  var isCancelled: Bool { lock.withLock { state == .cancelled } }

  init(id: UUID, underlyingQueue: DispatchQueue, onFinish: @escaping (NetworkDataStream) -> Void) {
    self.id = id
    self.underlyingQueue = underlyingQueue
    self.onFinish = onFinish
  }

  func task(for request: URLRequest, using session: URLSession) -> URLSessionTask {
    let task = session.dataTask(with: request)
    task.priority = URLSessionTask.highPriority
    lock.withLock { self.task = task }
    return task
  }

  @discardableResult
  func responseStream(completion: @escaping StreamCompletion) -> Self {
    lock.withLock {
      if state != .cancelled && state != .finished { streamCallback = completion }
    }
    return self
  }

  @discardableResult
  func resume() -> Self {
    lock.withLock {
      guard state.canBecome(.resumed) else { return }
      state = .resumed
      task?.resume()
    }
    return self
  }

  func cancel() {
    _ = finish(as: .cancelled)
  }

  // A cancel can race the final URLSession callback. Only the winner
  // unregisters the task, and no client callbacks run under the state lock.
  private func finish(as terminal: State) -> StreamCompletion? {
    lock.lock()
    guard state.canBecome(terminal) else {
      lock.unlock()
      return nil
    }
    state = terminal
    let callback = streamCallback
    let completedTask = task
    streamCallback = nil
    task = nil
    lock.unlock()
    if terminal == .cancelled { completedTask?.cancel() }
    onFinish(self)
    return callback
  }

  func suspend() {
    lock.withLock {
      guard state.canBecome(.suspended) else { return }
      state = .suspended
      task?.suspend()
    }
  }

  // MARK: Internal

  func didReceive(response: HTTPURLResponse?) {
    underlyingQueue.async { [weak self] in
      guard let self = self else { return }
      guard let streamCallback = lock.withLock({ self.streamCallback }) else { return }
      streamCallback(.response(response))
    }
  }

  func didReceive(data: Data, response: HTTPURLResponse?) {
    underlyingQueue.async { [weak self] in
      guard let self = self else { return }
      guard let streamCallback = lock.withLock({ self.streamCallback }) else { return }
      let streamResponse = Response(response: response, data: data)
      streamCallback(.stream(.success(streamResponse)))
    }
  }

  func didComplete(with error: Error?, response: HTTPURLResponse?) {
    underlyingQueue.async { [weak self] in
      guard let self = self else { return }
      guard let stream = finish(as: .finished) else { return }
      if let error = error {
        stream(.stream(.failure(error)))
      } else {
        let completion = Completion(response: response, error: error)
        stream(.complete(completion))
      }
    }
  }
}

// MARK: Equatable

extension NetworkDataStream: Equatable {
  static func == (lhs: NetworkDataStream, rhs: NetworkDataStream) -> Bool {
    lhs.id == rhs.id
  }
}

// MARK: Hashable

extension NetworkDataStream: Hashable {
  func hash(into hasher: inout Hasher) {
    hasher.combine(id)
  }
}

extension NetworkDataStream.State {
  func canBecome(_ state: NetworkDataStream.State) -> Bool {
    switch (self, state) {
    case (.initialised, _):
      return true
    case (_, .initialised),
         (.cancelled, _),
         (.finished, _):
      return false
    case (.resumed, .cancelled),
         (.resumed, .suspended),
         (.suspended, .cancelled),
         (.suspended, .resumed):
      return true
    case (.resumed, .resumed),
         (.suspended, .suspended):
      return false
    case (_, .finished):
      return true
    }
  }
}
