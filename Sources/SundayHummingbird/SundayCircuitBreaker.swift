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

  /// Classifies delegate attempts and guards one operation using its configured store.
  public struct SundayCircuitBreaker: Sendable {
    /// State-transition parameters shared with the store.
    public struct Settings: Equatable, Sendable {
      /// Completions in a full rolling window.
      public let requestVolumeThreshold: Int
      /// Fraction of failed completions required to open a full window.
      public let failureRatio: Double
      /// Minimum open time before recovery probes are admitted.
      public let delay: Duration
      /// Number of successful probes required to close the circuit.
      public let successThreshold: Int

      /// Creates a policy using the SmallRye defaults for omitted parameters.
      public init(
        requestVolumeThreshold: Int = 20,
        failureRatio: Double = 0.5,
        delay: Duration = .seconds(5),
        successThreshold: Int = 1
      ) {
        precondition(
          requestVolumeThreshold > 0 && (0 ... 1)
            .contains(failureRatio) && delay >= .zero && successThreshold > 0
        )
        self.requestVolumeThreshold = requestVolumeThreshold
        self.failureRatio = failureRatio
        self.delay = delay
        self.successThreshold = successThreshold
      }
    }

    /// The result reported for a previously admitted attempt.
    public enum Outcome: Sendable { case success, failure, cancelled }

    /// An open circuit or a half-open circuit with all probes allocated.
    public struct Open: HTTPResponseError {
      /// HTTP status returned when the delegate cannot be admitted.
      public var status: HTTPResponse.Status { .serviceUnavailable }

      /// Returns the open-circuit failure as RFC 9457 Problem Details.
      public func response(from request: Request, context: some RequestContext) throws -> Response {
        let problem = GenericProblem(
          type: "about:blank",
          title: status.reasonPhrase,
          status: status.code,
          detail: "The operation's circuit breaker is open."
        )
        return try SundayHTTP.problem(problem, status: status, for: request, context: context)
      }
    }

    private let settings: Settings
    private let failOn: @Sendable (any Error) -> Bool
    private let skipOn: @Sendable (any Error) -> Bool

    /// Creates a breaker. Matching skipped errors occupy successful slots and still propagate to the caller.
    public init(
      settings: Settings = .init(),
      failOn: @escaping @Sendable (any Error) -> Bool = { _ in true },
      skipOn: @escaping @Sendable (any Error) -> Bool = { _ in false }
    ) {
      self.settings = settings
      self.failOn = failOn
      self.skipOn = skipOn
    }

    /// Admits an attempt and reports its outcome once. Unavailable admission storage fails closed.
    public func run<Value>(
      for key: SundayOperationKey, using store: any SundayCircuitBreakerStore, operation: () async throws -> Value
    ) async throws -> Value {
      try Task.checkCancellation()
      let ticket: String?
      do {
        ticket = try await store.acquire(for: key, settings: settings)
      }
      catch is CancellationError {
        throw CancellationError()
      }
      catch {
        try Task.checkCancellation()
        throw HTTPError(.serviceUnavailable)
      }
      guard let ticket else {
        try Task.checkCancellation()
        throw Open()
      }
      let value: Value
      do {
        try Task.checkCancellation()
        value = try await operation()
        try Task.checkCancellation()
      }
      catch {
        if Task.isCancelled || error is CancellationError {
          await store.record(.cancelled, for: key, ticket: ticket)
          throw CancellationError()
        }
        let outcome: Outcome = !skipOn(error) && failOn(error) ? .failure : .success
        await store.record(outcome, for: key, ticket: ticket)
        throw error
      }
      await store.record(.success, for: key, ticket: ticket)
      try Task.checkCancellation()
      return value
    }
  }
#endif
