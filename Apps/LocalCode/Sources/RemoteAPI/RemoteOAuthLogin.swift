import Dispatch
import Localization
import RemoteAPI
import SafariServices
import UIKit

private var shouldOpenOAuthInSystemBrowser: Bool {
  #if targetEnvironment(macCatalyst)
    return true
  #else
    return ProcessInfo.processInfo.isiOSAppOnMac
  #endif
}

/// OpenAI's device sign-in: a one-time code for the sign-in sheet to show, then the browser to
/// enter it in.
final class OpenAIOAuthLogin: NSObject, SFSafariViewControllerDelegate {
  private let viewController: UIViewController
  private var browser: SFSafariViewController?
  private var task: Task<Void, Never>?
  private var completion: ((Result<RemoteOAuthCredential, Error>?) -> Void)?

  init(viewController: UIViewController) {
    self.viewController = viewController
  }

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

  func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
    guard completion != nil else { return }
    browser = nil
    controller.dismiss(animated: true) {
      self.finish(nil)
    }
  }

  /// Opens the browser for the code and waits for the sign-in. The result is nil when the browser
  /// is closed first.
  func presentBrowser(
    _ authorization: OpenAIDeviceAuthorization,
    completion: @escaping (Result<RemoteOAuthCredential, Error>?) -> Void
  ) {
    guard self.completion == nil, browser == nil else { return }
    self.completion = completion
    if shouldOpenOAuthInSystemBrowser {
      UIApplication.shared.open(authorization.verificationURL) { [weak self] opened in
        guard !opened else { return }
        self?.finish(
          .failure(
            RemoteOAuthError.authorizationFailed(
              LocalizedString.forKey("could_not_open_browser"))))
      }
    } else {
      let browser = SFSafariViewController(url: authorization.verificationURL)
      browser.delegate = self
      self.browser = browser
      viewController.present(browser, animated: true)
    }
    task = Task { @MainActor [weak self] in
      do {
        let credential = try await RemoteOAuth.completeOpenAIDeviceAuthorization(authorization)
        try Task.checkCancellation()
        self?.finish(.success(credential))
      } catch is CancellationError {
        self?.finish(nil)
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

  private func finish(_ result: Result<RemoteOAuthCredential, Error>?) {
    guard let completion else { return }
    self.completion = nil
    task?.cancel()
    task = nil
    if let browser {
      self.browser = nil
      browser.dismiss(animated: true) {
        completion(result)
      }
    } else {
      completion(result)
    }
  }
}

/// Anthropic's sign-in in the browser. Its redirect comes back here on its own; when it cannot,
/// the sign-in sheet takes the code the page shows.
final class AnthropicOAuthLogin: NSObject, SFSafariViewControllerDelegate {
  private let viewController: UIViewController
  private let authorization: RemoteOAuthAuthorization
  private let server: RemoteOAuthLoopbackServer
  private var browser: SFSafariViewController?
  private var exchangeTask: Task<Void, Never>?
  private var completion: ((Result<RemoteOAuthCredential, Error>?) -> Void)?
  private var isExchanging = false

  init(viewController: UIViewController) throws {
    let authorization = try RemoteOAuth.anthropicAuthorization()
    self.viewController = viewController
    self.authorization = authorization
    server = try RemoteOAuthLoopbackServer(
      callbackURL: authorization.callbackURL, expectedState: authorization.state)
    super.init()
  }

  func start(completion: @escaping (Result<RemoteOAuthCredential, Error>?) -> Void) {
    self.completion = completion
    server.start(
      ready: { [weak self] result in
        DispatchQueue.main.async {
          switch result {
          case .success:
            self?.presentBrowser()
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

  func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
    guard completion != nil else { return }
    browser = nil
    guard !isExchanging else { return }
    server.cancel()
    controller.dismiss(animated: true)
  }

  private func presentBrowser() {
    guard completion != nil, browser == nil else { return }
    if shouldOpenOAuthInSystemBrowser {
      UIApplication.shared.open(authorization.url) { [weak self] opened in
        guard !opened else { return }
        self?.finish(
          .failure(
            RemoteOAuthError.authorizationFailed(
              LocalizedString.forKey("could_not_open_browser"))))
      }
    } else {
      let browser = SFSafariViewController(url: authorization.url)
      browser.delegate = self
      self.browser = browser
      viewController.present(browser, animated: true)
    }
  }

  /// Takes the redirect, or the code or redirect URL pasted from the browser.
  func exchange(_ input: String) {
    guard completion != nil, !isExchanging else { return }
    isExchanging = true
    server.cancel()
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

  private func finish(_ result: Result<RemoteOAuthCredential, Error>?) {
    guard let completion else { return }
    self.completion = nil
    server.cancel()
    exchangeTask?.cancel()
    if let browser {
      self.browser = nil
      browser.dismiss(animated: true) {
        completion(result)
      }
    } else {
      completion(result)
    }
  }

  /// Stops without a result.
  func cancel() {
    completion = nil
    server.cancel()
    exchangeTask?.cancel()
  }
}
