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
  /// Repeats a failed delegate invocation within its retry count and elapsed-time budget.
  public struct SundayRetry: Sendable {
    private let maxRetries: Int
    private let delay: Duration
    private let maxDuration: Duration
    private let jitter: Duration
    private let retryOn: @Sendable (any Error) -> Bool
    private let abortOn: @Sendable (any Error) -> Bool

    /// Counts retries after the initial attempt. Use -1 for unlimited retries and zero for an unlimited duration.
    public init(
      maxRetries: Int = 3, delay: Duration = .zero, maxDuration: Duration = .seconds(180),
      jitter: Duration = .milliseconds(200), retryOn: @escaping @Sendable (any Error) -> Bool = { _ in true },
      abortOn: @escaping @Sendable (any Error) -> Bool = { _ in false }
    ) {
      precondition(maxRetries >= -1 && delay >= .zero && maxDuration >= .zero && jitter >= .zero)
      self.maxRetries = maxRetries
      self.delay = delay
      self.maxDuration = maxDuration
      self.jitter = jitter
      self.retryOn = retryOn
      self.abortOn = abortOn
    }

    /// Runs attempts sequentially, propagating cancellation and preserving the final delegate error on exhaustion.
    /// The request can veto a retry once a single-pass input has been consumed.
    public func run<Value>(
      clock: some Clock<Duration> = ContinuousClock(), canRetry: () -> Bool = { true },
      operation: () async throws -> Value
    ) async throws -> Value {
      let start = clock.now
      var remaining = maxRetries
      while true {
        try Task.checkCancellation()
        do {
          let value = try await operation()
          try Task.checkCancellation()
          return value
        }
        catch {
          try Task.checkCancellation()
          guard !(error is CancellationError), remaining != 0, canRetry(), !abortOn(error),
                retryOn(error) else { throw error }
          if remaining > 0 { remaining -= 1 }

          let wait = jitter == .zero ? delay : adjustedDelay(by: .random(in: -1 ... 1))
          let now = clock.now
          if maxDuration > .zero, wait >= maxDuration - start.duration(to: now) { throw error }
          if wait > .zero {
            try await clock.sleep(until: now.advanced(by: wait), tolerance: nil)
          }
          else {
            await Task.yield()
          }
          try Task.checkCancellation()
          guard canRetry() else { throw error }
          // An executor can resume a sleeper after the last admissible start time.
          if maxDuration > .zero, start.duration(to: clock.now) >= maxDuration { throw error }
        }
      }
    }

    func adjustedDelay(by fraction: Double) -> Duration {
      max(.zero, delay + jitter * fraction)
    }
  }
#endif
