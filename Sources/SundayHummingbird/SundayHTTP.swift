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
  import PotentCBOR
  import SundayCore

  /// Wire adapters used by generated Hummingbird routes.
  public enum SundayHTTP {
    /// Decodes a required JSON entity and applies the operation's request validator.
    public static func decode<Value: Decodable>(
      _ type: Value.Type, from request: Request, context: some RequestContext,
      mediaType: String, validate: (Value) throws -> Void = { _ in }
    ) async throws -> Value {
      try await decode(type, from: request, context: context, mediaTypes: [mediaType], validate: validate)
    }

    /// Reads a required entity, including a zero-length binary representation.
    public static func decode<Value: Decodable>(
      _ type: Value.Type, from request: Request, context: some RequestContext,
      mediaTypes: [String], rawBody: Bool = false, form: URLFormSchema? = nil,
      multipart: MultipartFormSchema? = nil, validate: (Value) throws -> Void = { _ in }
    ) async throws -> Value {
      guard let value = try await decodeOptional(
        type,
        from: request,
        context: context,
        mediaTypes: mediaTypes,
        rawBody: rawBody,
        form: form,
        multipart: multipart,
        validate: validate
      ) else {
        throw HTTPError(.badRequest)
      }
      return value
    }

    /// Reads an optional entity. Content-Type distinguishes an empty representation from an absent entity.
    public static func decodeOptional<Value: Decodable>(
      _ type: Value.Type, from request: Request, context: some RequestContext,
      mediaTypes: [String], rawBody: Bool = false, form: URLFormSchema? = nil,
      multipart: MultipartFormSchema? = nil, validate: (Value) throws -> Void = { _ in }
    ) async throws -> Value? {
      var request = request
      let buffer = try await request.collectBody(upTo: context.maxUploadSize)
      let header = request.headers[.contentType]
      if buffer.readableBytes == 0, header == nil { return nil }
      guard let actual = SundayMediaRange(header ?? "application/octet-stream"),
            actual.isConcrete else { throw HTTPError(.badRequest) }
      guard mediaTypes.contains(where: { SundayMediaRange($0)?.matches(actual) == true }) else {
        throw HTTPError(.unsupportedMediaType)
      }
      let value: Value
      do {
        switch actual.essence {
        case _ where rawBody:
          guard let bytes = Data(buffer.readableBytesView) as? Value else { throw HTTPError(.internalServerError) }
          value = bytes
        case "multipart/form-data":
          guard let multipart, let boundary = actual.parameters["boundary"] else { throw HTTPError(.badRequest) }
          value = try await multipart.decode(type, from: Data(buffer.readableBytesView), boundary: boundary)
        case "application/cbor":
          let decoder = CBOR.Decoder()
          decoder.untaggedDateDecodingStrategy = .secondsSince1970
          value = try decoder.decode(type, from: Data(buffer.readableBytesView))
        case "application/x-www-form-urlencoded":
          guard let form else {
            throw HTTPError(.badRequest)
          }
          value = try form.decode(type, from: Data(buffer.readableBytesView))
        case _ where actual.isJSON:
          value = try await request.decode(as: type, context: context)
        default:
          guard let bytes = Data(buffer.readableBytesView) as? Value else { throw HTTPError(.unsupportedMediaType) }
          value = bytes
        }
        try validate(value)
      }
      catch let error as any HTTPResponseError {
        throw error
      }
      catch is CancellationError {
        throw CancellationError()
      }
      catch {
        throw HTTPError(.badRequest)
      }
      return value
    }

    /// Validates a successful response before encoding it with the request context's encoder.
    public static func response<Value: Encodable>(
      _ value: Value, status: Int, for request: Request, context: some RequestContext,
      validate: (Value) throws -> Void = { _ in }
    ) throws -> Response {
      try response(value, status: .init(code: status), for: request, context: context, validate: validate)
    }

    /// Writes a validated response with the selected HTTP status.
    public static func response<Value: Encodable>(
      _ value: Value, status: HTTPResponse.Status, for request: Request, context: some RequestContext,
      validate: (Value) throws -> Void = { _ in }
    ) throws -> Response {
      try validate(value)
      var response = try context.responseEncoder.encode(value, from: request, context: context)
      response.status = status
      return response
    }

    /// Selects a declared representation using Accept and encodes the validated value.
    public static func response<Value: Encodable>(
      _ value: Value, status: HTTPResponse.Status, for request: Request, context: some RequestContext,
      mediaTypes: [String], rawBody: Bool = false, validate: (Value) throws -> Void = { _ in }
    ) throws -> Response {
      guard let selected = SundayMediaRange.preferred(mediaTypes, accept: request.headers[.accept]),
            let media = SundayMediaRange(selected) else { throw HTTPError(.notAcceptable) }
      try validate(value)
      var response: Response
      switch media.essence {
      case _ where rawBody:
        guard let data = value as? Data else { throw HTTPError(.internalServerError) }
        response = Response(status: status, body: .init(byteBuffer: .init(bytes: data)))
      case "application/cbor":
        let encoder = CBOR.Encoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        response = try Response(status: status, body: .init(byteBuffer: .init(bytes: encoder.encode(value))))
      case "application/x-www-form-urlencoded":
        let encoded = try URLFormSchema.encode(value)
        response = Response(status: status, body: .init(byteBuffer: .init(string: encoded)))
      case _ where media.isJSON:
        response = try context.responseEncoder.encode(value, from: request, context: context)
      default:
        if media.essence == "text/plain", let text = value as? String {
          response = Response(status: status, body: .init(byteBuffer: .init(string: text)))
        }
        else {
          guard let data = value as? Data else { throw HTTPError(.internalServerError) }
          response = Response(status: status, body: .init(byteBuffer: .init(bytes: data)))
        }
      }
      response.status = status
      response.headers[.contentType] = selected
      response.headers.append(.init(name: .vary, value: "Accept"))
      return response
    }

    /// Encodes a declared Problem with its documented HTTP status and media type.
    public static func problem(
      _ problem: some Problem, status: Int, for request: Request, context: some RequestContext
    ) throws -> Response {
      try self.problem(problem, status: .init(code: status), for: request, context: context)
    }

    /// Encodes a declared Problem for a typed response case.
    public static func problem(
      _ problem: some Problem, status: HTTPResponse.Status, for request: Request, context: some RequestContext
    ) throws -> Response {
      var response = try context.responseEncoder.encode(problem, from: request, context: context)
      response.status = status
      response.headers[.contentType] = "application/problem+json"
      return response
    }
  }
#endif
