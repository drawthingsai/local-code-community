import Foundation
import MCP
import os

/// One MCP server session over Streamable HTTP. The SDK's async client stays inside this wrapper:
/// callers use completion handlers, which run on an arbitrary thread. The session initializes on
/// first use. A failed session is not retried; create a new connection instead. A tools/call is
/// never replayed after a failure. The transport owns network timeouts. Call disconnect() to
/// release requests that have been accepted without a JSON-RPC response.
public final class MCPConnection: Sendable {
  /// Presents the authorization URL and reports the full redirect URL after consent.
  public typealias AuthorizationHandler =
    @Sendable (URL, @escaping @Sendable (Result<URL, Error>) -> Void) -> Void

  public struct Catalog: Sendable {
    public var instructions: String?
    public var tools: [Tool]
  }

  private struct State: Sendable {
    var disconnected = false
    var initialization: Task<Initialize.Result, Error>?
    var catalog: Task<Catalog, Error>?
  }

  private let client: Client
  private let transport: HTTPClientTransport
  private let state = OSAllocatedUnfairLock(initialState: State())

  /// `tokenStorage` supplies OAuth credentials for this server.
  /// `headers` supplies values for `${NAME}` placeholders in `server.headers`.
  /// Without an authorization handler, servers that require interactive sign-in fail.
  public init(
    server: MCPConfiguration.Server, identity: Client.Info,
    tokenStorage: any TokenStorage,
    headers: [String: String],
    authorizationHandler: AuthorizationHandler? = nil,
    configuration: URLSessionConfiguration = .default
  ) throws {
    try server.validate()
    let resolvedHeaders = try server.resolvedHeaders(variables: headers)
    client = Client(
      name: identity.name, version: identity.version, title: identity.title,
      description: identity.description, websiteUrl: identity.websiteUrl,
      icons: identity.icons)
    transport = HTTPClientTransport(
      endpoint: server.url, configuration: configuration,
      authorizer: server.oauth.map { oauth in
        Self.authorizer(
          oauth: oauth, clientName: identity.name, handler: authorizationHandler,
          tokenStorage: tokenStorage)
      },
      requestModifier: { request in
        var request = request
        for (key, value) in resolvedHeaders { request.setValue(value, forHTTPHeaderField: key) }
        return request
      })
  }

  deinit {
    disconnect()
  }

  /// Concurrent callers share a catalog until the server reports a change.
  public func catalog(completion: @escaping @Sendable (Result<Catalog, Error>) -> Void) {
    let task = state.withLock { current -> Task<Catalog, Error>? in
      guard !current.disconnected else { return nil }
      if let task = current.catalog { return task }
      let initialization = initialize(&current)
      let task = Task { [client, state] in
        let result = try await initialization.value
        try Task.checkCancellation()
        guard result.capabilities.tools != nil else {
          return Catalog(instructions: result.instructions, tools: [])
        }
        var tools = [Tool]()
        var cursor: String?
        var seen = Set<String>()
        repeat {
          let request = ListTools.request(cursor.map { .init(cursor: $0) } ?? .init())
          let page = try await Self.send(request, to: client, state: state)
          tools += page.tools
          cursor = page.nextCursor
          if let cursor, !seen.insert(cursor).inserted { throw MCPClientError.invalidPagination }
        } while cursor != nil
        return Catalog(instructions: result.instructions, tools: tools)
      }
      current.catalog = task
      return task
    }
    guard let task else {
      completion(.failure(CancellationError()))
      return
    }
    Task { [state] in
      do {
        completion(.success(try await task.value))
      } catch {
        state.withLock { if $0.catalog == task { $0.catalog = nil } }
        completion(.failure(error))
      }
    }
  }

  public func call(
    name: String, arguments: [String: Value],
    completion: @escaping @Sendable (Result<CallTool.Result, Error>) -> Void
  ) {
    let initialization = state.withLock { current in
      current.disconnected ? nil : initialize(&current)
    }
    guard let initialization else {
      completion(.failure(CancellationError()))
      return
    }
    Task { [client, state] in
      do {
        _ = try await initialization.value
        let request = CallTool.request(.init(name: name, arguments: arguments))
        completion(.success(try await Self.send(request, to: client, state: state)))
      } catch {
        completion(.failure(error))
      }
    }
  }

