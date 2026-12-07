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

  /// Application-owned request properties and authenticated principal available to relationship-only routes.
  public protocol SundayRelationshipContext: RequestContext {
    /// Identity established by trusted application middleware for a route without a wire credential requirement.
    var relationshipIdentity: SundaySecurity.Identity? { get }
    /// Resolves an application-owned object identifier.
    func relationshipProperty(_ name: String) -> String?
  }

  /// One generated relationship authorization check.
  public struct SundayRelationship: Sendable {
    /// Source of the object identifier in the contract.
    public enum Source: Sendable {
      case fixed(String), path(String), query(String), header(String), property(String)
    }

    /// Fully bound relationship for the application's authorization service.
    public struct Tuple: Encodable, Sendable {
      public let user: String
      public let relation: String
      public let object: String
    }

    /// Returns the relationship decision or throws on backend failure.
    public typealias Checker = @Sendable (Tuple) async throws -> Bool

    private let userType: String
    private let objectType: String
    private let source: Source
    private let relation: String
    private let claims: [String]
    private let principalFallback: Bool

    /// Creates a check using the selected scheme's verified claims or subject.
    public init(
      userType: String,
      objectType: String,
      source: Source,
      relation: String,
      claims: [String] = [],
      principalFallback: Bool = true
    ) {
      self.userType = userType
      self.objectType = objectType
      self.source = source
      self.relation = relation
      self.claims = claims
      self.principalFallback = principalFallback
    }

    func authorize(
      _ identity: SundaySecurity.Identity?,
      request: Request,
      context: some RequestContext,
      checker: Checker
    ) async throws {
      guard let identity else { throw HTTPError(.unauthorized) }
      let principal = claims.lazy.compactMap { identity.claims[$0] }.first { !$0.isEmpty }
      guard let subject = principal ?? (principalFallback ? identity.subject : nil), Self.validID(subject)
      else { throw HTTPError(.forbidden) }
      let id: String?
      switch source {
      case .fixed(let value): id = value
      case .path(let name): id = context.parameters.get(name)
      case .query(let name): id = try SundayRequestParameters(request).optional(.query(name), parse: { $0 })
      case .header(let name): id = try SundayRequestParameters(request).optional(.header(name), parse: { $0 })
      case .property(let name): id = (context as? any SundayRelationshipContext)?.relationshipProperty(name)
      }
      guard let id, Self.validID(id) else { throw HTTPError(.badRequest) }
      guard try await checker(.init(user: "\(userType):\(subject)", relation: relation, object: "\(objectType):\(id)"))
      else { throw HTTPError(.forbidden) }
    }

    private static func validID(_ id: String) -> Bool {
      !id.isEmpty && !id.contains { $0.isWhitespace || $0 == "#" || $0 == "*" }
    }
  }
#endif
