import Foundation
import MCP
import XCTest
import os

@testable import MCPClient

final class MCPConnectionTests: XCTestCase {
  private let identity = Client.Info(name: "fixture-client", version: "2.3.4")

  private func connection(_ handler: @escaping MCPHTTPFixture.Handler) throws -> MCPConnection {
    let url = MCPHTTPFixture.install(for: self, handler: handler)
    var server = MCPConfiguration.Server(url: url)
    server.headers = ["Authorization": "Bearer ${TOKEN}"]
    return try MCPConnection(
      server: server, identity: identity, tokenStorage: InMemoryTokenStorage(),
      headers: ["TOKEN": "fixture"],
      configuration: MCPHTTPFixture.configuration)
  }

  func testInitializePaginationSessionHeadersAndSSEResult() async throws {
    let methods = OSAllocatedUnfairLock(initialState: [String]())
    let answeredPing = expectation(description: "ping answered")
    let connection = try connection { request, message in
      guard request.httpMethod == "POST" else { return (405, [:], Data()) }
      if message["method"] == nil {
        XCTAssertEqual(message["id"] as? String, "server-ping")
        XCTAssertNotNil(message["result"] as? [String: Any])
        XCTAssertNil(message["error"])
        answeredPing.fulfill()
        return (202, [:], Data())
      }
      let method = message["method"] as! String
      methods.withLock { $0.append(method) }
      XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
      if method == "initialize" {
        let params = message["params"] as? [String: Any]
        XCTAssertEqual(
          params?["clientInfo"] as? [String: String],
          ["name": "fixture-client", "version": "2.3.4"])
        return MCPHTTPFixture.reply(
          message,
          [
            "protocolVersion": "2025-11-25", "serverInfo": ["name": "fixture", "version": "1"],
            "capabilities": ["tools": ["listChanged": true]],
            "instructions": "Fixture instructions",
          ])
      }
      XCTAssertEqual(request.value(forHTTPHeaderField: "Mcp-Session-Id"), "fixture-session")
      XCTAssertEqual(request.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-11-25")
      if method == "notifications/initialized" { return (202, [:], Data()) }
      if method == "tools/list" {
        let next = (message["params"] as? [String: Any])?["cursor"] as? String
        let tool: [String: Any] = [
          "name": next == nil ? "first" : "second", "inputSchema": ["type": "object"],
        ]
        var result: [String: Any] = ["tools": [tool]]
        if next == nil { result["nextCursor"] = "page-2" } else { XCTAssertEqual(next, "page-2") }
        return MCPHTTPFixture.reply(message, result)
      }
      var response = MCPHTTPFixture.reply(
        message,
        ["content": [["type": "text", "text": "called"]], "structuredContent": ["count": 2]],
        sse: true)
      let ping = #"{"jsonrpc":"2.0","id":"server-ping","method":"ping"}"#
      response.2 = Data("event: message\ndata: \(ping)\n\n".utf8) + response.2
      return response
    }
    defer { connection.disconnect() }
    let catalog = try await connection.catalog()
    XCTAssertEqual(catalog.tools.map(\.name), ["first", "second"])
    XCTAssertEqual(catalog.instructions, "Fixture instructions")
    let result = try await connection.call(name: "first", arguments: [:])
    XCTAssertEqual(result.structuredContent, .object(["count": .int(2)]))
    await fulfillment(of: [answeredPing], timeout: 2)
    XCTAssertEqual(
      methods.withLock { Array($0.prefix(4)) },
      ["initialize", "notifications/initialized", "tools/list", "tools/list"])
  }

  func testCatalogCacheAndListChangedNotification() async throws {
    let pages = OSAllocatedUnfairLock(initialState: 0)
    let server = MCPHTTPFixture.server(tools: [])
    let connection = try connection { request, message in
      switch message["method"] as? String {
      case "tools/list":
        let number = pages.withLock {
          $0 += 1
          return $0
        }
        let tool: [String: Any] = ["name": "item_\(number)", "inputSchema": ["type": "object"]]
        return MCPHTTPFixture.reply(message, ["tools": [tool]])
      case "tools/call":
        var response = MCPHTTPFixture.reply(message, ["content": []], sse: true)
        let changed = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#
        response.2 = Data("event: message\ndata: \(changed)\n\n".utf8) + response.2
        return response
      default: return server(request, message)
      }
    }
    defer { connection.disconnect() }
    let first = try await connection.catalog()
    let cached = try await connection.catalog()
    XCTAssertEqual(first.tools.map(\.name), ["item_1"])
    XCTAssertEqual(cached.tools.map(\.name), ["item_1"])
    _ = try await connection.call(name: "item_1", arguments: [:])
    let updated = try await connection.catalog()
    XCTAssertEqual(updated.tools.map(\.name), ["item_2"])
  }

  func testListingFailureCanRetryWithoutReinitializing() async throws {
    let requests = OSAllocatedUnfairLock(initialState: [String]())
    let server = MCPHTTPFixture.server(tools: [])
    let connection = try connection { request, message in
      if let method = message["method"] as? String {
        let count = requests.withLock { methods in
          methods.append(method)
          return methods.filter { $0 == "tools/list" }.count
        }
        if method == "tools/list", count == 1 { return (500, [:], Data()) }
      }
      return server(request, message)
    }
    defer { connection.disconnect() }
    do {
      _ = try await connection.catalog()
      XCTFail("Expected listing failure")
    } catch {}
    _ = try await connection.catalog()
    XCTAssertEqual(
      requests.withLock { $0 },
      ["initialize", "notifications/initialized", "tools/list", "tools/list"])
  }

  func testFailedInitializationIsTerminal() async throws {
    let attempts = OSAllocatedUnfairLock(initialState: 0)
    let connection = try connection { _, message in
      if message["method"] as? String == "initialize" { attempts.withLock { $0 += 1 } }
      return (500, [:], Data())
    }
    for _ in 0..<2 {
      do {
        _ = try await connection.catalog()
        XCTFail("Expected initialization failure")
      } catch {}
    }
    XCTAssertEqual(attempts.withLock { $0 }, 1)
  }

  func testServerWithoutToolsSkipsListing() async throws {
    let connection = try connection { request, message in
      guard request.httpMethod == "POST" else { return (405, [:], Data()) }
      if message["method"] as? String == "initialize" {
        return MCPHTTPFixture.reply(
          message,
          [
            "protocolVersion": "2025-11-25", "serverInfo": ["name": "fixture", "version": "1"],
            "capabilities": [:], "instructions": "No tools",
          ])
      }
      XCTAssertEqual(message["method"] as? String, "notifications/initialized")
      return (202, [:], Data())
    }
    let catalog = try await connection.catalog()
    XCTAssertTrue(catalog.tools.isEmpty)
    XCTAssertEqual(catalog.instructions, "No tools")
  }

  func testConfigurationAndDirectConnectionsValidateEndpoints() throws {
    XCTAssertThrowsError(try MCPConfiguration(data: Data("invalid JSON".utf8)))
    for address in ["http://:8080/mcp", "http:///mcp", "file:///mcp", "ftp://mcp.test/mcp"] {
      let data = try JSONSerialization.data(withJSONObject: [
        "mcpServers": ["demo": ["url": address]]
      ])
      XCTAssertThrowsError(try MCPConfiguration(data: data), address)
      let server = MCPConfiguration.Server(url: try XCTUnwrap(URL(string: address)))
      XCTAssertThrowsError(
        try MCPConnection(
          server: server, identity: identity, tokenStorage: InMemoryTokenStorage(), headers: [:]),
        address)
    }
    let valid = #"{"mcpServers":{"demo":{"url":"https://mcp.test/mcp"}}}"#
    let loaded = try MCPConfiguration(data: Data(valid.utf8))
    XCTAssertEqual(loaded.mcpServers["demo"]?.url.host, "mcp.test")
  }

  func testOAuthEndpointValidationBeforeConnecting() throws {
    for address in ["http://remote.test/mcp", "https://remote.test/mcp#fragment"] {
      let json = #"{"mcpServers":{"demo":{"url":"\#(address)","oauth":{}}}}"#
      XCTAssertThrowsError(try MCPConfiguration(data: Data(json.utf8)), address)
      var server = MCPConfiguration.Server(url: try XCTUnwrap(URL(string: address)))
      server.oauth = .init(clientId: nil, redirectUri: nil, scope: nil)
      XCTAssertThrowsError(
        try MCPConnection(
          server: server, identity: identity, tokenStorage: InMemoryTokenStorage(), headers: [:]),
        address)
    }
    for address in ["https://remote.test/mcp", "http://localhost/mcp", "http://127.0.0.1:8080/mcp"]
    {
      let json = #"{"mcpServers":{"demo":{"url":"\#(address)","oauth":{}}}}"#
      XCTAssertNoThrow(try MCPConfiguration(data: Data(json.utf8)), address)
    }
    let plainHTTP = #"{"mcpServers":{"demo":{"url":"http://remote.test/mcp"}}}"#
    XCTAssertNoThrow(try MCPConfiguration(data: Data(plainHTTP.utf8)))
  }

  func testOAuthConfigurationValidatesRedirectAndAuthorizationHeader() throws {
    var server = MCPConfiguration.Server(url: URL(string: "https://mcp.test/mcp")!)
    for uri in [
      "http://remote.test/callback", "https://remote.test/callback#fragment", "https:///callback",
    ] {
      server.oauth = .init(clientId: nil, redirectUri: try XCTUnwrap(URL(string: uri)), scope: nil)
      XCTAssertThrowsError(
        try MCPConnection(
          server: server, identity: identity, tokenStorage: InMemoryTokenStorage(), headers: [:]),
        uri)
    }
    server.oauth = .init(
      clientId: nil, redirectUri: URL(string: "http://127.0.0.1:9000/callback"), scope: nil)
    XCTAssertNoThrow(
      try MCPConnection(
        server: server, identity: identity, tokenStorage: InMemoryTokenStorage(), headers: [:]))
    let json = """
      {"mcpServers":{"demo":{"url":"https://mcp.test/mcp","oauth":{},"headers":{"aUthorization":"Bearer x"}}}}
      """
    XCTAssertThrowsError(try MCPConfiguration(data: Data(json.utf8))) { error in
      guard case MCPClientError.conflictingAuthorization = error else { return XCTFail("\(error)") }
    }
  }

  func testOAuthDiscoveryDistinguishesHostnamesFromIPv6Addresses() {
    let validator = OAuthURLValidator()
    XCTAssertFalse(validator.isPrivateIPHost("fc12.mcp.test"))
    XCTAssertFalse(validator.isPrivateIPHost("fd12.mcp.test"))
    XCTAssertTrue(validator.isPrivateIPHost("fd12::1"))
    XCTAssertTrue(validator.isPrivateIPHost("fe80::1"))
  }

  func testSimultaneousServersUseIndependentHandlers() async throws {
    let first = try connection(MCPHTTPFixture.server(tools: [], instructions: "first"))
    let second = try connection(MCPHTTPFixture.server(tools: [], instructions: "second"))
    async let firstCatalog = first.catalog()
    async let secondCatalog = second.catalog()
    let instructions = try await [firstCatalog.instructions, secondCatalog.instructions]
    XCTAssertEqual(instructions, ["first", "second"])
  }

  private func oauthServer(
    registration: (() -> String)? = nil,
    mcp: MCPHTTPFixture.Handler? = nil,
    token: @escaping (String) -> (Int, [String: Any])
  ) -> URL {
    MCPHTTPFixture.install(for: self) { request, message in
      let origin = "https://\(request.url!.host!)"
      var status = 200
      let result: [String: Any]
      switch request.url!.path {
      case "/register":
        guard let registration else {
          XCTFail("Unexpected registration")
          return (400, [:], Data())
        }
        result = ["client_id": registration()]
      case "/mcp":
        if let mcp { return mcp(request, message) }
        return (401, ["WWW-Authenticate": "Bearer"], Data())
      case "/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp":
        result = [
          "resource": "\(origin)/mcp", "authorization_servers": [origin],
          "scopes_supported": ["read"],
        ]
      case "/.well-known/oauth-authorization-server":
        result = [
          "issuer": origin, "authorization_endpoint": "\(origin)/authorize",
          "token_endpoint": "\(origin)/token",
          "registration_endpoint": "\(origin)/register",
          "response_types_supported": ["code"], "code_challenge_methods_supported": ["S256"],
          "token_endpoint_auth_methods_supported": ["none"],
        ]
      case "/token":
        (status, result) = token(String(decoding: request.httpBody!, as: UTF8.self))
      default:
        XCTFail("Unexpected OAuth request: \(request.url!.path)")
        return (400, [:], Data())
      }
      return (
        status, ["Content-Type": "application/json"],
        try! JSONSerialization.data(withJSONObject: result)
      )
    }
  }

  private func headlessAuthorizer(_ storage: TokenStorage) -> OAuthAuthorizer {
    MCPConnection.authorizer(
      oauth: .init(clientId: nil, redirectUri: nil, scope: nil), clientName: identity.name,
      handler: nil, tokenStorage: storage)
  }

  private let authorize: MCPConnection.AuthorizationHandler = { url, completion in
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
    XCTAssertEqual(query.first { $0.name == "code_challenge_method" }?.value, "S256")
    XCTAssertFalse(query.first { $0.name == "code_challenge" }!.value!.isEmpty)
    var callback = URLComponents(string: "https://localhost/callback")!
    callback.queryItems = [
      URLQueryItem(name: "code", value: "fixture-code"),
      query.first { $0.name == "state" }!,
    ]
    completion(.success(callback.url!))
  }

  func testOAuthPublicClientPKCEAndRefreshAfterRestoration() async throws {
    let grants = OSAllocatedUnfairLock(initialState: [String]())
    let endpoint = oauthServer { form in
      XCTAssertTrue(form.contains("client_id=registered-client"))
      if form.contains("grant_type=authorization_code") {
        XCTAssertTrue(form.contains("code_verifier="))
        grants.withLock { $0.append("code") }
      } else {
        XCTAssertTrue(form.contains("grant_type=refresh_token"))
        XCTAssertTrue(form.contains("refresh_token=refresh-1"))
        grants.withLock { $0.append("refresh") }
      }
      let count = grants.withLock { $0.count }
      return (
        200,
        [
          "access_token": "access-\(count)", "token_type": "Bearer", "expires_in": 3600,
          "scope": "read", "refresh_token": "refresh-\(count)",
        ]
      )
    }
    let session = URLSession(configuration: MCPHTTPFixture.configuration)
    defer { session.invalidateAndCancel() }
    let storage = InMemoryTokenStorage()
    let oauth = MCPConfiguration.Server.OAuth(
      clientId: "registered-client", redirectUri: URL(string: "https://localhost/callback"),
      scope: nil)
    let authorizer = MCPConnection.authorizer(
      oauth: oauth, clientName: identity.name, handler: authorize, tokenStorage: storage)
    let authorized = try await authorizer.handleChallenge(
      statusCode: 401, headers: [:], endpoint: endpoint, session: session)
    XCTAssertTrue(authorized)
    XCTAssertEqual(storage.load()?.clientID, "registered-client")
    XCTAssertEqual(try authorizer.authorizationHeader(for: endpoint), "Bearer access-1")
    let restored = headlessAuthorizer(storage)
    let refreshed = try await restored.handleChallenge(
      statusCode: 401, headers: [:], endpoint: endpoint, session: session)
    XCTAssertTrue(refreshed)
    XCTAssertEqual(grants.withLock { $0 }, ["code", "refresh"])
    XCTAssertEqual(storage.load()?.refreshToken, "refresh-2")
    XCTAssertEqual(try restored.authorizationHeader(for: endpoint), "Bearer access-2")
  }

  private let expiredToken = OAuthAccessToken(
    value: "old", tokenType: "Bearer", expiresAt: .distantPast, scopes: ["read"],
    authorizationServer: nil, refreshToken: "original", clientID: "registered-client")

  func testConnectionRefreshesThroughInjectedStorage() async throws {
    let storage = InMemoryTokenStorage()
    storage.save(expiredToken)
    let handler = MCPHTTPFixture.server(tools: [], instructions: "authorized")
    let endpoint = oauthServer(mcp: { request, message in
      XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer new")
      return handler(request, message)
    }) { _ in
      return (200, ["access_token": "new", "token_type": "Bearer", "refresh_token": "rotated"])
    }
    var server = MCPConfiguration.Server(url: endpoint)
    server.oauth = .init(clientId: nil, redirectUri: nil, scope: nil)
    let connection = try MCPConnection(
      server: server, identity: identity, tokenStorage: storage, headers: [:],
      configuration: MCPHTTPFixture.configuration)
    defer { connection.disconnect() }
    XCTAssertEqual(storage.load()?.refreshToken, "original")
    let catalog = try await connection.catalog()
    XCTAssertEqual(catalog.instructions, "authorized")
    XCTAssertEqual(storage.load()?.refreshToken, "rotated")
  }

  func testRestoredSessionRefreshesBeforeConcurrentToolCalls() async throws {
    let storage = InMemoryTokenStorage()
    let refreshes = OSAllocatedUnfairLock(initialState: 0)
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let endpoint = oauthServer(mcp: { request, message in
      let isCall = message["method"] as? String == "tools/call"
      if isCall { calls.withLock { $0 += 1 } }
      let expected = isCall ? "Bearer new" : "Bearer old"
      guard request.value(forHTTPHeaderField: "Authorization") == expected else {
        return (401, ["WWW-Authenticate": "Bearer"], Data())
      }
      return (202, [:], Data())
    }) { form in
      XCTAssertTrue(form.contains("client_id=registered-client"))
      XCTAssertTrue(form.contains("refresh_token=original"))
      refreshes.withLock { $0 += 1 }
      return (200, ["access_token": "new", "token_type": "Bearer", "refresh_token": "rotated"])
    }
    func token(validFor seconds: TimeInterval) -> OAuthAccessToken {
      .init(
        value: "old", tokenType: "Bearer", expiresAt: Date().addingTimeInterval(seconds),
        scopes: ["read"], authorizationServer: URL(string: "https://\(endpoint.host!)"),
        refreshToken: "original",
        clientID: "registered-client")
    }
    storage.save(token(validFor: 3600))
    let transport = HTTPClientTransport(
      endpoint: endpoint, configuration: MCPHTTPFixture.configuration,
      streaming: false, authorizer: headlessAuthorizer(storage))
    try await transport.connect()
    try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8))
    XCTAssertEqual(refreshes.withLock { $0 }, 0)
    storage.save(token(validFor: 45))
    try await withThrowingTaskGroup(of: Void.self) { group in
      for id in 2...9 {
        group.addTask {
          try await transport.send(
            Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call"}"#.utf8))
        }
      }
      try await group.waitForAll()
    }
    await transport.disconnect()
    XCTAssertEqual(refreshes.withLock { $0 }, 1)
    XCTAssertEqual(calls.withLock { $0 }, 8)
    XCTAssertEqual(storage.load()?.refreshToken, "rotated")
  }

