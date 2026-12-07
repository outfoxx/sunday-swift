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
import SundayCore
import Testing

struct MultipartFormSchemaTests {
  private struct Metadata: Codable, Equatable { let title: String }
  private struct Upload: Codable, Equatable {
    let bytes: Data
    let approvals: [Bool]
    let count: Int
    let metadata: Metadata
    let note: String?
  }

  private let schema = MultipartFormSchema([
    "bytes": .init(.binary, required: true),
    "approvals": .init(.boolean, repeated: true),
    "count": .init(.number, required: true),
    "metadata": .init(.json),
    "note": .init(.text),
  ])

  @Test func preservesQuotedWireNames() async throws {
    let name = "order; \"note\""
    let schema = MultipartFormSchema([name: .init(.text, required: true)])
    let fields = [name: "quoted"]
    let (wire, boundary) = try await schema.encode(fields)
    #expect(try await schema.decode([String: String].self, from: wire, boundary: boundary) == fields)
  }

  @Test func mapsCodableFieldsToNamedParts() async throws {
    let value = Upload(bytes: Data([0, 128, 255]), approvals: [false, true], count: -17,
                       metadata: Metadata(title: "東京"), note: nil)
    let (wire, boundary) = try await schema.encode(value)
    #expect(wire.range(of: Data("\r\n\r\n".utf8) + value.bytes + Data("\r\n".utf8)) != nil)
    #expect(wire.range(of: Data("name=\"note\"".utf8)) == nil)
    #expect(try await schema.decode(Upload.self, from: wire, boundary: boundary) == value)
  }
}
