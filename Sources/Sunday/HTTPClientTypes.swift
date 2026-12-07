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
import SundayCore

extension HTTP {

  public enum Method: String, Sendable {
    case options = "OPTIONS"
    case get = "GET"
    case head = "HEAD"
    case post = "POST"
    case put = "PUT"
    case patch = "PATCH"
    case delete = "DELETE"
    case trace = "TRACE"
    case connect = "CONNECT"
  }

  public struct Header: Equatable {
    var name: String
    var value: String
  }

  public typealias HeaderList = [Header]
  public typealias Headers = [String: [String]]
  public typealias RawHeaders = [(name: String, value: Data)]
  public typealias Version = (major: Int, minor: Int)

  public enum StdHeaders {

    public static let accept = "accept"
    public static let authorization = "authorization"
    public static let connection = "connection"
    public static let contentLength = "content-length"
    public static let contentType = "content-type"
    public static let location = "location"
    public static let server = "server"
    public static let transferEncoding = "transfer-encoding"
    public static let userAgent = "user-agent"
    public static let cookie = "cookie"
    public static let setCookie = "set-cookie"
    public static let expect = "expect"

  }

}

public typealias Parameters = [String: (any Sendable)?]


public extension URL {

  enum Scheme: String {
    case http
    case https
  }

}
