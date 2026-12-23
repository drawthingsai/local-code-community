import Components
import Localization
import RemoteAPI
import SQLiteDflat
import SnapKit
import Style
import UIKit
import WebSearch

private enum SettingsSection: CaseIterable, Hashable {
  case whereModelsRun
  case modelsFolder
  case reasoningEffort
  case thinkingBudget
  case searchProvider
  case workAttitude
  case memory
}

extension ReasoningEffort {
  var title: String {
    switch self {
    case .low:
      return LocalizedString.forKey("low")
    case .medium:
      return LocalizedString.forKey("medium")
    case .high:
      return LocalizedString.forKey("high")
    case .max:
      return LocalizedString.forKey("max")
    }
  }
}

enum WorkAttitude: String, Codable, CaseIterable {
  case deterministic
  case creative

  var title: String {
    switch self {
    case .deterministic:
      return LocalizedString.forKey("deterministic")
    case .creative:
      return LocalizedString.forKey("creative")
    }
  }
}

/// From the gear's menu on a provider's row.
enum RemoteAccountAction {
  /// Signs in again, or changes the key.
  case configure
  case signOut
}

protocol SettingsSectionsControllerDelegate: AnyObject {
  func settingsSectionsController(
    _ controller: SettingsSectionsController,
    didReasoningEffortChange reasoningEffort: ReasoningEffort)
  func settingsSectionsController(
    _ controller: SettingsSectionsController, didWorkAttitudeChange workAttitude: WorkAttitude)
  func settingsSectionsController(
    _ controller: SettingsSectionsController, didMemoryEnabledChange isMemoryEnabled: Bool)
  func settingsSectionsController(
    _ controller: SettingsSectionsController, didThinkingBudgetChange thinkingBudget: Int32)
  func settingsSectionsController(
    _ controller: SettingsSectionsController, didSearchProviderChange provider: WebSearchProvider)
  func settingsSectionsController(
    _ controller: SettingsSectionsController, didChangeAPIKey apiKey: String)
  func settingsSectionsController(
    _ controller: SettingsSectionsController, didChangeSearchBaseURL baseURL: String)
  /// A row of Where Models Run's menu, to check or uncheck. No provider is On Device.
  func settingsSectionsController(
    _ controller: SettingsSectionsController, didSelectRemoteProvider provider: RemoteProvider?,
    sourceView: UIView)
  /// The capsule on a provider's row, which signs in to it.
  func settingsSectionsController(
    _ controller: SettingsSectionsController, didTapRemoteProvider provider: RemoteProvider,
    sourceView: UIView)
  func settingsSectionsController(
    _ controller: SettingsSectionsController, didRequest action: RemoteAccountAction,
    forRemoteProvider provider: RemoteProvider)
  func settingsSectionsControllerDidRequestTopUp(_ controller: SettingsSectionsController)
  func settingsSectionsControllerDidRequestModelSpeed(_ controller: SettingsSectionsController)
  func settingsSectionsControllerDidSelectModelsInApp(_ controller: SettingsSectionsController)
  func settingsSectionsController(
    _ controller: SettingsSectionsController, didSelectModelsFolder currentFolder: String?)
}

extension WebSearchProvider {
  var title: String {
    switch self {
    case .duckDuckGo:
      return LocalizedString.forKey("search_provider_duckduckgo")
    case .sogou:
      return LocalizedString.forKey("search_provider_sogou")
    case .kagi:
      return LocalizedString.forKey("search_provider_kagi")
    case .brave:
      return LocalizedString.forKey("search_provider_brave")
    case .searXNG:
      return LocalizedString.forKey("searxng")
    case .disabled:
      return LocalizedString.forKey("disabled")
    }
  }
}

