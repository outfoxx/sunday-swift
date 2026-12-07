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
  /// The atomic admission boundary for a rate-limited delegate. Implementations may be shared across replicas.
  public protocol SundayRateLimitStore: Sendable {
    /// Records one attempt and decides its admission in a single atomic operation using the store's clock.
    /// A denial includes the delay until another attempt could succeed absent competing calls.
    /// Throw when the decision cannot be made. A backend error prevents delegate execution.
    func acquire(for key: SundayRateLimit.Key, policy: SundayRateLimit) async throws -> SundayRateLimit.Decision
  }
#endif
