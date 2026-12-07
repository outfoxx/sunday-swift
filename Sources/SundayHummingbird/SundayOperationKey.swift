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
  /// The stable wire identity of an operation across registrations and server replicas.
  public struct SundayOperationKey: Hashable, Sendable {
    /// The API identifier or contract title.
    public let api: String
    /// The uppercase HTTP method.
    public let method: String
    /// The contract route template, shared by all concrete paths.
    public let path: String

    /// Creates the policy identity for one generated operation.
    public init(api: String, method: String, path: String) {
      self.api = api
      self.method = method
      self.path = path
    }
  }
#endif
