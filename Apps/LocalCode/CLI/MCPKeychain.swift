import Foundation
import MCP
import MCPClient
import Security

/// Each named server has its own credentials, even when the endpoint and OAuth client match.
final class MCPKeychain: TokenStorage {
  private enum KeychainError: LocalizedError {
    case failed(String, OSStatus)
    case invalidData

    var errorDescription: String? {
      switch self {
      case .failed(let operation, let status):
        return "MCP Keychain \(operation) failed (OSStatus \(status))."
      case .invalidData:
        return "The MCP credential in Keychain is unreadable."
      }
    }
  }

  #if os(macOS)
    // Embedded shell commands can change HOME before the first MCP call.
    private static let defaultKeychain: Result<SecKeychain, Error> = Result {
      var keychain: SecKeychain?
      let status = SecKeychainCopyDefault(&keychain)
      guard status == errSecSuccess, let keychain else {
        throw KeychainError.failed("lookup", status)
      }
      return keychain
    }
  #endif

  static func prepareForEmbeddedCommands() {
    #if os(macOS)
      _ = defaultKeychain
    #endif
  }

  private let service: String
  private let account: String
  private let allowCredentialRepair: Bool

  init(serverName: String, server: MCPConfiguration.Server, allowCredentialRepair: Bool = false) {
    service = "com.liuliu.local-code.mcp.\(serverName)"
    account = server.url.absoluteString + "\n" + (server.oauth?.clientId ?? "")
    self.allowCredentialRepair = allowCredentialRepair
  }

  private func query() throws -> [String: Any] {
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    #if os(macOS)
      query[kSecMatchSearchList as String] = [try Self.defaultKeychain.get()]
    #endif
    return query
  }

  func load() throws -> OAuthAccessToken? {
    var query = try query()
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess else { throw KeychainError.failed("read", status) }
    guard let data = item as? Data,
      let token = try? JSONDecoder().decode(OAuthAccessToken.self, from: data)
    else {
      // Only an interactive sign-in can replace a malformed record. Keep it until save succeeds.
      if allowCredentialRepair { return nil }
      throw KeychainError.invalidData
    }
    return token
  }

  func save(_ token: OAuthAccessToken) throws {
    let data = try JSONEncoder().encode(token)
    let query = try query()
    let update: [String: Any] = [
      kSecValueData as String: data,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
    if status == errSecSuccess { return }
    guard status == errSecItemNotFound else { throw KeychainError.failed("update", status) }
    var item = query
    #if os(macOS)
      item.removeValue(forKey: kSecMatchSearchList as String)
      item[kSecUseKeychain as String] = try Self.defaultKeychain.get()
    #endif
    for (key, value) in update { item[key] = value }
    let addStatus = SecItemAdd(item as CFDictionary, nil)
    if addStatus == errSecDuplicateItem {
      let retry = SecItemUpdate(query as CFDictionary, update as CFDictionary)
      guard retry == errSecSuccess else { throw KeychainError.failed("update", retry) }
      return
    }
    guard addStatus == errSecSuccess else { throw KeychainError.failed("insert", addStatus) }
  }

  func clear() throws {
    let status = SecItemDelete(try query() as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw KeychainError.failed("delete", status)
    }
  }
}
