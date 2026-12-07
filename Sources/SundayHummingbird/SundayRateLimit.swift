/*
 * Copyright 2026 Outfox, Inc.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *    http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#if HummingbirdServer
  import Hummingbird
  import SundayCore

  /// The maximum number of delegate attempts allowed in a time window.
  public struct SundayRateLimit: Sendable, Equatable {
    /// The stable wire identity used by admission stores.
    public typealias Key = SundayOperationKey

    /// The window accounting algorithm.
    public enum Window: Sendable { case fixed, rolling, smooth }

    /// The result of recording an attempt at the store.
    public enum Decision: Sendable, Equatable {
      case allowed
      case denied(retryAfter: Duration)
    }

    /// A denied admission, rendered as HTTP 429 with a whole-second Retry-After header.
    public struct Rejected: HTTPResponseError {
      /// Time until another attempt could be admitted.
      public let retryAfter: Duration
      /// HTTP status for quota exhaustion.
      public var status: HTTPResponse.Status { .tooManyRequests }

      /// Encodes the rejection as Problem Details with a rounded-up delay.
      public func response(from request: Request, context: some RequestContext) throws -> Response {
        let problem = GenericProblem(
          type: "about:blank",
          title: status.reasonPhrase,
          status: status.code,
          detail: "The operation exceeded its server rate limit."
        )
        var response = try SundayHTTP.problem(problem, status: status, for: request, context: context)
        let parts = max(.zero, retryAfter).components
        response.headers[.retryAfter] = String(UInt64(parts.seconds) + (parts.attoseconds > 0 ? 1 : 0))
        return response
      }
    }

    /// Maximum invocations per window.
    public let value: Int
    /// Duration of the accounting window.
    public let window: Duration
    /// Minimum time between successive attempts, including denials.
    public let minSpacing: Duration
    /// How capacity replenishes.
    public let type: Window

    /// Creates a policy shared by the application and its admission store.
    public init(value: Int, window: Duration = .seconds(1), minSpacing: Duration = .zero, type: Window = .fixed) {
      precondition(value > 0 && window > .zero && minSpacing >= .zero)
      self.value = value
      self.window = window
      self.minSpacing = minSpacing
      self.type = type
    }

    /// Invokes the delegate once after admission. A store failure returns HTTP 503.
    public func run<Value>(
      for key: Key, using store: any SundayRateLimitStore, operation: () async throws -> Value
    ) async throws -> Value {
      try Task.checkCancellation()
      let decision: Decision
      do {
        decision = try await store.acquire(for: key, policy: self)
      }
      catch is CancellationError {
        throw CancellationError()
      }
      catch {
        try Task.checkCancellation()
        throw HTTPError(.serviceUnavailable)
      }
      try Task.checkCancellation()
      if case .denied(let delay) = decision { throw Rejected(retryAfter: delay) }
      return try await operation()
    }
  }
#endif
