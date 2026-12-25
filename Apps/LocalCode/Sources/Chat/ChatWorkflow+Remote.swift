import BashToolContext
import DataModels
import Dflat
import Foundation
import Localization
import ModelZoo
import ProjectHistoryManager
import QuartzCore
import RemoteAPI
import SQLiteDflat
import UIKit
import WebSearch

extension ChatWorkflow {
  func registerRemoteChatProvider(_ remoteChatProvider: RemoteChatProvider) {
    remoteChatProviders[remoteChatProvider.provider.rawValue] = remoteChatProvider
    remoteChatProvider.statusDidChange = { [weak self, weak remoteChatProvider] id, status in
      guard let self, let remoteChatProvider,
        self.isSelected(remoteChatProvider, conversation: id)
      else { return }
      self.settingsWorkflow.setRemoteContextStatus(status)
    }
  }

  func remoteChatProvider(for provider: RemoteProvider) -> RemoteChatProvider {
    if let remoteChatProvider = remoteChatProviders[provider.rawValue] {
      return remoteChatProvider
    }
    let remoteChatProvider = RemoteChatProvider(provider: provider, workspace: workspace)
    registerRemoteChatProvider(remoteChatProvider)
    return remoteChatProvider
  }

  private func select(_ remoteChatProvider: RemoteChatProvider) {
    // One the storefront does not offer stops here, whoever asks: a sheet or a model selector
    // that was up as the storefront changed still can.
    guard remoteChatProvider.provider.isOffered(in: workspace) else { return }
    workspace.dictionary["chat_backend", String.self] = remoteChatProvider.provider.rawValue
    // Every pick of a provider comes here, first-time setup included once it's saved.
    workspace.dictionary["where_models_run_last_used", String.self] =
      remoteChatProvider.provider.rawValue
    codeAgentWrapper = .remote(remoteChatProvider)
    settingsWorkflow.setRemoteContextStatus(nil)
    let label = remoteChatProvider.modelLabel
    chatInputController.setModel(name: label.name, image: label.image)
    settingsWorkflow.setRemoteMetrics(nil)
  }

  private func selectLocalProvider() {
    guard chatInputController.sendState == .idle else { return }
    workspace.dictionary["chat_backend", String.self] = nil
    settingsWorkflow.setRemoteContextStatus(nil)
    guard let selectedLLM else {
      codeAgentWrapper = nil
      chatInputController.setModel(
        name: LocalizedString.forKey("unspecified"), image: Self.modelImage(for: nil))
      settingsWorkflow.setPrefillTokensPerSecond(0, tokenGeneratedPerSecond: 0)
      settingsWorkflow.setContextUsed(0, contextWindowTokens: 0)
      return
    }
    self.selectedLLM = selectedLLM
    chatInputController.setModel(
      name: LLMZoo.humanReadableNameForModel(selectedLLM), image: Self.modelImage(for: selectedLLM))
  }

  /// A phone opening a thread with no model it can run: it takes the first provider that can
  /// answer of the last used, Cloud Compute, and the others, those checked under Where models run
  /// before the rest; or Cloud Compute, with its sign-in. An iPad or a Mac leaves the model
  /// unspecified instead.
  func selectCloudFallbackProvider() {
    let lastUsed = workspace.dictionary["where_models_run_last_used", String.self].flatMap(
      RemoteProvider.init(rawValue:))
    let providers = [lastUsed, .localCode].compactMap { $0 } + RemoteProvider.allCases
    let selectedModelSources = selectedModelSources
    // One that can answer now: set up with an account and a model. Each is asked once, as asking
    // reads the keychain.
    var askedProviders = [RemoteProvider]()
    let provider =
      (providers.filter { selectedModelSources.contains($0) } + providers).first {
        guard !askedProviders.contains($0) else { return false }
        askedProviders.append($0)
        return $0.profile(in: workspace) != nil
      } ?? .localCode
    select(remoteChatProvider(for: provider))
  }

  private func remoteConversationID() -> ProjectThreadIdentifier? {
    guard let projectURL, let projectHistoryManager, projectHistoryManager.threadId >= 0 else {
      return nil
    }
    return ProjectThreadIdentifier(
      projectURL: projectURL, threadId: projectHistoryManager.threadId)
  }

  private func isSelected(
    _ remoteChatProvider: RemoteChatProvider,
    conversation id: ProjectThreadIdentifier
  ) -> Bool {
    guard case .some(.remote(let selectedProvider)) = codeAgentWrapper,
      selectedProvider === remoteChatProvider,
      projectHistoryManager?.threadId == id.threadId,
      let projectURL
    else { return false }
    return ProjectThreadIdentifier(
      projectURL: projectURL, threadId: id.threadId
    ).projectPath == id.projectPath
  }

  func handle(url: URL) -> Bool {
    settingsWorkflow.handle(url: url)
  }

  var remoteChatProviderIdentifier: String? {
    guard case .some(.remote(let remoteChatProvider)) = codeAgentWrapper,
      let model = remoteChatProvider.provider.model(in: workspace)
    else { return nil }
    return remoteThreadModelIdentifier(provider: remoteChatProvider.provider, model: model)
  }

  func remoteThreadModelIdentifier(provider: RemoteProvider, model: String) -> String {
    "cloud:\(provider.rawValue):\(model)"
  }

