import Foundation
import MCP

public struct MCPConfiguration: Decodable, Sendable {
  public struct Server: Decodable, Sendable {
    public struct OAuth: Decodable, Sendable {
      public var clientId: String?
      public var redirectUri: URL?
      public var scope: String?

      public init(clientId: String?, redirectUri: URL?, scope: String?) {
        self.clientId = clientId
        self.redirectUri = redirectUri
        self.scope = scope
      }
    }

    public var url: URL
    public var headers: [String: String]?
    public var oauth: OAuth?
    public var description: String?
    public var enabled: Bool?
    public var disabledTools: [String]?

    public init(url: URL) {
      self.url = url
    }

    func validate(name: String? = nil) throws {
      guard name?.isEmpty != true, let host = url.host, !host.isEmpty,
        let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
      else { throw MCPClientError.invalidServer(name) }
      if let oauth {
        if headers?.keys.contains(where: {
          $0.caseInsensitiveCompare("Authorization") == .orderedSame
        }) == true {
          throw MCPClientError.conflictingAuthorization
        }
        let validator = OAuthURLValidator()
        try validator.validateHTTPSOrLoopback(url, context: "MCP endpoint")
        if let redirect = oauth.redirectUri {
          try validator.validateHTTPSOrLoopback(redirect, context: "OAuth redirect URI")
        }
      }
    }

    public func resolvedHeaders(variables: [String: String]) throws -> [String: String] {
      let pattern = #/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/#
      return try (headers ?? [:]).mapValues { value in
        try value.replacing(pattern) { match in
          let variable = String(match.1)
          guard let replacement = variables[variable] else {
            throw MCPClientError.missingHeaderVariable(variable)
          }
          return replacement
        }
      }
    }
  }

  public var mcpServers: [String: Server]

  public init(mcpServers: [String: Server]) { self.mcpServers = mcpServers }

  public init(data: Data) throws {
    self = try JSONDecoder().decode(Self.self, from: data)
    for (name, server) in mcpServers {
      try server.validate(name: name)
    }
  }
}

public enum MCPClientError: LocalizedError {
  case invalidServer(String?)
  case missingHeaderVariable(String)
  case conflictingAuthorization
  case signInRequired
  case invalidPagination

  public var errorDescription: String? {
    switch self {
    case .invalidServer(let name):
      if let name, !name.isEmpty { return "Invalid MCP HTTP server: \(name)" }
      return "An MCP server requires an HTTP or HTTPS URL with a host."
    case .missingHeaderVariable(let name): return "Missing MCP header variable: \(name)"
    case .conflictingAuthorization:
      return "An MCP server cannot use both OAuth and an Authorization header."
    case .signInRequired: return "MCP sign-in required."
    case .invalidPagination: return "MCP server repeated a tools/list cursor."
    }
  }
}
