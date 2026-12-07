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

import SundayCore
import Testing

struct URLFormSchemaTests {
  private struct Row: Codable, Equatable {
    let label: String
    let values: [Int]
  }

  private struct Fields: Codable, Equatable {
    let rows: [Row]
  }

  private let schema = URLFormSchema.object(["rows": .array(.object(["label": .string, "values": .array(.number)]))])

  @Test func preservesNestedArraysAndEscapesSeparators() throws {
    let fields = Fields(rows: [Row(label: "007 + & =", values: []), Row(label: "true", values: [1, -2])])
    let form = try URLFormSchema.encode(fields)
    #expect(form.contains("%2B"))
    #expect(try schema.decode(Fields.self, from: form) == fields)
  }

  @Test(arguments: ["rows[99][label]=x", "rows[0][label]=x&rows[0][values]=1&rows[0][values]=no"])
  func rejectsSparseIndicesAndInvalidItems(_ form: String) {
    #expect(throws: URLFormSchema.InvalidField.self) { try schema.decode(Fields.self, from: form) }
  }
}
