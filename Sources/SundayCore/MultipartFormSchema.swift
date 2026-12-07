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
import HTTPTypes
@_spi(Generated) import OpenAPIRuntime
import enum PotentJSON.JSON
import enum PotentJSON.JSONSerialization

/// Maps named multipart upload fields to the Codable representation of a shared request model.
public struct MultipartFormSchema: Sendable {
  /// Representation and cardinality of one named part.
  public struct Field: Sendable {
    /// Wire encoding for each value of the field.
    public enum Kind: Sendable {
      case text, binary, boolean, number, json

      fileprivate var defaultContentType: String {
        switch self {
        case .binary: return "application/octet-stream"
        case .json: return "application/json"
        default: return "text/plain; charset=utf-8"
        }
      }
    }

    fileprivate let kind: Kind
    fileprivate let required: Bool
    fileprivate let repeated: Bool
    fileprivate let contentType: String?

    /// Declares a field. Repeated values are separate parts with the same name.
    public init(_ kind: Kind, required: Bool = false, repeated: Bool = false, contentType: String? = nil) {
      self.kind = kind
      self.required = required
      self.repeated = repeated
      self.contentType = contentType
    }

    fileprivate func encode(_ value: JSON) throws -> Data {
      switch (kind, value) {
      case (.text, .string(let text)): return Data(text.utf8)
      case (.binary, .string(let base64)):
        guard let data = Data(base64Encoded: base64) else { throw InvalidPart() }
        return data
      case (.number, .number), (.boolean, .bool), (.json, _): return try JSONSerialization.data(from: value)
      default: throw InvalidPart()
      }
    }

    fileprivate func decode(_ data: Data) throws -> JSON {
      switch kind {
      case .text:
        guard let text = String(bytes: data, encoding: .utf8) else { throw InvalidPart() }
        return .string(text)
      case .binary: return .string(data.base64EncodedString())
      case .json: return try JSONSerialization.json(from: data, options: .allowFragments)
      case .number, .boolean:
        let value = try JSONSerialization.json(from: data, options: .allowFragments)
        switch (kind, value) {
        case (.number, .number), (.boolean, .bool): return value
        default: throw InvalidPart()
        }
      }
    }
  }

  /// A part could not be represented by the declared upload schema.
  public struct InvalidPart: Error {}

  private let fields: [String: Field]
  private let allowsUnknownParts: Bool

  /// Creates a schema keyed by contract wire names.
  public init(_ fields: [String: Field], allowsUnknownParts: Bool = false) {
    self.fields = fields
    self.allowsUnknownParts = allowsUnknownParts
  }

  /// Encodes the complete upload and returns the case-sensitive boundary for its Content-Type.
  public func encode<T: Encodable>(_ value: T) async throws -> (data: Data, boundary: String) {
    let encoder = JSON.Encoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    guard case .object(let object) = try encoder.encodeTree(value) else { throw InvalidPart() }
    var parts: [MultipartRawPart] = []
    for (name, value) in object where value != .null {
      guard let field = fields[name], !name.isEmpty, name.utf8.allSatisfy({ $0 >= 32 && $0 != 127 })
      else { throw InvalidPart() }
      let values: [JSON]
      if field.repeated {
        guard case .array(let elements) = value else { throw InvalidPart() }
        values = elements
      }
      else {
        values = [value]
      }
      for item in values {
        let headers: HTTPFields = [.contentType: field.contentType ?? field.kind.defaultContentType]
        parts.append(.init(name: name, filename: field.kind == .binary ? name : nil, headerFields: headers,
                           body: HTTPBody(try field.encode(item))))
      }
    }
    let boundary = UUID().uuidString.lowercased()
    let generator = ConstantMultipartBoundaryGenerator(boundary: boundary)
    let converter = Converter(configuration: .init(multipartBoundaryGenerator: generator))
    var headers = HTTPFields()
    let body = try converter.setRequiredRequestBodyAsMultipart(
      MultipartBody(parts), headerFields: &headers, contentType: "multipart/form-data",
      allowsUnknownParts: allowsUnknownParts,
      requiredExactlyOncePartNames: names(required: true, repeated: false),
      requiredAtLeastOncePartNames: names(required: true, repeated: true),
      atMostOncePartNames: names(required: false, repeated: false),
      zeroOrMoreTimesPartNames: names(required: false, repeated: true), encoding: { $0 }
    )
    return (try await Data(collecting: body, upTo: .max), boundary)
  }

  /// Decodes a bounded upload, binding parts by wire name independently of their order.
  public func decode<T: Decodable>(_ type: T.Type, from data: Data, boundary: String) async throws -> T {
    guard (1...70).contains(boundary.utf8.count) else { throw InvalidPart() }
    let parts = try Converter(configuration: .init()).getRequiredRequestBodyAsMultipart(
      MultipartBody<MultipartRawPart>.self, from: HTTPBody(data), transforming: { $0 }, boundary: boundary,
      allowsUnknownParts: allowsUnknownParts, requiredExactlyOncePartNames: names(required: true, repeated: false),
      requiredAtLeastOncePartNames: names(required: true, repeated: true),
      atMostOncePartNames: names(required: false, repeated: false),
      zeroOrMoreTimesPartNames: names(required: false, repeated: true), decoding: { $0 }
    )
    var object = JSON.Object()
    var arrays: [String: [JSON]] = [:]
    for try await part in parts {
      guard let name = part.name, let disposition = part.headerFields[.contentDisposition],
            disposition.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == "form-data"
      else { throw InvalidPart() }
      let contents = try await Data(collecting: part.body, upTo: data.count)
      guard let field = fields[name] else { continue }
      if let expected = field.contentType {
        let actual = part.headerFields[.contentType] ?? "text/plain"
        guard Self.essence(actual) == Self.essence(expected) else { throw InvalidPart() }
      }
      let value = try field.decode(contents)
      if field.repeated {
        arrays[name, default: []].append(value)
      }
      else {
        object[name] = value
      }
    }
    for (name, values) in arrays { object[name] = .array(values) }
    let decoder = JSON.Decoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    return try decoder.decodeTree(type, from: .object(object))
  }

  private func names(required: Bool, repeated: Bool) -> Set<String> {
    Set(fields.compactMap { $0.value.required == required && $0.value.repeated == repeated ? $0.key : nil })
  }

  private static func essence(_ media: String) -> String {
    media.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces).lowercased()
  }
}