  func testConcurrentChallengesRefreshOnce() async throws {
    let storage = InMemoryTokenStorage()
    storage.save(
      .init(
        value: "old", tokenType: "Bearer", expiresAt: nil, scopes: ["read"],
        authorizationServer: nil, refreshToken: "original", clientID: "registered-client"))
    let refreshes = OSAllocatedUnfairLock(initialState: 0)
    let endpoint = oauthServer(mcp: { request, _ in
      guard request.value(forHTTPHeaderField: "Authorization") == "Bearer new" else {
        return (401, ["WWW-Authenticate": "Bearer"], Data())
      }
      return (202, [:], Data())
    }) { form in
      XCTAssertTrue(form.contains("refresh_token=original"))
      refreshes.withLock { $0 += 1 }
      return (200, ["access_token": "new", "token_type": "Bearer", "refresh_token": "rotated"])
    }
    let transport = HTTPClientTransport(
      endpoint: endpoint, configuration: MCPHTTPFixture.configuration,
      streaming: false, authorizer: headlessAuthorizer(storage))
    try await transport.connect()
    try await withThrowingTaskGroup(of: Void.self) { group in
      for id in 1...8 {
        group.addTask {
          try await transport.send(
            Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"tools/list"}"#.utf8))
        }
      }
      try await group.waitForAll()
    }
    await transport.disconnect()
    XCTAssertEqual(refreshes.withLock { $0 }, 1)
  }

