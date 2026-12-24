# Upstream

Source: https://github.com/modelcontextprotocol/swift-sdk
Revision: `a0ae212ebf6eab5f754c3129608bc5557637e605`

Vendored library sources only. Bazel uses the repository’s SwiftLog and SwiftSystem dependencies.

Local build adaptations:
- `NetworkTransport.swift` (unrelated TCP transport) is excluded from Bazel; upstream currently has actor-isolation compile errors there. HTTP, stdio, and in-memory transports are included.
- The data-URL utility uses Foundation regex instead of RegexBuilder to support the app's iOS 15.4 deployment target.
- Compiled transports and client/server loops use `Task.sleep(nanoseconds:)` instead of the iOS 16 duration overload, with the same delays.
- Bazel supplies the Swift package name for upstream package-scoped declarations.
- OAuth restores a dynamic client ID from token storage on demand. An explicit rejection lets interactive sign-in register a replacement. Configured client IDs stay fixed.
- The HTTP client checks for cancellation, disconnect and an existing session ID before storing the initial session ID continuation. This closes a race during startup.
- On Apple platforms, HTTP responses with unused bodies are cancelled and read once to release the URLSession retained by unread AsyncBytes.
- The HTTP transport serializes access to its authorizer across suspension points and shares concurrent refreshes. A challenge never causes a tools/call replay.
- A restored token can trigger discovery and proactive refresh before a request. Transient failures and empty refresh tokens preserve the previous grant. If another session already rotated a rejected grant, the authorizer uses its valid replacement.
- The IPv6 private address check skips ordinary hostnames beginning with `fc`, `fd` or `fe`.
- `TokenStorage` operations and `HTTPClientAuthorizer.authorizationHeader(for:)` can throw. The HTTP transport propagates storage errors from both proactive refresh and challenge handling.
