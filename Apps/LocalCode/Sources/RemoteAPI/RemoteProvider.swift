import Localization
import RemoteAPI
import SQLiteDflat
import UIKit

private let compatibleContextWindowKey = "openai_compatible_context_window_tokens"
private let compatibleMaximumOutputKey = "openai_compatible_maximum_output_tokens"

/// China mainland requires a permit for a generative AI service, so on its storefront the app
/// leaves out the providers and Cloud Compute models that have none. AccountWorkflow saves the
/// storefront StoreKit names; until it names one, nothing is left out.
private func isChinaMainlandStorefront(in workspace: SQLiteWorkspace) -> Bool {
  workspace.dictionary["app_store_storefront", String.self] == "CHN"
}

struct RemoteProviderAppConfiguration {
  var title: String
  var modelDictionaryKey: String
  var modelsDictionaryKey: String
  var baseURLDictionaryKey: String?
  var detailKey: String
  var invalidKey: String
  var keyRequiredKey: String
}

extension RemoteProvider {
  var modelDictionaryKey: String { appConfiguration.modelDictionaryKey }

  var title: String {
    appConfiguration.title
  }

  var icon: UIImage {
    switch self {
    case .localCode:
      return #imageLiteral(resourceName: "draw-things-app-icon").withRenderingMode(.alwaysOriginal)
    case .openAI:
      return #imageLiteral(resourceName: "openai-20")
    case .anthropic:
      return #imageLiteral(resourceName: "anthropic-20")
    case .openRouter:
      return #imageLiteral(resourceName: "openrouter-20")
    case .openAICompatible:
      return #imageLiteral(resourceName: "cloud-compute-24").withRenderingMode(.alwaysTemplate)
    }
  }

  func modelImage(for model: String?) -> UIImage {
    guard self == .localCode, let model else { return icon }
    // Cloud Compute IDs use the router's vendor/model format, including for saved threads.
    switch model.split(separator: "/", maxSplits: 1).first {
    case "z-ai":
      return #imageLiteral(resourceName: "zai-20").withRenderingMode(.alwaysTemplate)
    case "deepseek":
      return #imageLiteral(resourceName: "deepseek-20")
    case "moonshotai":
      return #imageLiteral(resourceName: "kimi-20")
    case "qwen":
      return #imageLiteral(resourceName: "qwen-20")
    case "xiaomi":
      return #imageLiteral(resourceName: "mimo-20")
    case "openai":
      return RemoteProvider.openAI.icon
    case "anthropic":
      return #imageLiteral(resourceName: "claude-20")
    case "x-ai":
      return #imageLiteral(resourceName: "grok-20")
    case "meta":
      return #imageLiteral(resourceName: "meta-20")
    case "google":
      return model.hasPrefix("google/gemma-")
        ? #imageLiteral(resourceName: "gemma-20") : #imageLiteral(resourceName: "gemini-20")
    default:
      return icon
    }
  }

  var configurationDetail: String {
    LocalizedString.forKey(appConfiguration.detailKey)
  }

  var appConfiguration: RemoteProviderAppConfiguration {
    switch self {
    case .localCode:
      return RemoteProviderAppConfiguration(
        title: LocalizedString.forKey("cloud_compute"),
        modelDictionaryKey: "localcode_model", modelsDictionaryKey: "localcode_models",
        baseURLDictionaryKey: nil,
        detailKey: "cloud_compute_configuration_detail",
        invalidKey: "remote_api_invalid_configuration",
        keyRequiredKey: "remote_api_key_required")
    case .openRouter:
      return RemoteProviderAppConfiguration(
        title: "OpenRouter",
        modelDictionaryKey: "openrouter_model", modelsDictionaryKey: "openrouter_models",
        baseURLDictionaryKey: nil,
        detailKey: "openrouter_api_configuration_detail",
        invalidKey: "openrouter_api_invalid_configuration",
        keyRequiredKey: "openrouter_api_key_required")
    case .openAICompatible:
      return RemoteProviderAppConfiguration(
        title: LocalizedString.forKey("compatible_api"),
        modelDictionaryKey: "openai_compatible_model",
        modelsDictionaryKey: "openai_compatible_models",
        baseURLDictionaryKey: "openai_compatible_base_url",
        detailKey: "compatible_api_configuration_detail",
        invalidKey: "remote_api_invalid_configuration",
        keyRequiredKey: "remote_api_key_required")
    case .openAI:
      return RemoteProviderAppConfiguration(
        title: "OpenAI",
        modelDictionaryKey: "openai_model", modelsDictionaryKey: "openai_models",
        baseURLDictionaryKey: nil,
        detailKey: "openai_sign_in_configuration_detail",
        invalidKey: "remote_api_invalid_configuration",
        keyRequiredKey: "remote_api_key_required")
    case .anthropic:
      return RemoteProviderAppConfiguration(
        title: "Anthropic",
        modelDictionaryKey: "anthropic_model", modelsDictionaryKey: "anthropic_models",
        baseURLDictionaryKey: nil,
        detailKey: "claude_api_configuration_detail",
        invalidKey: "claude_api_invalid_configuration",
        keyRequiredKey: "claude_api_key_required")
    }
  }

