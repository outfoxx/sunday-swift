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

  private let route = SundayOperationKey(api: "inventory", method: "GET", path: "/items/{id}")

  private final class BreakerClock: Clock {
    typealias Instant = ContinuousClock.Instant
    private let current = Mutex(ContinuousClock.now)
    var now: Instant { current.withLock { $0 } }
    var minimumResolution: Duration { .nanoseconds(1) }
    func advance(_ delta: Duration) { current.withLock { $0 += delta } }
    func sleep(until deadline: Instant, tolerance: Duration?) async throws { Issue.record("Admission slept") }
  }

  @Test func rollingWindowWaitsForVolumeAndEvictsInCompletionOrder() async throws {
    let store = SundayMemoryCircuitBreakerStore()
    let settings = SundayCircuitBreaker.Settings(requestVolumeThreshold: 4, failureRatio: 0.65)
    for outcome in [SundayCircuitBreaker.Outcome.failure, .success, .failure, .success, .failure, .failure] {
      let ticket = try #require(try await store.acquire(for: route, settings: settings))
      await store.record(outcome, for: route, ticket: ticket)
    }
    #expect(try await store.acquire(for: route, settings: settings) == nil)
  }

  @Test func halfOpenLimitsProbesAndIgnoresDuplicateAndStaleCompletions() async throws {
    let clock = BreakerClock()
    let store = SundayMemoryCircuitBreakerStore(clock: clock)
    let settings = SundayCircuitBreaker.Settings(requestVolumeThreshold: 1, delay: .seconds(2), successThreshold: 2)
    func admit() async throws -> String { try #require(try await store.acquire(for: route, settings: settings)) }
    let stale = try await admit()
    let trigger = try await admit()
    await store.record(.failure, for: route, ticket: trigger)
    clock.advance(.milliseconds(1999))
    #expect(try await store.acquire(for: route, settings: settings) == nil)
    clock.advance(.milliseconds(1))

    let probes = try await withThrowingTaskGroup(of: String?.self) { group in
      for _ in 0 ..< 32 {
        group.addTask { try await store.acquire(for: route, settings: settings) }
      }
      var admitted: [String] = []
      for try await ticket in group {
        if let ticket { admitted.append(ticket) }
      }
      return admitted
    }
    try #require(probes.count == 2)
    await store.record(.failure, for: route, ticket: probes[0])
    clock.advance(.seconds(2))
    let first = try await admit()
    let second = try await admit()
    await store.record(.success, for: route, ticket: first)
    await store.record(.success, for: route, ticket: first)
    await store.record(.success, for: route, ticket: probes[1])
    #expect(try await store.acquire(for: route, settings: settings) == nil)
    await store.record(.cancelled, for: route, ticket: second)
    let replacement = try await admit()
    await store.record(.success, for: route, ticket: replacement)

    await store.record(.failure, for: route, ticket: stale)
    for _ in 0 ..< 3 {
      _ = try await admit()
    }
  }

  @Test func cancellationReleasesRecoveryProbeAndSkippedErrorStillPropagates() async throws {
    struct Broken: Error {}
    struct Expected: Error {}
    let store = SundayMemoryCircuitBreakerStore()
    let breaker = SundayCircuitBreaker(
      settings: .init(requestVolumeThreshold: 1, delay: .zero),
      skipOn: { $0 is Expected }
    )
    await #expect(throws: Broken.self) {
      try await breaker.run(for: route, using: store) { throw Broken() }
    }
    await #expect(throws: CancellationError.self) {
      try await breaker.run(for: route, using: store) { throw CancellationError() }
    }
    await #expect(throws: Expected.self) {
      try await breaker.run(for: route, using: store) { throw Expected() }
    }
    #expect(try await breaker.run(for: route, using: store) { 42 } == 42)
  }

  @Test func zeroFailureRatioOpensOnlyWhenTheWindowIsFull() async throws {
    let store = SundayMemoryCircuitBreakerStore()
    let breaker = SundayCircuitBreaker(settings: .init(requestVolumeThreshold: 2, failureRatio: 0))
    for _ in 0 ..< 2 {
      try await breaker.run(for: route, using: store) {}
    }
    await #expect(throws: SundayCircuitBreaker.Open.self) {
      try await breaker.run(for: route, using: store) { Issue.record("Open circuit admitted the delegate") }
    }
  }

  @Test func callerCancellationDoesNotCountAsACompletedSuccess() async throws {
    let store = SundayMemoryCircuitBreakerStore()
    // With a zero ratio even a successful completion would open this one-slot window.
    let breaker = SundayCircuitBreaker(settings: .init(requestVolumeThreshold: 1, failureRatio: 0))
    let task = Task {
      try await breaker.run(for: route, using: store) {
        withUnsafeCurrentTask { $0?.cancel() }
        return 1
      }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(try await breaker.run(for: route, using: store) { 2 } == 2)
  }
#endif
