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
  /// Atomic admission and completion for a breaker. Implementations can coordinate independent server replicas.
  public protocol SundayCircuitBreakerStore: Sendable {
    /// Returns a unique opaque ticket for the current state generation, or nil when open or out of probes.
    /// Use the store's clock and throw if admission cannot be determined.
    func acquire(for key: SundayOperationKey, settings: SundayCircuitBreaker.Settings) async throws -> String?

    /// Consumes the ticket once. Ignore duplicates and tickets from an earlier state generation.
    /// Cancellation releases a probe without adding an outcome. Remote stores own completion retries and
    /// abandoned-ticket cleanup so bookkeeping cannot replay a delegate that already ran.
    func record(_ outcome: SundayCircuitBreaker.Outcome, for key: SundayOperationKey, ticket: String) async
  }
#endif
