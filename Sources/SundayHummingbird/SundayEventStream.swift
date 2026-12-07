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

  /// Writes typed and preframed server-sent event responses.
  public enum SundayEventStream {
    /// A typed SSE record produced by an outbound-event delegate.
    public enum Frame<Payload: Sendable>: Sendable {
      /// Delivers a model with optional reconnection metadata. An empty ID clears the resume cursor.
      case event(Payload, id: String? = nil, retryMilliseconds: UInt? = nil)
      /// Sends a comment-only record. Each line of the comment is written as a separate comment field.
      case heartbeat(String)
      /// Updates the client's reconnect delay without delivering a model.
      case retry(milliseconds: UInt)
    }

    /// A JSON event payload and the optional SSE event name used to dispatch it.
    public struct Event: Sendable {
      fileprivate let name: String?
      fileprivate let payload: any Encodable & Sendable

      /// Validates the payload and rejects names that cannot be written on a single SSE field line.
      public init<Value: Encodable & Sendable>(
        _ value: Value, name: String? = nil, validate: (Value) throws -> Void = { _ in }
      ) throws {
        if let name, name.isEmpty || name.utf8.contains(13) || name.utf8.contains(10) {
          throw EncodingError.invalidValue(name, .init(codingPath: [], debugDescription: "Invalid SSE event name"))
        }
        try validate(value)
        self.name = name
        payload = value
      }

      fileprivate func fields(using encoder: JSONEncoder) throws -> String {
        // JSONEncoder emits UTF-8.
        // swiftlint:disable:next optional_data_string_conversion
        let json = try String(decoding: encoder.encode(payload), as: UTF8.self)
        // Pretty-printed JSON needs a data field for every physical line.
        let data = json.split(separator: "\n", omittingEmptySubsequences: false).map { "data: \($0)\n" }
        return (name.map { "event: \($0)\n" } ?? "") + data.joined()
      }
    }

    /// Passing the live request cancels iteration when its client disconnects.
    /// Writes one SSE record per element. Producer, validation, and write failures terminate the response body.
    public static func response<Element: Encodable & Sendable>(
      _ events: AsyncThrowingStream<Element, any Error>, status: HTTPResponse.Status, for request: Request? = nil,
      context: some RequestContext,
      validate: @escaping @Sendable (Element) throws -> Void = { _ in }
    ) -> Response {
      response(events, status: status, for: request, context: context, event: { try Event($0, validate: validate) })
    }

    /// Passing the live request cancels iteration when its client disconnects.
    /// Maps each stream element to its declared SSE name and concrete payload immediately before writing it.
    public static func response<Element: Sendable>(
      _ events: AsyncThrowingStream<Element, any Error>, status: HTTPResponse.Status, for request: Request? = nil,
      context: some RequestContext,
      event: @escaping @Sendable (Element) throws -> Event
    ) -> Response {
      encodedResponse(events, status: status, for: request, context: context) { element, encoder in
        try event(element).fields(using: encoder)
      }
    }

    /// Streams metadata and heartbeats alongside the operation's validated payloads.
    /// Passing the live request cancels iteration when its client disconnects.
    public static func outboundResponse<Payload: Sendable>(
      _ frames: AsyncThrowingStream<Frame<Payload>, any Error>, status: HTTPResponse.Status,
      for request: Request? = nil,
      context: some RequestContext,
      event: @escaping @Sendable (Payload) throws -> Event
    ) -> Response {
      encodedResponse(frames, status: status, for: request, context: context) { frame, encoder in
        switch frame {
        case .event(let payload, let id, let retryMilliseconds):
          var fields = ""
          if let id {
            guard !id.utf8.contains(0), !id.utf8.contains(10), !id.utf8.contains(13) else {
              throw EncodingError.invalidValue(id, .init(codingPath: [], debugDescription: "Invalid SSE event ID"))
            }
            fields += "id: \(id)\n"
          }
          if let retryMilliseconds { fields += "retry: \(retryMilliseconds)\n" }
          return try fields + event(payload).fields(using: encoder)
        case .heartbeat(let comment):
          let lines = comment.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
          return lines.components(separatedBy: "\n").map { ": \($0)\n" }.joined()
        case .retry(let milliseconds):
          return "retry: \(milliseconds)\n"
        }
      }
    }

    /// Writes the supplied bytes verbatim. The delegate owns the UTF-8 encoding and all SSE field and record
    /// delimiters.
    public static func rawResponse(
      _ chunks: AsyncThrowingStream<Data, any Error>, status: HTTPResponse.Status, for request: Request? = nil
    ) -> Response {
      streamingResponse(chunks, status: status, for: request) { ByteBuffer(bytes: $0) }
    }

    private static func encodedResponse<Element: Sendable>(
      _ elements: AsyncThrowingStream<Element, any Error>, status: HTTPResponse.Status, for request: Request?,
      context: some RequestContext,
      fields: @escaping @Sendable (Element, JSONEncoder) throws -> String
    ) -> Response {
      let encoder: JSONEncoder
      if let configured = context.responseEncoder as? JSONEncoder {
        encoder = configured
      }
      else {
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
      }
      return streamingResponse(elements, status: status, for: request) { element in
        try ByteBuffer(string: fields(element, encoder) + "\n")
      }
    }

    private static func streamingResponse<Element: Sendable>(
      _ elements: AsyncThrowingStream<Element, any Error>, status: HTTPResponse.Status, for request: Request?,
      buffer: @escaping @Sendable (Element) throws -> ByteBuffer
    ) -> Response {
      Response(status: status, headers: [.contentType: "text/event-stream"], body: ResponseBody { writer in
        func writeEvents(to writer: inout any ResponseBodyWriter) async throws {
          for try await element in elements {
            try Task.checkCancellation()
            let chunk = try buffer(element)
            if chunk.readableBytes > 0 { try await writer.write(chunk) }
          }
        }

        if let request {
          // An idle delegate may never write again, so observe the peer independently of writes.
          try await request.body.withCancellationOnInboundClose { try await writeEvents(to: &writer) }
        }
        else {
          try await writeEvents(to: &writer)
        }
        try await writer.finish(nil)
      })
    }
  }
#endif
