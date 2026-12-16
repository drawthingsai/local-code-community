import Components
import Localization
import RemoteAPI
import SnapKit
import Style
import UIKit

protocol RemoteProviderConfigurationViewControllerDelegate: AnyObject {
  func didTapClose()
  /// Continue under OpenAI's one-time code, or Sign in with Claude.
  func didTapSignIn()
  /// The one-time code's card, which copies the code again.
  func didTapCopyCode()
  func didTapContinue(authorizationCode: String)
  func didTapSave(model: String, apiKey: String)
  func didTapRemove()
  func didSelect(method: RemoteProviderConfigurationViewController.Method)
}

/// The sheet that signs in to OpenAI or Anthropic, or takes an API key for Anthropic or
/// OpenRouter.
final class RemoteProviderConfigurationViewController: UIViewController, EscapeKeyDismissible {
  /// How Anthropic is connected, by the tabs at the top.
  enum Method {
    case account
    case apiKey
  }

  enum State: Equatable {
    /// OpenAI's one-time code, nil while it is requested.
    case deviceCode(String?)
    /// The browser has OpenAI's sign-in. Only Cancel is left here.
    case waiting
    /// A Claude account, before the browser opens.
    case account
    /// The browser has the Claude sign-in, whose code can be pasted here.
    case authorizationCode
    case apiKey
  }

  weak var delegate: RemoteProviderConfigurationViewControllerDelegate?

  var state: State {
    didSet {
      guard state != oldValue, isViewLoaded else { return }
      updateState()
      updatePreferredContentSize()
    }
  }

  /// Under the model field, until the model changes.
  var modelError: String? {
    didSet {
      modelFieldController.error = modelError
      updatePreferredContentSize()
    }
  }

  /// Under the API key field, until the key changes.
  var apiKeyError: String? {
    didSet {
      apiKeyFieldController.error = apiKeyError
      updatePreferredContentSize()
    }
  }

  private let provider: RemoteProvider
  private let model: String
  /// Nil leaves the model field out.
  private let modelPlaceholder: String?
  /// Sign out, or Remove API Key. Nil while there is no account to remove.
  private let removeTitle: String?

  override var keyCommands: [UIKeyCommand]? {
    let command = UIKeyCommand(
      input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(dismissWithEscape))
    command.wantsPriorityOverSystemBehavior = true
    return [command]
  }