  func testRefreshUsesGrantRotatedByAnotherSession() async throws {
    let storage = InMemoryTokenStorage()
    storage.save(expiredToken)
    let endpoint = oauthServer { _ in
      storage.save(
        .init(
          value: "new", tokenType: "Bearer", expiresAt: nil, scopes: ["read"],
          authorizationServer: nil, refreshToken: "rotated", clientID: "registered-client"))
      return (400, ["error": "invalid_grant"])
    }
    let session = URLSession(configuration: MCPHTTPFixture.configuration)
    defer { session.invalidateAndCancel() }
    let authorizer = headlessAuthorizer(storage)
    let handled = try await authorizer.handleChallenge(
      statusCode: 401, headers: [:], endpoint: endpoint, session: session)
    XCTAssertTrue(handled)
    XCTAssertEqual(try authorizer.authorizationHeader(for: endpoint), "Bearer new")
  }

  func testRevokedDynamicClientRegistersAgainDuringSignIn() async throws {
    for (status, error) in [
      (400, "invalid_grant"), (401, "invalid_client"), (400, "unauthorized_client"),
    ] {
      let storage = InMemoryTokenStorage()
      storage.save(expiredToken)
      let registrations = OSAllocatedUnfairLock(initialState: 0)
      let endpoint = oauthServer(registration: {
        registrations.withLock { $0 += 1 }
        return "replacement"
      }) { form in
        if form.contains("grant_type=refresh_token") {
          XCTAssertTrue(form.contains("client_id=registered-client"))
          return (status, ["error": error])
        }
        XCTAssertTrue(form.contains("client_id=replacement"))
        return (200, ["access_token": "new", "token_type": "Bearer", "refresh_token": "rotated"])
      }
      let session = URLSession(configuration: MCPHTTPFixture.configuration)
      defer { session.invalidateAndCancel() }
      let oauth = MCPConfiguration.Server.OAuth(
        clientId: nil, redirectUri: URL(string: "https://localhost/callback"), scope: nil)
      let authorizer = MCPConnection.authorizer(
        oauth: oauth, clientName: identity.name, handler: authorize, tokenStorage: storage)
      let handled = try await authorizer.handleChallenge(
        statusCode: 401, headers: [:], endpoint: endpoint, session: session)
      XCTAssertTrue(handled)
      XCTAssertEqual(registrations.withLock { $0 }, 1)
      XCTAssertEqual(storage.load()?.clientID, "replacement")
    }
  }

