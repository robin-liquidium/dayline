import Foundation

/// Ephemeral HTTP client that reuses HTTP/2 connections during a refresh burst
/// and invalidates its `URLSession` after a short idle period so CFNetwork does
/// not keep an idle `NSURLConnectionLoader` thread, `Cache.db`, or cookie store
/// resident in memory.
actor EphemeralHTTP {
  static let shared = EphemeralHTTP()

  private var session: URLSession?
  private var inFlightCount = 0
  private var idleTask: Task<Void, Never>?

  private static func makeSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.httpCookieStorage = nil
    config.httpCookieAcceptPolicy = .never
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 30
    config.timeoutIntervalForResource = 60
    return URLSession(configuration: config)
  }

  private func acquireSession() -> URLSession {
    idleTask?.cancel()
    idleTask = nil
    inFlightCount += 1
    if let session {
      return session
    }
    let created = Self.makeSession()
    session = created
    return created
  }

  private func releaseSession() {
    inFlightCount = max(0, inFlightCount - 1)
    guard inFlightCount == 0 else { return }
    idleTask?.cancel()
    idleTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(5))
      guard !Task.isCancelled else { return }
      await self?.invalidateIfIdle()
    }
  }

  private func invalidateIfIdle() {
    guard inFlightCount == 0, let session else { return }
    self.session = nil
    session.finishTasksAndInvalidate()
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let activeSession = acquireSession()
    do {
      let result = try await activeSession.data(for: request)
      releaseSession()
      return result
    } catch {
      releaseSession()
      throw error
    }
  }
}