  /// Whether the app offers the provider on its App Store storefront. One it does not offer is
  /// left out of every list, and its saved account is passed over, not removed.
  func isOffered(in workspace: SQLiteWorkspace) -> Bool {
    switch self {
    case .openAI, .anthropic:
      return !isChinaMainlandStorefront(in: workspace)
    case .localCode, .openRouter, .openAICompatible:
      return true
    }
  }

  /// Whether the provider offers the model on the app's storefront. In China mainland Cloud
  /// Compute offers only the models it lists there, even to a thread saved with another.
  func isModelOffered(_ model: String, in workspace: SQLiteWorkspace) -> Bool {
    guard self == .localCode, isChinaMainlandStorefront(in: workspace) else { return true }
    return hasCachedModel(model, in: workspace)
  }

  func account(in workspace: SQLiteWorkspace) -> RemoteProviderAccount? {
    guard isOffered(in: workspace) else { return nil }
    let baseURL: URL
    if self == .localCode {
      baseURL = AccountRouterConfiguration.baseURL.appendingPathComponent(
        "v1/openrouter", isDirectory: false)
    } else if let baseURLDictionaryKey = appConfiguration.baseURLDictionaryKey {
      guard let value = workspace.dictionary[baseURLDictionaryKey, String.self],
        let url = URL(string: value)
      else { return nil }
      baseURL = url
    } else {
      guard let defaultBaseURL else { return nil }
      baseURL = defaultBaseURL
    }
    // Only a server the user enters has a choice of API; the endpoint ignores it for the others.
    let apiFormat =
      workspace.dictionary["openai_compatible_api_format", String.self].flatMap(
        RemoteAPIFormat.init(rawValue:)) ?? .chatCompletions
    guard
      let endpoint = try? RemoteProviderAccountEndpoint(
        provider: self, baseURL: baseURL, apiFormat: apiFormat),
      let credential = try? RemoteCredentialStore.readCredential(
        account: endpoint.baseURL.absoluteString, provider: self),
      self != .openAI || credential.kind == .oauth,
      self != .openAICompatible || credential.kind != .oauth
    else { return nil }
    return RemoteProviderAccount(
      endpoint: endpoint, credentialIdentifier: credential.identifier,
      authorization: RemoteCredentialAuthorizer(
        provider: self, account: endpoint.baseURL.absoluteString, credential: credential))
  }

  func profile(in workspace: SQLiteWorkspace) -> RemoteProviderProfile? {
    guard let account = account(in: workspace), let model = model(in: workspace),
      let endpoint = try? RemoteProviderEndpoint(
        provider: self, baseURL: account.endpoint.baseURL, model: model,
        apiFormat: account.endpoint.apiFormat)
    else { return nil }
    let reasoningEffort =
      workspace.dictionary["reasoning_effort", ReasoningEffort.self] ?? .high
    return RemoteProviderProfile(
      endpoint: endpoint,
      modelDisplayName: RemoteModelItem(
        provider: self, id: model, name: modelNames(in: workspace)[model]
      ).displayName,
      credentialIdentifier: account.credentialIdentifier,
      authorization: account.authorization,
      reasoningEffort: RemoteReasoningEffort(rawValue: reasoningEffort.rawValue) ?? .high,
      fallbackLimits: self == .openAICompatible
        ? RemoteModelLimits(
          contextWindowTokens: workspace.dictionary[
            compatibleContextWindowKey, Int.self]
            ?? RemoteModelLimits.openAICompatibleFallback.contextWindowTokens,
          maximumOutputTokens: workspace.dictionary[
            compatibleMaximumOutputKey, Int.self]
            ?? RemoteModelLimits.openAICompatibleFallback.maximumOutputTokens)
        : .openAICompatibleFallback)
  }

