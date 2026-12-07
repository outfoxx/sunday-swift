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
  @testable import SundayHummingbird
  import Synchronization
  import Testing

  private struct FailedAttempt: Error, Equatable {
    let number: Int
  }

  private final class RetryClock: Clock {
    typealias Instant = ContinuousClock.Instant
    private let time = Mutex(ContinuousClock.now)
    private let oversleep: Duration
    private let beforeWaking: @Sendable () async throws -> Void

    init(oversleep: Duration = .zero, beforeWaking: @escaping @Sendable () async throws -> Void = {}) {
      self.oversleep = oversleep
      self.beforeWaking = beforeWaking
    }

    var now: Instant { time.withLock { $0 } }
    var minimumResolution: Duration { .nanoseconds(1) }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
      try await beforeWaking()
      time.withLock { $0 = deadline.advanced(by: oversleep) }
    }
  }

  @Test func retryDefaultsExhaustWithTheLastError() async {
    var calls = 0
    await #expect(throws: FailedAttempt(number: 4)) {
      try await SundayRetry().run(clock: RetryClock()) {
        calls += 1
        throw FailedAttempt(number: calls)
      }
    }
    #expect(calls == 4)
  }

  @Test func retryTimeBudgetIncludesBackoffAndSchedulerDelay() async {
    for late in [false, true] {
      let clock = RetryClock(oversleep: late ? .seconds(2) : .zero)
      let policy = SundayRetry(maxRetries: -1, delay: .seconds(1), maxDuration: .seconds(3), jitter: .zero)
      var calls = 0
      let expected = late ? 1 : 3
      await #expect(throws: FailedAttempt(number: expected)) {
        try await policy.run(clock: clock) {
          calls += 1
          throw FailedAttempt(number: calls)
        }
      }
      #expect(calls == expected)
    }
  }

  @Test func unlimitedRetryCanRecoverAndJitterIsAdditive() async throws {
    let policy = SundayRetry(maxRetries: -1, delay: .seconds(2), maxDuration: .zero, jitter: .seconds(3))
    #expect(policy.adjustedDelay(by: -1) == .zero)
    #expect(policy.adjustedDelay(by: 0) == .seconds(2))
    #expect(policy.adjustedDelay(by: 1) == .seconds(5))
    var calls = 0
    let result = try await policy.run(clock: RetryClock()) {
      calls += 1
      if calls < 10 { throw FailedAttempt(number: calls) }
      return calls
    }
    #expect(result == 10)
  }

  @Test func retryHonorsExclusionsAndZeroRetryCount() async {
    for policy in [
      SundayRetry(maxRetries: 0),
      SundayRetry(retryOn: { _ in false }),
      SundayRetry(abortOn: { _ in true }),
    ] {
      var calls = 0
      await #expect(throws: FailedAttempt(number: 1)) {
        try await policy.run {
          calls += 1
          throw FailedAttempt(number: calls)
        }
      }
      #expect(calls == 1)
    }
  }

  @Test func retryStopsOnDelegateOrCallerCancellation() async {
    var calls = 0
    await #expect(throws: CancellationError.self) {
      try await SundayRetry().run {
        calls += 1
        throw CancellationError()
      }
    }
    #expect(calls == 1)

    let sleeping = AsyncStream<Void>.makeStream()
    let clock = RetryClock {
      sleeping.continuation.finish()
      try await Task.sleep(for: .seconds(30))
    }
    let attempts = Mutex(0)
    let task = Task {
      try await SundayRetry(delay: .seconds(1), jitter: .zero).run(clock: clock) {
        attempts.withLock { $0 += 1 }
        throw FailedAttempt(number: 1)
      }
    }
    for await _ in sleeping.stream {}
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(attempts.withLock { $0 } == 1)
  }
#endif
