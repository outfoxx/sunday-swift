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

  /// A deadline for one invocation of an application delegate.
  public enum SundayTimeout {
    /// The attempt reached its server deadline and its child tasks have finished.
    public struct Expired: HTTPResponseError {
      /// HTTP status for an expired operation.
      public var status: HTTPResponse.Status { .gatewayTimeout }

      /// Encodes the deadline failure as RFC 9457 Problem Details.
      public func response(from request: Request, context: some RequestContext) throws -> Response {
        let problem = GenericProblem(
          type: "about:blank",
          title: status.reasonPhrase,
          status: status.code,
          detail: "The operation exceeded its server timeout."
        )
        return try SundayHTTP.problem(problem, status: status, for: request, context: context)
      }
    }

    /// Cancels an expired attempt and waits for it to finish. Caller cancellation propagates as cancellation.
    public static func run<Value: Sendable>(
      for duration: Duration, clock: some Clock<Duration> = ContinuousClock(),
      operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
      try Task.checkCancellation()
      guard duration > .zero else { throw Expired() }
      let deadline = clock.now.advanced(by: duration)
      do {
        let value = try await withThrowingTaskGroup(of: Value.self) { group in
          defer { group.cancelAll() }
          group.addTask {
            try Task.checkCancellation()
            guard clock.now < deadline else { throw Expired() }
            let result: Result<Value, any Error>
            do {
              result = try .success(await operation())
            }
            catch { result = .failure(error) }
            // A busy executor can delay the timer beyond the deadline.
            guard clock.now < deadline else { throw Expired() }
            return try result.get()
          }
          group.addTask {
            try await clock.sleep(until: deadline, tolerance: nil)
            throw Expired()
          }
          // Both children were added unconditionally.
          return try await group.next()!
        }
        try Task.checkCancellation()
        return value
      }
      catch {
        // The parent can be cancelled while the group is waiting for delegate cleanup.
        try Task.checkCancellation()
        throw error
      }
    }
  }
#endif
