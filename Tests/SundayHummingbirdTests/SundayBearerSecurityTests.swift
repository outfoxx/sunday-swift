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

  @Test func bearerValidatorChecksAllPermissionsAndPropagatesFailures() async throws {
    struct Unavailable: Error {}
    let security = SundayBearerSecurity(validators: ["users": { token in
      switch token {
      case "both": return .init(subject: "reader", permissions: ["read", "share"])
      case "read": return .init(subject: "reader", permissions: ["read"])
      case "unavailable": throw Unavailable()
      default: return nil
      }
    },
    ])
    let validate = try security.validator(for: "users")
    let router = Router()
    router.get("/shared") { request, _ in
      try await SundayBearerSecurity.withIdentity(for: request, permissions: ["read", "share"], using: validate) {
        try #require(SundayBearerSecurity.Identity.current).subject
      }
    }
    try await Application(router: router).test(.router) { client in
      for (authorization, status): (String, HTTPResponse.Status) in [
        ("Bearer  both", .ok), ("Bearer read", .forbidden), ("Bearer unavailable", .internalServerError),
        ("Basic both", .unauthorized), ("Bearer", .unauthorized), ("Bearer both extra", .unauthorized),
      ] {
        let response = try await client.execute(uri: "/shared", method: .get, headers: [.authorization: authorization])
        #expect(response.status == status)
      }
      var headers = HTTPFields()
      headers[values: .authorization] = ["Bearer both", "Bearer both"]
      let repeated = try await client.execute(uri: "/shared", method: .get, headers: headers)
      #expect(repeated.status == .unauthorized)
    }
    #expect(SundayBearerSecurity.Identity.current == nil)
  }
#endif