  func parseRemoteThreadModelIdentifier(
    _ identifier: String
  ) -> (provider: RemoteProvider, model: String)? {
    let components = identifier.split(
      separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
    guard components.count == 3, components[0] == "cloud",
      let provider = RemoteProvider(rawValue: String(components[1])), !components[2].isEmpty
    else { return nil }
    return (provider, String(components[2]))
  }

  func remoteModelSection(
    provider: RemoteProvider, models: [RemoteModelItem]
  ) -> ItemDisplaySectionModel {
    let providerIcon = provider.icon
    // A provider with no account has a row that signs in to it, in place of its models.
    guard provider.account(in: workspace) != nil else {
      let viewModel = ItemAcronymViewModel(
        itemIdentifier: .identifier(provider),
        title: .title(
          LocalizedString.forKey(
            provider == .openRouter || provider == .openAICompatible ? "connect" : "sign_in")),
        backgroundColor: .secondaryFill, detail: "", thumbnail: .image(providerIcon), isList: true,
        thumbnailTintColor: .primaryText)
      return ItemDisplaySectionModel(
        identifier: .noSection,
        items: [ItemDisplayCollectionViewCellViewModel.itemAcronymViewModel(viewModel)])
    }
    let viewModels = models.map { model in
      // Reuse the provider image across the hundreds of rows in a catalog like OpenRouter's.
      let image = provider == .localCode ? provider.modelImage(for: model.id) : providerIcon
      let viewModel = ItemAcronymViewModel(
        itemIdentifier: .identifier(
          remoteThreadModelIdentifier(provider: provider, model: model.id)),
        title: .title(model.displayName),
        backgroundColor: .secondaryFill,
        // The provider is the same for every row, so a remote model has no detail to show.
        detail: "", searchAlias: model.id, thumbnail: .image(image), isList: true,
        thumbnailTintColor: .primaryText)
      return ItemDisplayCollectionViewCellViewModel.itemAcronymViewModel(viewModel)
    }
    return ItemDisplaySectionModel(identifier: .noSection, items: viewModels)
  }

  /// Fetches the models of every provider at once, so one that is slow to answer holds up no
  /// other, and fills each section in as its list arrives. Cloud Compute's list comes with the
  /// account.
  func populateRemoteModels(
    providers: [RemoteProvider], modelSelectWorkflow: ItemSelectWorkflow
  ) {
    remoteModelCatalogRequests = providers.compactMap { provider in
      guard provider != .localCode, let account = provider.account(in: workspace) else {
        return nil
      }
      return remoteModelMetadataClient.fetchModels(
        accountEndpoint: account.endpoint, authorization: account.authorization
      ) { [weak self, weak modelSelectWorkflow] result in
        DispatchQueue.main.async {
          guard let self, let modelSelectWorkflow,
            self.modelSelectWorkflow === modelSelectWorkflow,
            case .success(let models) = result
          else { return }
          // A list that comes back as it was leaves the selector alone: setting its rows again
          // scrolls back to the model in use.
          let cachedModels = provider.cachedModels(in: self.workspace)
          provider.setCachedModels(models, in: self.workspace)
          guard provider.cachedModels(in: self.workspace) != cachedModels else { return }
          if case .some(.remote(let selected)) = self.codeAgentWrapper,
            selected.provider == provider
          {
            let label = selected.modelLabel
            self.chatInputController.setModel(name: label.name, image: label.image)
          }
          modelSelectWorkflow.setViewModels(self.modelSelectorSections(), flag: nil)
          if let identifier = self.remoteChatProviderIdentifier {
            modelSelectWorkflow.selectItem(at: .identifier(identifier))
          }
        }
      }
    }
  }

  /// What Where models run has checked, in its order; nil is On Device. The one in use counts
  /// whatever is saved, as a thread opens with the provider of its model.
  var selectedModelSources: [RemoteProvider?] {
    let providers: [RemoteProvider?] =
      [nil] + RemoteProvider.allCases.filter { $0.isOffered(in: workspace) }.map(Optional.some)
    return providers.filter {
      let source = $0?.rawValue ?? "on_device"
      return workspace.dictionary["where_models_run_\(source)", Bool.self] == true
        || workspace.dictionary["chat_backend", String.self] == $0?.rawValue
    }
  }

  func presentRemoteProviderConfiguration(_ provider: RemoteProvider, sourceView: UIView? = nil) {
    guard chatInputController.sendState == .idle
    else { return }
    if provider == .localCode {
      settingsWorkflow.presentAccount(
        from: presentedViewController, sourceView: sourceView ?? projectBarController.view)
      return
    }
    if provider == .openAICompatible {
      RemoteProviderConfiguration.present(
        provider, workspace: workspace, on: presentedViewController
      ) { [weak self] change in
        self?.remoteProviderConfigurationDidChange(change, provider: provider)
      }
      return
    }
    guard remoteProviderConfigurationWorkflow == nil else { return }
    let remoteProviderConfigurationWorkflow = RemoteProviderConfigurationWorkflow(
      provider: provider, workspace: workspace, modelIsOptional: false)
    remoteProviderConfigurationWorkflow.delegate = self
    presentedViewController.present(
      remoteProviderConfigurationWorkflow.viewControllable, animated: true
    ) {
      remoteProviderConfigurationWorkflow.didPresentRemoteProviderConfigurationView()
    }
    self.remoteProviderConfigurationWorkflow = remoteProviderConfigurationWorkflow
  }

  /// A provider saved leaves the model in use as it is. It is picked only as the one in use
  /// already, to take what was saved, or with no model in use, and not when it's busy. One removed
  /// leaves for a local model.
  private func remoteProviderConfigurationDidChange(
    _ change: RemoteProviderConfigurationChange, provider: RemoteProvider
  ) {
    settingsWorkflow.refreshRemoteProviderConfiguration()
    // The rows show what was saved either way. A turn that started behind the sheet keeps the
    // provider it has.
    guard chatInputController.sendState == .idle else { return }
    switch change {
    case .saved:
      switch codeAgentWrapper {
      case .some(.local):
        return
      case .some(.remote(let remoteChatProvider)):
        guard remoteChatProvider.provider == provider else { return }
      case nil:
        break
      }
      let remoteChatProvider = remoteChatProvider(for: provider)
      guard !remoteChatProvider.hasActiveConversations() else { return }
      select(remoteChatProvider)
    case .removed:
      remoteChatProviders[provider.rawValue]?.unload()
      closeIdleRemoteProjects()
      guard case .some(.remote(let remoteChatProvider)) = codeAgentWrapper,
        remoteChatProvider.provider == provider
      else { return }
      workspace.dictionary["chat_backend", String.self] = nil
      if let selectedLLM,
        DeviceCapability.canRunLocalModel(selectedLLM, userInterfaceIdiom: userInterfaceIdiom)
      {
        self.selectedLLM = selectedLLM
        chatInputController.setModel(
          name: LLMZoo.humanReadableNameForModel(selectedLLM),
          image: Self.modelImage(for: selectedLLM))
      } else {
        codeAgentWrapper = nil
        chatInputController.setModel(
          name: LocalizedString.forKey("unspecified"), image: Self.modelImage(for: nil))
        settingsWorkflow.setPrefillTokensPerSecond(0, tokenGeneratedPerSecond: 0)
        settingsWorkflow.setContextUsed(0, contextWindowTokens: 0)
      }
    }
  }

  /// A provider the storefront no longer offers leaves as one signed out does, unless it's busy;
  /// then the next thread opened passes it over.
  func storefrontDidChange() {
    for provider in RemoteProvider.allCases where !provider.isOffered(in: workspace) {
      remoteProviderConfigurationDidChange(.removed, provider: provider)
    }
    // The model selector, if it's up, lists what the storefront offers now, after the above has
    // settled what is in use.
    modelSelectWorkflow?.setViewModels(modelSelectorSections(), flag: nil)
  }

  /// Checks or unchecks a source under Where models run. The model selector lists the checked
  /// ones, and picks which is in use.
  func settingsWorkflow(
    _ workflow: SettingsWorkflow, didRequestSelect provider: RemoteProvider?, sourceView: UIView
  ) {
    guard chatInputController.sendState == .idle else { return }
    let sources = selectedModelSources
    guard sources.contains(provider) else {
      // The one in use was checked for being in use. It is saved, to stay checked with this one.
      let source = workspace.dictionary["chat_backend", String.self] ?? "on_device"
      workspace.dictionary["where_models_run_\(source)", Bool.self] = true
      workspace.dictionary["where_models_run_\(provider?.rawValue ?? "on_device")", Bool.self] =
        true
      settingsWorkflow.refreshRemoteProviderConfiguration()
      return
    }
    // The last one stays checked. Unchecking the one in use leaves for the first of the others.
    guard let nextSource = sources.first(where: { $0 != provider }) else { return }
    workspace.dictionary["where_models_run_\(provider?.rawValue ?? "on_device")", Bool.self] =
      false
    if workspace.dictionary["chat_backend", String.self] == provider?.rawValue {
      if let nextSource {
        select(remoteChatProvider(for: nextSource))
      } else {
        selectLocalProvider()
      }
    }
    settingsWorkflow.refreshRemoteProviderConfiguration()
  }

  func settingsWorkflow(
    _ workflow: SettingsWorkflow, didRequestConfigure provider: RemoteProvider,
    sourceView: UIView
  ) {
    presentRemoteProviderConfiguration(provider, sourceView: sourceView)
  }

  func settingsWorkflow(
    _ workflow: SettingsWorkflow, didRequest action: RemoteAccountAction,
    forRemoteProvider provider: RemoteProvider
  ) {
    switch action {
    case .configure:
      presentRemoteProviderConfiguration(provider)
    case .signOut:
      guard chatInputController.sendState == .idle, let account = provider.account(in: workspace)
      else { return }
      do {
        try RemoteCredentialStore.delete(
          account: account.endpoint.baseURL.absoluteString, provider: provider)
      } catch {
        RemoteProviderConfiguration.presentError(
          on: presentedViewController, message: error.localizedDescription)
        return
      }
      remoteProviderConfigurationDidChange(.removed, provider: provider)
    }
  }

  /// The model selector lists every checked provider, so this may change the one in use.
  func selectRemoteModel(_ model: String, provider: RemoteProvider) {
    guard chatInputController.sendState == .idle,
      provider != .localCode || provider.hasCachedModel(model, in: workspace)
    else { return }
    provider.setModel(model, in: workspace)
    select(remoteChatProvider(for: provider))
    settingsWorkflow.refreshRemoteProviderConfiguration()
  }

  func settingsWorkflowDidUpdateHostedProvider(_ workflow: SettingsWorkflow) {
    onboardingWorkflow?.refresh()
    if RemoteProvider.localCode.profile(in: workspace) == nil {
      let localCodeProvider = remoteChatProviders[RemoteProvider.localCode.rawValue]
      localCodeProvider?.statusRequest?.request.cancel()
      localCodeProvider?.statusRequest = nil
      localCodeProvider?.unload()
      closeIdleRemoteProjects()
    }
    // Cloud Compute's section is in the model selector whenever it is checked.
    if let modelSelectWorkflow {
      modelSelectWorkflow.setViewModels(modelSelectorSections(), flag: nil)
      if let identifier = remoteChatProviderIdentifier {
        modelSelectWorkflow.selectItem(at: .identifier(identifier))
      }
    }
    guard case .some(.remote(let remoteChatProvider)) = codeAgentWrapper,
      remoteChatProvider.provider == .localCode
    else { return }
    remoteChatProvider.statusRequest?.request.cancel()
    remoteChatProvider.statusRequest = nil
    settingsWorkflow.setRemoteContextStatus(nil)
    let label = remoteChatProvider.modelLabel
    chatInputController.setModel(name: label.name, image: label.image)
    restoreRemoteConversation()
  }

  func settingsWorkflow(
    _ workflow: SettingsWorkflow, didDeleteThread thread: ProjectController.Thread
  ) {
    let conversationID = ProjectThreadIdentifier(
      projectURL: URL(fileURLWithPath: thread.projectPath, isDirectory: true),
      threadId: thread.threadId)
    remoteChatProviders.values.forEach { $0.remove(conversationID) }
    closeIdleRemoteProjects()
    browserWorkflows.removeValue(forKey: ProjectThreadIdentifier(thread: thread))?.close()
    // A later thread can reuse this identifier, and must not restore the deleted thread's turn.
    if let storePath = contextCacheStorePath(projectPath: thread.projectPath) {
      removeContextCacheSuspension(storePath: storePath, threadId: thread.threadId)
    }
    // Nor take over its chats.
    messagingBridge.threadWasRemoved(conversationID)
  }

  func settingsWorkflow(
    _ workflow: SettingsWorkflow, isRemoteConversationActiveFor thread: ProjectController.Thread
  ) -> Bool {
    let id = ProjectThreadIdentifier(thread: thread)
    return remoteChatProviders.values.contains { $0.isActive(id) }
  }

  func settingsWorkflowActiveRemoteConversations(_ workflow: SettingsWorkflow)
    -> [ProjectThreadIdentifier]
  {
    remoteChatProviders.values.flatMap(\.activeConversations)
  }

  /// Returns whether the message was sent.
  @discardableResult
  func didTapSendRemote(_ prompt: String, imagePaths: [String] = []) -> Bool {
    guard chatInputController.sendState == .idle,
      case .some(.remote(let remoteChatProvider)) = codeAgentWrapper
    else { return false }
    let provider = remoteChatProvider.provider
    if prompt.caseInsensitiveCompare("/status") == .orderedSame {
      sendRemoteStatus(remoteChatProvider: remoteChatProvider, viewController: viewController)
      return true
    }
    guard let profile = remoteChatProvider.profile else {
      if provider.account(in: workspace) != nil {
        chatInputController.selectModel()
      } else {
        presentRemoteProviderConfiguration(provider)
      }
      return false
    }
    guard let projectURL, let projectHistoryManager else {
      let alertController = UIAlertController(
        title: LocalizedString.forKey("cloud"),
        message: LocalizedString.forKey(
          workspace.dictionary["bot_mode", Bool.self] == true
            ? "cloud_bot_required" : "cloud_project_required"), preferredStyle: .alert)
      alertController.addAction(
        UIAlertAction(title: LocalizedString.forKey("ok"), style: .default))
      presentedViewController.present(alertController, animated: true)
      return false
    }
    // Each provider asks once, before the first message goes to it.
    guard workspace.dictionary["remote_api_allowed_\(provider.rawValue)", Bool.self] == true else {
      let title: String
      let message: String
      switch provider {
      case .localCode, .openRouter, .openAI, .anthropic:
        // Cloud Compute's title is a common noun in most languages; this one names Draw Things.
        let recipient =
          provider == .localCode
          ? LocalizedString.forKey("cloud_compute_by_draw_things") : provider.title
        title = LocalizedString.format(key: "allow_sending_data_to_x", recipient)
        message = LocalizedString.format(key: "allow_sending_data_to_x_detail", recipient)
      case .openAICompatible:
        // The user typed this server in, and the API names no company to ask about.
        title = LocalizedString.forKey("allow_sending_data_to_this_provider")
        message = LocalizedString.forKey("allow_sending_data_to_this_provider_detail")
      }
      let alertController = UIAlertController(
        title: title, message: message, preferredStyle: .alert)
      alertController.addAction(
        UIAlertAction(title: LocalizedString.forKey("dont_allow"), style: .cancel))
      alertController.addAction(
        UIAlertAction(title: LocalizedString.forKey("allow"), style: .default) {
          [weak self] _ in
          guard let self, case .some(.remote(let remoteChatProvider)) = self.codeAgentWrapper,
            remoteChatProvider.provider == provider
          else { return }
          workspace.dictionary["remote_api_allowed_\(provider.rawValue)", Bool.self] = true
          // A message from the input stayed there while this asked.
          if didTapSendRemote(prompt, imagePaths: imagePaths) {
            setTextToEmpty()
          }
        })
      presentedViewController.present(alertController, animated: true)
      return false
    }

    let textEdits = textHistoryManager.currentEdits
    let textLineage = textHistoryManager.lineage
    let threadModel = remoteThreadModelIdentifier(provider: provider, model: profile.model)
    let threadId: Int64
    let userDatetime: Int64
    let conversationModel: String
    if projectHistoryManager.threadId == -1 {
      let title =
        prompt.components(separatedBy: .newlines).first {
          !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? prompt
      let thread = projectHistoryManager.createThread(
        title: title, model: threadModel, userTokens: [], textEdits: textEdits,
        textLineage: textLineage, plaintext: prompt)
      projectHistoryManager.threadId = thread.id
      observeQueuedItems(threadId: thread.id)
      moveNewChatBrowser(to: thread.id)
      threadId = thread.id
      userDatetime = thread.updatedAt
      conversationModel = threadModel
    } else {
      threadId = projectHistoryManager.threadId
      guard let thread = projectHistoryManager.thread(id: threadId) else { return false }
      guard let sourceModel = thread.model ?? selectedLLM else { return false }
      if thread.model != threadModel {
        // Only local models store tokens; any other thread (a remote provider's, including one
        // this build no longer knows) already keeps plain text and only needs its model updated.
        if parseRemoteThreadModelIdentifier(sourceModel) != nil
          || LLMZoo.specificationForModel(sourceModel) == nil
        {
          guard projectHistoryManager.updateThreadModel(id: threadId, model: threadModel) else {
            return false
          }
        } else {
          let history = projectHistoryManager.history(threadId: threadId)
          guard
            let convertedHistory = convertedHistoryForRemoteModel(
              history, sourceModel: sourceModel),
            projectHistoryManager.rewriteHistory(
              threadId: threadId, nodes: convertedHistory, model: threadModel)
          else { return false }
        }
      }
      let userNode: ProjectHistoryNode?
      if let restoredUserNode, restoredUserNode.threadId == threadId {
        userNode = projectHistoryManager.replaceUser(
          threadId: threadId, datetime: restoredUserNode.datetime, tokens: [],
          textEdits: textEdits, textLineage: textLineage, plaintext: prompt)
      } else {
        userNode = projectHistoryManager.appendUser(
          threadId: threadId, tokens: [], textEdits: textEdits,
          textLineage: textLineage, plaintext: prompt)
      }
      guard let userNode else {
        restoreRemoteConversation()
        return false
      }
      userDatetime = userNode.datetime
      conversationModel = threadModel
    }
    restoredUserNode = nil
    let conversationID = ProjectThreadIdentifier(
      projectURL: projectURL, threadId: threadId)
    let conversation = ProjectRemoteConversation.load(
      history: projectHistoryManager.history(threadId: threadId), model: conversationModel)
    // An image that cannot be read stays a link in the prompt, which tools can still open.
    let accessed = projectURL.startAccessingSecurityScopedResource()
    let images = imagePaths.compactMap {
      try? RemoteImage(attachmentContentsOf: projectURL.appendingPathComponent($0))
    }
    if accessed { projectURL.stopAccessingSecurityScopedResource() }

    let changedFilesScanner = ChangedFilesScanner(projectURL: projectURL)
    let bashUserInteraction = BashUserInteraction()
    let startTime = CACurrentMediaTime()
    viewController.appendUser(
      prompt, datetime: Date(timeIntervalSince1970: Double(userDatetime) / 1_000))
    viewController.appendAssistant(
      "", isTransient: true,
      mode: .reading(0, 0, startTime: startTime, bashUserInteraction: bashUserInteraction))
    chatInputController.sendState = .sending
    threadNotifications.requestAuthorizationIfNeeded()
    remoteChatProvider.bashToolContext = bashToolContext
    remoteChatProvider.prepare(
      conversationID, profile: profile, workspacePath: settingsWorkflow.workspaceFolderURL.path,
      webSearchProvider: webSearchProvider, state: conversation.state,
      forceHistoryCheckpoint: conversation.forceCheckpoint, forSending: true
    ) { [weak self] preparationResult in
      guard let self else { return }
      if case .failure = preparationResult {
        if self.isSelected(remoteChatProvider, conversation: conversationID) {
          var history = projectHistoryManager.history(threadId: threadId)
          self.restoreDraftIfNeeded(from: &history)
          viewController.setHistory(self.historyMessages(from: history))
          self.chatInputController.sendState = .idle
        }
        self.closeIdleRemoteProjects()
        return
      }
      remoteChatProvider.send(
        prompt, images: images,
        in: conversationID, bashUserInteraction: bashUserInteraction,
        changedFilesScanner: changedFilesScanner,
        progress: { [weak self] progress in
          guard let self,
            self.isSelected(remoteChatProvider, conversation: conversationID)
          else { return }
          self.updateRemoteProgress(
            progress, startTime: startTime, bashUserInteraction: bashUserInteraction)
        },
        completion: { [weak self] result, historyResult, wasCancelled in
          guard let self else { return }
          let changedFiles = changedFilesScanner.changedFiles
          if remoteChatProvider.provider == .localCode {
            self.settingsWorkflow.refreshAccountBalance()
            if case .failure(let error) = result,
              case .provider(statusCode: 402, message: _) = error
            {
              self.settingsWorkflow.presentAccountTopUp(from: self.presentedViewController)
            }
          }
          defer {
            // After the reply is written to a project left while it ran.
            self.closeIdleRemoteProjects()
            self.openPendingNotificationThread()
          }
          let text: String
          let response: String
          switch result {
          case .success(let completion):
            if self.isSelected(remoteChatProvider, conversation: conversationID) {
              self.settingsWorkflow.setRemoteMetrics(completion.metrics)
            }
            let tools = completion.tools.map(\.subtitle).filter { !$0.isEmpty }.joined(
              separator: "\n")
            text = [tools, completion.text].filter { !$0.isEmpty }.joined(separator: "\n---\n")
            response = completion.text
          case .failure(let error):
            text = error.localizedDescription
            response = text
          }
          let historyEntry: (plaintext: String, compacted: Bool)?
          switch historyResult {
          case .success(let entry):
            historyEntry = entry
          case .failure(let error):
            historyEntry = nil
            print("Unable to encode remote conversation history: %@", error.localizedDescription)
          }
          let duration =
            CACurrentMediaTime() - startTime
            - bashUserInteraction.userInteractionInterval(since: startTime)
          let finished: Bool
          if case .success = result { finished = !wasCancelled } else { finished = false }
          guard
            projectHistoryManager.appendAssistant(
              threadId: threadId, logTokens: [], tokens: [], toolCalls: [],
              plaintext: text, logPlaintext: historyEntry?.plaintext,
              duration: duration, compacted: historyEntry?.compacted ?? false,
              incrementTurnCountSinceLastReview: finished,
              changedFiles: changedFiles.paths, changedFileCount: changedFiles.count,
              lastMessage: response) != nil
          else {
            if self.isSelected(remoteChatProvider, conversation: conversationID) {
              self.restoreRemoteConversation()
              self.continueWithQueuedItems()
            }
            return
          }
          if remoteChatProvider.provider == .localCode, !wasCancelled,
            case .failure(.provider(statusCode: 429, message: _)) = result,
            self.remoteConversationID() != conversationID
              || self.remoteChatProviderIdentifier == conversationModel
          {
            self.showTopUpAction(
              title: LocalizedString.forKey("free_request_rate_limit_reached"),
              subtitle: LocalizedString.forKey("free_request_rate_limit_description"),
              conversation: conversationID, remoteModel: conversationModel)
          }
          if self.isSelected(remoteChatProvider, conversation: conversationID) {
            viewController.setLastMessage(
              text, thinking: "", output: "", datetime: nil, duration: duration,
              changedFiles: changedFiles, isTransient: false, mode: .none)
            // A message that failed goes back to the input to send again, unless something new
            // was typed there meanwhile. Its attachments are already in the project.
            if case .failure = result, !wasCancelled,
              self.chatInputController.text.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty,
              self.chatInputController.attachments.isEmpty
            {
              let sections = ChatAttachment.parseSections(prompt)
              self.textHistoryManager.pushChange(
                range: NSRange(
                  location: 0, length: self.textHistoryManager.currentPositiveText.utf16.count),
                replacementText: sections.text, textType: .positiveText)
              self.chatInputController.setText(self.textHistoryManager.currentPositiveText)
              self.chatInputController.addAttachments(
                projectFiles: sections.paths.map { projectURL.appendingPathComponent($0) })
              self.updateTextHistoryPointers()
            }
            self.continueWithQueuedItems()
          }
          if finished, !remoteChatProvider.isActive(conversationID) {
            self.notifyThreadCompletion(
              projectURL: projectURL, threadId: threadId,
              projectHistoryManager: projectHistoryManager, duration: duration)
            if historyEntry != nil {
              self.scheduleRemoteMemoryReview(
                remoteChatProvider, id: conversationID, history: projectHistoryManager)
            }
          } else if case .failure = result, !wasCancelled,
            !remoteChatProvider.isActive(conversationID)
          {
            // Chats that sent to the thread get its error as the answer.
            self.messagingBridge.threadDidFinishTurn(
              ProjectThreadIdentifier(projectURL: projectURL, threadId: threadId),
              title: projectHistoryManager.thread(id: threadId)?.title ?? "", response: response)
          }
        })
    }
    return true
  }

  private func scheduleRemoteMemoryReview(
    _ provider: RemoteChatProvider, id: ProjectThreadIdentifier, history: ProjectHistoryManager
  ) {
    guard let thread = history.thread(id: id.threadId),
      RemoteMemoryReview.isDue(
        memoryEnabled: workspace.dictionary["is_memory_enabled", Bool.self] ?? true,
        turns: thread.turnCountSinceLastReview),
      history.queuedItems(threadId: id.threadId).isEmpty
    else { return }
    let startTime = CACurrentMediaTime()
    let started = provider.reviewMemory(
      in: id,
      progress: { [weak self, weak provider] progress in
        guard let self, let provider, self.isSelected(provider, conversation: id) else { return }
        self.updateRemoteProgress(
          progress, startTime: startTime, bashUserInteraction: nil, reviewingMemory: true)
      },
      completion: { [weak self, weak provider] finished, stopped in
        guard let self, let provider else { return }
        if stopped || finished {
          history.setThreadTurnCountSinceLastReview(
            id: id.threadId,
            turnCountSinceLastReview: stopped ? thread.turnCountSinceLastReview / 2 : 0)
        }
        if provider.provider == .localCode { self.settingsWorkflow.refreshAccountBalance() }
        if self.isSelected(provider, conversation: id) {
          self.viewController.removeLastTransientMessage()
          self.continueWithQueuedItems()
        }
        self.closeIdleRemoteProjects()
        self.openPendingNotificationThread()
      })
    if started, isSelected(provider, conversation: id) {
      viewController.appendAssistant(
        LocalizedString.forKey("reviewing_memory_dot"), isTransient: true,
        mode: .bringup(startTime: startTime))
      chatInputController.sendState = .sending
    }
  }

  func restoreRemoteConversation() {
    guard case .some(.remote(let remoteChatProvider)) = codeAgentWrapper
    else { return }
    restoredUserNode = nil
    guard let projectURL, let projectHistoryManager else {
      cancelRemoteStatusRequest(remoteChatProvider)
      viewController.setHistory([])
      chatInputController.sendState = .idle
      settingsWorkflow.setRemoteContextStatus(nil)
      settingsWorkflow.setRemoteMetrics(nil)
      return
    }
    let threadId = projectHistoryManager.threadId
    guard threadId >= 0, let thread = projectHistoryManager.thread(id: threadId) else {
      cancelRemoteStatusRequest(remoteChatProvider)
      viewController.setHistory([])
      chatInputController.sendState = .idle
      settingsWorkflow.setRemoteContextStatus(nil)
      settingsWorkflow.setRemoteMetrics(nil)
      return
    }
    let conversationID = ProjectThreadIdentifier(
      projectURL: projectURL, threadId: threadId)
    settingsWorkflow.setRemoteMetrics(remoteChatProvider.metrics(for: conversationID))
    var history = projectHistoryManager.history(threadId: threadId)
    if remoteChatProvider.isActive(conversationID) {
      viewController.setHistory(historyMessages(from: history))
      let bashUserInteraction = remoteChatProvider.bashUserInteraction(for: conversationID)
      let startTime = CACurrentMediaTime()
      lastPartialResultRendered = 0
      let reviewingMemory = remoteChatProvider.isReviewingMemory(conversationID)
      viewController.appendAssistant(
        reviewingMemory ? LocalizedString.forKey("reviewing_memory_dot") : "", isTransient: true,
        mode: .reading(0, 0, startTime: startTime, bashUserInteraction: bashUserInteraction))
      if let progress = remoteChatProvider.latestProgress(for: conversationID) {
        updateRemoteProgress(
          progress, startTime: startTime, bashUserInteraction: bashUserInteraction,
          reviewingMemory: reviewingMemory)
      }
      chatInputController.sendState = .sending
      settingsWorkflow.setRemoteContextStatus(remoteChatProvider.status(for: conversationID))
      return
    }
    chatInputController.sendState = .idle
    if history.last(where: { $0.role != .memory })?.role != .user, !queuedItems.isEmpty {
      viewController.setHistory(historyMessages(from: history))
      continueWithQueuedItems()
      return
    }
    restoreDraftIfNeeded(from: &history)
    viewController.setHistory(historyMessages(from: history))
    guard let profile = remoteChatProvider.profile else {
      cancelRemoteStatusRequest(remoteChatProvider)
      settingsWorkflow.setRemoteContextStatus(nil)
      return
    }
    guard let conversationModel = thread.model ?? selectedLLM else { return }
    let conversation = ProjectRemoteConversation.load(
      history: history, model: conversationModel)
    settingsWorkflow.setRemoteContextStatus(remoteChatProvider.status(for: conversationID))
    remoteChatProvider.bashToolContext = bashToolContext
    remoteChatProvider.prepare(
      conversationID, profile: profile, workspacePath: settingsWorkflow.workspaceFolderURL.path,
      webSearchProvider: webSearchProvider, state: conversation.state,
      forceHistoryCheckpoint: conversation.forceCheckpoint)
  }

  private func sendRemoteStatus(
    remoteChatProvider: RemoteChatProvider, viewController: any ChatViewControllable
  ) {
    if projectURL != nil {
      restoreRemoteConversation()
    }
    let agentStatus = remoteConversationID().flatMap {
      remoteChatProvider.status(for: $0)
    }
    viewController.appendUser("/status", datetime: Date())
    guard let profile = remoteChatProvider.profile else {
      viewController.appendAssistant(
        RemoteStatusReport.markdown(
          providerTitle: nil, agentStatus: agentStatus,
          account: .notExposed),
        isTransient: false, mode: .none)
      return
    }

    guard remoteChatProvider.provider == .openRouter else {
      viewController.appendAssistant(
        RemoteStatusReport.markdown(
          providerTitle: profile.title, agentStatus: agentStatus,
          account: .notExposed),
        isTransient: false, mode: .none)
      return
    }

    viewController.appendAssistant(
      RemoteStatusReport.markdown(
        providerTitle: profile.title, agentStatus: agentStatus,
        account: .loading),
      isTransient: true,
      mode: .reading(0, 0, startTime: CACurrentMediaTime()))
    chatInputController.sendState = .sending
    cancelRemoteStatusRequest(remoteChatProvider)
    let provider = remoteChatProvider.provider
    let requestIdentifier = UUID()
    let request = remoteChatProvider.openRouterKeyStatusClient.fetch(
      authorization: profile.authorization
    ) { [weak self, weak viewController] result in
      DispatchQueue.main.async {
        guard let self, let viewController,
          case .some(.remote(let remoteChatProvider)) = self.codeAgentWrapper,
          remoteChatProvider.statusRequest?.identifier == requestIdentifier,
          remoteChatProvider.provider == provider
        else { return }
        remoteChatProvider.statusRequest = nil
        let account: RemoteStatusReport.Account
        switch result {
        case .success(let status):
          account = .openRouter(status)
        case .failure(let error):
          account = .failed(error.localizedDescription)
        }
        viewController.setLastMessage(
          RemoteStatusReport.markdown(
            providerTitle: profile.title,
            agentStatus: self.remoteConversationID().flatMap {
              remoteChatProvider.status(for: $0)
            },
            account: account),
          isTransient: false, mode: .none)
        self.chatInputController.sendState = .idle
      }
    }
    remoteChatProvider.statusRequest = RemoteChatProvider.StatusRequest(
      identifier: requestIdentifier, request: request)
  }

  func didTapStopRemote(_ controller: ChatInputController) -> Bool {
    guard case .some(.remote(let remoteChatProvider)) = codeAgentWrapper else { return false }
    if remoteChatProvider.statusRequest != nil {
      controller.sendState = .stopping
      cancelRemoteStatusRequest(remoteChatProvider)
      viewController.setLastMessage(
        RemoteStatusReport.markdown(
          providerTitle: remoteChatProvider.profile?.title,
          agentStatus: remoteConversationID().flatMap {
            remoteChatProvider.status(for: $0)
          },
          account: .failed(RemoteChatError.cancelled.localizedDescription)),
        isTransient: false, mode: .none)
      controller.sendState = .idle
      return true
    }
    guard let conversationID = remoteConversationID() else { return true }
    guard remoteChatProvider.isActive(conversationID) else {
      return true
    }
    controller.sendState = .stopping
    remoteChatProvider.cancel(conversationID)
    return true
  }

  func unloadRemoteConversations() {
    cancelRemoteStatusRequests()
    guard let projectURL else { return }
    let projectPath = ProjectThreadIdentifier(
      projectURL: projectURL, threadId: -1
    ).projectPath
    remoteChatProviders.values.forEach {
      $0.removeIdleConversations(projectPath: projectPath)
    }
  }

  func cancelRemoteStatusRequests() {
    remoteChatProviders.values.forEach(cancelRemoteStatusRequest)
  }

  private func cancelRemoteStatusRequest(_ remoteChatProvider: RemoteChatProvider) {
    let request = remoteChatProvider.statusRequest?.request
    remoteChatProvider.statusRequest = nil
    request?.cancel()
  }

  private func updateRemoteProgress(
    _ progress: RemoteAgentProgress, startTime: CFTimeInterval,
    bashUserInteraction: BashUserInteraction?, reviewingMemory: Bool = false
  ) {
    if !reviewingMemory { settingsWorkflow.setRemoteMetrics(progress.metrics) }
    guard CACurrentMediaTime() - lastPartialResultRendered >= Self.partialResultRenderInterval
    else {
      return
    }
    let completedTools = progress.tools.filter(\.isCompleted).map(\.subtitle)
    let runningTools = progress.tools.filter { !$0.isCompleted }.map(\.subtitle)
    let streamingTools = progress.streamingToolCalls.map { call in
      call.name.isEmpty
        ? LocalizedString.forKey("remote_api_tool_call") : call.name
    }
    let toolHistory = completedTools.filter { !$0.isEmpty }.joined(separator: "\n")
    let currentTools = (runningTools + streamingTools).filter { !$0.isEmpty }.joined(
      separator: "\n")
    let heading = reviewingMemory ? LocalizedString.forKey("reviewing_memory_dot") : ""
    let text = [heading, toolHistory, progress.text, currentTools].filter { !$0.isEmpty }.joined(
      separator: "\n---\n")
    // Like local models, show the latest reasoning until the answer text or a tool call starts.
    viewController.setLastMessage(
      text, thinking: currentTools.isEmpty ? Self.chainOfThoughtExcerpt(progress.thinking) : "",
      output: "", datetime: nil, duration: 0, changedFiles: ChangedFiles(), isTransient: true,
      mode: currentTools.isEmpty
        ? .thinking(
          (progress.thinking + progress.text).utf8.count, startTime: startTime,
          bashUserInteraction: bashUserInteraction)
        : .working(
          progress.tools.count, startTime: startTime, bashUserInteraction: bashUserInteraction))
    // Measured after rendering, as updatePartialResult does: a render slower than the interval
    // otherwise makes every queued progress render too, and the main queue never drains.
    lastPartialResultRendered = CACurrentMediaTime()
  }
}

extension ChatWorkflow: RemoteProviderConfigurationWorkflowDelegate {
  func remoteProviderConfigurationWorkflow(
    _ workflow: RemoteProviderConfigurationWorkflow,
    didChange change: RemoteProviderConfigurationChange
  ) {
    remoteProviderConfigurationDidChange(change, provider: workflow.provider)
  }

  func didDismiss(workflow: RemoteProviderConfigurationWorkflow) {
    guard workflow === remoteProviderConfigurationWorkflow else { return }
    remoteProviderConfigurationWorkflow = nil
  }
}
