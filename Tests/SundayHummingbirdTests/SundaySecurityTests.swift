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
  import HummingbirdTesting
  import SundayHummingbird
  import Testing

  @Test func securityPolicyValidatesAllBindingsAtRegistration() throws {
    let security = SundaySecurity(providers: ["token": .bearer { _ in nil }, "key": .apiKey { _ in nil }])
    let token = SundaySecurity.Requirement("token", provider: "token", mechanism: .bearer)
    let key = SundaySecurity.Requirement("key", provider: "key", mechanism: .query("api_key"))
    #expect(throws: SundaySecurity.ConfigurationError.self) { try security.bind([[token, key]]) }
    #expect(throws: SundaySecurity.ConfigurationError.self) {
      try security.bind([[.init("token", provider: "key", mechanism: .bearer)]])
    }
    #expect(throws: SundaySecurity.MissingValidator.self) {
      try security.bind([[token], [.init("cert", provider: "cert", mechanism: .mutualTLS)]])
    }
    #expect(throws: SundaySecurity.ConfigurationError.self) {
      try security.bind(
        [],
        relationship: .init(userType: "user", objectType: "order", source: .fixed("4"), relation: "viewer")
      )
    }
  }

  @Test func alternativesReuseAuthenticationOnlyWithinOneRequest() async throws {
    actor Tokens {
      var calls = 0
      func validate(_ token: String) -> SundaySecurity.Identity? {
        calls += 1
        return token == "reader" ? .init(subject: "user", permissions: ["read"]) : nil
      }
    }
    let tokens = Tokens()
    let security = SundaySecurity(providers: ["token": .bearer { await tokens.validate($0) }])
    let policy = try security.bind(["admin", "read"].map {
      [.init("jwt", provider: "token", mechanism: .bearer, permissions: [$0])]
    })
    let router = Router()
    router.get("/") { request, context in
      try await policy
        .withIdentity(for: request, context: context) { try #require(SundaySecurity.Identity.current).subject }
    }
    try await Application(router: router).test(.router) { client in
      for (token, status): (String, HTTPResponse.Status) in [("reader", .ok), ("invalid", .unauthorized)] {
        let response = try await client.execute(uri: "/", method: .get, headers: [.authorization: "Bearer \(token)"])
        #expect(response.status == status)
      }
      #expect(await tokens.calls == 2)
    }
  }

  @Test func relationshipOnlyRouteRequiresTrustedContextIdentity() async throws {
    let security = SundaySecurity(providers: [:], relationshipChecker: { _ in
      Issue.record("Checked a relationship for an unauthenticated caller")
      return true
    })
    let policy = try security.bind([], relationship: .init(
      userType: "user", objectType: "order", source: .fixed("4"), relation: "viewer"
    ))
    let router = Router()
    router.get("/") { request, context in
      try await policy.withIdentity(for: request, context: context) {
        Issue.record("Invoked the protected delegate")
        return "order"
      }
    }
    try await Application(router: router).test(.router) { client in
      let response = try await client.execute(uri: "/", method: .get)
      #expect(response.status == .unauthorized)
    }
  }

  @Test func repeatedAPIKeysAreRejectedBeforeValidation() async throws {
    let security = SundaySecurity(providers: ["key": .apiKey { _ in
      Issue.record("Validated an ambiguous credential")
      return .init(subject: "unexpected")
    },
    ])
    let router = Router()
    let header = try #require(HTTPFields.Element.Name("X-Key"))
    for (path, mechanism): (String, SundaySecurity.Mechanism) in [
      ("/header", .header("X-Key")), ("/query", .query("key")), ("/cookie", .cookie("key")),
    ] {
      let policy = try security.bind([[.init("key", provider: "key", mechanism: mechanism)]])
      router.get(RouterPath(path)) { request, context in
        try await policy.withIdentity(for: request, context: context) { "unexpected" }
      }
    }
    try await Application(router: router).test(.router) { client in
      var repeated = HTTPFields()
      repeated[values: header] = ["one", "two"]
      for (uri, fields): (String, HTTPFields) in [
        ("/header", repeated), ("/query?key=one&key=two", [:]), ("/cookie", [.cookie: "key=one; key=two"]),
      ] {
        let response = try await client.execute(uri: uri, method: .get, headers: fields)
        #expect(response.status == .unauthorized)
      }
    }
  }
#endif