  private lazy var closeButton: UIButton = {
    let button = UIButton(type: .custom)
    var configuration = UIButton.Configuration.filled()
    configuration.cornerStyle = .capsule
    configuration.background.backgroundColor = .clear
    configuration.baseForegroundColor = .senaryText
    configuration.image = #imageLiteral(resourceName: "close-16").withRenderingMode(
      .alwaysTemplate)
    configuration.contentInsets = .zero
    button.configuration = configuration
    button.configurationUpdateHandler = {
      guard var configuration = $0.configuration else { return }
      configuration.background.backgroundColor =
        $0.isHighlighted || $0.state.contains(.focused) ? .quinaryBackground : .clear
      $0.configuration = configuration
    }
    button.addAction(
      UIAction { [weak self] _ in
        self?.delegate?.didTapClose()
      }, for: .touchUpInside)
    return button
  }()

  private lazy var titleLabel: UILabel = {
    let label = UILabel()
    label.text =
      provider == .openAI ? LocalizedString.forKey("remote_oauth_openai_title") : provider.title
    label.textColor = .primaryText
    FontMetrics.default.scaleFont(.systemFont(ofSize: 15, weight: .medium), bindTo: label)
    return label
  }()

  private lazy var methodControl: UISegmentedControl = {
    let control = UISegmentedControl(items: [
      LocalizedString.forKey("claude_account"), LocalizedString.forKey("api_key"),
    ])
    // Only Anthropic takes either an account or a key.
    control.isHidden = provider != .anthropic
    control.addAction(
      UIAction { [weak self] action in
        guard let self, let control = action.sender as? UISegmentedControl else { return }
        delegate?.didSelect(method: control.selectedSegmentIndex == 1 ? .apiKey : .account)
      }, for: .valueChanged)
    return control
  }()

  private lazy var detailLabel: UILabel = {
    let label = UILabel()
    label.textColor = .tertiaryText
    label.numberOfLines = 0
    FontMetrics.default.scaleFont(.systemFont(ofSize: 14, weight: .light), bindTo: label)
    return label
  }()

  private lazy var codeCaptionLabel: UILabel = {
    let label = UILabel()
    label.text = LocalizedString.forKey("one_time_code")
    label.textColor = .secondaryText
    FontMetrics.default.scaleFont(.systemFont(ofSize: 11, weight: .medium), bindTo: label)
    return label
  }()

  private lazy var copiedButton: UIButton = {
    // A label with a check before it; nothing to tap.
    let button = UIButton(type: .custom)
    var configuration = UIButton.Configuration.plain()
    configuration.title = LocalizedString.forKey("copied")
    configuration.image = UIImage(imageLiteralResourceName: "check-16").withTintColor(
      .shadePalette(for: .green))
    configuration.imagePadding = 2
    configuration.baseBackgroundColor = .clear
    configuration.baseForegroundColor = .shadePalette(for: .green)
    configuration.contentInsets = .zero
    button.configuration = configuration
    button.isUserInteractionEnabled = false
    FontMetrics.default.scaleFont(.systemFont(ofSize: 11, weight: .medium), bindTo: button)
    return button
  }()

  private lazy var codeLabel: UILabel = {
    let label = UILabel()
    label.textColor = .primaryText
    label.adjustsFontSizeToFitWidth = true
    label.minimumScaleFactor = 0.5
    FontMetrics.default.scaleFont(
      .monospacedSystemFont(ofSize: 24, weight: .semibold), bindTo: label)
    return label
  }()

  private lazy var codeIndicator: UIActivityIndicatorView = {
    let indicator = UIActivityIndicatorView(style: .medium)
    indicator.color = .septenaryText
    indicator.hidesWhenStopped = true
    return indicator
  }()

  private lazy var codeCopyButton: UIButton = {
    // The whole card, under its labels. An authenticator's code can take the one-time code's place
    // on the pasteboard, so a tap copies it again.
    let button = UIButton(type: .custom)
    var configuration = UIButton.Configuration.plain()
    configuration.baseBackgroundColor = .clear
    configuration.background.cornerRadius = 16
    button.configuration = configuration
    // What the card shows are its siblings, so the button says what it does itself.
    button.accessibilityLabel = LocalizedString.forKey("copy")
    button.configurationUpdateHandler = {
      guard var configuration = $0.configuration else { return }
      configuration.background.backgroundColor = $0.isHighlighted ? .quinaryBackground : .clear
      $0.configuration = configuration
    }
    button.addAction(
      UIAction { [weak self] _ in
        guard let self else { return }
        delegate?.didTapCopyCode()
        // Copied! is on already, so it comes back in to say so again.
        copiedButton.alpha = 0
        UIView.animate(
          withDuration: 0.2, delay: 0,
          options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]
        ) {
          self.copiedButton.alpha = 1
        }
      }, for: .touchUpInside)
    return button
  }()

  private lazy var codeCardView: UIView = {
    let view = BorderView.defaultBorderView(cornerRadius: 16)
    view.backgroundColor = .tertiaryBackground
    view.addSubview(codeCopyButton)
    view.addSubview(codeCaptionLabel)
    view.addSubview(copiedButton)
    view.addSubview(codeLabel)
    view.addSubview(codeIndicator)
    codeCopyButton.snp.makeConstraints { make in
      make.edges.equalToSuperview()
    }
    codeCaptionLabel.snp.makeConstraints { make in
      make.top.leading.equalToSuperview().inset(16)
    }
    copiedButton.snp.makeConstraints { make in
      make.centerY.equalTo(codeCaptionLabel)
      make.trailing.equalToSuperview().inset(16)
    }
    codeLabel.snp.makeConstraints { make in
      make.top.equalTo(codeCaptionLabel.snp.bottom).offset(8)
      make.leading.trailing.bottom.equalToSuperview().inset(16)
      make.height.greaterThanOrEqualTo(32)
    }
    codeIndicator.snp.makeConstraints { make in
      make.leading.centerY.equalTo(codeLabel)
    }
    return view
  }()

  private lazy var messageLabel: UILabel = {
    let label = UILabel()
    label.textColor = .septenaryText
    label.numberOfLines = 0
    FontMetrics.default.scaleFont(.systemFont(ofSize: 12), bindTo: label)
    return label
  }()

  private lazy var modelFieldController = FormFieldController(
    caption: LocalizedString.forKey("model"), placeholder: modelPlaceholder ?? "", text: model,
    isSecret: false)

  private lazy var apiKeyFieldController = FormFieldController(
    caption: LocalizedString.forKey("api_key"),
    placeholder: LocalizedString.forKey("remote_api_key_placeholder"), text: "", isSecret: true)

  private lazy var authorizationCodeFieldController = FormFieldController(
    caption: LocalizedString.forKey("authorization_code"),
    placeholder: LocalizedString.forKey("remote_oauth_code_placeholder"), text: "",
    isSecret: false)

  private lazy var removeButton: UIButton = {
    let button = UIButton(type: .custom)
    var configuration = UIButton.Configuration.plain()
    configuration.title = removeTitle
    configuration.titleLineBreakMode = .byTruncatingTail
    configuration.baseBackgroundColor = .clear
    configuration.baseForegroundColor = .shadePalette(for: .red)
    configuration.contentInsets = .init(top: 8, leading: 8, bottom: 8, trailing: 8)
    button.configuration = configuration
    FontMetrics.default.scaleFont(.systemFont(ofSize: 14, weight: .medium), bindTo: button)
    button.isHidden = removeTitle == nil
    button.addAction(
      UIAction { [weak self] _ in
        self?.delegate?.didTapRemove()
      }, for: .touchUpInside)
    return button
  }()

  private lazy var cancelButton: UIButton = {
    let button = UIButton(type: .custom)
    var configuration = UIButton.Configuration.filled()
    configuration.title = LocalizedString.forKey("cancel")
    configuration.titleAlignment = .center
    configuration.titleLineBreakMode = .byTruncatingTail
    configuration.cornerStyle = .capsule
    configuration.background.backgroundColor = .nonaryFill
    configuration.background.strokeWidth = 1
    configuration.background.strokeColor = .primaryBorder
    configuration.baseForegroundColor = .octonaryText
    configuration.contentInsets = .init(top: 8, leading: 16, bottom: 8, trailing: 16)
    button.configuration = configuration
    FontMetrics.default.scaleFont(.systemFont(ofSize: 14, weight: .medium), bindTo: button)
    button.addAction(
      UIAction { [weak self] _ in
        self?.delegate?.didTapClose()
      }, for: .touchUpInside)
    return button
  }()

  private lazy var primaryButton: UIButton = {
    let button = UIButton(type: .custom)
    var configuration = UIButton.Configuration.filled()
    configuration.titleAlignment = .center
    // One line, so the button is as wide as its title and a narrow sheet does not wrap it.
    configuration.titleLineBreakMode = .byTruncatingTail
    configuration.cornerStyle = .capsule
    configuration.background.backgroundColor = .primaryFill
    configuration.baseForegroundColor = .nonaryText
    configuration.imagePlacement = .trailing
    configuration.imagePadding = 6
    configuration.contentInsets = .init(top: 8, leading: 16, bottom: 8, trailing: 16)
    button.configuration = configuration
    FontMetrics.default.scaleFont(.systemFont(ofSize: 14, weight: .medium), bindTo: button)
    button.addAction(
      UIAction { [weak self] _ in
        guard let self else { return }
        switch state {
        case .deviceCode, .account:
          delegate?.didTapSignIn()
        case .authorizationCode:
          delegate?.didTapContinue(authorizationCode: authorizationCodeFieldController.text)
        case .apiKey:
          delegate?.didTapSave(
            model: modelFieldController.text, apiKey: apiKeyFieldController.text)
        case .waiting:
          break
        }
      }, for: .touchUpInside)
    return button
  }()

  private lazy var buttonStack: UIStackView = {
    let stackView = UIStackView(arrangedSubviews: [cancelButton, primaryButton])
    stackView.axis = .horizontal
    stackView.spacing = 8
    return stackView
  }()

  /// Scrolls where the sheet gets less height than what it shows, as with the keyboard up on a
  /// small phone.
  private lazy var scrollView = UIScrollView()

  /// Everything the sheet shows, whose height is the sheet's.
  private lazy var contentView = UIView()
  private var removeButtonAboveConstraint: Constraint?

  init(
    provider: RemoteProvider, state: State, model: String, modelPlaceholder: String?,
    removeTitle: String?
  ) {
    self.provider = provider
    self.state = state
    self.model = model
    self.modelPlaceholder = modelPlaceholder
    self.removeTitle = removeTitle
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) {
    fatalError()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .secondaryBackground
    view.addSubview(scrollView)
    scrollView.addSubview(contentView)
    contentView.addSubview(closeButton)
    contentView.addSubview(titleLabel)
    let titleDivider = SettingsViewFactory.makeDividerView()
    contentView.addSubview(titleDivider)
    let contentStack = UIStackView(arrangedSubviews: [
      methodControl, detailLabel, codeCardView, messageLabel, modelFieldController.view,
      apiKeyFieldController.view, authorizationCodeFieldController.view,
    ])
    contentStack.axis = .vertical
    contentStack.spacing = 16
    contentView.addSubview(contentStack)
    contentView.addSubview(removeButton)
    contentView.addSubview(buttonStack)

    scrollView.snp.makeConstraints { make in
      make.top.leading.trailing.equalToSuperview()
      make.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
    }
    contentView.snp.makeConstraints { make in
      make.edges.equalTo(scrollView.contentLayoutGuide)
      make.width.equalTo(scrollView.frameLayoutGuide)
    }
    closeButton.snp.makeConstraints { make in
      make.top.equalToSuperview().offset(10)
      make.trailing.equalToSuperview().inset(14)
      make.size.equalTo(32)
    }
    titleLabel.snp.makeConstraints { make in
      make.leading.equalToSuperview().inset(24)
      make.centerY.equalTo(closeButton)
      make.trailing.lessThanOrEqualTo(closeButton.snp.leading).offset(-12)
    }
    titleDivider.snp.makeConstraints { make in
      make.top.equalToSuperview().offset(52)
      make.leading.trailing.equalToSuperview()
      make.height.equalTo(1)
    }
    contentStack.snp.makeConstraints { make in
      make.top.equalTo(titleDivider.snp.bottom).offset(20)
      make.leading.trailing.equalToSuperview().inset(24)
    }
    buttonStack.snp.makeConstraints { make in
      // Right under the content, by this fallback, unless the remove button is in between.
      make.top.equalTo(contentStack.snp.bottom).offset(20).priority(.low)
      make.leading.greaterThanOrEqualToSuperview().inset(16)
      make.trailing.bottom.equalToSuperview().inset(16)
      make.height.greaterThanOrEqualTo(40)
    }
    removeButton.snp.makeConstraints { make in
      make.leading.equalToSuperview().inset(16)
      make.trailing.lessThanOrEqualToSuperview().inset(16)
      make.top.greaterThanOrEqualTo(contentStack.snp.bottom).offset(12)
      // Beside the other two, by this fallback, where the three fit in a row.
      make.centerY.equalTo(buttonStack).priority(.low)
      removeButtonAboveConstraint = make.bottom.equalTo(buttonStack.snp.top).constraint
    }
    removeButtonAboveConstraint?.deactivate()
    updateState()
    updatePreferredContentSize()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    // Text wraps at the width the sheet was given, which is what its height goes by.
    updatePreferredContentSize()
  }

  @objc func dismissWithEscape() {
    delegate?.didTapClose()
  }

  private func updateState() {
    var primaryTitle: String?
    var primaryImage: UIImage?
    var isCodeCardHidden = true
    var isMessageHidden = true
    var isModelFieldHidden = true
    var isAPIKeyFieldHidden = true
    var isAuthorizationCodeFieldHidden = true
    switch state {
    case .deviceCode(let code):
      detailLabel.text = provider.configurationDetail
      isCodeCardHidden = false
      codeLabel.text = code
      copiedButton.isHidden = code == nil
      codeCopyButton.isEnabled = code != nil
      if let code {
        codeIndicator.stopAnimating()
        messageLabel.text = LocalizedString.format(key: "remote_oauth_device_message", code)
        isMessageHidden = false
      } else {
        codeIndicator.startAnimating()
      }
      primaryTitle = LocalizedString.forKey("continue")
      primaryImage = UIImage(imageLiteralResourceName: "arrow-right-16")
      primaryButton.isEnabled = code != nil
    case .waiting:
      isCodeCardHidden = false
      messageLabel.text = LocalizedString.forKey("waiting_for_browser_sign_in_detail")
      isMessageHidden = false
    case .account:
      methodControl.selectedSegmentIndex = 0
      detailLabel.text = LocalizedString.forKey("claude_account_sign_in_detail")
      primaryTitle = LocalizedString.forKey("remote_oauth_anthropic_action")
      primaryImage = UIImage(imageLiteralResourceName: "arrow-right-16")
      primaryButton.isEnabled = true
    case .authorizationCode:
      methodControl.selectedSegmentIndex = 0
      detailLabel.text = LocalizedString.forKey("remote_oauth_anthropic_message")
      isAuthorizationCodeFieldHidden = false
      primaryTitle = LocalizedString.forKey("continue")
      primaryButton.isEnabled = true
    case .apiKey:
      methodControl.selectedSegmentIndex = 1
      // Anthropic's own detail asks for a model too, which only onboarding's sheet has a field for.
      detailLabel.text =
        provider == .anthropic && modelPlaceholder == nil
        ? LocalizedString.forKey("anthropic_api_key_detail") : provider.configurationDetail
      isModelFieldHidden = modelPlaceholder == nil
      isAPIKeyFieldHidden = false
      primaryTitle = LocalizedString.forKey("save")
      primaryButton.isEnabled = true
    }
    codeCardView.isHidden = isCodeCardHidden
    messageLabel.isHidden = isMessageHidden
    modelFieldController.view.isHidden = isModelFieldHidden
    apiKeyFieldController.view.isHidden = isAPIKeyFieldHidden
    authorizationCodeFieldController.view.isHidden = isAuthorizationCodeFieldHidden
    primaryButton.configuration?.title = primaryTitle
    primaryButton.configuration?.image = primaryImage?.withTintColor(.nonaryText)
    primaryButton.isHidden = primaryTitle == nil
    primaryButton.alpha = primaryButton.isEnabled ? 1 : 0.5
  }

  private func updatePreferredContentSize() {
    guard isViewLoaded else { return }
    let width = min(view.bounds.width, 430)
    // The remove button goes above the other two where the three do not fit in a row, as on a
    // phone with a longer title or translation, so none of them is cut short.
    removeButtonAboveConstraint?.isActive =
      !removeButton.isHidden
      && removeButton.intrinsicContentSize.width + 8
        + buttonStack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width
        > width - 32
    let height = contentView.systemLayoutSizeFitting(
      CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
      withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
    ).height
    guard preferredContentSize.height != height else { return }
    preferredContentSize = CGSize(width: 430, height: height)
    // On a phone the sheet is as tall as its content.
    sheetPresentationController?.animateChanges {
      sheetPresentationController?.invalidateDetents()
    }
  }
}
