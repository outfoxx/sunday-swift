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


/// A transport that delivers successful binary response bodies in ordered chunks.
public protocol DownloadTransport: Transport {

  /// Calls the receiver as bytes arrive and returns response metadata at EOF.
  /// Throwing from the receiver or cancelling the calling task stops the download.
  func download<RequestBody: Sendable>(
    spec: OperationSpec<RequestBody>, receive: @escaping @Sendable (Data) throws -> Void
  ) async throws -> Response

}
