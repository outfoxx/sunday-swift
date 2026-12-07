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
  import HummingbirdTesting
  import SundayHummingbird
  import Testing

  @Test func multilineJSONStaysInOneEvent() async throws {
    struct PrettyJSONContext: RequestContext {
      var coreContext: CoreRequestContextStorage

      init(source: ApplicationRequestContextSource) { coreContext = .init(source: source) }

      var responseEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        return encoder
      }
    }

    let router = Router(context: PrettyJSONContext.self)
    router.get("/events") { request, context in
      let events = AsyncThrowingStream<[String], any Error> { continuation in
        continuation.yield(["first\nline", "second"])
        continuation.finish()
      }
      return SundayEventStream.response(events, status: .ok, for: request, context: context)
    }
    try await Application(router: router).test(.router) { client in
      let response = try await client.execute(uri: "/events", method: .get)
      let body = try #require(String(bytes: response.body.readableBytesView, encoding: .utf8))
      let records = body.components(separatedBy: "\n\n")
      try #require(records.count == 2 && records[1].isEmpty)
      let fields = records[0].components(separatedBy: "\n")
      #expect(fields.count > 1)
      try #require(fields.allSatisfy { $0.hasPrefix("data: ") })
      let json = fields.map { $0.dropFirst(6) }.joined(separator: "\n")
      #expect(try JSONDecoder().decode([String].self, from: Data(json.utf8)) == ["first\nline", "second"])
    }
  }

  @Test func namedEventsRequireOneNonemptyFieldLine() throws {
    for name in ["", "placed\ncancelled", "placed\rcancelled", "placed\r\ncancelled"] {
      #expect(throws: EncodingError.self) { try SundayEventStream.Event("payload", name: name) }
    }
    _ = try SundayEventStream.Event("payload", name: "order.placed")
  }

  @Test(arguments: ["one\ntwo", "one\rtwo", "one\u{0}two"])
  func rejectsInvalidResumeIDs(_ id: String) async throws {
    let router = Router()
    router.get("/events") { request, context in
      let frames = AsyncThrowingStream<SundayEventStream.Frame<Int>, any Error> { continuation in
        continuation.yield(.event(1, id: id))
        continuation.finish()
      }
      return SundayEventStream.outboundResponse(
        frames,
        status: .ok,
        for: request,
        context: context,
        event: { try .init($0) }
      )
    }
    try await Application(router: router).test(.router) { client in
      _ = await #expect(throws: EncodingError.self) { try await client.execute(uri: "/events", method: .get) }
    }
  }

  @Test func rawResponsePreservesAnUnterminatedFrame() async throws {
    let router = Router()
    router.get("/events") { request, _ in
      let chunks = AsyncThrowingStream<Data, any Error> { continuation in
        continuation.yield(Data("data:".utf8))
        continuation.yield(Data())
        continuation.yield(Data(" unfinished".utf8))
        continuation.finish()
      }
      return SundayEventStream.rawResponse(chunks, status: .ok, for: request)
    }
    try await Application(router: router).test(.router) { client in
      let response = try await client.execute(uri: "/events", method: .get)
      #expect(response.headers[.contentType] == "text/event-stream")
      #expect(Data(response.body.readableBytesView) == Data("data: unfinished".utf8))
    }
  }
#endif
