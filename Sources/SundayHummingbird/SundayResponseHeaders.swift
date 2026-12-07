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

  /// Encodes declared simple-style headers after the route has encoded its body.
  public enum SundayResponseHeaders {
    /// Checks the delegate's header value against its declared response constraints.
    public static func validate(
      _ value: ModelValidationValue,
      field: String,
      constraints: ModelValueConstraints
    ) throws {
      var context = ModelValidationContext(collectsDiagnostics: true, path: [.property(field)])
      guard constraints.isValid(value, context: &context) else { throw context.validationError }
    }

    /// Sets one field. An absent optional value leaves the field absent.
    public static func set<T: CustomStringConvertible>(
      _ name: String,
      _ value: T?,
      on response: inout Response
    ) throws {
      guard let value else { return }
      try write(name, [wireValue(value)], on: &response)
    }

    /// Joins list fields with commas and writes each Set-Cookie value as a separate field.
    public static func setList<T: CustomStringConvertible>(
      _ name: String, _ values: [T]?, on response: inout Response
    ) throws {
      guard let values else { return }
      try write(name, values.map { wireValue($0) }, on: &response)
    }

    private static func wireValue(_ value: any CustomStringConvertible) -> String {
      // A URL with a base can include the base as debug text in its description.
      (value as? URL)?.absoluteString ?? value.description
    }

    private static func write(_ name: String, _ values: [String], on response: inout Response) throws {
      guard let field = HTTPFields.Element.Name(name), values.allSatisfy(HTTPFields.Element.isValidValue) else {
        throw HTTPError(.internalServerError)
      }
      response.headers[values: field] = field == .setCookie ? values : [values.joined(separator: ", ")]
    }
  }
#endif
