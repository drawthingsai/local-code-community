import Foundation
import XCTest
import os

/// Each in-process MCP server has its own host, including across concurrent tests.
final class MCPHTTPFixture: URLProtocol, @unchecked Sendable {
  typealias Handler = (URLRequest, [String: Any]) -> (Int, [String: String], Data)

  private static let handlers = OSAllocatedUnfairLock(uncheckedState: [String: Handler]())

  static var configuration: URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [MCPHTTPFixture.self]
    return configuration
  }

  static func install(for test: XCTestCase, handler: @escaping Handler) -> URL {
    let host = UUID().uuidString.lowercased() + ".mcp.test"
    handlers.withLockUnchecked { $0[host] = handler }
    test.addTeardownBlock {
      handlers.withLockUnchecked { $0[host] = nil }
    }
    return URL(string: "https://" + host + "/mcp")!
  }

  /// A server with the given tools. `call` receives tools/call params and returns its result.
  static func server(
    tools: [[String: Any]], instructions: String? = nil,
    call: @escaping ([String: Any]) -> [String: Any] = { _ in ["content": []] }
  ) -> Handler {
    { request, message in
      guard request.httpMethod == "POST" else { return (405, [:], Data()) }
      switch message["method"] as? String {
      case "initialize":
        var result: [String: Any] = [
          "protocolVersion": "2025-11-25", "serverInfo": ["name": "fixture", "version": "1"],
          "capabilities": ["tools": [:]],
        ]
        result["instructions"] = instructions
        return reply(message, result)
      case "tools/list":
        return reply(message, ["tools": tools])
      case "tools/call":
        return reply(message, call(message["params"] as? [String: Any] ?? [:]))
      default:
        return (202, [:], Data())
      }
    }
  }

  static func reply(_ request: [String: Any], _ result: [String: Any], sse: Bool = false) -> (
    Int, [String: String], Data
  ) {
    let data = try! JSONSerialization.data(withJSONObject: [
      "jsonrpc": "2.0", "id": request["id"]!, "result": result,
    ])
    return (
      200,
      [
        "Content-Type": sse ? "text/event-stream" : "application/json",
        "Mcp-Session-Id": "fixture-session",
      ],
      sse ? Data("event: message\ndata: \(String(decoding: data, as: UTF8.self))\n\n".utf8) : data
    )
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    var data = request.httpBody ?? Data()
    if let stream = request.httpBodyStream {
      stream.open()
      defer { stream.close() }
      var buffer = [UInt8](repeating: 0, count: 4096)
      while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        data.append(contentsOf: buffer.prefix(count))
      }
    }
    let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    let handler = Self.handlers.withLockUnchecked { $0[request.url?.host ?? ""] }
    var decodedRequest = request
    decodedRequest.httpBody = data
    let response = handler?(decodedRequest, message) ?? (500, [:], Data())
    client?.urlProtocol(
      self,
      didReceive: HTTPURLResponse(
        url: request.url!, statusCode: response.0, httpVersion: "HTTP/1.1", headerFields: response.1
      )!, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: response.2)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
