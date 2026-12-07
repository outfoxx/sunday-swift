/*
 * Copyright 2021 Outfox, Inc.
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
import PotentCodables
import OSLog
import Synchronization

private struct RegisteredProblem: Sendable {

  let decode: @Sendable (MediaTypeDecoder, Data) throws -> any Problem

  static func erase<P: Problem>(_ problemType: P.Type) -> RegisteredProblem {
    RegisteredProblem(
      decode: { decoder, data in try decoder.decode(P.self, from: data) }
    )
  }

}


private struct URLSessionTransportState: Sendable {

  var isClosed = false
  var eventSources: [UUID: EventSource] = [:]

}


// swiftlint:disable type_body_length
/// URLSession-backed transport shared by generated clients.
public final class URLSessionTransport: DownloadTransport, Sendable {

  public static let eventRequestTimeoutInterval: TimeInterval = 15 * 60 // 15 minutes

  public let baseURL: URI.Template
  public let session: URLSession
  public let eventSession: URLSession
  /// Adapter run immediately before each managed send, and once for request export.
  public let requestAdapter: (any RequestAdapter)?
  /// Adapter run on every managed response before normal response handling.
  public let responseAdapter: (any ResponseAdapter)?
  public let requestQueue: DispatchQueue
  public let mediaTypeEncoders: MediaTypeEncoders
  public let mediaTypeDecoders: MediaTypeDecoders
  public let pathEncoders: PathEncoders
  public let eventRequestTimeoutInterval: TimeInterval
  private let problemTypes = Mutex<[String: RegisteredProblem]>([:])
  private let state = Mutex(URLSessionTransportState())

  /// Creates a URLSession-backed transport.
  ///
  /// - Parameters:
  ///   - baseURL: Base URI template used to resolve request paths.
  ///   - session: Session used for non-streaming requests and responses. Use `URLSession.sunday(...)`,
  ///     or an equivalent delegate implementation, when streaming uploads must be replayed for
  ///     redirects or authentication retries.
  ///   - eventSession: Session used for server-sent event streams. Pass `session` when event streams
  ///     must use the same delegate or session behavior. Pass a session created with
  ///     `.sunday(configuration: .events(...))` or an equivalent configuration when SSE-specific
  ///     timeout and resource settings are required.
  ///   - requestAdapter: Optional adapter applied before each send.
  ///   - responseAdapter: Optional independent response adapter.
  ///     No response behavior is inferred from the request adapter.
  ///   - requestQueue: Queue used to schedule request preparation work.
  ///   - mediaTypeEncoders: Encoders used to serialize request bodies.
  ///   - mediaTypeDecoders: Decoders used to deserialize response bodies.
  ///   - eventRequestTimeoutInterval: Timeout used for server-sent event requests.
  ///   - pathEncoders: Encoders used to format path parameter values.
  public init(
    baseURL: URI.Template,
    session: URLSession,
    eventSession: URLSession,
    requestAdapter: (any RequestAdapter)? = nil,
    responseAdapter: (any ResponseAdapter)? = nil,
    requestQueue: DispatchQueue = .global(qos: .utility),
    mediaTypeEncoders: MediaTypeEncoders = .default,
    mediaTypeDecoders: MediaTypeDecoders = .default,
    eventRequestTimeoutInterval: TimeInterval = URLSessionTransport.eventRequestTimeoutInterval,
    pathEncoders: PathEncoders = .default
  ) {
    self.baseURL = baseURL
    self.session = session
    self.eventSession = eventSession
    self.requestAdapter = requestAdapter
    self.responseAdapter = responseAdapter
    self.requestQueue = requestQueue
    self.mediaTypeEncoders = mediaTypeEncoders
    self.mediaTypeDecoders = mediaTypeDecoders
    self.pathEncoders = pathEncoders
    self.eventRequestTimeoutInterval = eventRequestTimeoutInterval
  }

  public convenience init(
    baseURL: URI.Template, requestAdapter: (any RequestAdapter)? = nil,
    responseAdapter: (any ResponseAdapter)? = nil,
    serverTrustPolicyManager: ServerTrustPolicyManager? = nil,
    sessionConfiguration: URLSessionConfiguration = .rest(),
    requestQueue: DispatchQueue = .global(qos: .utility),
    mediaTypeEncoders: MediaTypeEncoders = .default,
    mediaTypeDecoders: MediaTypeDecoders = .default
  ) {
    self.init(
      baseURL: baseURL,
      session: .sunday(configuration: sessionConfiguration, serverTrustPolicyManager: serverTrustPolicyManager),
      eventSession: .sunday(configuration: .events(), serverTrustPolicyManager: serverTrustPolicyManager),
      requestAdapter: requestAdapter,
      responseAdapter: responseAdapter,
      requestQueue: requestQueue,
      mediaTypeEncoders: mediaTypeEncoders,
      mediaTypeDecoders: mediaTypeDecoders
    )
  }

  deinit {
    closeEventSources()
    session.close(cancelOutstandingTasks: true)
    if eventSession !== session {
      eventSession.close(cancelOutstandingTasks: true)
    }
  }

  public func registerProblem<P: Problem>(type: URL, problemType: P.Type) {
    registerProblem(type: type.absoluteString, problemType: problemType)
  }

  public func registerProblem<P: Problem>(type: String, problemType: P.Type) {
    problemTypes.withLock { $0[type] = RegisteredProblem.erase(problemType) }
  }

  /// Materializes an optionally authorized native request. Its execution and lifecycle belong to the caller.
  public func transportRequest<RequestBody: Sendable>(
    spec: OperationSpec<RequestBody>
  ) async throws -> URLRequest {
    let request = try await prepareRequest(spec: spec)
    let adapted = try await adaptRequest(request, using: requestAdapter)
    return try adapted.withoutSecurity()
  }

  private func prepareRequest<RequestBody: Sendable>(spec: OperationSpec<RequestBody>) async throws -> URLRequest {

    try spec.validateParameters()

    var url =
      try baseURL.complete(
        relative: spec.pathTemplate,
        parameters: try URI.Template.parameters(from: spec.pathParameters ?? [:]),
        encoders: pathEncoders
      )

    url = try appendQueryParameters(spec.queryParameters, to: url)

    var urlRequest = URLRequest(url: url)
    urlRequest.httpMethod = spec.method.rawValue
    try appendHeaders(spec.headers, to: &urlRequest)
    try appendAcceptHeader(spec, to: &urlRequest)

    let preparedBody = try await spec.prepareBody(mediaTypeEncoders: mediaTypeEncoders)
    let contentType =
      preparedBody?.contentType ??
      spec.contentTypes?.first { mediaTypeEncoders.supports(for: $0) }

    // If matched, add content type (even if body is nil, to match any expected server requirements)
    if let contentType = contentType {
      urlRequest.setValue(contentType.value, forHTTPHeaderField: HTTP.StdHeaders.contentType)
    }

    switch preparedBody {
    case .data(let data, _):
      urlRequest.httpBody = data
    case .stream:
      break
    case nil:
      break
    }

    switch preparedBody {
    case .stream(let streamingBody, _):
      urlRequest = try urlRequest.with(streamingBody: streamingBody)
    case .data, nil:
      break
    }

    if let security = spec.security, !security.isEmpty { return try urlRequest.withSecurity(security) }
    return urlRequest
  }

  private func appendQueryParameters(_ queryParameters: Parameters?, to url: URL) throws -> URL {

    guard let queryParameters = queryParameters, !queryParameters.isEmpty else {
      return url
    }

    guard let urlQueryEncoder = try mediaTypeEncoders.find(for: .wwwFormUrlEncoded) as? WWWFormURLEncoder else {
      fatalError("MediaTypeEncoder for \(MediaType.wwwFormUrlEncoded) must be an instance of WWWFormURLEncoder")
    }

    var urlComponents = URLComponents(url: url, resolvingAgainstBaseURL: false)!
    urlComponents.percentEncodedQuery = try urlQueryEncoder.encodeQueryString(parameters: queryParameters)

    guard let queryUrl = urlComponents.url else {
      throw SundayError.invalidURL(urlComponents)
    }

    return queryUrl
  }

  private func appendHeaders(_ headers: Parameters?, to urlRequest: inout URLRequest) throws {

    guard let headers else {
      return
    }

    try HeaderParameters.encode(headers: headers)
      .forEach { entry in
        if entry.name.caseInsensitiveCompare(HTTP.StdHeaders.cookie) == .orderedSame {
          // An explicit Cookie field owns this request even when the session also has stored cookies.
          urlRequest.httpShouldHandleCookies = false
        }
        urlRequest.addValue(entry.value, forHTTPHeaderField: entry.name)
      }
  }

  private func appendAcceptHeader<T>(_ spec: OperationSpec<T>, to urlRequest: inout URLRequest) throws {

    guard let acceptTypes = spec.acceptTypes, !acceptTypes.isEmpty else {
      return
    }

    let supportedAcceptTypes = acceptTypes.filter { media in
      spec.allowsEmptyBinaryResponse || (spec.responseForm != nil && MediaType.wwwFormUrlEncoded ~= media)
        || mediaTypeDecoders.supports(for: media)
    }
    if supportedAcceptTypes.isEmpty {
      throw SundayError.requestEncodingFailed(reason: .noSupportedAcceptTypes(acceptTypes))
    }

    let accept = supportedAcceptTypes.map(\.value).joined(separator: " , ")

    urlRequest.setValue(accept, forHTTPHeaderField: HTTP.StdHeaders.accept)
  }

  private func dataResponse(request: URLRequest) async throws -> (Data?, HTTPURLResponse) {

    return try await session.validatedData(for: request)
  }

  private func dataResponse<RequestBody: Sendable>(
    spec: OperationSpec<RequestBody>
  ) async throws -> (Data?, HTTPURLResponse) {

    let request = try await prepareRequest(spec: spec)
    return try await session.validatedData(
      for: request, requestAdapter: requestAdapter, responseAdapter: responseAdapter
    )
  }

  /// Streams successful response chunks through the configured session and decodes error responses as Problems.
  public func download<RequestBody: Sendable>(
    spec: OperationSpec<RequestBody>, receive: @escaping @Sendable (Data) throws -> Void
  ) async throws -> HTTPURLResponse {
    let request = try await prepareRequest(spec: spec)
    let (data, response) = try await session.adaptedData(
      for: request, requestAdapter: requestAdapter, responseAdapter: responseAdapter, receive: receive
    )
    if (400 ..< 600).contains(response.statusCode) {
      throw parse(error: SundayError.responseValidationFailed(reason: .unacceptableStatusCode(response: response, data: data)))
    }
    return response
  }

  public func transportResponse(request: URLRequest) async throws -> HTTPURLResponse {
    try await dataResponse(request: request).1
  }

  public func transportResponse<RequestBody: Sendable>(
    spec: OperationSpec<RequestBody>
  ) async throws -> HTTPURLResponse {
    try await dataResponse(spec: spec).1
  }

  /// Decodes a previously validated response, preserving top-level `Data` results as raw bytes.
  /// Raw bytes do not require a `Content-Type`; structured values use the registered media type decoders.
  /// Bodyless statuses require an `Empty` result.
  public func parse<D: Decodable>(dataResponse: (Data?, HTTPURLResponse)) throws -> D {
    try parse(dataResponse: dataResponse, allowsEmptyBinaryResponse: false)
  }

  private func parse<D: Decodable>(
    dataResponse: (Data?, HTTPURLResponse), responseForm: URLFormSchema? = nil, allowsEmptyBinaryResponse: Bool
  ) throws -> D {
    let (responseData, response) = dataResponse

    guard !emptyDataStatusCodes.contains(response.statusCode) else {

      guard D.self == Empty.self else {
        throw SundayError.unexpectedEmptyResponse
      }

      // swiftlint:disable:next force_cast
      return Empty.instance as! D
    }

    if D.self == Data.self, responseData?.isEmpty == false || allowsEmptyBinaryResponse {
      // A binary operation can download any media type without decoding it.
      // swiftlint:disable:next force_cast
      return (responseData ?? Data()) as! D
    }
    let media = response.value(forHTTPHeaderField: HTTP.StdHeaders.contentType).flatMap(MediaType.init(_:))
    if let responseForm, let media, MediaType.wwwFormUrlEncoded ~= media {
      do {
        return try responseForm.decode(D.self, from: responseData ?? Data())
      }
      catch {
        throw SundayError.responseDecodingFailed(reason: .deserializationFailed(contentType: media, error: error))
      }
    }
    guard let data = responseData, !data.isEmpty else {
      if let empty = Empty.instance as? D { return empty }
      throw SundayError.responseDecodingFailed(reason: .noData)
    }

    guard let contentType = media else {
      let badType = response.value(forHTTPHeaderField: HTTP.StdHeaders.contentType) ?? "none"
      throw SundayError.responseDecodingFailed(reason: .invalidContentType(badType))
    }

    let mediaTypeDecoder = try mediaTypeDecoders.find(for: contentType)
    do {
      return try mediaTypeDecoder.decode(D.self, from: data)

    }
    catch {
      if isRequestCancellation(error) { throw error }
      throw SundayError.responseDecodingFailed(reason: .deserializationFailed(contentType: contentType, error: error))
    }
  }

  public func parse(error: Error) -> Error {
    if isRequestCancellation(error) { return error }

    // Check if this is an HTTP error response
    guard
      case SundayError.responseValidationFailed(reason: let reason) = error,
      case let ResponseValidationFailureReason.unacceptableStatusCode(response: response, data: possibleData) = reason
    else {
      return error
    }

    // Check if response from error is "application/problem+json"
    guard
      let contentTypeHeader = response.value(forHTTPHeaderField: HTTP.StdHeaders.contentType),
      let contentType = MediaType(contentTypeHeader),
      contentType == .problem
    else {
      return HTTP.StatusProblem(statusCode: response.statusCode)
    }

    // Ensure data is available
    guard let data = possibleData, !data.isEmpty else {
      // Return standard problem
      return HTTP.StatusProblem(statusCode: response.statusCode)
    }

    // Find decoder
    let mediaTypeDecoder: MediaTypeDecoder
    do {
      mediaTypeDecoder = try mediaTypeDecoders.find(for: .json)
    }
    catch {
      return error
    }

    do {
      let (normalized, type) = try ProblemDecoding.contextualJSON(data, status: response.statusCode)
      if let registeredProblem = problemTypes.withLock({ $0[type] }) {
        return try registeredProblem.decode(mediaTypeDecoder, normalized)
      }
      // Dictionary decoding preserves extension keys under custom key-decoding strategies.
      let fields = try mediaTypeDecoder.decode([String: AnyValue].self, from: normalized)
      return try GenericProblem(statusCode: response.statusCode, data: fields)
    }
    catch {
      if isRequestCancellation(error) { return error }
      return SundayError.responseDecodingFailed(reason: .deserializationFailed(contentType: .problem, error: error))
    }
  }

  public func response<RequestBody: Sendable, D: Decodable>(
    spec: OperationSpec<RequestBody>
  ) async throws -> OperationResponse<D> {

    do {

      let dataResponse = try await dataResponse(spec: spec)

      let result: D = try parse(dataResponse: dataResponse, responseForm: spec.responseForm,
                                allowsEmptyBinaryResponse: spec.allowsEmptyBinaryResponse)

      return OperationResponse(result: result, response: dataResponse.1)
    }
    catch {
      throw parse(error: error)
    }

  }

  public func response<RequestBody: Sendable>(
    spec: OperationSpec<RequestBody>
  ) async throws -> OperationResponse<Void> {

    do {

      let dataResponse = try await dataResponse(spec: spec)

      _ = try parse(dataResponse: dataResponse) as Empty

      return OperationResponse(result: (), response: dataResponse.1)
    }
    catch {
      throw parse(error: error)
    }

  }

  public func result<RequestBody: Sendable, D: Decodable>(
    spec: OperationSpec<RequestBody>
  ) async throws -> D {

    do {

      let dataResponse = try await dataResponse(spec: spec)

      return try parse(dataResponse: dataResponse, responseForm: spec.responseForm,
                       allowsEmptyBinaryResponse: spec.allowsEmptyBinaryResponse)

    }
    catch {
      throw parse(error: error)
    }
  }

  public func result<D: Decodable>(request: URLRequest) async throws -> D {

    do {

      let dataResponse = try await dataResponse(request: request)

      return try parse(dataResponse: dataResponse)

    }
    catch {
      throw parse(error: error)
    }
  }

  public func result(request: URLRequest) async throws {

    do {

      let dataResponse = try await dataResponse(request: request)

      _ = try parse(dataResponse: dataResponse) as Empty

    }
    catch {
      throw parse(error: error)
    }
  }

  public func result<RequestBody: Sendable>(
    spec: OperationSpec<RequestBody>
  ) async throws {

    do {

      let dataResponse = try await dataResponse(spec: spec)

      _ = try parse(dataResponse: dataResponse) as Empty

    }
    catch {
      throw parse(error: error)
    }
  }

  /// Creates a caller-owned event source for the generated request.
  ///
  /// The returned source is not retained by the transport. Callers are responsible for closing it.
  public func eventSource<RequestBody: Sendable>(spec: OperationSpec<RequestBody>) -> EventSource {

    eventSource(from: { @Sendable [weak self] in
      guard let self else { return nil }

      return try await self.prepareRequest(spec: spec)
    })
  }

  /// Creates a caller-owned event source for a custom request builder.
  ///
  /// The returned source is not retained by the transport. Callers are responsible for closing it.
  public func eventSource(from request: @escaping @Sendable () async throws -> URLRequest?) -> EventSource {
    makeEventSource(from: request)
  }

  private func makeEventSource(from request: @escaping @Sendable () async throws -> URLRequest?) -> EventSource {
    return EventSource(queue: requestQueue) { [weak self] headers in
      guard let self else { return nil }
      guard var request = try await request() else { return nil }
      var headers = headers
      if let cursor = headers.removeValue(forKey: HTTP.StdHeaders.lastEventId) {
        request.setValue(cursor.first, forHTTPHeaderField: HTTP.StdHeaders.lastEventId)
      }
      let updatedRequest =
        request
          .adding(httpHeaders: headers)
          .with(timeoutInterval: self.eventRequestTimeoutInterval)
      return self.eventSession.dataEventStream(
        for: updatedRequest, requestAdapter: self.requestAdapter, responseAdapter: self.responseAdapter
      )
    }
  }

  public func eventStream<RequestBody: Sendable, D>(
    spec: OperationSpec<RequestBody>,
    decoder: @escaping @Sendable (TextMediaTypeDecoder, String?, String?, String, Logger) throws -> D?
  ) -> AsyncThrowingStream<D, any Error> {

    eventStream(
      decoder: decoder,
      from: { @Sendable [weak self] in
        guard let self else { return nil }

        return try await self.prepareRequest(spec: spec)
      }
    )
  }

  public func eventStream<D>(
    decoder: @escaping @Sendable (TextMediaTypeDecoder, String?, String?, String, Logger) throws -> D?,
    from request: @escaping @Sendable () async throws -> URLRequest?
  ) -> AsyncThrowingStream<D, any Error> {

    guard let jsonDecoder = try? mediaTypeDecoders.find(for: .json) as? TextMediaTypeDecoder else {
      fatalError("JSON media-type decoder must conform to TextMediaTypeDecoder")
    }

    return AsyncThrowingStream(D.self) { continuation in

      let eventSource = makeEventSource(from: request)
      guard let registration = register(eventSource: eventSource) else {
        continuation.finish()
        return
      }
      let setup = URLSessionTransportEventStreamSetup()

      continuation.onTermination = { @Sendable [weak self] _ in
        setup.terminate()?.cancel()

        Task {
          await eventSource.close()
          await eventSource.setOnMessage(nil)
          await eventSource.setOnError(nil)
          await eventSource.setOnStateError(nil)
          self?.unregister(registration: registration)
        }
      }

      let setupTask = setup.start(
        eventSource: eventSource,
        continuation: continuation,
        shouldCancel: { [weak self] in self?.isClosed ?? true },
        jsonDecoder: jsonDecoder,
        decoder: decoder
      )
      setup.store(task: setupTask)
    }
  }

  public func close(cancelOutstandingRequests: Bool = true) {
    closeEventSources()
    session.close(cancelOutstandingTasks: cancelOutstandingRequests)
    if eventSession !== session {
      eventSession.close(cancelOutstandingTasks: cancelOutstandingRequests)
    }
  }

  private func register(eventSource: EventSource) -> UUID? {
    state.withLock { state in
      guard !state.isClosed else {
        return nil
      }

      let registration = UUID()
      state.eventSources[registration] = eventSource
      return registration
    }
  }

  private func unregister(registration: UUID) {
    _ = state.withLock { state in
      state.eventSources.removeValue(forKey: registration)
    }
  }

  private func closeEventSources() {
    let currentEventSources = state.withLock { state in
      state.isClosed = true
      let currentEventSources = Array(state.eventSources.values)
      state.eventSources.removeAll()
      return currentEventSources
    }
    currentEventSources.forEach { eventSource in
      Task { await eventSource.close() }
    }
  }

  private var isClosed: Bool {
    state.withLock { $0.isClosed }
  }

}
// swiftlint:enable type_body_length
