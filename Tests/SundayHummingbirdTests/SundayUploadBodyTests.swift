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

  @Test func uploadIsSinglePassAndRequestScoped() async throws {
    let router = Router()
    router.post("/upload") { request, context -> Response in
      let body = try await SundayUploadBody.bind(request, context: context, mediaTypes: ["application/octet-stream"])
      #expect(body.canRetry)
      var first = body.makeAsyncIterator()
      var second = body.makeAsyncIterator()
      let bytes = try await first.next()
      #expect(bytes == Data([0xFF]))
      #expect(!body.canRetry)
      do {
        _ = try await second.next()
        Issue.record("A second iterator read a single-pass upload")
      }
      catch is SundayUploadBody.AlreadyConsumed {}
      body.close()
      do {
        _ = try await first.next()
        Issue.record("A closed upload retained its iterator")
      }
      catch is CancellationError {}
      return Response(status: .noContent)
    }
    try await Application(router: router).test(.router) { client in
      let response = try await client.execute(
        uri: "/upload",
        method: .post,
        headers: [.contentType: "application/octet-stream"],
        body: .init(bytes: [0xFF])
      )
      #expect(response.status == .noContent)
    }
  }

  @Test func optionalUploadDistinguishesAbsentFromTypedEmpty() async throws {
    let router = Router()
    router.post("/upload") { request, context -> Response in
      let body = try await SundayUploadBody.bindOptional(
        request,
        context: context,
        mediaTypes: ["application/octet-stream"]
      )
      defer { body?.close() }
      return try await SundayUploadBody.withConsumption(of: body) {
        Response(status: body == nil ? .noContent : .ok)
      }
    }
    try await Application(router: router).test(.router) { client in
      let missing = try await client.execute(uri: "/upload", method: .post)
      #expect(missing.status == .noContent)
      let empty = try await client.execute(
        uri: "/upload",
        method: .post,
        headers: [.contentType: "application/octet-stream"]
      )
      #expect(empty.status == .ok)
    }
  }
#endif
