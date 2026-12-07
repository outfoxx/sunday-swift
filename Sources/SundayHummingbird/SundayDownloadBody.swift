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
  import Hummingbird

  /// A raw response whose producer runs for the lifetime of the HTTP body.
  public struct SundayDownloadBody: Sendable {
    private let contentLength: Int?
    private let produce: @Sendable (_ write: (Data) async throws -> Void) async throws -> Void

    /// Creates a lazy producer. Await each write and use defer for cleanup on completion or cancellation.
    public init(_ produce: @escaping @Sendable (_ write: (Data) async throws -> Void) async throws -> Void) {
      contentLength = nil
      self.produce = produce
    }

    /// Creates a producer for a file of known length so the client can detect truncation.
    public init(
      contentLength: Int,
      _ produce: @escaping @Sendable (_ write: (Data) async throws -> Void) async throws -> Void
    ) {
      self.contentLength = contentLength
      self.produce = produce
    }

    private enum LengthError: Error { case mismatch }

    /// Negotiates the binary media type and cancels the producer if its peer disconnects between writes.
    public func response(status: HTTPResponse.Status, for request: Request, mediaTypes: [String]) throws -> Response {
      guard let media = SundayMediaRange.preferred(mediaTypes, accept: request.headers[.accept]) else {
        throw HTTPError(.notAcceptable)
      }
      if let contentLength, contentLength < 0 { throw HTTPError(.internalServerError) }
      // Hummingbird writes the body after the generated route's authorization scope has exited.
      let identity = SundaySecurity.Identity.current
      let body = ResponseBody(contentLength: contentLength) { writer in
        try await request.body.withCancellationOnInboundClose {
          try await SundaySecurity.Identity.$scoped.withValue(identity) {
            var remaining = contentLength
            try await produce { data in
              try Task.checkCancellation()
              if let count = remaining {
                guard data.count <= count else { throw LengthError.mismatch }
                remaining = count - data.count
              }
              if !data.isEmpty { try await writer.write(ByteBuffer(bytes: data)) }
            }
            if let remaining, remaining != 0 { throw LengthError.mismatch }
          }
        }
        try await writer.finish(nil)
      }
      return Response(status: status, headers: [.contentType: media, .vary: "Accept"], body: body)
    }
  }
#endif
