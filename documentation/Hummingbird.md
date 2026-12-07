# SundayHummingbird

The `SundayHummingbird` library supplies the HTTP bindings used by Sunday's
`swift/hummingbird` output. It decodes and validates request bodies, encodes
validated responses, and writes each declared status and its response headers.
Scalar headers carry one value, lists use simple-style encoding, and each
Set-Cookie value is written as a separate field.

Enable the `HummingbirdServer` trait on the `sunday-swift` package dependency
and add its `SundayHummingbird` product to the generated server target. The
library supports Linux and macOS. Implement the generated delegate and register
it on your Hummingbird router before starting the listener.

```swift
let router = Router()
OrdersServer.API.register(on: router, delegate: orders)
let application = Application(router: router)
try await application.runService()
```

### Shared rate limits

Generated services with a rate limit accept a `SundayRateLimitStore` at registration.
Each registration defaults to its own in-process `SundayMemoryRateLimitStore`.
To share a quota across replicas, give each replica an adapter connected to the same
backend and namespace.

```swift
OrdersServer.API.register(on: router, delegate: orders, rateLimitStore: sharedStore)
```

Implement `acquire(for:policy:)` as an atomic check and update keyed by the API,
HTTP method, and contract path template. For a Redis implementation, a server-side
script can use Redis time to update the window and minimum-spacing state together.
Return `.allowed` or `.denied(retryAfter:)`. A thrown store error prevents the
attempt from reaching the delegate. Quota denial produces HTTP 429 and an unavailable
store produces HTTP 503.

### Shared circuit breakers

For an operation with a breaker, pass a `SundayCircuitBreakerStore` to generated
registration using `circuitBreakerStore:`. The default store keeps actor-isolated
state in the server process. Service and aggregate registration accept the same
protocol, so replicas can use adapters connected to a common backend.

A store owns the clock and two atomic operations for each `SundayOperationKey`.
`acquire` returns a unique ticket for the current state, returns nil to reject a
call, or throws if admission is unavailable. `record` consumes an admitted
ticket once. Discard stale tickets on a state change. A cancelled probe frees
its slot. A distributed implementation should namespace keys by deployment,
reconcile lost completions and expire abandoned reservations if a replica dies.
Completion bookkeeping must preserve the delegate result.

### Streaming uploads

A generated streaming binary route passes a `SundayUploadBody` to the delegate.
Use `for try await chunk in body` to process each `Data` chunk and release request
resources in `defer`. Consume the body inside the delegate invocation. The route
enforces the context's `maxUploadSize` and checks any unread bytes before sending
a successful response. A retry policy can repeat a failed invocation until its
first attempt to read the body.

### Streaming downloads

Return a `SundayDownloadBody` from a generated streaming binary route. Put resource
acquisition inside its producer and use `defer` for cleanup. Each write awaits the
HTTP writer. Hummingbird closes the HTTP/1 connection when a disconnect-aware
response finishes. Client disconnects cancel the producer while it is writing or waiting
on a cancellation-aware operation. On a protected route, the producer can read the
verified caller from `SundaySecurity.Identity.current`, including after suspension.
For files with a known byte count, use `SundayDownloadBody(contentLength:)` with
a producer closure. This gives the client an expected length if the transfer ends early.

```swift
return SundayDownloadBody { write in
  for try await chunk in fileChunks {
    try await write(chunk)
  }
}
```
