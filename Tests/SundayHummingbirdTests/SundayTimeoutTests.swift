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

  // A single-deadline clock. The test advances time only after the attempt is running.
  private final class DeadlineClock: Clock {
    typealias Instant = ContinuousClock.Instant
    private let time = Mutex(ContinuousClock.now)
    private let alarm = AsyncStream<Void>.makeStream()

    var now: Instant { time.withLock { $0 } }
    var minimumResolution: Duration { .nanoseconds(1) }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
      if now < deadline {
        for await _ in alarm.stream {}
      }
      try Task.checkCancellation()
    }

    func advance(by duration: Duration) {
      time.withLock { $0 = $0.advanced(by: duration) }
      alarm.continuation.finish()
    }
  }

  // Cleanup can include work that continues after task cancellation.
  private actor CleanupGate {
    var finished = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
      if !released {
        await withCheckedContinuation { waiter = $0 }
      }
      finished = true
    }

    func release() {
      released = true
      waiter?.resume()
      waiter = nil
    }
  }

  @Test(arguments: [false, true])
  func deadlineWaitsForCleanupAndPreservesParentCancellation(cancelParent: Bool) async {
    let clock = DeadlineClock()
    let started = AsyncStream<Void>.makeStream()
    let cancelled = AsyncStream<Void>.makeStream()
    let cleanup = CleanupGate()
    let task = Task {
      try await SundayTimeout.run(for: .seconds(1), clock: clock) {
        await withTaskCancellationHandler {
          started.continuation.finish()
          await cleanup.wait()
          return 42
        } onCancel: { cancelled.continuation.finish() }
      }
    }
    for await _ in started.stream {}
    clock.advance(by: .seconds(1))
    for await _ in cancelled.stream {}
    if cancelParent { task.cancel() }
    #expect(await !cleanup.finished)
    await cleanup.release()

    switch await task.result {
    case .success: Issue.record("Returned a late delegate result")
    case .failure(let error):
      if cancelParent {
        #expect(error is CancellationError)
      }
      else { #expect(error is SundayTimeout.Expired) }
    }
    #expect(await cleanup.finished)
  }

  @Test func timeoutPreservesPromptResultsAndErrors() async throws {
    struct Rejected: Error {}
    let clock = DeadlineClock()
    #expect(try await SundayTimeout.run(for: .seconds(1), clock: clock) { 42 } == 42)
    await #expect(throws: Rejected.self) {
      try await SundayTimeout.run(for: .seconds(1), clock: clock) { throw Rejected() }
    }
    await #expect(throws: SundayTimeout.Expired.self) {
      try await SundayTimeout.run(for: .zero, clock: clock) { Issue.record("Started an expired attempt") }
    }
  }

  @Test func callerCanCancelBeforeDeadline() async {
    let started = AsyncStream<Void>.makeStream()
    let task = Task {
      try await SundayTimeout.run(for: .seconds(1), clock: DeadlineClock()) {
        started.continuation.finish()
        try await Task.sleep(for: .seconds(30))
      }
    }
    for await _ in started.stream {}
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
  }
#endif
