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
  import SundayCore
  import SundayHummingbird
  import Testing

  @Test func distinguishesInvalidRequestAndResponseBodies() async throws {
    let router = Router()
    router.post("/value") { request, context -> Response in
      let value = try await SundayHTTP
        .decode(Int.self, from: request, context: context, mediaType: "application/json") {
          guard $0 > 0 else { throw ModelValidationError(diagnostics: []) }
        }
      return try SundayHTTP.response(value, status: 201, for: request, context: context) {
        guard $0.isMultiple(of: 2) else { throw ModelValidationError(diagnostics: []) }
      }
    }
    try await Application(router: router).test(.router) { client in
      for (body, status): (String, HTTPResponse.Status) in [
        ("invalid", .badRequest), ("0", .badRequest), ("3", .internalServerError), ("4", .created),
      ] {
        let response = try await client.execute(
          uri: "/value", method: .post, headers: [.contentType: "application/json; charset=utf-8"],
          body: .init(string: body)
        )
        #expect(response.status == status)
      }
    }
  }

  @Test func listBindingsSplitWireDelimitersBeforeDecoding() async throws {
    let router = Router()
    router.get("/values") { request, _ -> [String] in
      let parameters = SundayRequestParameters(request)
      let query = try parameters.requiredList(.query("tag"), explode: true) { $0 }
      let repeated = try parameters.requiredList(.cookie("item"), explode: true) { $0 }
      let packed = try parameters.requiredList(.cookie("packed"), explode: false) { $0 }
      return query + repeated + packed
    }
    try await Application(router: router).test(.router) { client in
      let response = try await client.execute(
        uri: "/values?tag=a+b&tag=%2B&tag=%252B", method: .get,
        headers: [.cookie: "item=a%3Db; item=x%3By; packed=a%2Cb,%2B"]
      )
      #expect(response.status == .ok)
      let values = try JSONDecoder().decode([String].self, from: Data(response.body.readableBytesView))
      #expect(values == ["a b", "+", "%2B", "a=b", "x;y", "a,b", "+"])
    }
  }

  @Test func responseHeadersPreserveSeparateCookiesAndRejectMalformedValues() throws {
    var response = Response(status: .created)
    try SundayResponseHeaders.setList("Set-Cookie", ["a=1; Path=/", "b=2; Path=/"], on: &response)
    #expect(response.headers[values: .setCookie] == ["a=1; Path=/", "b=2; Path=/"])
    let base = try #require(URL(string: "https://example.org/orders/"))
    let location = try #require(URL(string: "1", relativeTo: base))
    try SundayResponseHeaders.set("Location", location, on: &response)
    #expect(throws: HTTPError.self) {
      try SundayResponseHeaders.set("Location", "/orders/1\r\nX-Other: injected", on: &response)
    }
    #expect(response.headers[.location] == "https://example.org/orders/1")
  }

  @Test func negotiatesPlainUTF8AndJSONStringRepresentations() async throws {
    let router = Router()
    let message = "café \"☕\""
    router.get("/text") { request, context in
      try SundayHTTP.response(
        message, status: .created, for: request, context: context,
        mediaTypes: ["text/plain; charset=utf-8", "application/json"]
      )
    }
    try await Application(router: router).test(.router) { client in
      let plain = try await client.execute(uri: "/text", method: .get, headers: [.accept: "text/plain"])
      #expect(plain.status == .created)
      #expect(plain.headers[.contentType] == "text/plain; charset=utf-8")
      #expect(Array(plain.body.readableBytesView) == Array(message.utf8))
      let json = try await client.execute(uri: "/text", method: .get, headers: [.accept: "application/json"])
      #expect(try JSONDecoder().decode(String.self, from: Data(json.body.readableBytesView)) == message)
      let rejected = try await client.execute(uri: "/text", method: .get, headers: [.accept: "image/png"])
      #expect(rejected.status == .notAcceptable)
    }
  }

  @Test func declaredEntityMediaParametersAreEnforced() async throws {
    let router = Router()
    router.post("/value") { request, context in
      let value = try await SundayHTTP.decode(
        Int.self,
        from: request,
        context: context,
        mediaTypes: ["application/json;profile=v1"]
      )
      return try SundayHTTP.response(
        value,
        status: .ok,
        for: request,
        context: context,
        mediaTypes: ["application/json;profile=v1", "application/cbor"]
      )
    }
    try await Application(router: router).test(.router) { client in
      // swiftlint:disable:next large_tuple
      for (content, accept, expected): (String, String, HTTPResponse.Status) in [
        ("application/json;profile=v1", "application/json;profile=v1", .ok),
        ("application/json;profile=v2", "*/*", .unsupportedMediaType),
        ("not a media type", "*/*", .badRequest),
        ("application/json;profile=v1", "application/json;profile=v2", .notAcceptable),
        ("application/json;profile=v1", "application/*;q=0, */*;q=1", .notAcceptable),
      ] {
        let response = try await client.execute(
          uri: "/value",
          method: .post,
          headers: [.contentType: content, .accept: accept],
          body: .init(string: "3")
        )
        #expect(response.status == expected)
      }
    }
  }

  @Test func formBindingPreservesScalarTypesAndRejectsDuplicateScalars() async throws {
    struct Fields: Codable, ResponseCodable {
      let counts: [Int]
      let names: [String: String]
      let enabled: Bool
    }
    let router = Router()
    router.post("/form") { request, context in
      try await SundayHTTP.decode(
        Fields.self,
        from: request,
        context: context,
        mediaTypes: ["application/x-www-form-urlencoded"],
        form: .object([
          "counts": .array(.number),
          "names": .dictionary(.string),
          "enabled": .boolean,
        ])
      )
    }
    try await Application(router: router).test(.router) { client in
      let form = "counts=1&counts=2&names%5Bx%5D=007&enabled=true"
      let response = try await client.execute(
        uri: "/form",
        method: .post,
        headers: [.contentType: "application/x-www-form-urlencoded"],
        body: .init(string: form)
      )
      let fields = try JSONDecoder().decode(Fields.self, from: Data(response.body.readableBytesView))
      #expect(fields.counts == [1, 2] && fields.names["x"] == "007" && fields.enabled)
      for suffix in ["&counts=no", "&enabled=false", "&names%5Bx%5D=8", "&other=%ZZ"] {
        let invalid = try await client.execute(
          uri: "/form",
          method: .post,
          headers: [.contentType: "application/x-www-form-urlencoded"],
          body: .init(string: form + suffix)
        )
        #expect(invalid.status == .badRequest)
      }
    }
  }
#endif
