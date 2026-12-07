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

  /// Supplies the verified peer of this connection from the application's mutually authenticated TLS transport.
  public protocol SundayMutualTLSContext: RequestContext {
    /// DER encoding of the verified leaf certificate, or nil for an unauthenticated connection.
    var verifiedPeerCertificate: Data? { get async throws }
  }

  /// Validators and authorization services supplied by the application when mounting generated routes.
  public struct SundaySecurity: Sendable {
    /// Trusted subject, permissions and verified string claims returned by the provider.
    public struct Identity: Sendable {
      public let subject: String
      public let permissions: Set<String>
      public let claims: [String: String]

      /// Creates an identity from the provider's validated credentials.
      public init(subject: String, permissions: Set<String> = [], claims: [String: String] = [:]) {
        self.subject = subject
        self.permissions = permissions
        self.claims = claims
      }

      /// Selected subject of the authorized operation.
      public static var current: Self? { scoped }
      @TaskLocal static var scoped: Identity?
    }

    /// Returns nil when the credential is rejected. Provider failures propagate.
    public typealias Validator = @Sendable (String) async throws -> Identity?

    /// A validator bound to one credential mechanism.
    public enum Provider: Sendable {
      case bearer(Validator)
      case basic(@Sendable (String, String) async throws -> Identity?)
      case apiKey(Validator)
      case mutualTLS(@Sendable (Data) async throws -> Identity?)
    }

    /// Where the contract places the credential.
    public enum Mechanism: Sendable, Equatable {
      case bearer, basic, mutualTLS
      case header(String), query(String), cookie(String)
    }

    /// One named scheme and the permissions required from its validator.
    public struct Requirement: Sendable {
      let scheme: String
      let provider: String
      let mechanism: Mechanism
      let permissions: Set<String>

      /// Describes one member of an OpenAPI security requirement.
      public init(_ scheme: String, provider: String, mechanism: Mechanism, permissions: Set<String> = []) {
        self.scheme = scheme
        self.provider = provider
        self.mechanism = mechanism
        self.permissions = permissions
      }
    }

    /// Required server provider missing from application configuration.
    public struct MissingValidator: Error, Equatable {
      public let provider: String
    }

    /// A generated policy could not be bound safely during registration.
    public enum ConfigurationError: Error {
      case wrongMechanism(String), missingSubject(Set<String>), missingRelationshipChecker, inconsistentScheme(String)
    }

    private let providers: [String: Provider]
    private let subjects: [Set<String>: String]
    private let checker: SundayRelationship.Checker?

    /// Configures a bearer-only service.
    public init(validators: [String: Validator] = [:]) {
      self.init(providers: validators.mapValues(Provider.bearer))
    }

    /// Select one subject scheme for every multi-scheme group and supply a checker for relationship-protected routes.
    public init(
      providers: [String: Provider],
      subjects: [Set<String>: String] = [:],
      relationshipChecker: SundayRelationship.Checker? = nil
    ) {
      self.providers = providers
      self.subjects = subjects
      checker = relationshipChecker
    }

    /// Looks up the configured bearer validator before installing routes.
    public func validator(for provider: String) throws -> Validator {
      guard let value = providers[provider] else { throw MissingValidator(provider: provider) }
      guard case .bearer(let validate) = value else { throw ConfigurationError.wrongMechanism(provider) }
      return validate
    }

    /// Resolves every alternative and its subject before any routes are mounted.
    public func bind(_ alternatives: [[Requirement]], relationship: SundayRelationship? = nil) throws -> Policy {
      if relationship != nil, checker == nil { throw ConfigurationError.missingRelationshipChecker }
      var bindings: [String: Binding] = [:]
      let groups = try alternatives.map { requirements in
        let schemes = Set(requirements.map(\.scheme))
        let subject = schemes.count == 1 ? schemes.first : subjects[schemes]
        guard let subject, schemes.contains(subject) else { throw ConfigurationError.missingSubject(schemes) }
        for item in requirements {
          guard let provider = providers[item.provider] else { throw MissingValidator(provider: item.provider) }
          if let existing = bindings[item.scheme],
             existing.name != item.provider || existing.mechanism != item.mechanism {
            throw ConfigurationError.inconsistentScheme(item.scheme)
          }
          bindings[item.scheme] = try Binding(name: item.provider, mechanism: item.mechanism, provider: provider)
        }
        return Group(requirements: requirements, subject: subject)
      }
      return Policy(groups: groups, bindings: bindings, relationship: relationship, checker: checker)
    }

    fileprivate struct Group: Sendable {
      let requirements: [Requirement]
      let subject: String
    }

    fileprivate enum Authentication {
      case missing, invalid, authenticated(Identity)
    }

    fileprivate struct Binding: Sendable {
      let name: String
      let mechanism: Mechanism
      let provider: Provider

      init(name: String, mechanism: Mechanism, provider: Provider) throws {
        switch (mechanism, provider) {
        case (.bearer, .bearer), (.basic, .basic), (.mutualTLS, .mutualTLS),
             (.header, .apiKey), (.query, .apiKey), (.cookie, .apiKey): break
        default: throw ConfigurationError.wrongMechanism(name)
        }
        self.name = name
        self.mechanism = mechanism
        self.provider = provider
      }

      func authenticate(_ request: Request, _ context: some RequestContext) async throws -> Authentication {
        let result: Identity?
        switch provider {
        case .mutualTLS(let validate):
          guard let peer = try await(context as? any SundayMutualTLSContext)?.verifiedPeerCertificate,
                !peer.isEmpty else { return .missing }
          result = try await validate(peer)
        case .basic(let validate):
          let fields = request.headers[values: .authorization]
          guard !fields.isEmpty else { return .missing }
          guard fields.count == 1, let match = fields[0].wholeMatch(of: /(?i:Basic) +([A-Za-z0-9+\/=]+)/),
                let bytes = Data(base64Encoded: String(match.1)), let pair = String(data: bytes, encoding: .utf8),
                let colon = pair.firstIndex(of: ":") else { return .invalid }
          result = try await validate(String(pair[..<colon]), String(pair[pair.index(after: colon)...]))
        case .bearer(let validate):
          return try await Self.bearer(request, validate: validate)
        case .apiKey(let validate):
          let field: SundayRequestParameters.Field
          switch mechanism {
          case .query(let key): field = .query(key)
          case .header(let key): field = .header(key)
          case .cookie(let key): field = .cookie(key)
          default: throw ConfigurationError.wrongMechanism(name)
          }
          guard let key = try? SundayRequestParameters(request).optional(field, parse: { $0 }), !key.isEmpty
          else { return .missing }
          result = try await validate(key)
        }
        return result.map(Authentication.authenticated) ?? .invalid
      }

      static func bearer(_ request: Request, validate: Validator) async throws -> Authentication {
        let fields = request.headers[values: .authorization]
        guard !fields.isEmpty else { return .missing }
        guard fields.count == 1, let match = fields[0].wholeMatch(of: /(?i:Bearer) +([A-Za-z0-9._~+\/-]+=*)/),
              let identity = try await validate(String(match.1)) else { return .invalid }
        return .authenticated(identity)
      }
    }

    /// A registration-time policy that evaluates the contract before calling the delegate.
    public struct Policy: Sendable {
      fileprivate let groups: [Group]
      fileprivate let bindings: [String: Binding]
      fileprivate let relationship: SundayRelationship?
      fileprivate let checker: SundayRelationship.Checker?

      /// Evaluates ordered alternatives and scopes the winning identity to the handler.
      public func withIdentity<Result>(
        for request: Request,
        context: some RequestContext,
        perform: nonisolated(nonsending)() async throws -> Result
      ) async throws -> Result {
        let identity = try await authenticate(request, context)
        if let relationship, let checker {
          try await relationship.authorize(identity, request: request, context: context, checker: checker)
        }
        return try await Identity.$scoped.withValue(identity, operation: perform)
      }

      private func authenticate(_ request: Request, _ context: some RequestContext) async throws -> Identity? {
        if groups.isEmpty { return (context as? any SundayRelationshipContext)?.relationshipIdentity }
        var cache: [String: Authentication] = [:]
        var challenges: [String] = []
        var denied = false
        var insufficientBearer = false
        for group in groups {
          var complete = true
          var permitted = true
          var bearerDenied = false
          for item in group.requirements {
            let result: Authentication
            if let cached = cache[item.scheme] {
              result = cached
            }
            else {
              guard let binding = bindings[item.scheme]
              else { throw ConfigurationError.inconsistentScheme(item.scheme) }
              result = try await binding.authenticate(request, context)
              cache[item.scheme] = result
            }
            switch result {
            case .authenticated(let identity):
              if !item.permissions.isSubset(of: identity.permissions) {
                permitted = false
                if item.mechanism == .bearer { bearerDenied = true }
              }
            case .missing, .invalid:
              complete = false
              let challenge: String
              switch item.mechanism {
              case .basic: challenge = #"Basic realm="Sunday""#
              case .bearer:
                if case .invalid = result {
                  challenge = #"Bearer error="invalid_token""#
                }
                else { challenge = "Bearer" }
              default: continue
              }
              if !challenges.contains(challenge) { challenges.append(challenge) }
            }
          }
          if complete {
            if permitted, case .authenticated(let identity) = cache[group.subject] { return identity }
            denied = true
            insufficientBearer = insufficientBearer || bearerDenied
          }
        }
        if denied {
          var headers = HTTPFields()
          if insufficientBearer { headers[.wwwAuthenticate] = #"Bearer error="insufficient_scope""# }
          throw HTTPError(.forbidden, headers: headers)
        }
        var headers = HTTPFields()
        headers[values: .wwwAuthenticate] = challenges
        throw HTTPError(.unauthorized, headers: headers)
      }
    }

    /// Authorizes previously generated bearer routes.
    public static func withIdentity<Result>(
      for request: Request, permissions: Set<String>, using validate: Validator,
      perform: nonisolated(nonsending)() async throws -> Result
    ) async throws -> Result {
      switch try await Binding.bearer(request, validate: validate) {
      case .missing: throw HTTPError(.unauthorized, headers: [.wwwAuthenticate: "Bearer"])
      case .invalid: throw HTTPError(.unauthorized, headers: [.wwwAuthenticate: #"Bearer error="invalid_token""#])
      case .authenticated(let identity):
        guard permissions.isSubset(of: identity.permissions) else {
          throw HTTPError(.forbidden, headers: [.wwwAuthenticate: #"Bearer error="insufficient_scope""#])
        }
        return try await Identity.$scoped.withValue(identity, operation: perform)
      }
    }
  }
#endif
