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

import Foundation
import enum PotentJSON.JSON

/// Schema for interpreting URL-encoded fields before decoding a shared model.
public indirect enum URLFormSchema: Sendable {
  case string, number, boolean
  case array(URLFormSchema)
  case object([String: URLFormSchema])
  case dictionary(URLFormSchema)

  private struct Field {
    var keys: ArraySlice<String>
    let value: String?
  }

  /// A field's value or nesting cannot be represented by the declared form schema.
  public struct InvalidField: Error {
    /// Creates a malformed-form error.
    public init() {}
  }

  /// Encodes model fields as UTF-8 form pairs, escaping literal plus signs and field delimiters.
  public static func encode<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSON.Encoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    guard case .object(let fields) = try encoder.encodeTree(value) else { throw InvalidField() }
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    func escape(_ text: String) throws -> String {
      guard let escaped = text.addingPercentEncoding(withAllowedCharacters: allowed) else { throw InvalidField() }
      return escaped
    }
    func append(_ value: JSON, key: String, to pairs: inout [String]) throws {
      let wireKey = try escape(key)
      switch value {
      case .null: pairs.append(wireKey)
      case .string(let text): pairs.append(try wireKey + "=" + escape(text))
      case .bool(let boolean): pairs.append(wireKey + "=" + String(boolean))
      case .number(let number): pairs.append(try wireKey + "=" + escape(number.value))
      case .array(let elements):
        if elements.isEmpty { pairs.append(wireKey + "%5B%5D") }
        for (index, element) in elements.enumerated() {
          try append(element, key: "\(key)[\(index)]", to: &pairs)
        }
      case .object(let fields):
        for (name, field) in fields { try append(field, key: "\(key)[\(name)]", to: &pairs) }
      }
    }
    var pairs: [String] = []
    for (key, field) in fields { try append(field, key: key, to: &pairs) }
    return pairs.joined(separator: "&")
  }

  /// Decodes an entity using UTF-8 form encoding.
  public func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    guard let text = String(bytes: data, encoding: .utf8) else { throw InvalidField() }
    return try decode(type, from: text)
  }

  /// Decodes bracketed or repeated URL-encoded fields into the shared model.
  public func decode<T: Decodable>(_ type: T.Type, from text: String) throws -> T {
    let fields = try text.split(separator: "&").map { pair in
      let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      let name = try Self.unescape(parts[0])
      var keys: [String] = []
      var slice = name[...]
      let first = slice.prefix { $0 != "[" }
      guard !first.isEmpty else { throw InvalidField() }
      keys.append(String(first))
      slice = slice.dropFirst(first.count)
      while !slice.isEmpty {
        guard slice.first == "[", let end = slice.firstIndex(of: "]") else { throw InvalidField() }
        keys.append(String(slice[slice.index(after: slice.startIndex)..<end]))
        slice = slice[slice.index(after: end)...]
      }
      return Field(keys: keys[...], value: try parts.count == 2 ? Self.unescape(parts[1]) : nil)
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    return try decoder.decode(type, from: Data(try json(fields).utf8))
  }

  private static func unescape(_ text: Substring) throws -> String {
    guard let value = text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding else {
      throw InvalidField()
    }
    return value
  }

  private static func quote(_ text: String) throws -> String {
    guard let quoted = String(bytes: try JSONEncoder().encode(text), encoding: .utf8) else { throw InvalidField() }
    return quoted
  }

  private func json(_ fields: [Field]) throws -> String {
    if fields.count == 1, fields[0].keys.isEmpty, fields[0].value == nil { return "null" }
    switch self {
    case .object, .dictionary:
      var children: [String: [Field]] = [:]
      for var field in fields {
        guard let key = field.keys.popFirst(), !key.isEmpty else { throw InvalidField() }
        children[key, default: []].append(field)
      }
      let entries = try children.map { key, group in
        let child: Self
        switch self {
        case .object(let types): child = types[key] ?? .string
        case .dictionary(let type): child = type
        default: throw InvalidField()
        }
        return try Self.quote(key) + ":" + child.json(group)
      }
      return "{" + entries.joined(separator: ",") + "}"
    case .array(let element):
      return try element.jsonArray(fields)
    default:
      guard fields.count == 1, fields[0].keys.isEmpty, let value = fields[0].value else { throw InvalidField() }
      switch self {
      case .boolean:
        switch value {
        case "true", "1": return "true"
        case "false", "0": return "false"
        default: throw InvalidField()
        }
      case .number:
        // Only JSON number tokens may pass through unquoted. Keep their original precision.
        guard value.wholeMatch(of: /-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/) != nil else {
          throw InvalidField()
        }
        return value
      default:
        return try Self.quote(value)
      }
    }
  }

  private func jsonArray(_ fields: [Field]) throws -> String {
    if fields.count == 1, fields[0].keys.elementsEqual([""]), fields[0].value == nil { return "[]" }
    if let key = fields.first?.keys.first, !key.isEmpty {
      var groups: [Int: [Field]] = [:]
      for var field in fields {
        guard let raw = field.keys.popFirst(), let index = Int(raw), String(index) == raw, index >= 0 else {
          throw InvalidField()
        }
        groups[index, default: []].append(field)
      }
      let entries = try (0..<groups.count).map { index in
        guard let group = groups[index] else { throw InvalidField() }
        return try json(group)
      }
      return "[" + entries.joined(separator: ",") + "]"
    }
    let entries = try fields.map { field in
      var field = field
      if field.keys.first == "" { field.keys.removeFirst() }
      return try json([field])
    }
    return "[" + entries.joined(separator: ",") + "]"
  }
}