  private func modelNames(in workspace: SQLiteWorkspace) -> [String: String] {
    workspace.dictionary[modelDictionaryKey + "_names", [String: String].self] ?? [:]
  }

  func model(in workspace: SQLiteWorkspace) -> String? {
    workspace.dictionary[appConfiguration.modelDictionaryKey, String.self]
  }

  func setModel(_ model: String, in workspace: SQLiteWorkspace) {
    let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty else { return }
    workspace.dictionary[appConfiguration.modelDictionaryKey, String.self] = model
  }

  func cachedModels(in workspace: SQLiteWorkspace) -> [RemoteModelItem] {
    var seen = Set<String>()
    let names = modelNames(in: workspace)
    let models =
      workspace.dictionary[appConfiguration.modelsDictionaryKey, [String].self]
      ?? [model(in: workspace)].compactMap { $0 }
    return models.compactMap { model in
      let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !model.isEmpty, seen.insert(model).inserted else { return nil }
      return RemoteModelItem(provider: self, id: model, name: names[model])
    }
  }

  func setCachedModels(_ models: [RemoteModelItem], in workspace: SQLiteWorkspace) {
    var ids = models.map(\.id)
    if self == .openAICompatible, let model = model(in: workspace), !ids.contains(model) {
      ids.append(model)
    }
    var names = [String: String]()
    for model in models where model.displayName != model.id {
      names[model.id] = model.displayName
    }
    workspace.dictionary[modelDictionaryKey + "_names", [String: String].self] = names
    workspace.dictionary[appConfiguration.modelsDictionaryKey, [String].self] = ids
  }

  func hasCachedModel(_ model: String, in workspace: SQLiteWorkspace) -> Bool {
    (workspace.dictionary[appConfiguration.modelsDictionaryKey, [String].self] ?? []).contains(
      model)
  }
}

struct RemoteProviderAccount {
  let endpoint: RemoteProviderAccountEndpoint
  let credentialIdentifier: String
  let authorization: any RemoteAuthorizationProviding
}

struct RemoteProviderProfile: Equatable {
  let endpoint: RemoteProviderEndpoint
  let modelDisplayName: String
  let credentialIdentifier: String
  let authorization: any RemoteAuthorizationProviding
  let reasoningEffort: RemoteReasoningEffort
  let fallbackLimits: RemoteModelLimits

  var model: String { endpoint.model }

  var title: String {
    "\(endpoint.provider.title) · \(modelDisplayName)"
  }

  static func == (lhs: RemoteProviderProfile, rhs: RemoteProviderProfile) -> Bool {
    lhs.endpoint == rhs.endpoint && lhs.credentialIdentifier == rhs.credentialIdentifier
      && lhs.authorization.kind == rhs.authorization.kind
      && lhs.reasoningEffort == rhs.reasoningEffort
      && lhs.fallbackLimits == rhs.fallbackLimits
  }
}

enum RemoteProviderConfigurationChange {
  case saved
  case removed
}

