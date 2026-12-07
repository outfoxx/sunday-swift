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

  @Test func emptyDownloadPreservesStatusAndNegotiatedMediaType() async throws {
    let router = Router()
    router.get("/file") { request, _ in
      try SundayDownloadBody { write in
        try await write(Data())
      }.response(status: .created, for: request, mediaTypes: ["application/octet-stream;profile=archive"])
    }
    try await Application(router: router).test(.ahc(.http)) { client in
      let response = try await client.execute(uri: "/file", method: .get, headers: [.accept: "application/*"])
      #expect(response.status == .created)
      #expect(response.headers[.contentType] == "application/octet-stream;profile=archive")
      #expect(response.headers[.vary] == "Accept")
      #expect(response.body.readableBytes == 0)
    }
  }

  @Test func reusedDownloadBodyUsesTheIdentityOfEachResponse() async throws {
    let body = SundayDownloadBody { write in
      let identity = SundaySecurity.Identity.current
      try await write(Data((identity?.subject ?? "public").utf8))
    }
    let policy = try SundaySecurity(validators: ["reader": { .init(subject: $0) }])
      .bind([[.init("bearer", provider: "reader", mechanism: .bearer)]])
    let router = Router()
    router.get("/private") { request, context in
      try await policy.withIdentity(for: request, context: context) {
        try body.response(status: .ok, for: request, mediaTypes: ["application/octet-stream"])
      }
    }
    router.get("/public") { request, _ in
      try body.response(status: .ok, for: request, mediaTypes: ["application/octet-stream"])
    }
    try await Application(router: router).test(.ahc(.http)) { client in
      // Hummingbird closes the HTTP/1 connection after a disconnect-aware body finishes.
      for subject in ["one", "two"] {
        let response = try await client.execute(
          uri: "/private",
          method: .get,
          headers: [.authorization: "Bearer " + subject, .connection: "close"]
        )
        #expect(String(buffer: response.body) == subject)
      }
      let response = try await client.execute(uri: "/public", method: .get, headers: [.connection: "close"])
      #expect(String(buffer: response.body) == "public")
    }
  }

  @Test func declaredDownloadLengthBoundsWrites() async throws {
    let router = Router()
    router.get("/{length}") { request, context in
      let length: Int = try context.parameters.require("length", as: Int.self)
      return try SundayDownloadBody(contentLength: length) { write in
        try await write(Data([1, 2]))
        try await write(Data([3, 4]))
      }.response(status: .ok, for: request, mediaTypes: ["application/octet-stream"])
    }
    try await Application(router: router).test(.ahc(.http)) { client in
      let headers: HTTPFields = [.connection: "close"]
      let exact = try await client.execute(uri: "/4", method: .get, headers: headers)
      #expect(exact.headers[.contentLength] == "4" && Array(exact.body.readableBytesView) == [1, 2, 3, 4])
      let invalid = try await client.execute(uri: "/-1", method: .get, headers: headers)
      #expect(invalid.status == .internalServerError)
      for length in [3, 5] {
        do {
          _ = try await client.execute(uri: "/\(length)", method: .get, headers: headers)
          Issue.record("A mismatched file length completed")
        }
        catch {}
      }
    }
  }
#endif