  func testRejectedGrantKeepsConfiguredClientID() async throws {
    let storage = InMemoryTokenStorage()
    storage.save(expiredToken)
    let endpoint = oauthServer { form in
      XCTAssertTrue(form.contains("client_id=fixed"))
      if form.contains("grant_type=refresh_token") { return (400, ["error": "invalid_grant"]) }
      return (200, ["access_token": "new", "token_type": "Bearer"])
    }
    let session = URLSession(configuration: MCPHTTPFixture.configuration)
    defer { session.invalidateAndCancel() }
    let authorizer = MCPConnection.authorizer(
      oauth: .init(
        clientId: "fixed", redirectUri: URL(string: "https://localhost/callback"), scope: nil),
      clientName: identity.name, handler: authorize, tokenStorage: storage)
    let handled = try await authorizer.handleChallenge(
      statusCode: 401, headers: [:], endpoint: endpoint, session: session)
    XCTAssertTrue(handled)
    XCTAssertEqual(storage.load()?.clientID, "fixed")
  }

  func testScopeUpgradeAndEmptyConfiguredScope() async throws {
    let endpoint = oauthServer { _ in (200, ["access_token": "new", "token_type": "Bearer"]) }
    let session = URLSession(configuration: MCPHTTPFixture.configuration)
    defer { session.invalidateAndCancel() }
    for status in [401, 403] {
      let storage = InMemoryTokenStorage()
      let oauth = MCPConfiguration.Server.OAuth(
        clientId: "fixed", redirectUri: URL(string: "https://localhost/callback"),
        scope: status == 403 ? "read" : " \t ")
      let authorizer = MCPConnection.authorizer(
        oauth: oauth, clientName: identity.name, handler: authorize, tokenStorage: storage)
      let challenge = #"Bearer error="insufficient_scope", scope="write""#
      let handled = try await authorizer.handleChallenge(
        statusCode: status, headers: status == 403 ? ["WWW-Authenticate": challenge] : [:],
        endpoint: endpoint, session: session)
      XCTAssertTrue(handled)
      XCTAssertEqual(storage.load()?.scopes, status == 403 ? ["read", "write"] : ["read"])
    }
  }

