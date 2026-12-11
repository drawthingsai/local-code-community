import Localization
import RemoteAPI
import SQLiteDflat
import UIKit

protocol RemoteProviderConfigurationWorkflowDelegate: AnyObject {
  /// The sheet is gone by now.
  func remoteProviderConfigurationWorkflow(
    _ workflow: RemoteProviderConfigurationWorkflow,
    didChange change: RemoteProviderConfigurationChange)
  func didDismiss(workflow: RemoteProviderConfigurationWorkflow)
}

/// Signs in to OpenAI or Anthropic, or saves an API key for Anthropic or OpenRouter, from a sheet.
/// Cloud Compute signs in with the app's account, and the Chat Completions API has its own form.
final class RemoteProviderConfigurationWorkflow: Workflow {
  var viewControllable: UIViewController { viewController }

  let provider: RemoteProvider
  private let workspace: SQLiteWorkspace
  /// Onboarding picks the model on its next step, so there a model is not needed to save.
  private let modelIsOptional: Bool
  private let viewController: RemoteProviderConfigurationViewController
  private var openAILogin: OpenAIOAuthLogin?
  /// The code OpenAI's sign-in page asks for.
  private var deviceAuthorization: OpenAIDeviceAuthorization?
  private var anthropicLogin: AnthropicOAuthLogin?
  /// What was saved or removed, until the delegate is told as the sheet goes.
  private var change: RemoteProviderConfigurationChange?

  final class ObjCResponder: NSObject {
    weak var workflow: RemoteProviderConfigurationWorkflow?
  }

  private let objCResponder = ObjCResponder()
  weak var delegate: RemoteProviderConfigurationWorkflowDelegate?

  init(provider: RemoteProvider, workspace: SQLiteWorkspace, modelIsOptional: Bool) {
    self.provider = provider
    self.workspace = workspace
    self.modelIsOptional = modelIsOptional
    let authenticationKind = provider.account(in: workspace)?.authorization.kind
    let state: RemoteProviderConfigurationViewController.State
    switch provider {
    case .openAI:
      state = .deviceCode(nil)
    case .anthropic:
      // The tab opens on how the account is connected now.
      state = authenticationKind == .apiKey ? .apiKey : .account
    case .localCode, .openRouter, .openAICompatible:
      state = .apiKey
    }
    // Anthropic lists its models once connected, so only onboarding's sheet names one for it.
    let showsModelField = modelIsOptional || provider != .anthropic
    viewController = RemoteProviderConfigurationViewController(
      provider: provider, state: state, model: provider.model(in: workspace) ?? "",
      modelPlaceholder: showsModelField
        ? LocalizedString.forKey(modelIsOptional ? "model_optional" : "model") : nil,
      removeTitle: authenticationKind.map {
        LocalizedString.forKey($0 == .oauth ? "sign_out" : "remove_api_key")
      })
    viewController.modalPresentationStyle = .formSheet
    if let sheetPresentationController = viewController.sheetPresentationController {
      // A phone's sheet comes up as tall as its content. An iPad's or a Mac's is centered at its
      // preferred size, and has no detents.
      sheetPresentationController.detents = [
        .custom { [weak viewController] _ in viewController?.preferredContentSize.height }
      ]
    }
    viewController.delegate = self
    objCResponder.workflow = self
    if provider == .openAI {
      let openAILogin = OpenAIOAuthLogin(viewController: viewController)
      self.openAILogin = openAILogin
      openAILogin.requestAuthorization { [weak self] result in
        guard let self else { return }
        switch result {
        case .success(let authorization):
          UIPasteboard.general.string = authorization.userCode
          deviceAuthorization = authorization
          viewController.state = .deviceCode(authorization.userCode)
        case .failure(let error):
          fail(error)
        }
      }
    }
  }

  deinit {
    // An owner that goes with the sheet still up, as one whose window closes does, dismisses
    // nothing, so the sign-ins stop here: OpenAI's waits on its code for minutes otherwise.
    cancelSignIns()
  }

  /// A sign-in cancelled takes no answer that comes later.
  private func cancelSignIns() {
    openAILogin?.cancel()
    anthropicLogin?.cancel()
  }

  func didPresentRemoteProviderConfigurationView() {
    viewController.presentationController?.delegate = objCResponder
  }

  /// The way out for everything but a swipe down. A sign-in is given up as the sheet starts to
  /// leave, so one that answers on the way out is not saved.
  private func dismissView(completion: (() -> Void)?) {
    cancelSignIns()
    viewController.dismiss(animated: true) { [weak self] in
      completion?()
      self?.didDismissView()
    }
  }

  /// Every way out ends here, a swipe down too, so what was saved is told from here: once,
  /// whichever of the sheet's callbacks comes first.
  private func didDismissView() {
    cancelSignIns()
    if let change {
      self.change = nil
      delegate?.remoteProviderConfigurationWorkflow(self, didChange: change)
    }
    delegate?.didDismiss(workflow: self)
  }

