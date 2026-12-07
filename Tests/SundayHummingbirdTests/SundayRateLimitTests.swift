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
  import SundayHummingbird
  import Synchronization
  import Testing

  private final class AdmissionClock: Clock {
    typealias Instant = ContinuousClock.Instant
    private let time = Mutex(ContinuousClock.now)
    var now: Instant { time.withLock { $0 } }
    var minimumResolution: Duration { .nanoseconds(1) }
    func advance(_ amount: Duration) { time.withLock { $0 += amount } }
    func sleep(until deadline: Instant, tolerance: Duration?) async throws { Issue.record("Admission slept") }
  }

  private let key = SundayRateLimit.Key(api: "orders", method: "GET", path: "/orders/{id}")

  @Test func fixedWindowResetsAtStoreBoundariesAndCountsSpacingRejections() async throws {
    let clock = AdmissionClock()
    let store = SundayMemoryRateLimitStore(clock: clock)
    let policy = SundayRateLimit(value: 2, window: .seconds(10), minSpacing: .seconds(2))
    clock.advance(.seconds(7))
    #expect(try await store.acquire(for: key, policy: policy) == .allowed)
    #expect(try await store.acquire(for: key, policy: policy) == .denied(retryAfter: .seconds(3)))
    clock.advance(.seconds(3))
    #expect(try await store.acquire(for: key, policy: policy) == .allowed)
    clock.advance(.seconds(35))
    #expect(try await store.acquire(for: key, policy: policy) == .allowed)
  }

  @Test func rollingWindowCountsRejectedAttempts() async throws {
    let clock = AdmissionClock()
    let store = SundayMemoryRateLimitStore(clock: clock)
    let policy = SundayRateLimit(value: 2, window: .seconds(10), type: .rolling)
    #expect(try await store.acquire(for: key, policy: policy) == .allowed)
    clock.advance(.seconds(2))
    #expect(try await store.acquire(for: key, policy: policy) == .allowed)
    clock.advance(.seconds(1))
    #expect(try await store.acquire(for: key, policy: policy) == .denied(retryAfter: .seconds(9)))
    clock.advance(.seconds(7))
    #expect(try await store.acquire(for: key, policy: policy) == .denied(retryAfter: .seconds(3)))
    clock.advance(.seconds(3))
    #expect(try await store.acquire(for: key, policy: policy) == .allowed)
  }

  @Test func smoothWindowRefillsFromOnePermitAndPreservesCreditOnDenial() async throws {
    let clock = AdmissionClock()
    let store = SundayMemoryRateLimitStore(clock: clock)
    let policy = SundayRateLimit(value: 3, window: .seconds(1), type: .smooth)
    #expect(try await store.acquire(for: key, policy: policy) == .allowed)
    let third = Duration(secondsComponent: 0, attosecondsComponent: 333_333_333_333_333_334)
    #expect(try await store.acquire(for: key, policy: policy) == .denied(retryAfter: third))
    clock.advance(.milliseconds(300))
    #expect(try await store.acquire(for: key, policy: policy) == .denied(retryAfter: third - .milliseconds(300)))
    clock.advance(.milliseconds(100))
    #expect(try await store.acquire(for: key, policy: policy) == .allowed)
    clock.advance(.seconds(10))
    for _ in 0 ..< 3 {
      #expect(try await store.acquire(for: key, policy: policy) == .allowed)
    }
    #expect(try await store.acquire(for: key, policy: policy) == .denied(retryAfter: third))
  }

  @Test func spacingStartsAgainAfterEachRejectionAcrossWindowBoundaries() async throws {
    for type in [SundayRateLimit.Window.fixed, .rolling, .smooth] {
      let clock = AdmissionClock()
      let store = SundayMemoryRateLimitStore(clock: clock)
      let policy = SundayRateLimit(value: 2, window: .seconds(1), minSpacing: .seconds(2), type: type)
      #expect(try await store.acquire(for: key, policy: policy) == .allowed)
      clock.advance(.seconds(1))
      #expect(try await store.acquire(for: key, policy: policy) == .denied(retryAfter: .seconds(2)))
      clock.advance(.seconds(2))
      #expect(try await store.acquire(for: key, policy: policy) == .allowed)
    }
  }

  @Test func concurrentAdmissionIsAtomicForEveryWindow() async throws {
    for type in [SundayRateLimit.Window.fixed, .rolling, .smooth] {
      let clock = AdmissionClock()
      let store = SundayMemoryRateLimitStore(clock: clock)
      let policy = SundayRateLimit(value: 7, type: type)
      clock.advance(.seconds(1))
      let admitted = try await withThrowingTaskGroup(of: Bool.self) { group in
        for _ in 0 ..< 100 {
          group.addTask { try await store.acquire(for: key, policy: policy) == .allowed }
        }
        return try await group.reduce(0) { $0 + ($1 ? 1 : 0) }
      }
      #expect(admitted == 7)
      await #expect(throws: (any Error).self) {
        try await store.acquire(for: key, policy: SundayRateLimit(value: 99))
      }
    }
  }
#endif
