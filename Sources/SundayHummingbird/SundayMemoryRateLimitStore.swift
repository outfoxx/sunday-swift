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
  /// An atomic, process-local admission store. Each operation has its own bucket.
  public actor SundayMemoryRateLimitStore: SundayRateLimitStore {
    private let elapsed: @Sendable () -> Duration
    private var buckets: [SundayRateLimit.Key: Bucket] = [:]

    /// Starts the store's windows on the supplied monotonic clock.
    public init(clock: some Clock<Duration> = ContinuousClock()) {
      let start = clock.now
      elapsed = { start.duration(to: clock.now) }
    }

    /// Records one attempt. Registrations sharing a key must agree on the policy.
    public func acquire(for key: SundayRateLimit.Key, policy: SundayRateLimit) throws -> SundayRateLimit.Decision {
      try Task.checkCancellation()
      let now = elapsed().ticks
      return try buckets[key, default: Bucket(policy)].record(at: now, policy: policy)
    }

    private struct ConflictingPolicy: Error {}

    // Only the owning store actor touches a bucket or its bounded timestamp ring.
    private struct Bucket {
      let policy: SundayRateLimit
      let window: UInt128
      var lastAttempt: UInt128?
      var fixedPeriod: UInt128 = 0
      var fixedCount = 0
      var timestamps: [UInt128] = []
      var oldest = 0
      var permits = 1
      var fraction: UInt128 = 0

      init(_ policy: SundayRateLimit) {
        self.policy = policy
        window = policy.window.ticks
      }

      mutating func record(at now: UInt128, policy requested: SundayRateLimit) throws -> SundayRateLimit.Decision {
        guard policy == requested else { throw ConflictingPolicy() }
        let spacing = policy.minSpacing.ticks
        let tooSoon = lastAttempt.map { now - $0 < spacing } ?? false
        defer { lastAttempt = now }
        let wait: UInt128
        switch policy.type {
        case .fixed:
          let period = now / window
          if period != fixedPeriod {
            fixedPeriod = period
            fixedCount = 0
          }
          let full = fixedCount == policy.value
          if !full { fixedCount += 1 }
          if !full, !tooSoon { return .allowed }
          wait = fixedCount == policy.value ? window - now % window : 0
        case .rolling:
          let full = timestamps.count == policy.value
          let exhausted = full && now - timestamps[oldest] < window
          if full {
            timestamps[oldest] = now
            oldest = (oldest + 1) % policy.value
          }
          else {
            timestamps.append(now)
          }
          if !exhausted, !tooSoon { return .allowed }
          let age = now - timestamps[oldest]
          wait = timestamps.count == policy.value && age < window ? window - age : 0
        case .smooth:
          refill(over: now - (lastAttempt ?? 0))
          if permits > 0, !tooSoon {
            permits -= 1
            return .allowed
          }
          wait = permits == 0 ? 1 + (window - fraction - 1) / UInt128(policy.value) : 0
        }
        // Even a denied invocation resets spacing and may have displaced the oldest rolling timestamp.
        return .denied(retryAfter: Duration(ticks: max(spacing, wait)))
      }

      private mutating func refill(over elapsed: UInt128) {
        if elapsed >= window {
          permits = policy.value
          fraction = 0
        }
        else {
          // Preserve fractional permits exactly even when elapsed * capacity exceeds UInt128.
          let refill = window.dividingFullWidth(elapsed.multipliedFullWidth(by: UInt128(policy.value)))
          fraction += refill.remainder
          let gained = Int(refill.quotient) + (fraction >= window ? 1 : 0)
          permits += min(gained, policy.value - permits)
          fraction = permits == policy.value ? 0 : fraction % window
        }
      }
    }
  }

  private extension Duration {
    static let ticksPerSecond: UInt128 = 1_000_000_000_000_000_000

    var ticks: UInt128 {
      UInt128(components.seconds) * Self.ticksPerSecond + UInt128(components.attoseconds)
    }

    init(ticks: UInt128) {
      let parts = ticks.quotientAndRemainder(dividingBy: Self.ticksPerSecond)
      self.init(secondsComponent: Int64(parts.quotient), attosecondsComponent: Int64(parts.remainder))
    }
  }
#endif
