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
  import Synchronization

  /// A request-scoped, single-pass sequence of raw upload bytes, bounded by the request context's upload limit.
  public final class SundayUploadBody: Sendable, AsyncSequence {
    /// Reads the next chunk on demand. A second consumer cannot restart the upload.
    public struct AsyncIterator: AsyncIteratorProtocol {
      fileprivate final class Consumer: Sendable {}
      fileprivate let body: SundayUploadBody
      fileprivate let consumer = Consumer()

      /// Returns the next chunk, or nil at the end of the request.
      public mutating func next() async throws -> Data? {
        try await body.next(for: consumer).map { Data($0.readableBytesView) }
      }
    }

    /// Indicates that application code attempted to consume the same request from multiple iterators.
    public struct AlreadyConsumed: Error {}

    // The lock transfers exclusive access to the upstream iterator for the duration of each asynchronous read.
    private final class Cursor: @unchecked Sendable {
      var iterator: RequestBody.AsyncIterator
      var first: ByteBuffer?
      var remaining: Int
      var expected: Int?

      init(_ iterator: RequestBody.AsyncIterator, first: ByteBuffer?, limit: Int, expected: Int?) {
        self.iterator = iterator
        self.first = first
        remaining = limit
        self.expected = expected
      }

      func next() async throws -> ByteBuffer? {
        try Task.checkCancellation()
        let chunk: ByteBuffer?
        if let first {
          chunk = first
          self.first = nil
        }
        else {
          chunk = try await iterator.next()
        }
        try Task.checkCancellation()
        guard let chunk else {
          if let expected, expected != 0 { throw HTTPError(.badRequest) }
          return nil
        }
        guard chunk.readableBytes <= remaining else { throw HTTPError(.contentTooLarge) }
        remaining -= chunk.readableBytes
        if let expected {
          guard chunk.readableBytes <= expected else { throw HTTPError(.badRequest) }
          self.expected = expected - chunk.readableBytes
        }
        return chunk
      }
    }

    private struct State {
      var cursor: Cursor?
      var consumer: AsyncIterator.Consumer?
      var finished = false
      var failure: (any Error)?
    }

    private let state: Mutex<State>

    private init(_ cursor: Cursor) { state = Mutex(State(cursor: cursor)) }

    /// Creates an iterator. Reading the first chunk claims the body for this iterator.
    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(body: self) }

    /// True until a consumer starts reading, including a read that fails or reaches EOF.
    public var canRetry: Bool { state.withLock { $0.consumer == nil && !$0.finished && $0.failure == nil } }

    /// Releases the upstream iterator when the route exits. Later reads throw cancellation.
    public func close() {
      state.withLock {
        $0.cursor = nil
        $0.failure = CancellationError()
      }
    }

    /// Binds a required binary request body. A typed zero-length upload is a present body.
    public static func bind(
      _ request: Request,
      context: some RequestContext,
      mediaTypes: [String]
    ) async throws -> SundayUploadBody {
      guard let body = try await bindOptional(request, context: context, mediaTypes: mediaTypes) else {
        throw HTTPError(.badRequest)
      }
      return body
    }

    /// Binds an optional binary body, preserving the first chunk for requests without representation headers.
    public static func bindOptional(
      _ request: Request,
      context: some RequestContext,
      mediaTypes: [String]
    ) async throws -> SundayUploadBody? {
      let header = request.headers[.contentType]
      guard let media = SundayMediaRange(header ?? "application/octet-stream"),
            media.isConcrete else { throw HTTPError(.badRequest) }
      guard mediaTypes.contains(where: { SundayMediaRange($0)?.matches(media) == true })
      else { throw HTTPError(.unsupportedMediaType) }
      var length: Int?
      if let field = request.headers[.contentLength] {
        guard let count = Int(field), count >= 0 else { throw HTTPError(.badRequest) }
        guard count <= context.maxUploadSize else { throw HTTPError(.contentTooLarge) }
        length = count
      }
      var iterator = request.body.makeAsyncIterator()
      var first: ByteBuffer?
      if header == nil, (length ?? 0) == 0 {
        repeat {
          first = try await iterator.next()
        }
        while first?.readableBytes == 0
        guard first != nil else {
          return nil
        }
      }
      return SundayUploadBody(Cursor(iterator, first: first, limit: context.maxUploadSize, expected: length))
    }

    /// Checks any unread bytes before a successful delegate result can commit its response.
    public static func withConsumption<Result>(
      of body: SundayUploadBody?,
      _ operation: () async throws -> Result
    ) async throws -> Result {
      let result = try await operation()
      if let body { while try await body.next(for: nil) != nil {} }
      return result
    }

    private func next(for consumer: AsyncIterator.Consumer?) async throws -> ByteBuffer? {
      let cursor: Cursor? = try state.withLock { state in
        if let consumer {
          if let owner = state.consumer, owner !== consumer { throw AlreadyConsumed() }
          state.consumer = consumer
        }
        if let failure = state.failure { throw failure }
        if state.finished { return nil }
        guard let cursor = state.cursor else { throw AlreadyConsumed() }
        state.cursor = nil
        return cursor
      }
      guard let cursor else { return nil }
      do {
        let chunk = try await cursor.next()
        try state.withLock {
          if let failure = $0.failure { throw failure }
          $0.finished = chunk == nil
          if chunk != nil { $0.cursor = cursor }
        }
        return chunk
      }
      catch {
        state.withLock { $0.failure = error }
        throw error
      }
    }
  }
#endif