  func testRefreshSurvivesTransientErrorsAndOmittedRefreshToken() async throws {
    let attempts = OSAllocatedUnfairLock(initialState: 0)
    let endpoint = oauthServer { form in
      XCTAssertTrue(form.contains("client_id=registered-client"))
      XCTAssertTrue(form.contains("refresh_token=original"))
      let count = attempts.withLock {
        $0 += 1
        return $0
      }
      if count == 1 { return (503, ["error": "temporarily_unavailable"]) }
      if count == 2 { return (429, ["error": "slow_down"]) }
      if count == 4 {
        return (200, ["access_token": "new", "token_type": "Bearer", "refresh_token": ""])
      }
      return (200, ["access_token": "new", "token_type": "Bearer"])
    }
    let session = URLSession(configuration: MCPHTTPFixture.configuration)
    defer { session.invalidateAndCancel() }
    let storage = InMemoryTokenStorage()
    storage.save(expiredToken)
    for status in [503, 429] {
      let authorizer = headlessAuthorizer(storage)
      do {
        _ = try await authorizer.handleChallenge(
          statusCode: 401, headers: [:], endpoint: endpoint, session: session)
        XCTFail("Expected refresh failure")
      } catch OAuthAuthorizationError.tokenRequestFailed(let actual, _) {
        XCTAssertEqual(actual, status)
      }
      XCTAssertEqual(storage.load()?.refreshToken, "original")
      XCTAssertEqual(storage.load()?.clientID, "registered-client")
    }
    for _ in 0..<2 {
      let authorizer = headlessAuthorizer(storage)
      let refreshed = try await authorizer.handleChallenge(
        statusCode: 401, headers: [:], endpoint: endpoint, session: session)
      XCTAssertTrue(refreshed)
      XCTAssertEqual(storage.load()?.refreshToken, "original")
      XCTAssertEqual(try authorizer.authorizationHeader(for: endpoint), "Bearer new")
    }
    XCTAssertEqual(attempts.withLock { $0 }, 4)
  }

