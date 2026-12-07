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
  import Foundation

  /// Process-local breaker state serialized across admissions and completions for each operation.
  public actor SundayMemoryCircuitBreakerStore: SundayCircuitBreakerStore {
    private let elapsed: @Sendable () -> Duration
    private var circuits: [SundayOperationKey: Circuit] = [:]

    /// Creates a store whose open delay uses the supplied monotonic clock.
    public init(clock: some Clock<Duration> = ContinuousClock()) {
      let start = clock.now
      elapsed = { start.duration(to: clock.now) }
    }

    /// Atomically reserves a closed attempt or half-open probe.
    public func acquire(for key: SundayOperationKey, settings: SundayCircuitBreaker.Settings) throws -> String? {
      try Task.checkCancellation()
      return try circuits[key, default: Circuit(settings: settings)].acquire(at: elapsed(), settings: settings)
    }

    /// Records a completion in the state that admitted the attempt.
    public func record(_ outcome: SundayCircuitBreaker.Outcome, for key: SundayOperationKey, ticket: String) {
      circuits[key]?.record(outcome, ticket: ticket, at: elapsed())
    }

    private struct ConflictingSettings: Error {}

    private struct Circuit {
      enum Phase { case closed, open(since: Duration), halfOpen }
      let settings: SundayCircuitBreaker.Settings
      var phase = Phase.closed
      var tickets: Set<String> = []
      var window: [Bool] = []
      var oldest = 0
      var failures = 0
      var successfulProbes = 0

      mutating func acquire(at now: Duration, settings requested: SundayCircuitBreaker.Settings) throws -> String? {
        guard settings == requested else { throw ConflictingSettings() }
        if case .open(let since) = phase {
          guard now - since >= settings.delay else { return nil }
          phase = .halfOpen
        }
        if case .halfOpen = phase, tickets.count >= settings.successThreshold - successfulProbes { return nil }
        let ticket = UUID().uuidString
        tickets.insert(ticket)
        return ticket
      }

      mutating func record(_ outcome: SundayCircuitBreaker.Outcome, ticket: String, at now: Duration) {
        guard tickets.remove(ticket) != nil, outcome != .cancelled else { return }
        switch phase {
        case .closed:
          if append(failed: outcome == .failure) { transition(to: .open(since: now)) }
        case .halfOpen:
          if outcome == .failure {
            transition(to: .open(since: now))
          }
          else {
            successfulProbes += 1
            if successfulProbes == settings.successThreshold { transition(to: .closed) }
          }
        case .open: break
        }
      }

      mutating func append(failed: Bool) -> Bool {
        if window.count == settings.requestVolumeThreshold {
          if window[oldest] { failures -= 1 }
          window[oldest] = failed
          oldest = (oldest + 1) % window.count
        }
        else {
          window.append(failed)
        }
        if failed { failures += 1 }
        return window.count == settings.requestVolumeThreshold &&
          Double(failures) >= (Double(window.count) * settings.failureRatio).rounded(.up)
      }

      mutating func transition(to phase: Phase) {
        self.phase = phase
        // Invalidating outstanding tickets prevents a late completion from advancing the new state.
        tickets.removeAll()
        window.removeAll()
        oldest = 0
        failures = 0
        successfulProbes = 0
      }
    }
  }
#endif