final class SettingsSectionsController {
  let view = UIView(frame: .zero)
  weak var delegate: SettingsSectionsControllerDelegate?
  private let workspace: SQLiteWorkspace
  private let showsAccountBalance: Bool
  private let showsModelSpeed: Bool
  private var isViewLoaded = false
  private var verticalScrollIndicatorController: VerticalScrollIndicatorController? = nil
  private let sections: [SettingsSection]
  private var displayingSections: [SettingsSection: any SettingsViewObservable] = [:]
  private var sectionViewModifiers: [SettingsSection: any SettingsViewModifying] = [:]
  var reasoningEffort: ReasoningEffort = .deviceDefault {
    didSet {
      guard reasoningEffort != oldValue else { return }
      updateSettingsSections()
    }
  }
  var workAttitude: WorkAttitude = .deterministic {
    didSet {
      guard workAttitude != oldValue else { return }
      updateSettingsSections()
    }
  }
  var isBotModeEnabled = false {
    didSet {
      guard isBotModeEnabled != oldValue else { return }
      updateSettingsSections()
    }
  }
  var isMemoryEnabled = true {
    didSet {
      guard isMemoryEnabled != oldValue else { return }
      updateSettingsSections()
    }
  }
  var thinkingBudget: Int32 = 131_072 {
    didSet {
      guard thinkingBudget != oldValue else { return }
      updateSettingsSections()
    }
  }
  var searchProvider: WebSearchProvider = .duckDuckGo {
    didSet {
      guard searchProvider != oldValue else { return }
      updateSettingsSections()
    }
  }
  var modelsFolder: String? {
    didSet {
      guard modelsFolder != oldValue else { return }
      updateSettingsSections()
    }
  }
  /// In bytes a second, measured when the folder was chosen.
  var modelsFolderReadSpeed: Double? {
    didSet {
      guard modelsFolderReadSpeed != oldValue else { return }
      updateSettingsSections()
    }
  }
  var remoteProvider: RemoteProvider? {
    didSet {
      guard remoteProvider != oldValue else { return }
      updateSettingsSections()
      updateAccountBalanceVisibility()
      if isViewLoaded, showsModelSpeed {
        viewMoreButton.isHidden = remoteProvider != nil
      }
    }
  }
  var isModelSpeedEnabled = true {
    didSet {
      if isViewLoaded, showsModelSpeed {
        viewMoreButton.isEnabled = isModelSpeedEnabled
      }
    }
  }
  var hostedAccountBalance: String? {
    didSet {
      guard hostedAccountBalance != oldValue, isViewLoaded else { return }
      accountBalanceView.balance = hostedAccountBalance
    }
  }
  var isHostedAccountSignedIn = false {
    didSet {
      guard isHostedAccountSignedIn != oldValue else { return }
      updateSettingsSections()
      updateAccountBalanceVisibility()
    }
  }
  private lazy var scrollView: UIScrollView = {
    let scrollView = UIScrollView(frame: .zero)
    scrollView.alwaysBounceVertical = true
    scrollView.contentInsetAdjustmentBehavior = .never
    #if targetEnvironment(macCatalyst)
      scrollView.showsVerticalScrollIndicator = false
    #endif
    scrollView.showsHorizontalScrollIndicator = false
    scrollView.automaticallyAdjustsScrollIndicatorInsets = false
    scrollView.contentInset = UIEdgeInsets(
      top: Theme.current.individualStackViewItemSpacing, left: 0,
      bottom: Theme.current.individualStackViewItemSpacing, right: 0)
    return scrollView
  }()
  private lazy var stackView: UIStackView = {
    let stackView = UIStackView(frame: .zero)
    stackView.axis = .vertical
    stackView.alignment = .fill
    stackView.spacing = Theme.current.individualStackViewItemSpacing
    return stackView
  }()
  public var promptProcessingLabel: String? {
    get { promptProcessingView.label.text }
    set { promptProcessingView.label.text = newValue }
  }
  public var promptProcessingTitle: String? {
    get { promptProcessingView.titleLabel.text }
    set { promptProcessingView.titleLabel.text = newValue }
  }
  private lazy var promptProcessingView: (view: UIView, titleLabel: UILabel, label: UILabel) =
    makeAverageSpeedItemView(
      title: LocalizedString.forKey("prompt_processing"),
      image: #imageLiteral(resourceName: "prompt-processing-16").withRenderingMode(.alwaysTemplate),
      value: "0.0 tok/s")
  public var tokenGenerationLabel: String? {
    get { tokenGenerationView.label.text }
    set { tokenGenerationView.label.text = newValue }
  }
  public var tokenGenerationTitle: String? {
    get { tokenGenerationView.titleLabel.text }
    set { tokenGenerationView.titleLabel.text = newValue }
  }
  private lazy var tokenGenerationView: (view: UIView, titleLabel: UILabel, label: UILabel) =
    makeAverageSpeedItemView(
      title: LocalizedString.forKey("token_generation"),
      image: #imageLiteral(resourceName: "token-generation-16").withRenderingMode(.alwaysTemplate),
      value: "0.0 tok/s")
  public var performanceTitle: String? {
    get { performanceTitleLabel.text }
    set { performanceTitleLabel.text = newValue }
  }
  private lazy var performanceTitleLabel: UILabel = {
    let label = UILabel(frame: .zero)
    label.text = LocalizedString.forKey("avg_speed")
    label.textColor = .secondaryText
    label.lineBreakMode = .byTruncatingTail
    label.numberOfLines = 1
    FontMetrics.default.scaleFont(.systemFont(ofSize: 13, weight: .semibold), bindTo: label)
    return label
  }()
  private lazy var viewMoreButton: UIButton = {
    let button = UIButton(type: .custom)
    var configuration = UIButton.Configuration.plain()
    configuration.title = LocalizedString.forKey("view_more")
    configuration.image = #imageLiteral(resourceName: "arrow-right-16").withRenderingMode(
      .alwaysTemplate)
    configuration.imagePlacement = .trailing
    configuration.imagePadding = 4
    configuration.baseForegroundColor = .secondaryText
    configuration.contentInsets = NSDirectionalEdgeInsets(
      top: 8, leading: 12, bottom: 8, trailing: 8)
    button.configuration = configuration
    FontMetrics.default.scaleFont(.systemFont(ofSize: 11, weight: .medium), bindTo: button)
    button.setContentCompressionResistancePriority(.required, for: .horizontal)
    // Model Speed runs local models only.
    button.isHidden = remoteProvider != nil
    button.isEnabled = isModelSpeedEnabled
    button.addAction(
      UIAction { [weak self] _ in
        guard let self else { return }
        self.delegate?.settingsSectionsControllerDidRequestModelSpeed(self)
      }, for: .touchUpInside)
    return button
  }()
  private lazy var accountBalanceView: AccountBalanceView = {
    let view = AccountBalanceView()
    view.balance = hostedAccountBalance
    view.isHidden = remoteProvider != .localCode || !isHostedAccountSignedIn
    view.onTopUp = { [weak self] in
      guard let self else { return }
      delegate?.settingsSectionsControllerDidRequestTopUp(self)
    }
    return view
  }()
  private lazy var averageSpeedView: UIView = {
    let view = UIView(frame: .zero)
    view.backgroundColor = .secondaryBackground

    let topDivider = SettingsViewFactory.makeDividerView()
    topDivider.backgroundColor = .primaryBorder
    view.addSubview(topDivider)
    topDivider.snp.makeConstraints { make in
      make.top.leading.trailing.equalToSuperview()
      make.height.equalTo(1)
    }

    let titleView = UIView(frame: .zero)
    let titleIconView = UIImageView(
      image: #imageLiteral(resourceName: "speedometer-20").withRenderingMode(.alwaysTemplate))
    titleIconView.tintColor = .secondaryText
    titleIconView.contentMode = .scaleAspectFit
    titleView.addSubview(titleIconView)
    titleIconView.snp.makeConstraints { make in
      make.leading.equalToSuperview().offset(20)
      make.centerY.equalToSuperview()
      make.size.equalTo(20)
    }

    if showsModelSpeed {
      titleView.addSubview(viewMoreButton)
      viewMoreButton.snp.makeConstraints { make in
        // With the 8pt trailing content inset, the arrow ends 20pt from the edge.
        make.trailing.equalToSuperview().offset(-12)
        make.centerY.equalToSuperview()
      }
    }

    titleView.addSubview(performanceTitleLabel)
    performanceTitleLabel.snp.makeConstraints { make in
      make.leading.equalTo(titleIconView.snp.trailing).offset(4)
      if showsModelSpeed {
        make.trailing.lessThanOrEqualTo(viewMoreButton.snp.leading).offset(-8)
      } else {
        make.trailing.lessThanOrEqualToSuperview().offset(-20)
      }
      make.centerY.equalToSuperview()
    }

    let statsView = UIView(frame: .zero)
    let statsStackView = UIStackView(frame: .zero)
    statsStackView.axis = .horizontal
    statsStackView.alignment = .fill
    statsStackView.distribution = .fill
    statsStackView.spacing = 0
    statsView.addSubview(statsStackView)
    statsStackView.snp.makeConstraints { make in
      make.edges.equalToSuperview()
    }
    let stackTopDivider = SettingsViewFactory.makeDividerView()
    stackTopDivider.backgroundColor = .primaryBorder
    statsView.addSubview(stackTopDivider)
    stackTopDivider.snp.makeConstraints { make in
      make.height.equalTo(1)
      make.top.leading.trailing.equalTo(statsStackView)
    }

    let divider = SettingsViewFactory.makeDividerView()
    divider.backgroundColor = .primaryBorder

    statsStackView.addArrangedSubview(promptProcessingView.view)
    statsStackView.addArrangedSubview(divider)
    statsStackView.addArrangedSubview(tokenGenerationView.view)
    divider.snp.makeConstraints { make in
      make.width.equalTo(1)
    }
    promptProcessingView.view.snp.makeConstraints { make in
      make.width.equalTo(tokenGenerationView.view)
    }

    let contentStackView = UIStackView(
      arrangedSubviews: showsAccountBalance
        ? [accountBalanceView, titleView, statsView] : [titleView, statsView])
    contentStackView.axis = .vertical
    contentStackView.alignment = .fill
    contentStackView.spacing = 0
    view.addSubview(contentStackView)
    contentStackView.snp.makeConstraints { make in
      make.top.equalTo(topDivider.snp.bottom)
      make.leading.trailing.bottom.equalToSuperview()
    }
    titleView.snp.makeConstraints { make in
      make.height.equalTo(56)
    }

    return view
  }()

  init(workspace: SQLiteWorkspace, showsAccountBalance: Bool, showsModelSpeed: Bool) {
    self.workspace = workspace
    self.showsAccountBalance = showsAccountBalance
    self.showsModelSpeed = showsModelSpeed
    self.sections = [
      .whereModelsRun,
      .modelsFolder,
      .reasoningEffort,
      .thinkingBudget,
      .searchProvider,
      .workAttitude,
      .memory,
    ]
  }

  func refreshRemoteProviderConfiguration() {
    updateSettingsSections()
  }

  func loadViewIfNeeded() {
    guard !isViewLoaded else { return }
    isViewLoaded = true
    view.backgroundColor = .secondaryBackground

    view.addSubview(scrollView)
    view.addSubview(averageSpeedView)
    scrollView.addSubview(stackView)
    averageSpeedView.snp.makeConstraints { make in
      make.leading.trailing.bottom.equalToSuperview()
    }
    scrollView.snp.makeConstraints { make in
      make.top.leading.trailing.equalToSuperview()
      make.bottom.equalTo(averageSpeedView.snp.top)
    }
    stackView.snp.makeConstraints { make in
      make.leading.trailing.equalTo(scrollView.contentLayoutGuide).inset(
        Theme.current.individualStackViewItemSpacing)
      make.top.bottom.equalTo(scrollView.contentLayoutGuide)
      make.width.equalTo(scrollView.frameLayoutGuide).offset(
        -Theme.current.individualStackViewItemSpacing * 2)
    }
    #if targetEnvironment(macCatalyst)
      let verticalScrollIndicatorController = VerticalScrollIndicatorController(
        scrollView: scrollView)
      scrollView.delegate = verticalScrollIndicatorController.objCResponder
      self.verticalScrollIndicatorController = verticalScrollIndicatorController
      view.addSubview(verticalScrollIndicatorController.view)
      verticalScrollIndicatorController.view.snp.makeConstraints { make in
        make.top.bottom.trailing.equalTo(scrollView)
        make.width.equalTo(12)
      }
    #endif

    for section in sections {
      let sectionItem = makeSection(section)
      let (sectionViews, sectionViewModifier) = sectionItem.viewModifying.makeViews(
        from: sectionItem)
      sectionViews.forEach { stackView.addArrangedSubview($0) }
      displayingSections[section] = sectionItem
      sectionViewModifiers[section] = sectionViewModifier
    }
  }

  private func makeSection(_ section: SettingsSection) -> SettingsSectionItem {
    switch section {
    case .reasoningEffort:
      return reasoningEffortSection()
    case .workAttitude:
      return workAttitudeSection()
    case .thinkingBudget:
      return thinkingBudgetSection()
    case .searchProvider:
      return searchProviderSection()
    case .whereModelsRun:
      return whereModelsRunSection()
    case .modelsFolder:
      return modelsFolderSection()
    case .memory:
      return memorySection()
    }
  }

  private func updateSettingsSections() {
    guard isViewLoaded else { return }
    for section in sections {
      let sectionItem = makeSection(section)
      guard let displayingSection = displayingSections[section],
        let viewModifier = sectionViewModifiers[section]
      else { continue }
      displayingSections[section] = viewModifier.updateViews(displayingSection, with: sectionItem)
    }
  }

  private func updateAccountBalanceVisibility() {
    guard isViewLoaded else { return }
    accountBalanceView.isHidden = remoteProvider != .localCode || !isHostedAccountSignedIn
  }

  private func reasoningEffortSection() -> SettingsSectionItem {
    SettingsSectionItem(
      settingsItems: [
        SettingsButtonItem(
          value: reasoningEffort,
          showsMenuAsPrimaryAction: true,
          makeButtonsUI: { [weak self] reasoningEffort, button in
            button?.menu = UIMenu(
              children: ReasoningEffort.allCases.map { effort in
                UIAction(
                  title: effort.title, state: reasoningEffort == effort ? .on : .off
                ) { [weak self] _ in
                  guard let self else { return }
                  self.delegate?.settingsSectionsController(
                    self, didReasoningEffortChange: effort)
                }
              })
            button?.setTitle(reasoningEffort.title, for: .normal)
          })
      ], title: LocalizedString.forKey("reasoning_effort"),
      detail: LocalizedString.forKey("reasoning_effort_detail"),
      lookUpKey: "local_code_reasoning_effort_detail_hidden", workspace: workspace)
  }

  private func workAttitudeSection() -> SettingsSectionItem {
    var section = SettingsSectionItem(
      settingsItems: [
        SettingsButtonItem(
          value: workAttitude,
          showsMenuAsPrimaryAction: true,
          makeButtonsUI: { [weak self] workAttitude, button in
            button?.menu = UIMenu(
              children: WorkAttitude.allCases.map { attitude in
                UIAction(
                  title: attitude.title, state: workAttitude == attitude ? .on : .off
                ) { [weak self] _ in
                  guard let self else { return }
                  self.delegate?.settingsSectionsController(
                    self, didWorkAttitudeChange: attitude)
                }
              })
            button?.setTitle(workAttitude.title, for: .normal)
          })
      ], title: LocalizedString.forKey("work_attitude"),
      detail: LocalizedString.forKey("work_attitude_detail"),
      lookUpKey: "local_code_work_attitude_detail_hidden", workspace: workspace)
    section.isHidden = remoteProvider != nil
    return section
  }

  private func memorySection() -> SettingsSectionItem {
    SettingsSectionItem(
      settingsItems: [
        SettingsSwitchItem(
          value: isMemoryEnabled,
          title: LocalizedString.forKey("enable"),
          handleValueChange: { [weak self] value in
            guard let self else { return }
            self.delegate?.settingsSectionsController(self, didMemoryEnabledChange: value)
          })
      ], title: LocalizedString.forKey("memory"),
      detail: LocalizedString.forKey(isBotModeEnabled ? "bot_memory_detail" : "memory_detail"),
      lookUpKey: "local_code_memory_detail_hidden", workspace: workspace)
  }

  private func thinkingBudgetSection() -> SettingsSectionItem {
    var section = SettingsSectionItem(
      settingsItems: [
        SettingsSliderItem(
          title: LocalizedString.forKey("thinking_budget_tokens"), minValue: 0,
          maxValue: 256 * 1024, value: Float(thinkingBudget),
          valueType: .scale,
          customScale: SettingsSliderItem.CustomScale(
            rounded: { ($0 / 256).rounded() * 256 },
            increment: { min(256 * 1024, (($0 / 256).rounded() + 1) * 256) }
          )
        ) { [weak self] value in
          guard let self else { return }
          self.delegate?.settingsSectionsController(
            self, didThinkingBudgetChange: Int32(min(max(Int(value), 0), 256 * 1024)))
        }
      ], title: LocalizedString.forKey("thinking_budget"),
      detail: LocalizedString.forKey("thinking_budget_detail"),
      lookUpKey: "local_code_thinking_budget_detail_hidden", workspace: workspace)
    section.isHidden = remoteProvider != nil
    return section
  }

  private func searchProviderSection() -> SettingsSectionItem {
    let apiKey: String?
    let baseURL: String?
    switch searchProvider {
    case .kagi(let key), .brave(let key):
      apiKey = key
      baseURL = nil
    case .searXNG(let url):
      apiKey = nil
      baseURL = url
    case .duckDuckGo, .sogou, .disabled:
      apiKey = nil
      baseURL = nil
    }
    var apiKeyPlainTextItem = SettingsPlainTextItem(
      leadingText: LocalizedString.forKey("api_key"), trailingText: "")
    var apiKeyItem = SettingsTextFieldItem(
      value: apiKey ?? "",
      placeholderText: LocalizedString.forKey("enter_your_api_key"),
      isSecret: true,
      didChangeText: { [weak self] text in
        guard let self else { return }
        self.delegate?.settingsSectionsController(
          self, didChangeAPIKey: text)
      })
    apiKeyPlainTextItem.isHidden = apiKey == nil
    apiKeyItem.isHidden = apiKey == nil
    var baseURLPlainTextItem = SettingsPlainTextItem(
      leadingText: LocalizedString.forKey("instance_url"), trailingText: "")
    var baseURLItem = SettingsTextFieldItem(
      value: baseURL ?? "", placeholderText: "https://searxng.example.org", keyboardType: .URL,
      didChangeText: { [weak self] text in
        guard let self else { return }
        self.delegate?.settingsSectionsController(self, didChangeSearchBaseURL: text)
      })
    baseURLPlainTextItem.isHidden = baseURL == nil
    baseURLItem.isHidden = baseURL == nil
    return SettingsSectionItem(
      settingsItems: [
        SettingsButtonItem(
          value: searchProvider,
          showsMenuAsPrimaryAction: true,
          makeButtonsUI: { [weak self] searchProvider, button in
            button?.menu = UIMenu(
              children: WebSearchProvider.allCases.map { provider in
                UIAction(
                  title: provider.title,
                  state: searchProvider.identifier == provider.identifier ? .on : .off
                ) { [weak self] _ in
                  guard let self else { return }
                  self.delegate?.settingsSectionsController(
                    self, didSearchProviderChange: provider)
                }
              })
            button?.setTitle(searchProvider.title, for: .normal)
          }),
        apiKeyPlainTextItem,
        apiKeyItem,
        baseURLPlainTextItem,
        baseURLItem,
      ], title: LocalizedString.forKey("search_provider"),
      detail: LocalizedString.forKey("search_provider_detail"),
      lookUpKey: "local_code_search_provider_detail_hidden", workspace: workspace)
  }

  // nil is On Device. The source in use counts as checked even when a thread selected it.
  private func isModelSourceChecked(_ provider: RemoteProvider?) -> Bool {
    provider == remoteProvider
      || workspace.dictionary["where_models_run_\(provider?.rawValue ?? "on_device")", Bool.self]
        == true
  }

  private func whereModelsRunSection() -> SettingsSectionItem {
    // No provider is On Device, which a phone lists too: it goes back to a local model it has.
    let providers: [RemoteProvider?] =
      [nil] + RemoteProvider.allCases.filter { $0.isOffered(in: workspace) }.map(Optional.some)
    let noProviderTitle = LocalizedString.forKey("on_device")
    let selectedProviders = providers.filter(isModelSourceChecked)
    // A section keeps the items it was made with, so every provider has a row, hidden until the
    // provider is checked.
    let statusItems: [any SettingsViewObservable] = RemoteProvider.allCases.map { provider in
      // Cloud Compute's account is the app's. A hidden row asks for none: asking reads the
      // keychain, and the section is made again whenever a setting changes.
      let account =
        provider == .localCode || !selectedProviders.contains(provider)
        ? nil : provider.account(in: workspace)
      let isConnected = provider == .localCode ? isHostedAccountSignedIn : account != nil
      let title: String
      if !isConnected {
        title = provider.title
      } else if account?.authorization.kind == .oauth {
        title = LocalizedString.format(key: "signed_into_x", provider.title)
      } else {
        // The Compatible API names no server, so its row names the host.
        title = LocalizedString.format(
          key: "connected_to_x",
          provider == .openAICompatible
            ? account?.endpoint.baseURL.host ?? provider.title : provider.title)
      }
      // The gear's menu has the account, so Cloud Compute and a signed-out provider have none.
      let accessoryMenu = (account?.authorization.kind).map { authenticationKind in
        let configureTitle: String
        if provider == .openAI {
          configureTitle = LocalizedString.forKey("remote_oauth_openai_action")
        } else if provider == .anthropic && authenticationKind == .oauth {
          configureTitle = LocalizedString.forKey("remote_oauth_anthropic_action")
        } else {
          configureTitle = LocalizedString.forKey("api_key")
        }
        return UIMenu(
          title: provider.title,
          children: [
            UIAction(title: configureTitle) { [weak self] _ in
              guard let self else { return }
              self.delegate?.settingsSectionsController(
                self, didRequest: .configure, forRemoteProvider: provider)
            },
            UIAction(
              title: LocalizedString.forKey(
                authenticationKind == .oauth ? "sign_out" : "remove_api_key"),
              attributes: .destructive
            ) { [weak self] _ in
              guard let self else { return }
              self.delegate?.settingsSectionsController(
                self, didRequest: .signOut, forRemoteProvider: provider)
            },
          ])
      }
      var item = SettingsProviderStatusItem(
        title: title, isConnected: isConnected,
        actionTitle: LocalizedString.forKey(
          provider == .openRouter || provider == .openAICompatible ? "connect" : "sign_in"),
        accessoryMenu: accessoryMenu,
        buttonAction: { [weak self] sourceView in
          guard let self else { return }
          self.delegate?.settingsSectionsController(
            self, didTapRemoteProvider: provider, sourceView: sourceView)
        })
      item.isHidden = !selectedProviders.contains(provider)
      return item
    }
    return SettingsSectionItem(
      settingsItems: [
        SettingsButtonItem(
          value: selectedProviders,
          showsMenuAsPrimaryAction: true,
          makeButtonsUI: { [weak self] selectedProviders, button in
            guard let self else { return }
            // The item keeps this closure from when it was first made, so what is offered is asked
            // for here: the storefront that decides it can arrive after that.
            let offeredProviders: [RemoteProvider?] =
              [nil]
              + RemoteProvider.allCases.filter { $0.isOffered(in: self.workspace) }.map(
                Optional.some)
            button?.menu = UIMenu(
              children: offeredProviders.map { provider in
                UIAction(
                  title: provider?.title ?? noProviderTitle,
                  state: selectedProviders.contains(provider) ? .on : .off
                ) { [weak self, weak button] _ in
                  guard let self, let button else { return }
                  self.delegate?.settingsSectionsController(
                    self, didSelectRemoteProvider: provider, sourceView: button)
                }
              })
            button?.setTitle(
              selectedProviders.map { $0?.title ?? noProviderTitle }.joined(separator: ", "),
              for: .normal)
          })
      ] + statusItems, title: LocalizedString.forKey("where_models_run"),
      detail: LocalizedString.forKey("where_models_run_detail"),
      lookUpKey: "local_code_provider_detail_hidden", workspace: workspace)
  }

  private func modelsFolderSection() -> SettingsSectionItem {
    // Models load from the folder, which an internal drive reads at several GiB a second.
    let gibibyte: Double = 1_024 * 1_024 * 1_024
    // A folder whose bookmark no longer resolves shows as In Local Code App, but keeps its speed.
    let readSpeed = modelsFolder != nil ? modelsFolderReadSpeed : nil
    let warning: SettingsWarning?
    switch readSpeed {
    case .some(let readSpeed) where readSpeed < gibibyte:
      warning = SettingsWarning(text: LocalizedString.forKey("very_slow_drive"), severity: .error)
    case .some(let readSpeed) where readSpeed < 2.5 * gibibyte:
      warning = SettingsWarning(text: LocalizedString.forKey("slow_drive"))
    default:
      warning = nil
    }
    var section = SettingsSectionItem(
      settingsItems: [
        SettingsButtonItem(
          value: modelsFolder, warning: warning, showsMenuAsPrimaryAction: true,
          showsTooltip: true,
          makeButtonsUI: { [weak self] folder, button in
            button?.configuration?.titleLineBreakMode = .byTruncatingHead
            button?.menu = UIMenu(children: [
              UIAction(
                title: LocalizedString.forKey("in_local_code_app"),
                state: folder == nil ? .on : .off
              ) { [weak self] _ in
                guard let self else { return }
                self.delegate?.settingsSectionsControllerDidSelectModelsInApp(self)
              },
              UIAction(title: LocalizedString.forKey("select_a_folder_dot")) { [weak self] _ in
                guard let self else { return }
                self.delegate?.settingsSectionsController(
                  self, didSelectModelsFolder: self.modelsFolder)
              },
            ])
            button?.setTitle(folder ?? LocalizedString.forKey("in_local_code_app"), for: .normal)
          })
      ], title: LocalizedString.forKey("model_folder"),
      detail: LocalizedString.forKey("model_folder_detail"),
      lookUpKey: "local_code_model_folder_detail_hidden", workspace: workspace)
    #if targetEnvironment(macCatalyst)
      section.isHidden = !isModelSourceChecked(nil)
    #else
      // Not on iPad until it is tested with external drives.
      section.isHidden = true
    #endif
    return section
  }

  private func makeAverageSpeedItemView(title: String, image: UIImage, value: String) -> (
    view: UIView, titleLabel: UILabel, label: UILabel
  ) {
    let view = UIView(frame: .zero)
    view.backgroundColor = .secondaryBackground

    let imageView = UIImageView(image: image)
    imageView.tintColor = .senaryText
    imageView.contentMode = .scaleAspectFit
    view.addSubview(imageView)
    imageView.snp.makeConstraints { make in
      make.leading.top.equalToSuperview().offset(16)
      make.size.equalTo(16)
    }

    let titleLabel = UILabel(frame: .zero)
    titleLabel.text = title
    titleLabel.textColor = .senaryText
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.numberOfLines = 1
    FontMetrics.default.scaleFont(.systemFont(ofSize: 11, weight: .regular), bindTo: titleLabel)
    view.addSubview(titleLabel)
    titleLabel.snp.makeConstraints { make in
      make.leading.equalTo(imageView.snp.trailing).offset(4)
      make.trailing.lessThanOrEqualToSuperview().offset(-16)
      make.centerY.equalTo(imageView)
    }

    let valueLabel = UILabel(frame: .zero)
    valueLabel.text = value
    valueLabel.textColor = .secondaryText
    valueLabel.lineBreakMode = .byTruncatingTail
    valueLabel.numberOfLines = 1
    FontMetrics.default.scaleFont(
      .monospacedDigitSystemFont(ofSize: 21, weight: .semibold), bindTo: valueLabel)
    view.addSubview(valueLabel)
    valueLabel.snp.makeConstraints { make in
      make.top.equalTo(imageView.snp.bottom).offset(8)
      make.leading.trailing.bottom.equalToSuperview().inset(16)
    }

    return (view, titleLabel, valueLabel)
  }
}

extension SettingsSectionsController: LightweightViewControllable {}