  func testRejectedGrantAndHeadlessRetriesNeverRegister() async throws {
    let requests = OSAllocatedUnfairLock(initialState: 0)
    let endpoint = oauthServer { _ in
      requests.withLock { $0 += 1 }
      return (400, ["error": "invalid_grant"])
    }
    let storage = InMemoryTokenStorage()
    storage.save(expiredToken)
    for _ in 0..<3 {
      let transport = HTTPClientTransport(
        endpoint: endpoint, configuration: MCPHTTPFixture.configuration,
        streaming: false, authorizer: headlessAuthorizer(storage))
      try await transport.connect()
      do {
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#.utf8))
        XCTFail("Expected sign-in to be required")
      } catch MCPClientError.signInRequired {}
      await transport.disconnect()
      XCTAssertNil(storage.load())
    }
    XCTAssertEqual(requests.withLock { $0 }, 1)
  }

  func testRefreshStorageFailureReachesCaller() async throws {
    final class ReadOnlyStorage: TokenStorage {
      enum Error: Swift.Error { case readOnly }
      let token: OAuthAccessToken
      init(_ token: OAuthAccessToken) { self.token = token }
      func load() -> OAuthAccessToken? { token }
      func save(_ token: OAuthAccessToken) throws { throw Error.readOnly }
      func clear() { XCTFail("Do not discard the old grant on a failed write") }
    }
    let refreshes = OSAllocatedUnfairLock(initialState: 0)
    let endpoint = oauthServer { _ in
      refreshes.withLock { $0 += 1 }
      return (200, ["access_token": "new", "token_type": "Bearer"])
    }
    let authorizer = headlessAuthorizer(ReadOnlyStorage(expiredToken))
    let transport = HTTPClientTransport(
      endpoint: endpoint, configuration: MCPHTTPFixture.configuration,
      streaming: false, authorizer: authorizer)
    try await transport.connect()
    for _ in 0..<2 {
      do {
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#.utf8))
        XCTFail("Expected a storage error")
      } catch ReadOnlyStorage.Error.readOnly {}
    }
    await transport.disconnect()
    XCTAssertEqual(refreshes.withLock { $0 }, 2)
  }

