import Dispatch
import Localization
import RemoteAPI
import UIKit

/// A Mac keeps the app running behind the browser, so a redirect to this device reaches it. A
/// phone or an iPad suspends the app there.
private var staysRunningBehindBrowser: Bool {
  #if targetEnvironment(macCatalyst)
    return true
  #else
    return ProcessInfo.processInfo.isiOSAppOnMac
  #endif
}

/// OpenAI's device sign-in: a one-time code for the sign-in sheet to show, then the browser to
/// enter it in.
final class OpenAIOAuthLogin {
  private var task: Task<Void, Never>?
  private var completion: ((Result<RemoteOAuthCredential, Error>) -> Void)?

  func requestAuthorization(
    completion: @escaping (Result<OpenAIDeviceAuthorization, Error>) -> Void
  ) {
    task = Task { @MainActor [weak self] in
      let result: Result<OpenAIDeviceAuthorization, Error>
      do {
        result = .success(try await RemoteOAuth.requestOpenAIDeviceAuthorization())
      } catch {
        result = .failure(error)
      }
      guard let self, !Task.isCancelled else { return }
      self.task = nil
      completion(result)
    }
  }

  /// Opens the browser for the code and waits for the sign-in. The browser is its own app, so the
  /// sign-in sheet and its code are there to come back to, as from an authenticator: a browser
  /// inside this app covers the code, and has none of the browser's own sign-ins.
  func openBrowser(
    _ authorization: OpenAIDeviceAuthorization,
    completion: @escaping (Result<RemoteOAuthCredential, Error>) -> Void
  ) {
    guard self.completion == nil else { return }
    self.completion = completion
    UIApplication.shared.open(authorization.verificationURL) { [weak self] opened in
      guard !opened else { return }
      self?.finish(
        .failure(
          RemoteOAuthError.authorizationFailed(
            LocalizedString.forKey("could_not_open_browser"))))
    }
    task = Task { @MainActor [weak self] in
      do {
        let credential = try await RemoteOAuth.completeOpenAIDeviceAuthorization(authorization)
        try Task.checkCancellation()
        self?.finish(.success(credential))
      } catch is CancellationError {
      } catch {
        self?.finish(.failure(error))
      }
    }
  }

  /// Stops without a result.
  func cancel() {
    completion = nil
    task?.cancel()
    task = nil
  }

  private func finish(_ result: Result<RemoteOAuthCredential, Error>) {
    guard let completion else { return }
    self.completion = nil
    task?.cancel()
    task = nil
    completion(result)
  }
}

/// Anthropic's sign-in in the browser. On a Mac its redirect comes back here on its own. A phone
/// or an iPad suspends the app behind the browser, so there Claude's page shows a code instead,
/// which the sign-in sheet takes.
final class AnthropicOAuthLogin {
  private let authorization: RemoteOAuthAuthorization
  /// Takes the redirect. Nil where Claude's page shows a code instead.
  private let server: RemoteOAuthLoopbackServer?
  private var exchangeTask: Task<Void, Never>?
  private var completion: ((Result<RemoteOAuthCredential, Error>) -> Void)?
  private var isExchanging = false

  init() throws {
    let authorization = try RemoteOAuth.anthropicAuthorization(
      showsCode: !staysRunningBehindBrowser)
    self.authorization = authorization
    server =
      try staysRunningBehindBrowser
      ? RemoteOAuthLoopbackServer(
        callbackURL: authorization.callbackURL, expectedState: authorization.state) : nil
  }

  func start(completion: @escaping (Result<RemoteOAuthCredential, Error>) -> Void) {
    self.completion = completion
    guard let server else {
      openBrowser()
      return
    }
    server.start(
      ready: { [weak self] result in
        DispatchQueue.main.async {
          switch result {
          case .success:
            self?.openBrowser()
          case .failure(let error):
            self?.finish(.failure(error))
          }
        }
      },
      callback: { [weak self] result in
        DispatchQueue.main.async {
          guard let self else { return }
          switch result {
          case .success(let input):
            self.exchange(input)
          case .failure(let error):
            self.finish(.failure(error))
          }
        }
      })
  }

  private func openBrowser() {
    guard completion != nil else { return }
    UIApplication.shared.open(authorization.url) { [weak self] opened in
      guard !opened else { return }
      self?.finish(
        .failure(
          RemoteOAuthError.authorizationFailed(
            LocalizedString.forKey("could_not_open_browser"))))
    }
  }

  /// Takes the redirect, or the code or redirect URL pasted from the browser.
  func exchange(_ input: String) {
    guard completion != nil, !isExchanging else { return }
    isExchanging = true
    server?.cancel()
    exchangeTask = Task { @MainActor in
      do {
        let credential = try await RemoteOAuth.exchangeAnthropicCode(
          input, authorization: authorization)
        try Task.checkCancellation()
        finish(.success(credential))
      } catch is CancellationError {
      } catch {
        finish(.failure(error))
      }
    }
  }

  private func finish(_ result: Result<RemoteOAuthCredential, Error>) {
    guard let completion else { return }
    self.completion = nil
    server?.cancel()
    exchangeTask?.cancel()
    completion(result)
  }

  /// Stops without a result.
  func cancel() {
    completion = nil
    server?.cancel()
    exchangeTask?.cancel()
  }
}
