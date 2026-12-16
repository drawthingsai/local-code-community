import Foundation
import XCTest

@testable import RemoteAPI

final class RemoteOAuthTests: XCTestCase {
  override func tearDown() {
    MockURLProtocol.handler = nil
    super.tearDown()
  }

  /// A phone suspends the app during the browser's part of the sign-in, and the first request
  /// after that can fail on its connection. The code is still good, so the wait goes on.
  func testOpenAIDeviceAuthorizationAsksAgainAfterALostConnection() async throws {
    let payload = Data(#"{"https://api.openai.com/auth":{"chatgpt_account_id":"account"}}"#.utf8)
      .base64EncodedString().replacingOccurrences(of: "=", with: "")
    var requestedPaths = [String]()
    MockURLProtocol.handler = { request, urlProtocol in
      let path = request.url?.path ?? ""
      requestedPaths.append(path)
      if path == "/oauth/token" {
        urlProtocol.respond(
          status: 200,
          chunks: [
            Data(
              #"{"access_token":"header.\#(payload).signature","refresh_token":"refresh","expires_in":3600}"#
                .utf8)
          ])
      } else if requestedPaths.count == 1 {
        throw URLError(.networkConnectionLost)
      } else {
        urlProtocol.respond(
          status: 200,
          chunks: [Data(#"{"authorization_code":"code","code_verifier":"verifier"}"#.utf8)])
      }
    }
    let credential = try await RemoteOAuth.completeOpenAIDeviceAuthorization(
      OpenAIDeviceAuthorization(
        verificationURL: URL(string: "https://auth.openai.com/codex/device")!, userCode: "CODE",
        deviceAuthorizationID: "device", interval: 0.2),
      session: URLSession(configuration: mockSessionConfiguration()))
    XCTAssertEqual(credential.accountID, "account")
    XCTAssertEqual(
      requestedPaths,
      ["/api/accounts/deviceauth/token", "/api/accounts/deviceauth/token", "/oauth/token"])
  }

  /// Asking again waits out the server's interval, and twice that after a timeout.
  func testOpenAIDeviceAuthorizationBacksOffAfterATimeout() async {
    var requestTimes = [Date]()
    MockURLProtocol.handler = { _, urlProtocol in
      requestTimes.append(Date())
      if requestTimes.count == 1 { throw URLError(.timedOut) }
      urlProtocol.respond(status: 400, chunks: [Data(#"{"error":"expired_token"}"#.utf8)])
    }
    _ = try? await RemoteOAuth.completeOpenAIDeviceAuthorization(
      OpenAIDeviceAuthorization(
        verificationURL: URL(string: "https://auth.openai.com/codex/device")!, userCode: "CODE",
        deviceAuthorizationID: "device", interval: 0.6),
      session: URLSession(configuration: mockSessionConfiguration()))
    XCTAssertEqual(requestTimes.count, 2)
    guard requestTimes.count == 2 else { return }
    XCTAssertGreaterThanOrEqual(requestTimes[1].timeIntervalSince(requestTimes[0]), 1.2)
  }

  /// An answer that is not about the connection still ends the sign-in.
  func testOpenAIDeviceAuthorizationFailsOnARefusal() async {
    MockURLProtocol.handler = { _, urlProtocol in
      urlProtocol.respond(status: 400, chunks: [Data(#"{"error":"expired_token"}"#.utf8)])
    }
    do {
      _ = try await RemoteOAuth.completeOpenAIDeviceAuthorization(
        OpenAIDeviceAuthorization(
          verificationURL: URL(string: "https://auth.openai.com/codex/device")!, userCode: "CODE",
          deviceAuthorizationID: "device", interval: 1),
        session: URLSession(configuration: mockSessionConfiguration()))
      XCTFail("A refused code should end the sign-in.")
    } catch {
      XCTAssertEqual(error as? RemoteOAuthError, .requestFailed(400, "expired_token"))
    }
  }

  /// Where Claude's redirect cannot reach the app, its page shows the code, and the exchange names
  /// that page as the sign-in did.
  func testAnthropicAuthorizationShowsCodeToPaste() async throws {
    let loopback = try RemoteOAuth.anthropicAuthorization(showsCode: false)
    XCTAssertEqual(loopback.callbackURL.absoluteString, "http://localhost:53692/callback")
    let authorization = try RemoteOAuth.anthropicAuthorization(showsCode: true)
    let codePage = "https://platform.claude.com/oauth/code/callback"
    XCTAssertEqual(authorization.callbackURL.absoluteString, codePage)
    XCTAssertEqual(
      URLComponents(url: authorization.url, resolvingAgainstBaseURL: false)?.queryItems?.first {
        $0.name == "redirect_uri"
      }?.value, codePage)
    var body: [String: String]?
    MockURLProtocol.handler = { request, urlProtocol in
      body = requestBody(request).flatMap {
        try? JSONSerialization.jsonObject(with: $0) as? [String: String]
      }
      urlProtocol.respond(
        status: 200,
        chunks: [
          Data(#"{"access_token":"access","refresh_token":"refresh","expires_in":3600}"#.utf8)
        ])
    }
    // The page shows the code and the state as one string to paste.
    let credential = try await RemoteOAuth.exchangeAnthropicCode(
      " pasted#\(authorization.state)\n", authorization: authorization,
      session: URLSession(configuration: mockSessionConfiguration()))
    XCTAssertEqual(credential.accessToken, "access")
    XCTAssertEqual(body?["code"], "pasted")
    XCTAssertEqual(body?["state"], authorization.state)
    XCTAssertEqual(body?["redirect_uri"], codePage)
    XCTAssertEqual(body?["code_verifier"], authorization.verifier)
  }
}
