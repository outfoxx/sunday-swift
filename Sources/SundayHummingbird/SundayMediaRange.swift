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

  /// Parsed contract and wire media ranges used for entity selection.
  struct SundayMediaRange {
    let type: String
    let subtype: String
    let parameters: [String: String]
    let quality: Double

    var essence: String { type + "/" + subtype }
    var isJSON: Bool { essence == "application/json" || subtype.hasSuffix("+json") }
    var isConcrete: Bool { type != "*" && subtype != "*" }
    private var specificity: Int { type == "*" ? 0 : subtype == "*" ? 1 : 2 }

    private static func isToken(_ value: some StringProtocol) -> Bool {
      String(value).wholeMatch(of: /[a-zA-Z0-9!#$%&'*+.^_`|~-]+/) != nil
    }

    init?(_ field: String) {
      var parts = Self.split(field, separator: ";")[...]
      guard let name = parts.popFirst() else { return nil }
      let pair = name.lowercased().split(separator: "/", omittingEmptySubsequences: false)
      guard pair.count == 2, pair.allSatisfy(Self.isToken),
            pair[0] != "*" || pair[1] == "*" else { return nil }
      type = String(pair[0])
      subtype = String(pair[1])
      var parameters: [String: String] = [:]
      var quality: Double?
      for part in parts {
        let assignment = part.split(separator: "=", maxSplits: 1)
        guard assignment.count == 2 else { return nil }
        let key = assignment[0].trimmingCharacters(in: .whitespaces).lowercased()
        let raw = assignment[1].trimmingCharacters(in: .whitespaces)
        guard Self.isToken(key), let value = Self.parameterValue(raw) else { return nil }
        if key == "q" {
          guard quality == nil, let weight = Double(value), (0 ... 1).contains(weight) else { return nil }
          quality = weight
        }
        else {
          guard parameters[key] == nil else { return nil }
          parameters[key] = key == "charset" ? value.lowercased() : value
        }
      }
      self.parameters = parameters
      self.quality = quality ?? 1
    }

    private static func parameterValue(_ raw: String) -> String? {
      guard raw.first == "\"" else { return isToken(raw) ? raw : nil }
      guard raw.count >= 2, raw.last == "\"" else { return nil }
      var escaped = false
      var value = ""
      for character in raw.dropFirst().dropLast() {
        guard !character.isNewline else { return nil }
        if escaped {
          escaped = false
          value.append(character)
        }
        else if character == "\\" {
          escaped = true
        }
        else if character == "\"" {
          return nil
        }
        else {
          value.append(character)
        }
      }
      return escaped ? nil : value
    }

    func matches(_ media: Self) -> Bool {
      (type == "*" || type == media.type) && (subtype == "*" || subtype == media.subtype)
        && parameters.allSatisfy { media.parameters[$0.key] == $0.value }
    }

    static func preferred(_ offered: [String], accept: String?) -> String? {
      guard let accept else { return offered.first }
      let ranges = split(accept, separator: ",").compactMap(Self.init)
      var selected: String?
      var best = 0.0
      for candidate in offered {
        guard let media = Self(candidate) else { continue }
        // A specific exclusion overrides a positive wildcard for the same representation.
        let match = ranges.filter { $0.matches(media) }.max {
          ($0.specificity, $0.parameters.count, $0.quality) < ($1.specificity, $1.parameters.count, $1.quality)
        }
        if let weight = match?.quality, weight > best {
          selected = candidate
          best = weight
        }
      }
      return selected
    }

    private static func split(_ text: String, separator: Character) -> [String] {
      var quoted = false
      var escaped = false
      return text.split { character in
        if escaped { escaped = false; return false }
        if quoted, character == "\\" { escaped = true; return false }
        if character == "\"" { quoted.toggle() }
        return character == separator && !quoted
      }.map { $0.trimmingCharacters(in: .whitespaces) }
    }
  }
#endif