enum RemoteProviderConfiguration {
  /// Cloud Compute's note, or the Compatible API's form. The other providers have
  /// RemoteProviderConfigurationWorkflow's sheet.
  static func present(
    _ provider: RemoteProvider, workspace: SQLiteWorkspace, on viewController: UIViewController,
    completion: @escaping (RemoteProviderConfigurationChange) -> Void
  ) {
    if provider == .localCode {
      let alertController = UIAlertController(
        title: LocalizedString.forKey("cloud_compute"),
        message: LocalizedString.forKey("cloud_compute_configuration_detail"),
        preferredStyle: .alert)
      alertController.addAction(UIAlertAction(title: LocalizedString.forKey("ok"), style: .default))
      viewController.present(alertController, animated: true)
      return
    }
    let configuration = provider.appConfiguration
    let currentModel = workspace.dictionary[configuration.modelDictionaryKey, String.self] ?? ""
    let currentBaseURL = configuration.baseURLDictionaryKey.flatMap {
      workspace.dictionary[$0, String.self]
    }
    let currentAccount = provider.account(in: workspace)
    let hasEditableBaseURL = configuration.baseURLDictionaryKey != nil
    let modelIsOptional = provider == .openAICompatible
    let modelIndex = hasEditableBaseURL ? 1 : 0
    let keyIndex = modelIndex + 1
    let compatibleForm = CompatibleAPIConfigurationViewController()
    compatibleForm.baseURLField.text = currentBaseURL
    compatibleForm.apiFormat =
      workspace.dictionary["openai_compatible_api_format", String.self].flatMap(
        RemoteAPIFormat.init(rawValue:)) ?? .chatCompletions
    compatibleForm.modelField.text = currentModel
    compatibleForm.contextField.text = workspace.dictionary[compatibleContextWindowKey, Int.self]
      .map(String.init)
    compatibleForm.outputField.text = workspace.dictionary[compatibleMaximumOutputKey, Int.self]
      .map(String.init)
    compatibleForm.disconnectButton.isHidden = currentAccount == nil
    let fields = [
      compatibleForm.baseURLField, compatibleForm.modelField, compatibleForm.apiKeyField,
      compatibleForm.contextField, compatibleForm.outputField,
    ]
    let formController: UIViewController = compatibleForm

    let accountEndpointFromFields: () -> RemoteProviderAccountEndpoint? = { [weak compatibleForm] in
      let baseURL: URL
      if hasEditableBaseURL {
        let value = fields[0].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let url = URL(string: value) else { return nil }
        baseURL = url
      } else {
        guard let defaultBaseURL = provider.defaultBaseURL else { return nil }
        baseURL = defaultBaseURL
      }
      return try? RemoteProviderAccountEndpoint(
        provider: provider, baseURL: baseURL,
        apiFormat: compatibleForm?.apiFormat ?? .chatCompletions)
    }
    let endpointFromFields: () -> RemoteProviderEndpoint? = {
      guard fields.indices.contains(modelIndex), let accountEndpoint = accountEndpointFromFields()
      else { return nil }
      let model = fields[modelIndex].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return try? RemoteProviderEndpoint(
        provider: provider, baseURL: accountEndpoint.baseURL, model: model,
        apiFormat: accountEndpoint.apiFormat)
    }
    let persistConfiguration: (RemoteProviderAccountEndpoint, RemoteProviderEndpoint?) -> Void = {
      [weak compatibleForm] accountEndpoint, endpoint in
      if let baseURLDictionaryKey = configuration.baseURLDictionaryKey {
        workspace.dictionary[baseURLDictionaryKey, String.self] =
          accountEndpoint.baseURL.absoluteString
      }
      if let endpoint {
        workspace.dictionary[configuration.modelDictionaryKey, String.self] = endpoint.model
      } else if modelIsOptional, accountEndpoint.baseURL != currentAccount?.endpoint.baseURL {
        workspace.dictionary[configuration.modelDictionaryKey, String.self] = nil
      }
      workspace.dictionary[configuration.modelsDictionaryKey, [String].self] = nil
      compatibleForm?.presentingViewController?.dismiss(animated: true) { completion(.saved) }
    }

    let save = { [weak formController, weak viewController] in
      guard let formController, let viewController else { return }
      let errorPresenter = provider == .openAICompatible ? formController : viewController
      guard fields.indices.contains(keyIndex) else { return }
      guard let accountEndpoint = accountEndpointFromFields() else {
        presentError(
          on: errorPresenter,
          message: LocalizedString.forKey(configuration.invalidKey))
        return
      }
      let endpoint: RemoteProviderEndpoint?
      if !modelIsOptional
        || !(fields[modelIndex].text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          ?? true)
      {
        guard let configuredEndpoint = endpointFromFields() else {
          presentError(
            on: errorPresenter,
            message: LocalizedString.forKey(configuration.invalidKey))
          return
        }
        endpoint = configuredEndpoint
      } else {
        endpoint = nil
      }
      let newKey = fields[keyIndex].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      var fallbackContext: Int?
      var fallbackOutput: Int?
      if provider == .openAICompatible {
        let context =
          fields[keyIndex + 1].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let output =
          fields[keyIndex + 2].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        fallbackContext = Int(context)
        fallbackOutput = Int(output)
        guard
          context.isEmpty || (fallbackContext.map { (4_096...10_000_000).contains($0) } ?? false),
          output.isEmpty || (fallbackOutput.map { (512...10_000_000).contains($0) } ?? false)
        else {
          presentError(
            on: errorPresenter, message: LocalizedString.forKey("remote_api_invalid_limits"))
          return
        }
      }
      let saveConfiguration = {
        if provider == .openAICompatible {
          workspace.dictionary[compatibleContextWindowKey, Int.self] =
            fallbackContext
          workspace.dictionary[compatibleMaximumOutputKey, Int.self] = fallbackOutput
          workspace.dictionary["openai_compatible_api_format", String.self] =
            accountEndpoint.apiFormat.rawValue
        }
        persistConfiguration(accountEndpoint, endpoint)
      }
      do {
        let update = try RemoteCredentialUpdate.resolve(
          key: newKey, provider: provider,
          existing: RemoteCredentialStore.readCredential(
            account: accountEndpoint.baseURL.absoluteString, provider: provider))
        switch update {
        case .apiKey(let key):
          try RemoteCredentialStore.upsertAPIKey(
            key, account: accountEndpoint.baseURL.absoluteString, provider: provider)
        case .unchanged:
          break
        case .keyRequired:
          presentError(
            on: errorPresenter, message: LocalizedString.forKey(configuration.keyRequiredKey))
          return
        case .unauthenticated:
          if let currentAccount, currentAccount.authorization.kind != .unauthenticated {
            let confirmation = UIAlertController(
              title: LocalizedString.forKey("remote_api_without_key_title"),
              message: LocalizedString.forKey("remote_api_changed_url_without_key"),
              preferredStyle: .alert)
            confirmation.addAction(
              UIAlertAction(title: LocalizedString.forKey("cancel"), style: .cancel))
            confirmation.addAction(
              UIAlertAction(
                title: LocalizedString.forKey("remote_api_connect_without_key"), style: .default
              ) { [weak confirmation] _ in
                do {
                  try RemoteCredentialStore.upsertUnauthenticated(
                    account: accountEndpoint.baseURL.absoluteString)
                  saveConfiguration()
                } catch {
                  confirmation?.dismiss(animated: true) {
                    presentError(on: errorPresenter, message: error.localizedDescription)
                  }
                }
              })
            formController.present(confirmation, animated: true)
            return
          }
          try RemoteCredentialStore.upsertUnauthenticated(
            account: accountEndpoint.baseURL.absoluteString)
        }
        saveConfiguration()
      } catch {
        presentError(on: errorPresenter, message: error.localizedDescription)
      }
    }
    compatibleForm.saveButton.addAction(UIAction { _ in save() }, for: .touchUpInside)
    compatibleForm.cancelButton.addAction(
      UIAction { [weak compatibleForm] _ in
        compatibleForm?.dismiss(animated: true)
      }, for: .touchUpInside)
    if let currentAccount {
      let remove = { [weak formController, weak viewController] in
        guard let formController, let viewController else { return }
        do {
          try RemoteCredentialStore.delete(
            account: currentAccount.endpoint.baseURL.absoluteString, provider: provider)
          if provider == .openAICompatible {
            formController.dismiss(animated: true) { completion(.removed) }
          } else {
            completion(.removed)
          }
        } catch {
          presentError(
            on: provider == .openAICompatible ? formController : viewController,
            message: error.localizedDescription)
        }
      }
      compatibleForm.disconnectButton.addAction(UIAction { _ in remove() }, for: .touchUpInside)
    }
    viewController.present(formController, animated: true)
  }

  static func presentError(on viewController: UIViewController, message: String) {
    let alertController = UIAlertController(
      title: LocalizedString.forKey("remote_api_error"), message: message,
      preferredStyle: .alert)
    alertController.addAction(
      UIAlertAction(title: LocalizedString.forKey("ok"), style: .default))
    viewController.present(alertController, animated: true)
  }
}