  /// Terminal. Reject new submissions synchronously, then release pending SDK requests.
  public func disconnect() {
    let pending = state.withLock { current -> State? in
      guard !current.disconnected else { return nil }
      let pending = current
      current = State(disconnected: true)
      return pending
    }
    guard let pending else { return }
    pending.initialization?.cancel()
    pending.catalog?.cancel()
    Task { [client, transport] in
      await client.disconnect()
      await transport.disconnect()
    }
  }

  // Tasks capture the SDK objects and shared state so a stalled request cannot keep
  // the wrapper alive and prevent deinit from disconnecting it.
  private func initialize(_ current: inout State) -> Task<Initialize.Result, Error> {
    if let task = current.initialization { return task }
    let task = Task { [client, transport, state] in
      try await Self.connect(client, transport: transport, state: state)
    }
    current.initialization = task
    return task
  }

  private static func connect(
    _ client: isolated Client, transport: HTTPClientTransport, state: OSAllocatedUnfairLock<State>
  ) async throws -> Initialize.Result {
    try Task.checkCancellation()
    client.withMethodHandler(Ping.self) { _ in Empty() }
    await client.onNotification(ToolListChangedNotification.self) { _ in
      state.withLock { $0.catalog = nil }
    }
    do {
      try Task.checkCancellation()
      let result = try await client.connect(transport: transport)
      try Task.checkCancellation()
      return result
    } catch {
      // Disconnect may have cleared the client's transport while it was still connecting.
      await client.disconnect()
      await transport.disconnect()
      throw error
    }
  }

  private static func send<M: MCP.Method>(
    _ request: Request<M>, to client: isolated Client, state: OSAllocatedUnfairLock<State>
  ) async throws -> M.Result {
    // The actor hop can race with disconnect. Admit the request and submit it to the SDK
    // under the same lock, then release the lock before waiting for its response.
    let context = try state.withLockUnchecked { current in
      try Task.checkCancellation()
      guard !current.disconnected else { throw CancellationError() }
      return try client.send(request)
    }
    return try await context.value
  }

  static func authorizer(
    oauth: MCPConfiguration.Server.OAuth, clientName: String, handler: AuthorizationHandler?,
    tokenStorage: any TokenStorage
  ) -> OAuthAuthorizer {
    OAuthAuthorizer(
      configuration: OAuthConfiguration(
        grantType: .authorizationCode,
        authentication: .none(clientID: oauth.clientId ?? ""),
        authorizationRedirectURI: oauth.redirectUri,
        clientName: clientName,
        // The SDK consults the provider after refresh and before registering a new client.
        accessTokenProvider: { _, _ in
          guard handler != nil else { throw MCPClientError.signInRequired }
          return nil
        },
        authorizationDelegate: handler.map(AuthorizationDelegate.init)),
      tokenStorage: tokenStorage,
      scopeSelector: ScopeSelector(scope: oauth.scope))
  }

  private struct ScopeSelector: OAuthScopeSelecting {
    let scope: String?

    func selectScopes(challengeScope: String?, scopesSupported: [String]?) -> Set<String>? {
      let configured = scope.map(parseScopeString) ?? []
      let required = challengeScope.map(parseScopeString) ?? []
      let requested = configured.union(required)
      if !requested.isEmpty { return requested }
      return DefaultOAuthScopeSelector().selectScopes(
        challengeScope: nil, scopesSupported: scopesSupported)
    }

    func parseScopeString(_ scope: String) -> Set<String> {
      DefaultOAuthScopeSelector().parseScopeString(scope)
    }

    func serialize(_ scopes: Set<String>) -> String? {
      DefaultOAuthScopeSelector().serialize(scopes)
    }
  }

  private struct AuthorizationDelegate: OAuthAuthorizationDelegate {
    let handler: AuthorizationHandler

    func presentAuthorizationURL(_ url: URL) async throws -> URL {
      try await withCheckedThrowingContinuation { continuation in
        handler(url) { continuation.resume(with: $0) }
      }
    }
  }
}