  func testSuccessfulOAuthChallengeDoesNotReplayToolCalls() async throws {
    final class Authorizer: HTTPClientAuthorizer {
      let maxAuthorizationAttempts = 2
      func validateEndpointSecurity(for endpoint: URL) throws {}
      func authorizationHeader(for endpoint: URL) -> String? { nil }
      func prepareAuthorization(for endpoint: URL, session: URLSession) async throws {}
      func handleChallenge(
        statusCode: Int, headers: [String: String], endpoint: URL, operationKey: String?,
        session: URLSession
      ) async throws -> Bool {
        XCTAssertEqual(operationKey, CallTool.name)
        return true
      }
    }
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let endpoint = MCPHTTPFixture.install(for: self) { _, _ in
      calls.withLock { $0 += 1 }
      return (401, ["WWW-Authenticate": "Bearer"], Data())
    }
    let transport = HTTPClientTransport(
      endpoint: endpoint, configuration: MCPHTTPFixture.configuration,
      streaming: false, authorizer: Authorizer())
    try await transport.connect()
    do {
      try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call"}"#.utf8))
      XCTFail("Expected an explicit retry to be required")
    } catch {}
    await transport.disconnect()
    XCTAssertEqual(calls.withLock { $0 }, 1)
  }

  func testAuthenticationFailureDoesNotReplayToolCalls() async throws {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let server = MCPHTTPFixture.server(tools: [])
    let connection = try connection { request, message in
      guard message["method"] as? String == "tools/call" else { return server(request, message) }
      calls.withLock { $0 += 1 }
      return (
        401,
        [
          "WWW-Authenticate":
            "Bearer resource_metadata=\"https://mcp.test/.well-known/oauth-protected-resource\""
        ], Data()
      )
    }
    defer { connection.disconnect() }
    _ = try await connection.catalog()
    do {
      _ = try await connection.call(name: "write", arguments: [:])
      XCTFail("Expected 401")
    } catch {}
    XCTAssertEqual(calls.withLock { $0 }, 1)
  }

  func testHeaderVariableExpansion() throws {
    var server = MCPConfiguration.Server(url: URL(string: "https://mcp.test/mcp")!)
    server.headers = [
      "Authorization": "Bearer ${MCP_TOKEN}", "X-Literal": "$(not-a-command)",
      "X-Multiple": "${PREFIX}/${MCP_TOKEN}",
    ]
    let headers = try server.resolvedHeaders(variables: [
      "MCP_TOKEN": "fixture", "PREFIX": "${RAW}",
    ])
    XCTAssertEqual(headers["Authorization"], "Bearer fixture")
    XCTAssertEqual(headers["X-Literal"], "$(not-a-command)")
    XCTAssertEqual(headers["X-Multiple"], "${RAW}/fixture")
    XCTAssertThrowsError(try server.resolvedHeaders(variables: [:]))
  }

  func testMissingHeaderVariableFailsWithEmptyHeaders() throws {
    var server = MCPConfiguration.Server(url: URL(string: "https://mcp.test/mcp")!)
    server.headers = ["X-Path": "${PATH}"]
    XCTAssertThrowsError(
      try MCPConnection(
        server: server, identity: identity, tokenStorage: InMemoryTokenStorage(), headers: [:])
    ) { error in
      guard case MCPClientError.missingHeaderVariable("PATH") = error else {
        return XCTFail("Unexpected error: \(error)")
      }
    }
  }

