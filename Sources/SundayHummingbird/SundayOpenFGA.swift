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
  #if canImport(FoundationNetworking)
    import FoundationNetworking
  #endif

  /// Calls OpenFGA Check for one store and authorization model.
  public struct SundayOpenFGA: Sendable {
    private struct Check: Encodable {
      enum CodingKeys: String, CodingKey {
        case tupleKey = "tuple_key"
        case authorizationModelID = "authorization_model_id"
      }

      let tupleKey: SundayRelationship.Tuple
      let authorizationModelID: String
    }

    private struct Decision: Decodable { let allowed: Bool }

    /// The backend rejected the Check request or the policy requires wildcard expansion.
    public enum CheckError: Error { case unexpectedResponse, wildcardRelation }

    private let endpoint: URL
    private let model: String
    private let session: URLSession
    private let token: @Sendable () async throws -> String?

    /// Creates a checker for the given store and pinned model. The application supplies service credentials.
    public init(
      endpoint: URL,
      store: String,
      model: String,
      session: URLSession = .shared,
      token: @escaping @Sendable () async throws -> String? = { nil }
    ) {
      self.endpoint = endpoint.appendingPathComponent("stores").appendingPathComponent(store)
        .appendingPathComponent("check")
      self.model = model
      self.session = session
      self.token = token
    }

    /// Checks an exact relation. Applications with wildcard policies must supply a checker with model-specific
    /// expansion.
    public func check(_ tuple: SundayRelationship.Tuple) async throws -> Bool {
      guard tuple.relation != "*" else { throw CheckError.wildcardRelation }
      var request = URLRequest(url: endpoint)
      request.httpMethod = "POST"
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      if let token = try await token() { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
      request.httpBody = try JSONEncoder().encode(Check(tupleKey: tuple, authorizationModelID: model))
      let (data, response) = try await session.data(for: request)
      guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw CheckError.unexpectedResponse }
      return try JSONDecoder().decode(Decision.self, from: data).allowed
    }
  }
#endif