  /// A sign-in that failed leaves with the sheet, and says why on what the sheet covered.
  private func fail(_ error: Error) {
    let presentingViewController = viewController.presentingViewController
    dismissView {
      guard let presentingViewController else { return }
      RemoteProviderConfiguration.presentError(
        on: presentingViewController, message: error.localizedDescription)
    }
  }

  private func finish(_ change: RemoteProviderConfigurationChange) {
    self.change = change
    dismissView(completion: nil)
  }

  /// A credential was just saved, so the provider lists its models again.
  private func didSave() {
    workspace.dictionary[provider.appConfiguration.modelsDictionaryKey, [String].self] = nil
    finish(.saved)
  }

  private func save(_ result: Result<RemoteOAuthCredential, Error>?) {
    switch result {
    case .success(let credential):
      guard let accountEndpoint = try? RemoteProviderAccountEndpoint(provider: provider) else {
        return
      }
      // Onboarding picks the model next, so a first Claude sign-in there starts with none.
      let clearsModel =
        provider == .anthropic && modelIsOptional && provider.account(in: workspace) == nil
      do {
        try RemoteCredentialStore.upsertOAuth(
          credential, account: accountEndpoint.baseURL.absoluteString, provider: provider)
      } catch {
        fail(error)
        return
      }
      if clearsModel {
        workspace.dictionary[provider.modelDictionaryKey, String.self] = nil
      }
      didSave()
    case .failure(let error):
      fail(error)
    case nil:
      // The browser was closed before the sign-in finished; the code still works.
      guard let deviceAuthorization else { return }
      viewController.state = .deviceCode(deviceAuthorization.userCode)
    }
  }
}

extension RemoteProviderConfigurationWorkflow.ObjCResponder:
  UIAdaptivePresentationControllerDelegate
{
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    workflow?.didDismissView()
  }
}

extension RemoteProviderConfigurationWorkflow: RemoteProviderConfigurationViewControllerDelegate {
  func didTapClose() {
    dismissView(completion: nil)
  }

  func didTapSignIn() {
    if let deviceAuthorization {
      viewController.state = .waiting
      openAILogin?.presentBrowser(deviceAuthorization) { [weak self] result in
        self?.save(result)
      }
      return
    }
    guard provider == .anthropic else { return }
    do {
      let anthropicLogin = try AnthropicOAuthLogin(viewController: viewController)
      self.anthropicLogin = anthropicLogin
      viewController.state = .authorizationCode
      anthropicLogin.start { [weak self] result in
        self?.save(result)
      }
    } catch {
      fail(error)
    }
  }

  func didTapContinue(authorizationCode: String) {
    guard !authorizationCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return
    }
    anthropicLogin?.exchange(authorizationCode)
  }

  func didTapSave(model: String, apiKey: String) {
    let configuration = provider.appConfiguration
    guard let accountEndpoint = try? RemoteProviderAccountEndpoint(provider: provider) else {
      return
    }
    let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
    let showsModelField = modelIsOptional || provider != .anthropic
    var endpoint: RemoteProviderEndpoint?
    if showsModelField, !modelIsOptional || !model.isEmpty {
      endpoint = try? RemoteProviderEndpoint(
        provider: provider, baseURL: accountEndpoint.baseURL, model: model)
      guard endpoint != nil else {
        viewController.modelError = LocalizedString.forKey(configuration.invalidKey)
        return
      }
    }
    // As for a first sign-in from onboarding: with no model named, it starts with none.
    let clearsModel = modelIsOptional && provider.account(in: workspace) == nil
    do {
      let update = try RemoteCredentialUpdate.resolve(
        key: apiKey, provider: provider,
        // A Claude account's sign-in is not a saved key, so with only that a blank field asks for
        // a key.
        existing: RemoteCredentialStore.readCredential(
          account: accountEndpoint.baseURL.absoluteString, provider: provider
        ).flatMap { $0.kind == .oauth ? nil : $0 })
      switch update {
      case .apiKey(let key):
        try RemoteCredentialStore.upsertAPIKey(
          key, account: accountEndpoint.baseURL.absoluteString, provider: provider)
      case .unchanged:
        break
      case .keyRequired, .unauthenticated:
        viewController.apiKeyError = LocalizedString.forKey(configuration.keyRequiredKey)
        return
      }
    } catch {
      RemoteProviderConfiguration.presentError(
        on: viewController, message: error.localizedDescription)
      return
    }
    if let endpoint {
      workspace.dictionary[provider.modelDictionaryKey, String.self] = endpoint.model
    } else if clearsModel {
      workspace.dictionary[provider.modelDictionaryKey, String.self] = nil
    }
    didSave()
  }

  func didTapRemove() {
    guard let account = provider.account(in: workspace) else { return }
    do {
      try RemoteCredentialStore.delete(
        account: account.endpoint.baseURL.absoluteString, provider: provider)
    } catch {
      RemoteProviderConfiguration.presentError(
        on: viewController, message: error.localizedDescription)
      return
    }
    finish(.removed)
  }

  func didSelect(method: RemoteProviderConfigurationViewController.Method) {
    // A sign-in under way ends with its tab.
    anthropicLogin?.cancel()
    anthropicLogin = nil
    viewController.state = method == .apiKey ? .apiKey : .account
  }
}