  func testRepeatedPaginationCursorFails() async throws {
    let server = MCPHTTPFixture.server(tools: [])
    let connection = try connection { request, message in
      guard message["method"] as? String == "tools/list" else { return server(request, message) }
      return MCPHTTPFixture.reply(message, ["tools": [], "nextCursor": "same"])
    }
    defer { connection.disconnect() }
    do {
      _ = try await connection.catalog()
      XCTFail("Expected repeated cursor error")
    } catch MCPClientError.invalidPagination {}
  }

  func testDroppingConnectionReleasesSessionAfterEmptyHTTPResponses() async throws {
    // The ephemeral session owns this cache. Observe its lifetime without exposing SDK objects.
    final class SessionCache: URLCache, @unchecked Sendable {
      let released: XCTestExpectation

      init(released: XCTestExpectation) {
        self.released = released
        super.init(memoryCapacity: 0, diskCapacity: 0, diskPath: nil)
      }

      deinit { released.fulfill() }
    }

    for fails in [true, false] {
      let released = expectation(description: "URLSession released")
      do {
        let server = MCPHTTPFixture.server(tools: [])
        let url = MCPHTTPFixture.install(for: self) { request, message in
          if fails { return (500, [:], Data()) }
          return server(request, message)
        }
        let configuration = MCPHTTPFixture.configuration
        configuration.urlCache = SessionCache(released: released)
        let connection = try MCPConnection(
          server: .init(url: url), identity: identity, tokenStorage: InMemoryTokenStorage(),
          headers: [:],
          configuration: configuration)
        let catalog = try? await connection.catalog()
        XCTAssertEqual(catalog == nil, fails)
      }
      await fulfillment(of: [released], timeout: 2)
    }
  }

  func testDroppingConnectionReleasesPendingRequests() async throws {
    let accepted = expectation(description: "Server accepted initialization")
    let completed = expectation(description: "Catalog completed after release")
    var pending: MCPConnection? = try connection { _, message in
      if message["method"] as? String == "initialize" { accepted.fulfill() }
      return (202, [:], Data())
    }
    pending?.catalog { result in
      if case .success = result { XCTFail("Missing initialize result") }
      completed.fulfill()
    }
    await fulfillment(of: [accepted], timeout: 2)
    pending = nil
    await fulfillment(of: [completed], timeout: 2)
  }

  func testDisconnectBeforeUsePreventsStartup() async throws {
    let connection = try connection { _, _ in
      XCTFail("A disconnected client must not start an HTTP request")
      return (500, [:], Data())
    }
    connection.disconnect()
    do {
      _ = try await connection.catalog()
      XCTFail("Expected the catalog to be unavailable")
    } catch is CancellationError {}
    do {
      _ = try await connection.call(name: "write", arguments: [:])
      XCTFail("Expected the call to be rejected")
    } catch is CancellationError {}
  }

  func testDisconnectImmediatelyAfterCatalog() async throws {
    let completed = expectation(description: "All queued catalogs completed")
    completed.expectedFulfillmentCount = 20
    for _ in 0..<20 {
      let connection = try connection(MCPHTTPFixture.server(tools: []))
      connection.catalog { _ in completed.fulfill() }
      connection.disconnect()
      connection.disconnect()
      do {
        _ = try await connection.catalog()
        XCTFail("Disconnect must discard any cached catalog and prevent another connection")
      } catch is CancellationError {}
    }
    await fulfillment(of: [completed], timeout: 2)
  }

  func testDisconnectReleasesAcceptedRequestsWithoutResponses() async throws {
    let server = MCPHTTPFixture.server(tools: [])
    for method in ["initialize", "tools/list", "tools/call"] {
      let accepted = expectation(description: "Server received " + method)
      let completed = expectation(description: "Disconnect released " + method)
      let connection = try connection { request, message in
        guard message["method"] as? String == method else { return server(request, message) }
        accepted.fulfill()
        return (202, [:], Data())
      }
      if method == "tools/call" {
        _ = try await connection.catalog()
        connection.call(name: "write", arguments: [:]) { result in
          if case .success = result { XCTFail("Missing tool result") }
          completed.fulfill()
        }
      } else {
        connection.catalog { result in
          if case .success = result { XCTFail("Missing catalog response") }
          completed.fulfill()
        }
      }
      await fulfillment(of: [accepted], timeout: 2)
      connection.disconnect()
      await fulfillment(of: [completed], timeout: 2)
    }
  }
}

extension MCPConnection {
  fileprivate func catalog() async throws -> Catalog {
    try await withCheckedThrowingContinuation { continuation in
      catalog { continuation.resume(with: $0) }
    }
  }

  fileprivate func call(name: String, arguments: [String: Value]) async throws
    -> CallTool.Result
  {
    try await withCheckedThrowingContinuation { continuation in
      call(name: name, arguments: arguments) { continuation.resume(with: $0) }
    }
  }
}
