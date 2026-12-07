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
  import SundayCore

  /// Reads scalar and list arguments for one generated route.
  public struct SundayRequestParameters {
    /// The declared location and case-sensitive wire name (header names are case-insensitive).
    public enum Field {
      case path(String), label(String), matrix(String, name: String), query(String), header(String), cookie(String)
    }

    private let request: Request

    /// Uses the request's original query and header fields for binding.
    public init(_ request: Request) { self.request = request }

    /// Reads one value, preserving the difference between an empty string and an absent field.
    public func optional<T>(_ field: Field, parse: (String) -> T?) throws -> T? {
      let values = try strings(field, list: false, explode: true)
      guard let first = values.first else { return nil }
      guard values.count == 1, let result = parse(first) else { throw HTTPError(.badRequest) }
      return result
    }

    /// Rejects an absent or malformed required field.
    public func required<T>(_ field: Field, parse: (String) -> T?) throws -> T {
      guard let value = try optional(field, parse: parse) else { throw HTTPError(.badRequest) }
      return value
    }

    /// Parses each list element in wire order.
    public func optionalList<T>(
      _ field: Field,
      explode: Bool,
      separator: String = ",",
      parse: (String) -> T?
    ) throws -> [T]? {
      let values = try strings(field, list: true, explode: explode, separator: separator)
      guard !values.isEmpty else { return nil }
      return try values.map {
        guard let value = parse($0) else { throw HTTPError(.badRequest) }
        return value
      }
    }

    /// Rejects an absent list or an invalid element.
    public func requiredList<T>(
      _ field: Field,
      explode: Bool,
      separator: String = ",",
      parse: (String) -> T?
    ) throws -> [T] {
      guard let values = try optionalList(field, explode: explode, separator: separator, parse: parse)
      else { throw HTTPError(.badRequest) }
      return values
    }

    /// Requires unique set elements while the original wire multiplicity is still available.
    public func optionalSet<T: Hashable>(
      _ field: Field,
      explode: Bool,
      separator: String = ",",
      parse: (String) -> T?
    ) throws -> Set<T>? {
      guard let list = try optionalList(field, explode: explode, separator: separator, parse: parse) else { return nil }
      let values = Set(list)
      guard values.count == list.count else { throw HTTPError(.badRequest) }
      return values
    }

    /// Reads a required set, rejecting both omission and duplicate elements.
    public func requiredSet<T: Hashable>(
      _ field: Field,
      explode: Bool,
      separator: String = ",",
      parse: (String) -> T?
    ) throws -> Set<T> {
      guard let values = try optionalSet(field, explode: explode, separator: separator, parse: parse) else {
        throw HTTPError(.badRequest)
      }
      return values
    }

    /// Reads bracketed query object fields with the same scalar conversions as URL-encoded forms.
    public func optionalObject<T: Decodable>(_ name: String, as type: T.Type, schema: URLFormSchema) throws -> T? {
      let prefix = name + "["
      var fields: [String] = []
      for pair in (request.uri.query ?? "").split(separator: "&") {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let key = parts[0].replacingOccurrences(of: "+", with: " ").removingPercentEncoding else {
          throw HTTPError(.badRequest)
        }
        guard key.hasPrefix(prefix) else { continue }
        let path = key.dropFirst(prefix.count)
        guard let end = path.firstIndex(of: "]"), end != path.startIndex else { throw HTTPError(.badRequest) }
        let relative = String(path[..<end]) + path[path.index(after: end)...]
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let encoded = relative.addingPercentEncoding(withAllowedCharacters: safe)
        else { throw HTTPError(.badRequest) }
        fields.append(encoded + (parts.count == 2 ? "=" + parts[1] : ""))
      }
      guard !fields.isEmpty else { return nil }
      do {
        return try schema.decode(type, from: fields.joined(separator: "&"))
      }
      catch { throw HTTPError(.badRequest) }
    }

    /// Requires at least one field of a deep-object parameter.
    public func requiredObject<T: Decodable>(_ name: String, as type: T.Type, schema: URLFormSchema) throws -> T {
      guard let value = try optionalObject(name, as: type, schema: schema) else { throw HTTPError(.badRequest) }
      return value
    }

    /// Converts string-backed models through their generated decoder, including tolerant enum cases.
    public static func stringValue<T: Decodable>(_ type: T.Type, from text: String) -> T? {
      try? JSONDecoder().decode(type, from: JSONEncoder().encode(text))
    }

    /// Applies a shared model's request-direction validator before delegation.
    public static func validate<T>(_ value: T, using validation: (T) throws -> Void) throws {
      do {
        try validation(value)
      }
      catch is ModelValidationError { throw HTTPError(.badRequest) }
    }

    /// Applies schema constraints to the bound wire value before invoking the delegate.
    public static func validate(
      _ value: ModelValidationValue,
      field: String,
      constraints: ModelValueConstraints
    ) throws {
      var context = ModelValidationContext(collectsDiagnostics: true, path: [.property(field)])
      guard constraints.isValid(value, context: &context) else {
        throw HTTPError(.badRequest, message: context.validationError.localizedDescription)
      }
    }

    /// Accepts literal booleans and Sunday's numeric query representation.
    public static func queryBool(_ value: String) -> Bool? {
      switch value {
      case "1": true
      case "0": false
      default: Bool(value)
      }
    }

    private func strings(_ field: Field, list: Bool, explode: Bool, separator: String = ",") throws -> [String] {
      switch field {
      case .path(let raw):
        return try Self.pathValues(raw, separator: list ? "," : nil)
      case .label(let raw):
        guard raw.first == "." else { throw HTTPError(.badRequest) }
        return try Self.pathValues(String(raw.dropFirst()), separator: list ? (explode ? "." : ",") : nil)
      case .matrix(let raw, let name):
        guard raw.first == ";" else { throw HTTPError(.badRequest) }
        let pairs = raw.dropFirst().split(separator: ";", omittingEmptySubsequences: false)
        guard list && explode || pairs.count == 1 else { throw HTTPError(.badRequest) }
        return try pairs.flatMap { pair in
          let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
          guard let key = parts.first, key.removingPercentEncoding == name else { throw HTTPError(.badRequest) }
          return try Self.pathValues(parts.count == 2 ? String(parts[1]) : "", separator: list && !explode ? "," : nil)
        }
      case .header(let name):
        guard let fieldName = HTTPFields.Element.Name(name) else { throw HTTPError(.badRequest) }
        let lines = request.headers[values: fieldName]
        guard list else { return lines }
        return lines.flatMap { $0.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
      case .query(let name):
        return try Self.values(
          (request.uri.query ?? "").split(separator: "&"),
          name: name,
          query: true,
          list: list,
          explode: explode,
          separator: separator
        )
      case .cookie(let name):
        let pairs = request.headers[values: .cookie].flatMap { $0.split(separator: ";") }
        return try Self.values(pairs, name: name, query: false, list: list, explode: explode, separator: separator)
      }
    }

    private static func pathValues(_ raw: String, separator: String?) throws -> [String] {
      try (separator.map { raw.components(separatedBy: $0) } ?? [raw]).map {
        guard let value = $0.removingPercentEncoding else { throw HTTPError(.badRequest) }
        return value
      }
    }

    // swiftlint:disable:next function_parameter_count
    private static func values(
      _ pairs: [Substring], name: String, query: Bool, list: Bool, explode: Bool, separator: String
    ) throws -> [String] {
      func decode(_ value: String) throws -> String {
        let escaped = query ? value.replacingOccurrences(of: "+", with: " ") : value
        guard let decoded = escaped.removingPercentEncoding else { throw HTTPError(.badRequest) }
        return decoded
      }

      var result: [String] = []
      for pair in pairs {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let key = parts.first else { continue }
        let keyString = query ? String(key) : key.trimmingCharacters(in: .whitespaces)
        let decodedKey = try decode(keyString)
        guard decodedKey == name || (list && explode && query && decodedKey == name + "[]") else { continue }
        guard query || parts.count == 2 else { throw HTTPError(.badRequest) }
        let value = parts.count == 2 ? String(parts[1]) : ""
        // Split the wire representation first so an encoded comma stays inside its element.
        let items: [String]
        if list, !explode, separator == "|" {
          items = value.replacingOccurrences(of: "%7c", with: "|", options: .caseInsensitive)
            .components(separatedBy: "|")
        }
        else if list, !explode, separator == " " {
          items = value.components(separatedBy: "%20")
        }
        else {
          items = list && !explode ? value.components(separatedBy: separator) : [value]
        }
        result += try items.map(decode)
      }
      return result
    }
  }
#endif
