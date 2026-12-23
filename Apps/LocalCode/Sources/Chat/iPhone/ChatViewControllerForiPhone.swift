import Components
import ProjectHistoryManager
import SnapKit
import Style
import UIKit

/// The phone layout: one full-screen conversation. `ChatWorkflow` presents the projects / settings /
/// kit panel over it from the leading edge. An unfolded iPhone Duo held wide has that panel beside
/// the conversation instead.
final class ChatViewControllerForiPhone: UIViewController, ChatViewControllable {
  /// Before iOS 26, hides the transcript behind the status bar and project bar, fading out just
  /// below the bar. From iOS 26 the transcript runs on under them, in the scroll view's soft top
  /// edge effect.
  private final class TopFadeView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }

    override func layoutSubviews() {
      super.layoutSubviews()
      updateGradient()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
      super.traitCollectionDidChange(previousTraitCollection)
      updateGradient()
    }

    private func updateGradient() {
      guard let gradientLayer = layer as? CAGradientLayer else { return }
      let color = UIColor.tertiaryBackground.resolvedColor(with: traitCollection)
      gradientLayer.colors = [
        color.cgColor, color.cgColor, color.withAlphaComponent(0).cgColor,
      ]
      let height = max(bounds.height, 1)
      gradientLayer.locations = [0, NSNumber(value: Double(max(height - 20, 0) / height)), 1]
    }
  }

  weak var delegate: ChatViewControllableDelegate?
  var isBotModeEnabled = false
  var isReduceReasoningAnimationEnabled = false {
    didSet {
      guard isReduceReasoningAnimationEnabled != oldValue, isViewLoaded else { return }
      for case let cell as ProjectHistoryAssistantThinkViewCell
        in projectHistoryCollectionView.visibleCells
      {
        cell.isReduceReasoningAnimationEnabled = isReduceReasoningAnimationEnabled
      }
    }
  }
  private(set) var localPathResolver: LocalPathResolver?
  /// Whether settings stays away when it could sit beside the chat, because it was put away
  /// there. `ChatWorkflow` keeps the choice.
  var hidesSettingsBeside = false
  /// Whether settings sits beside the chat.
  private(set) var isSettingsBeside = false
  /// An unfolded iPhone Duo held wide has room for settings beside the chat. Turned upright it
  /// goes back to bars along the top, and to the layout of any other phone with them.
  private(set) var canShowSettingsBeside = false
  private var settingsWidth = settingsBesideWidth
  /// How wide settings is beside the chat with the phone open flat: as wide as it is over the
  /// chat on a 402 pt wide iPhone, which shows its title in full. Like the leading column the
  /// system gives a split view on this display, which is 320 pt, it stops well short of the fold.
  private static let settingsBesideWidth: CGFloat = 354

  private let chatInputController: ChatInputController
  private let projectBarController: ProjectBarController
  private let emptyBannerController: EmptyBannerController
  /// Once it has been beside the chat, settings waits off the leading edge while away, so a turn of
  /// the phone slides it out and back in with the rest of the layout, until
  /// `removeSettingsViewController` takes it out to present it over the chat.
  private let settingsViewController: UIViewController
  private var chatContainerLeadingConstraint: Constraint?
  private var backgroundViewTopConstraint: Constraint?
  private var statusBarBackgroundViewHeightConstraint: Constraint?
  private var onboardingViewController: OnboardingViewController?
  private var chatBannerView: UIView?
  private var projectHistoryItems = [ProjectHistoryItem]()
  private var actionableMessageItem: ProjectHistoryItem?
  private var queuedItems = [ProjectQueuedItem]()
  private var nextProjectHistoryItemId = 0
  private var queuedItemsViewBottomConstraint: Constraint?
  private var chatBannerBottomToQueueConstraint: Constraint?
  private var chatInputHorizontalConstraint: Constraint?
  private var keyboardAppearanceMonitor: KeyboardAppearanceMonitor? = nil
  /// How long the turn of the phone that is under way takes.
  private var turnDuration: TimeInterval?
  private var sideBarWidth: CGFloat = 0

  /// Its layout margins hold its safe area, and the chat lays out in those. See
  /// `updateChatSafeArea`.
  private lazy var chatContainerView: UIView = {
    let view = UIView(frame: .zero)
    view.insetsLayoutMarginsFromSafeArea = false
    view.layoutMargins = .zero
    return view
  }()
  /// Runs down the edge of the chat that meets settings, while settings is presented over the
  /// chat or sits beside it. It is above the chat, whose top goes under the bars.
  private lazy var settingsBorderView: UIView = {
    let view = UIView(frame: .zero)
    view.alpha = 0
    view.backgroundColor = .primaryBorder
    view.isUserInteractionEnabled = false
    return view
  }()
  /// Keeps the chat in its own color below the status bar while settings is presented.
  private lazy var backgroundView: UIView = {
    let view = UIView(frame: .zero)
    view.alpha = 0
    view.backgroundColor = .tertiaryBackground
    view.isUserInteractionEnabled = false
    return view
  }()
  private lazy var queuedItemsStackView: UIStackView = {
    let stackView = UIStackView(frame: .zero)
    stackView.axis = .vertical
    stackView.spacing = 2
    stackView.alignment = .fill
    stackView.distribution = .fill
    return stackView
  }()
  private lazy var queuedItemsView: UIView = {
    let view = BorderView.defaultBorderView(cornerRadius: 20)
    view.borderColor = .duodenaryBorder
    view.layer.borderWidth = 0.5
    view.backgroundColor = .novemdecenaryBackground
    view.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
    view.clipsToBounds = true
    view.addSubview(queuedItemsStackView)
    queuedItemsStackView.snp.makeConstraints { make in
      make.top.equalToSuperview().inset(8)
      make.trailing.equalToSuperview().inset(8)
      make.leading.equalToSuperview().inset(16)
      make.bottom.equalToSuperview().inset(7.5)
    }
    return view
  }()
  private lazy var projectHistoryCollectionView: UICollectionView = {
    let collectionView = UICollectionView(
      frame: .zero, collectionViewLayout: Self.projectHistoryCollectionViewLayout())
    collectionView.backgroundColor = .clear
    collectionView.alwaysBounceVertical = true
    // On the phone the keyboard covers most of the chat; any scroll puts it away.
    collectionView.keyboardDismissMode = .onDrag
    collectionView.showsHorizontalScrollIndicator = false
    collectionView.automaticallyAdjustsScrollIndicatorInsets = false
    collectionView.contentInsetAdjustmentBehavior = .never
    // A window resize measures rows before they take the new width, so a markdown image still
    // has its old size then. Its text view resizes the image afterwards; re-measure the row.
    collectionView.selfSizingInvalidation = .enabledIncludingConstraints
    collectionView.register(
      ProjectHistoryAssistantViewCell.self,
      forCellWithReuseIdentifier: ProjectHistoryAssistantViewCell.reusableIdentifier)
    collectionView.register(
      ProjectHistoryAssistantThinkViewCell.self,
      forCellWithReuseIdentifier: ProjectHistoryAssistantThinkViewCell.reusableIdentifier)
    collectionView.register(
      ProjectHistoryUserViewCell.self,
      forCellWithReuseIdentifier: ProjectHistoryUserViewCell.reusableIdentifier)
    collectionView.register(
      ProjectHistoryActionableMessageViewCell.self,
      forCellWithReuseIdentifier: ProjectHistoryActionableMessageViewCell.reusableIdentifier)
    return collectionView
  }()
  private lazy var projectHistoryContentInsetController = ContentInsetController(
    scrollView: projectHistoryCollectionView)
  private let projectHistoryBottomFadeController = ProjectHistoryBottomFadeController()
  private lazy var projectHistoryCollectionViewDiffableDataSource =
    UICollectionViewDiffableDataSource<Int, ProjectHistoryItem.ItemIdentifier>(
      collectionView: projectHistoryCollectionView
    ) { [weak self] collectionView, indexPath, item in
      guard let self else { return nil }
      let projectHistoryItem: ProjectHistoryItem
      if item.type == .actionableMessageItem {
        guard let actionableMessageItem else { return nil }
        projectHistoryItem = actionableMessageItem
      } else {
        projectHistoryItem = projectHistoryItems[indexPath.item]
      }
      switch projectHistoryItem {
      case .actionableMessageItem(_, let message):
        let cell =
          collectionView.dequeueReusableCell(
            withReuseIdentifier: ProjectHistoryActionableMessageViewCell.reusableIdentifier,
            for: indexPath) as! ProjectHistoryActionableMessageViewCell
        cell.viewModel = message
        return cell
      case .assistant(_, let text, let datetime, let duration, let changedFiles):
        let cell =
          collectionView.dequeueReusableCell(
            withReuseIdentifier: ProjectHistoryAssistantViewCell.reusableIdentifier,
            for: indexPath) as! ProjectHistoryAssistantViewCell
        cell.localPathResolver = localPathResolver
        cell.text = text
        cell.setDatetime(datetime, duration: duration)
        cell.changedFiles = changedFiles
        cell.delegate = self
        return cell
      case .assistantIncomplete(_, let text, let datetime):
        let cell =
          collectionView.dequeueReusableCell(
            withReuseIdentifier: ProjectHistoryAssistantViewCell.reusableIdentifier,
            for: indexPath) as! ProjectHistoryAssistantViewCell
        cell.localPathResolver = localPathResolver
        cell.text = text
        cell.setDatetime(datetime, duration: 0, isIncomplete: true)
        cell.changedFiles = ChangedFiles()
        cell.delegate = self
        return cell
      case .assistantThink(_, let text, let thinking, let output, let mode):
        let cell =
          collectionView.dequeueReusableCell(
            withReuseIdentifier: ProjectHistoryAssistantThinkViewCell.reusableIdentifier,
            for: indexPath) as! ProjectHistoryAssistantThinkViewCell
        cell.localPathResolver = localPathResolver
        cell.setLinkDelegate(self)
        cell.isReduceReasoningAnimationEnabled = isReduceReasoningAnimationEnabled
        cell.viewModel = ProjectHistoryAssistantThinkViewCell.ViewModel(
          temporary: text, thinking: thinking, output: output, mode: mode)
        return cell
      case .user(_, let text, let datetime):
        let cell =
          collectionView.dequeueReusableCell(
            withReuseIdentifier: ProjectHistoryUserViewCell.reusableIdentifier,
            for: indexPath) as! ProjectHistoryUserViewCell
        cell.localPathResolver = localPathResolver
        cell.text = text
        cell.datetime = datetime
        cell.delegate = self
        return cell
      }
    }
  private lazy var topFadeView: TopFadeView = {
    let view = TopFadeView(frame: .zero)
    view.isUserInteractionEnabled = false
    return view
  }()
  /// Covers the transcript under the status bar in the settings color while settings is presented.
  private lazy var statusBarBackgroundView: UIView = {
    let view = UIView(frame: .zero)
    view.alpha = 0
    view.backgroundColor = .primaryBackground
    view.isUserInteractionEnabled = false
    return view
  }()
  private lazy var screenEdgePanGestureRecognizer: UIScreenEdgePanGestureRecognizer = {
    let screenEdgePanGestureRecognizer = UIScreenEdgePanGestureRecognizer(
      target: self, action: #selector(screenEdgePan(_:)))
    screenEdgePanGestureRecognizer.edges = [.left]
    return screenEdgePanGestureRecognizer
  }()

  init(
    chatInputController: ChatInputController, projectBarController: ProjectBarController,
    emptyBannerController: EmptyBannerController, settingsViewController: UIViewController
  ) {
    self.chatInputController = chatInputController
    self.projectBarController = projectBarController
    self.emptyBannerController = emptyBannerController
    self.settingsViewController = settingsViewController
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "Local Code"
    view.backgroundColor = .tertiaryBackground
    view.addGestureRecognizer(screenEdgePanGestureRecognizer)
    view.addSubview(backgroundView)
    backgroundView.snp.makeConstraints { make in
      make.leading.trailing.bottom.equalToSuperview()
      backgroundViewTopConstraint = make.top.equalToSuperview().constraint
    }

    view.addSubview(chatContainerView)
    chatContainerView.snp.makeConstraints { make in
      make.top.bottom.trailing.equalToSuperview()
      // Settings beside the chat on an unfolded iPhone Duo sets this. A fold narrows the window
      // a moment before settings goes away, and for that moment the chat keeps the width its
      // content needs.
      chatContainerLeadingConstraint =
        make.leading.equalToSuperview().priority(.required.advanced(by: -1)).constraint
    }
    view.addSubview(settingsBorderView)
    settingsBorderView.snp.makeConstraints { make in
      make.leading.equalTo(chatContainerView)
      make.top.equalTo(backgroundView)
      make.bottom.equalToSuperview()
      make.width.equalTo(1)
    }
    chatInputController.addAttachmentDropInteraction(to: chatContainerView)
    chatInputController.setAttachmentDropDelegate(of: projectHistoryCollectionView)

    chatContainerView.addSubview(projectHistoryCollectionView)
    chatContainerView.addSubview(projectHistoryContentInsetController.view)
    if #available(iOS 26.0, *) {
      // The transcript scrolls on to the top of the display, under the project bar and the
      // status bar, and softens as it goes under them.
      let edgeElementContainerInteraction = UIScrollEdgeElementContainerInteraction()
      edgeElementContainerInteraction.scrollView = projectHistoryCollectionView
      edgeElementContainerInteraction.edge = .top
      projectBarController.view.addInteraction(edgeElementContainerInteraction)
      projectHistoryCollectionView.topEdgeEffect.style = .soft
    } else {
      chatContainerView.addSubview(topFadeView)
    }
    chatContainerView.addSubview(statusBarBackgroundView)
    chatContainerView.addSubview(queuedItemsView)
    chatContainerView.addSubview(chatInputController.view)
    chatContainerView.addSubview(projectBarController.view)
    projectHistoryCollectionView.delegate = self
    // A tap in the conversation also puts the keyboard away; links and buttons still get it.
    let dismissKeyboardTap = UITapGestureRecognizer(
      target: self, action: #selector(dismissKeyboard))
    dismissKeyboardTap.cancelsTouchesInView = false
    projectHistoryCollectionView.addGestureRecognizer(dismissKeyboardTap)

    projectBarController.view.snp.makeConstraints { make in
      make.top.equalTo(chatContainerView.layoutMarginsGuide).offset(8)
      make.leading.trailing.equalTo(chatContainerView.layoutMarginsGuide).inset(16)
    }
    // At rest the input sits on the safe area, 16pt in from the sides; over the keyboard it sits
    // 8pt above it and widens to 8pt from the sides.
    chatInputController.view.snp.makeConstraints { make in
      chatInputHorizontalConstraint =
        make.leading.trailing.equalTo(chatContainerView.layoutMarginsGuide).inset(16).constraint
      make.bottom.equalTo(chatContainerView.layoutMarginsGuide).priority(.high)
      make.bottom.lessThanOrEqualTo(view.keyboardLayoutGuide.snp.top).offset(-8)
    }
    if #available(iOS 17.0, *) {
      // Without a keyboard the guide's top is the bottom edge rather than the safe area, so the
      // input can rest on the safe area. Earlier systems keep it 8pt above.
      view.keyboardLayoutGuide.usesBottomSafeArea = false
    }
    keyboardAppearanceMonitor = KeyboardAppearanceMonitor(
      self, viewsScrollToVisible: [], isAdditionalSafeAreaInsetsManaged: false
    ) { [weak self] beginKeyboardFrame, endKeyboardFrame in
      guard let self = self, beginKeyboardFrame != endKeyboardFrame else { return }
      // We use this to guess if the keyboard is up or not.
      let isKeyboardUp = endKeyboardFrame.minY < self.view.bounds.height * 0.8
      self.chatInputHorizontalConstraint?.update(inset: isKeyboardUp ? 8 : 16)
    }
    // The queue sits on the input rather than tucking under its glass; the extra 0.5pt lays its
    // bottom border over the input's top one. Hidden, it waits 23pt lower.
    queuedItemsView.snp.makeConstraints { make in
      make.leading.trailing.equalTo(chatInputController.view).inset(24)
      make.height.equalTo(36).priority(.low)
      if queuedItems.isEmpty {
        queuedItemsViewBottomConstraint =
          make.bottom.equalTo(chatInputController.view.snp.top).offset(23.5).constraint
        queuedItemsView.alpha = 0
      } else {
        queuedItemsViewBottomConstraint =
          make.bottom.equalTo(chatInputController.view.snp.top).offset(0.5).constraint
        queuedItemsView.alpha = 1
      }
    }
    // The transcript runs the height of the display, but its content rests between the project bar
    // and the queue. It spans the safe area so wide tables can scroll out to its edges; rows keep a
    // 16pt margin.
    projectHistoryCollectionView.snp.makeConstraints { make in
      make.leading.trailing.equalTo(chatContainerView.layoutMarginsGuide)
      make.top.bottom.equalToSuperview()
    }
    projectHistoryContentInsetController.view.snp.makeConstraints { make in
      make.edges.equalTo(projectHistoryCollectionView)
    }
    projectHistoryContentInsetController.layoutGuide.snp.makeConstraints { make in
      make.top.equalTo(projectBarController.view.snp.bottom).offset(16)
      // As low as the queue allows; a chat banner holds it higher. The queue's height is at .low, and
      // at the same priority the empty queue could stretch up to meet a raised guide instead.
      make.bottom.lessThanOrEqualTo(queuedItemsView.snp.top).offset(-12)
      make.bottom.equalTo(queuedItemsView.snp.top).offset(-12).priority(249)
      make.leading.trailing.equalTo(projectHistoryCollectionView).inset(16)
    }
    projectHistoryCollectionView.addSubview(projectHistoryBottomFadeController.view)
    projectHistoryBottomFadeController.view.snp.makeConstraints { make in
      make.leading.trailing.bottom.equalTo(projectHistoryCollectionView.frameLayoutGuide)
    }
    // The transcript fades out behind the input between its corners, where the input is as wide
    // as the rows. Higher up the fade would show past the top corners, and beside the queue; lower
    // down, the transcript would show past the bottom ones. A continuous corner curves for one and
    // a half times its 32pt radius.
    projectHistoryBottomFadeController.fadeLayoutGuide.snp.makeConstraints { make in
      make.top.equalTo(chatInputController.view.snp.top).offset(48)
      make.bottom.equalTo(chatInputController.view.snp.bottom).offset(-48)
    }
    if #unavailable(iOS 26.0) {
      topFadeView.snp.makeConstraints { make in
        make.top.equalToSuperview()
        make.bottom.equalTo(projectBarController.view.snp.bottom).offset(20)
        make.leading.trailing.equalToSuperview()
      }
    }
    statusBarBackgroundView.snp.makeConstraints { make in
      make.top.leading.trailing.equalToSuperview()
      statusBarBackgroundViewHeightConstraint = make.height.equalTo(0).constraint
    }
    // A layout guide keeps the banner centered between the bar and the input as the keyboard moves.
    let bannerSpace = UILayoutGuide()
    chatContainerView.addLayoutGuide(bannerSpace)
    bannerSpace.snp.makeConstraints { make in
      make.top.equalTo(projectBarController.view.snp.bottom)
      make.bottom.equalTo(chatInputController.view.snp.top)
      make.leading.trailing.equalTo(projectHistoryCollectionView)
    }
    chatContainerView.addSubview(emptyBannerController.view)
    // The card sizes itself and shrinks to keep a 16pt margin when the keyboard leaves less room.
    emptyBannerController.view.snp.makeConstraints { make in
      make.center.equalTo(bannerSpace)
      make.top.greaterThanOrEqualTo(bannerSpace).offset(16)
    }
    if #available(iOS 27.1, *) {
      // An iPhone Duo has a bar down its side on the outer display, and on the inner one held
      // wide. It takes these from a navigation bar that is showing; with no title, that bar
      // has no height.
      navigationItem.title = nil
      navigationItem.leftBarButtonItem = projectBarController.settingsBarButtonItem
      navigationItem.rightBarButtonItem = projectBarController.newChatBarButtonItem
      registerForTraitChanges(
        UITraitCollection.systemTraitsAffectingVerticalBarEdge + [UITraitHorizontalSizeClass.self]
      ) { (self: ChatViewControllerForiPhone, _: UITraitCollection) in
        self.view.setNeedsLayout()
      }
    }

    updateChatInputEmptyState()
    updateQueuedItems(from: [])
    applyProjectHistorySnapshot(
      scrollTo: projectHistoryItems.last, animated: false,
      scrollToItem: !projectHistoryItems.isEmpty)
  }

  override func viewWillTransition(
    to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator
  ) {
    super.viewWillTransition(to: size, with: coordinator)
    guard #available(iOS 27.1, *) else { return }
    if coordinator.isAnimated {
      turnDuration = coordinator.transitionDuration
      coordinator.animate(alongsideTransition: nil) { _ in
        self.turnDuration = nil
      }
    }
    // The scene has the size class the window ends with. In an unfold, this view controller still
    // has the one it starts with.
    guard size.width > size.height,
      view.window?.windowScene?.traitCollection.horizontalSizeClass == .regular
    else {
      // Constraints update ahead of the layout pass. The labels in the chat would be measured there
      // in what settings leaves of the new width, and keep the width they wrap at.
      chatContainerLeadingConstraint?.update(offset: 0)
      return
    }
    if settingsViewController.presentingViewController != nil {
      // Open over the chat, settings stays open and moves beside it. With something of its own
      // open over it, it stays where it is.
      guard settingsViewController.presentedViewController == nil else { return }
      let isBeside = !settingsViewController.isBeingDismissed || !hidesSettingsBeside
      settingsViewController.dismiss(animated: false) {
        self.addSettingsViewController(frame: self.settingsViewController.view.frame)
        // This runs before dismiss returns, unless settings is still opening or closing. Then it
        // runs when that ends, after the layout for the new size.
        if self.canShowSettingsBeside {
          self.setSettingsBeside(isBeside, animated: true)
        } else {
          self.updateSettingsBeside(isBeside)
        }
      }
    } else if !hidesSettingsBeside {
      // Settings starts off the leading edge, so a turn of the phone slides it in.
      addSettingsViewController(
        frame: CGRect(
          x: -settingsWidth, y: 0, width: settingsWidth, height: view.bounds.height))
    }
  }

  override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    guard let turnDuration else { return }
    // The safe area follows the size in a turn of the phone, at once but outside the animation that
    // turns the screen. This has the layout it changes move along with that animation.
    UIView.animate(withDuration: turnDuration) {
      self.view.setNeedsLayout()
      self.view.layoutIfNeeded()
    }
  }

  override func viewWillLayoutSubviews() {
    super.viewWillLayoutSubviews()
    if #available(iOS 27.1, *) {
      updateForDisplay()
    }
    updateChatSafeArea()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    // With settings over the chat, the chat takes the settings color above where settings starts
    // and keeps its own below. Settings starts below the status bar on most phones. Where it
    // starts at the top, as on an unfolded iPhone Duo turned upright, the chat's own color runs
    // to the top beside it.
    let settingsTop = SettingsPresentationController.presentedFrame(in: view.window ?? view).minY
    backgroundViewTopConstraint?.update(offset: settingsTop)
    statusBarBackgroundViewHeightConstraint?.update(offset: settingsTop)
    // The scroll indicator spans the safe area, beside the project bar and the input. Before iOS 26
    // the top fade would cover it beside the bar, so it starts where the content does.
    var indicatorInsets = UIEdgeInsets.zero
    if #available(iOS 26.0, *) {
      indicatorInsets.top = chatContainerView.layoutMargins.top
    } else {
      indicatorInsets.top = projectBarController.view.frame.maxY + 16
    }
    indicatorInsets.bottom = chatContainerView.layoutMargins.bottom
    if projectHistoryCollectionView.verticalScrollIndicatorInsets != indicatorInsets {
      projectHistoryCollectionView.verticalScrollIndicatorInsets = indicatorInsets
    }
  }

  @objc private func dismissKeyboard() {
    view.endEditing(true)
  }

  @objc private func screenEdgePan(_ gestureRecognizer: UIScreenEdgePanGestureRecognizer) {
    delegate?.chatViewController(self, didReceiveScreenEdgePan: gestureRecognizer)
  }

  /// Shows settings beside the chat or puts it away. The chat has the width that is left.
  func setSettingsBeside(_ isBeside: Bool, animated: Bool) {
    guard canShowSettingsBeside, isBeside != isSettingsBeside else { return }
    guard animated, view.window != nil else {
      updateSettingsBeside(isBeside)
      view.setNeedsLayout()
      return
    }
    UIView.animate(
      withDuration: 0.4, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0,
      options: [.beginFromCurrentState, .curveEaseOut],
      animations: {
        self.updateSettingsBeside(isBeside)
        self.view.setNeedsLayout()
        self.view.layoutIfNeeded()
      })
  }

  /// Takes settings out of the view to present it over the chat.
  func removeSettingsViewController() {
    guard settingsViewController.parent === self else { return }
    isSettingsBeside = false
    settingsViewController.willMove(toParent: nil)
    settingsViewController.view.removeFromSuperview()
    settingsViewController.view.accessibilityElementsHidden = false
    // Presented, it starts from the look it has before it slides in.
    (settingsViewController as? AnimatingTransitioningPresentable)?.animate(
      alongsideTransition: .easeOut)
    settingsViewController.removeFromParent()
  }

  // MARK: - ChatViewControllable

  func setLocalPathResolver(_ resolver: LocalPathResolver?, refreshVisibleCells: Bool) {
    guard resolver != localPathResolver else { return }
    localPathResolver = resolver
    // During a project switch, setHistory replaces every item. Its cell provider
    // applies the new resolver; rebuilding the outgoing transcript is wasted work.
    guard refreshVisibleCells, isViewLoaded else { return }
    for cell in projectHistoryCollectionView.visibleCells {
      if let cell = cell as? ProjectHistoryAssistantViewCell {
        cell.localPathResolver = localPathResolver
      } else if let cell = cell as? ProjectHistoryAssistantThinkViewCell {
        cell.localPathResolver = localPathResolver
      } else if let cell = cell as? ProjectHistoryUserViewCell {
        cell.localPathResolver = localPathResolver
      }
    }
    projectHistoryCollectionView.collectionViewLayout.invalidateLayout()
  }

  func setOnboardingViewController(
    _ controller: OnboardingViewController?, animated: Bool, completionHandler: (() -> Void)?
  ) {
    loadViewIfNeeded()
    let previousController = onboardingViewController
    onboardingViewController = controller
    if let controller {
      view.endEditing(true)
      addChild(controller)
      chatContainerView.addSubview(controller.view)
      controller.view.snp.makeConstraints {
        $0.edges.equalTo(chatContainerView.layoutMarginsGuide)
      }
      controller.bannerGuide.snp.remakeConstraints { make in
        make.edges.equalTo(emptyBannerController.view)
      }
      controller.didMove(toParent: self)
    }
    let completion = { [self] in
      if let chatBannerView {
        insertChatBannerView(chatBannerView)
      }
      if let previousController {
        previousController.willMove(toParent: nil)
        previousController.view.removeFromSuperview()
        previousController.removeFromParent()
      }
      let isOnboarding = onboardingViewController != nil
      chatInputController.view.isHidden = isOnboarding
      queuedItemsView.isHidden = isOnboarding
      projectHistoryCollectionView.isHidden = isOnboarding
      projectBarController.view.isHidden = isOnboarding
      projectBarController.settingsBarButtonItem.isHidden = isOnboarding
      projectBarController.newChatBarButtonItem.isHidden = isOnboarding
      topFadeView.isHidden = isOnboarding
      updateChatInputEmptyState()
      completionHandler?()
    }
    guard animated, let controller else {
      completion()
      return
    }
    controller.view.alpha = 0
    UIView.animate(withDuration: 0.3) {
      controller.view.alpha = 1
    } completion: { _ in
      completion()
    }
  }

  func insertChatBannerView(_ bannerView: UIView) {
    loadViewIfNeeded()
    if let chatBannerView, chatBannerView !== bannerView {
      removeChatBannerView(chatBannerView)
    }
    chatBannerView = bannerView
    chatBannerBottomToQueueConstraint = nil
    if let onboardingViewController {
      onboardingViewController.insertBannerView(bannerView)
      return
    }
    chatContainerView.addSubview(bannerView)
    bannerView.snp.remakeConstraints { make in
      make.leading.trailing.equalTo(chatInputController.view)
      make.bottom.equalTo(chatInputController.view.snp.top).offset(-12).priority(.high)
      chatBannerBottomToQueueConstraint =
        make.bottom.equalTo(queuedItemsView.snp.top).offset(-12).constraint
      // The transcript rests above the card, and settles back when the card leaves. With the keyboard
      // up on a small phone there is no room for both; this gives way rather than squeeze the card.
      make.top.greaterThanOrEqualTo(projectHistoryContentInsetController.layoutGuide.snp.bottom)
        .offset(12).priority(.medium)
    }
    chatBannerBottomToQueueConstraint?.isActive = !queuedItems.isEmpty
  }

  func removeChatBannerView(_ bannerView: UIView) {
    guard chatBannerView === bannerView else { return }
    chatBannerBottomToQueueConstraint?.deactivate()
    chatBannerBottomToQueueConstraint = nil
    bannerView.removeFromSuperview()
    chatBannerView = nil
  }

  func setActionableMessage(_ message: ProjectHistoryItem.ActionableMessage?) {
    // Item type distinguishes this stable identifier from conversation identifiers.
    actionableMessageItem = message.map { .actionableMessageItem(id: 0, message: $0) }
    updateChatInputEmptyState()
    guard isViewLoaded else { return }
    applyProjectHistorySnapshot(
      scrollTo: actionableMessageItem ?? projectHistoryItems.last, animated: true,
      scrollToItem: message != nil)
  }

  func appendUser(_ text: String, datetime: Date) {
    let item = ProjectHistoryItem.user(
      id: loadNextProjectHistoryItemId(), text: text, datetime: datetime)
    projectHistoryItems.append(item)
    updateChatInputEmptyState()
    applyProjectHistorySnapshot(scrollTo: item, animated: true, scrollToItem: true)
  }

  func setHistory(
    _ messages: [ChatHistoryMessage], hasIncompleteResponse: Bool, incompleteResponseText: String
  ) {
    projectHistoryItems = messages.map { message in
      switch message {
      case .assistant(let text, let datetime, let duration, let changedFiles):
        return .assistant(
          id: loadNextProjectHistoryItemId(), text: text, datetime: datetime,
          duration: duration, changedFiles: changedFiles)
      case .user(let text, let datetime):
        return .user(id: loadNextProjectHistoryItemId(), text: text, datetime: datetime)
      }
    }
    if hasIncompleteResponse {
      let datetime: Date
      switch messages.last {
      case .some(.assistant(_, let messageDatetime, _, _)):
        datetime = messageDatetime
      case .some(.user(_, let messageDatetime)):
        datetime = messageDatetime
      case nil:
        datetime = Date()
      }
      projectHistoryItems.append(
        .assistantIncomplete(
          id: loadNextProjectHistoryItemId(), text: incompleteResponseText, datetime: datetime))
    }
    updateChatInputEmptyState()
    guard isViewLoaded else { return }
    applyProjectHistorySnapshot(
      scrollTo: projectHistoryItems.last, animated: false,
      scrollToItem: !projectHistoryItems.isEmpty)
  }

  func setQueuedItems(_ items: [ProjectQueuedItem], animated: Bool) {
    guard queuedItems != items else { return }
    let previousQueuedItems = queuedItems
    queuedItems = items
    guard isViewLoaded else { return }
    updateQueuedItems(from: previousQueuedItems)
    queuedItemsView.alpha = queuedItems.isEmpty ? 0 : 1
    queuedItemsViewBottomConstraint?.update(offset: queuedItems.isEmpty ? 23.5 : 0.5)
    chatBannerBottomToQueueConstraint?.isActive = !queuedItems.isEmpty
    if previousQueuedItems.count < queuedItems.count {
      queuedItemsView.layoutIfNeeded()
    }
    guard animated, view.window != nil else { return }
    UIView.animate(
      withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0,
      options: [.beginFromCurrentState, .curveEaseOut]
    ) {
      self.view.layoutIfNeeded()
    }
  }

  func setSteeringQueuedItems(_ items: [ProjectQueuedItem]) {
    guard isViewLoaded else { return }
    for case let view as QueuedItemView in queuedItemsStackView.arrangedSubviews {
      view.isSteering = items.contains(view.queuedItem)
    }
  }

  func appendAssistant(
    _ text: String, thinking: String, output: String, datetime: Date?, duration: TimeInterval,
    changedFiles: ChangedFiles, isTransient: Bool, mode: ProjectHistoryItem.Mode
  ) {
    let item: ProjectHistoryItem
    if isTransient {
      item = .assistantThink(
        id: loadNextProjectHistoryItemId(), text: text, thinking: thinking, output: output,
        mode: mode)
    } else if case .assistantThink(let id, _, _, _, _) = projectHistoryItems.last {
      item = .assistant(
        id: id, text: text, datetime: datetime ?? Date(), duration: duration,
        changedFiles: changedFiles)
      projectHistoryItems[projectHistoryItems.count - 1] = item
      updateChatInputEmptyState()
      applyProjectHistorySnapshot(scrollTo: item, animated: false, scrollToItem: false)
      return
    } else {
      item = .assistant(
        id: loadNextProjectHistoryItemId(), text: text, datetime: datetime ?? Date(),
        duration: duration, changedFiles: changedFiles)
    }
    projectHistoryItems.append(item)
    updateChatInputEmptyState()
    applyProjectHistorySnapshot(scrollTo: item, animated: true, scrollToItem: true)
  }

  func setLastMessage(
    _ text: String, thinking: String, output: String, datetime: Date?, duration: TimeInterval,
    changedFiles: ChangedFiles, isTransient: Bool, mode: ProjectHistoryItem.Mode
  ) {
    guard let lastItem = projectHistoryItems.last else {
      appendAssistant(
        text, thinking: thinking, output: output, datetime: datetime, duration: duration,
        changedFiles: changedFiles, isTransient: isTransient, mode: mode)
      return
    }
    let item: ProjectHistoryItem
    switch lastItem {
    case .assistant(let id, _, let currentDatetime, let currentDuration, let currentChangedFiles):
      item =
        isTransient
        ? .assistantThink(id: id, text: text, thinking: thinking, output: output, mode: mode)
        : .assistant(
          id: id, text: text, datetime: datetime ?? currentDatetime,
          duration: duration > 0 ? duration : currentDuration,
          changedFiles: changedFiles.count == 0 ? currentChangedFiles : changedFiles)
    case .assistantIncomplete(let id, _, let currentDatetime):
      item =
        isTransient
        ? .assistantThink(id: id, text: text, thinking: thinking, output: output, mode: mode)
        : .assistant(
          id: id, text: text, datetime: datetime ?? currentDatetime, duration: duration,
          changedFiles: changedFiles)
    case .assistantThink(let id, _, _, _, _):
      item =
        isTransient
        ? .assistantThink(id: id, text: text, thinking: thinking, output: output, mode: mode)
        : .assistant(
          id: id, text: text, datetime: datetime ?? Date(), duration: duration,
          changedFiles: changedFiles)
    case .user, .actionableMessageItem:
      appendAssistant(
        text, thinking: thinking, output: output, datetime: datetime, duration: duration,
        changedFiles: changedFiles, isTransient: isTransient, mode: mode)
      return
    }
    projectHistoryItems[projectHistoryItems.count - 1] = item
    updateChatInputEmptyState()
    applyProjectHistorySnapshot(scrollTo: item, animated: false, scrollToItem: false)
  }

  func removeLastTransientMessage() {
    guard case .assistantThink = projectHistoryItems.last else { return }
    projectHistoryItems.removeLast()
    updateChatInputEmptyState()
    applyProjectHistorySnapshot(
      scrollTo: projectHistoryItems.last, animated: false, scrollToItem: false)
  }

  // MARK: - Private

  /// Settings and new chat are in the bar down the side where an iPhone Duo has one, and in the
  /// project bar otherwise. Settings is beside the chat where there is room, unless it was put
  /// away there.
  ///
  /// This is decided in the layout pass, from the size it lays out for, because the one that
  /// follows a turn of the phone runs inside the animation that turns the screen. The traits change
  /// about 0.2 s before it.
  @available(iOS 27.1, *)
  private func updateForDisplay() {
    guard let window = view.window, let navigationController else { return }
    let isRegular = traitCollection.horizontalSizeClass == .regular
    let canShowSettingsBeside = isRegular && view.bounds.width > view.bounds.height
    let hasVerticalBar =
      traitCollection.verticalBarEdge != .unspecified && (canShowSettingsBeside || !isRegular)
    if navigationController.isNavigationBarHidden == hasVerticalBar {
      navigationController.setNavigationBarHidden(!hasVerticalBar, animated: false)
    }
    projectBarController.showsButtonsInVerticalBar = hasVerticalBar
    // Held half folded, settings and the chat have a half each and meet on the fold, which is
    // where the system moves a split view's columns too.
    let fold = window.reservedRegions(kind: .division).first {
      $0.frame.height > $0.frame.width
    }
    settingsWidth = fold?.frame.midX ?? Self.settingsBesideWidth
    // Settings moved from over the chat is beside it already, even where it was put away.
    let isBeside =
      canShowSettingsBeside
      && (isSettingsBeside || (!self.canShowSettingsBeside && !hidesSettingsBeside))
    self.canShowSettingsBeside = canShowSettingsBeside
    if isBeside != isSettingsBeside {
      updateSettingsBeside(isBeside)
    }
    chatContainerLeadingConstraint?.update(offset: isSettingsBeside ? settingsWidth : 0)
    guard settingsViewController.parent === self else { return }
    settingsViewController.view.frame = CGRect(
      x: isSettingsBeside ? 0 : -settingsWidth, y: 0, width: settingsWidth,
      height: view.bounds.height)
  }

  private func updateSettingsBeside(_ isBeside: Bool) {
    if isBeside {
      addSettingsViewController(
        frame: CGRect(
          x: -settingsWidth, y: 0, width: settingsWidth, height: view.bounds.height))
    }
    guard settingsViewController.parent === self else { return }
    isSettingsBeside = isBeside
    settingsBorderView.alpha = isBeside ? 1 : 0
    settingsViewController.view.accessibilityElementsHidden = !isBeside
    if !isBeside {
      settingsViewController.view.endEditing(true)
    }
  }

  private func addSettingsViewController(frame: CGRect) {
    // Still open over the chat, as it stays with something of its own open over it, settings
    // cannot also go beside the chat.
    guard settingsViewController.parent == nil,
      settingsViewController.presentingViewController == nil
    else { return }
    UIView.performWithoutAnimation {
      addChild(settingsViewController)
      // Laid out before it goes in, it moves as a whole from there.
      settingsViewController.view.frame = frame
      settingsViewController.view.layoutIfNeeded()
      view.insertSubview(settingsViewController.view, belowSubview: settingsBorderView)
      settingsViewController.view.accessibilityElementsHidden = true
      settingsViewController.didMove(toParent: self)
      // Settings takes the look it ends with when it slides in over the chat.
      (settingsViewController as? AnimatingTransitioningPresentable)?.animate(
        alongsideTransition: .easeIn)
    }
  }

  /// While settings pushes the chat aside, an iPhone Duo keeps its side bar at the edge of the
  /// display, so the chat's safe area grows by about as far as the chat has moved. Following it
  /// would lay the whole conversation out again in the sliver that still shows. The chat keeps
  /// the safe area it has in place.
  private func updateChatSafeArea() {
    // Settings moves the navigation controller's view. A sheet over the chat only scales it,
    // which leaves its center alone.
    let pushedView: UIView = navigationController?.view ?? view
    guard pushedView.center.x == pushedView.bounds.midX else { return }
    // Not the view's safe area, which starts below the navigation bar that feeds an iPhone Duo's
    // side bar. That bar has no height, and the chat has nothing to clear there.
    var safeAreaInsets = view.window?.safeAreaInsets ?? view.safeAreaInsets
    if safeAreaInsets.right > 0 {
      sideBarWidth = safeAreaInsets.right
    } else if canShowSettingsBeside, turnDuration != nil {
      // A turn to wide starts with the safe area the phone turns from.
      safeAreaInsets.top = 0
      safeAreaInsets.right = sideBarWidth
    }
    if canShowSettingsBeside, !isSettingsBeside {
      // With an unfolded iPhone Duo's width to itself, the chat is centered on the fold. It
      // leaves as much room at the leading edge as the side bar takes at the trailing one.
      safeAreaInsets.left = safeAreaInsets.right
    }
    guard chatContainerView.layoutMargins != safeAreaInsets else { return }
    chatContainerView.layoutMargins = safeAreaInsets
  }

  private func updateChatInputEmptyState() {
    let isEmpty = projectHistoryItems.isEmpty && actionableMessageItem == nil
    chatInputController.isEmptyState = isEmpty
    guard isViewLoaded else { return }
    emptyBannerController.setVisible(onboardingViewController == nil && isEmpty, animated: true)
  }

  private func updateQueuedItems(from previousQueuedItems: [ProjectQueuedItem]) {
    let difference = queuedItems.difference(from: previousQueuedItems) {
      $0.threadId == $1.threadId && $0.datetime == $1.datetime
    }
    for removal in difference.removals.reversed() {
      guard case .remove(let offset, _, _) = removal else { continue }
      let view = queuedItemsStackView.arrangedSubviews[offset]
      queuedItemsStackView.removeArrangedSubview(view)
      view.removeFromSuperview()
    }
    for insertion in difference.insertions {
      guard case .insert(let offset, let queuedItem, _) = insertion else { continue }
      let view = QueuedItemView(queuedItem: queuedItem, buttonSize: 32)
      view.delegate = self
      queuedItemsStackView.insertArrangedSubview(view, at: offset)
    }
    for (queuedItem, view) in zip(queuedItems, queuedItemsStackView.arrangedSubviews) {
      (view as? QueuedItemView)?.queuedItem = queuedItem
    }
  }

  private func loadNextProjectHistoryItemId() -> Int {
    defer { nextProjectHistoryItemId += 1 }
    return nextProjectHistoryItemId
  }

  private func applyProjectHistorySnapshot(
    scrollTo item: ProjectHistoryItem?, animated: Bool, scrollToItem: Bool
  ) {
    let shouldScrollToItem: Bool
    if scrollToItem {
      shouldScrollToItem = true
    } else {
      let contentHeight =
        projectHistoryCollectionView.contentSize.height
        + projectHistoryCollectionView.adjustedContentInset.top
        + projectHistoryCollectionView.adjustedContentInset.bottom
      if contentHeight <= projectHistoryCollectionView.bounds.height {
        shouldScrollToItem = true
      } else {
        let bottomOffset =
          projectHistoryCollectionView.contentSize.height
          + projectHistoryCollectionView.adjustedContentInset.bottom
          - projectHistoryCollectionView.bounds.height
        shouldScrollToItem = projectHistoryCollectionView.contentOffset.y >= bottomOffset - 16
      }
    }
    var snapshot = NSDiffableDataSourceSnapshot<Int, ProjectHistoryItem.ItemIdentifier>()
    snapshot.appendSections([0])
    snapshot.appendItems(projectHistoryItems.map(\.identifier))
    // A trailing presentation cell leaves all conversation indexes unchanged.
    if let actionableMessageItem {
      snapshot.appendItems([actionableMessageItem.identifier])
    }
    if let item {
      snapshot.reconfigureItems([item.identifier])
    }
    let scrollIdentifier = actionableMessageItem?.identifier ?? item?.identifier
    let scroll = { [weak self] in
      guard let self, shouldScrollToItem, let identifier = scrollIdentifier,
        let indexPath = projectHistoryCollectionViewDiffableDataSource.indexPath(
          for: identifier)
      else { return }
      projectHistoryCollectionView.scrollToItem(at: indexPath, at: .bottom, animated: animated)
    }
    guard !animated, !scrollToItem else {
      projectHistoryCollectionViewDiffableDataSource.apply(
        snapshot, animatingDifferences: animated, completion: scroll)
      return
    }
    // A streaming reply grows in place. The completion handler runs after the growth is on screen,
    // so scrolling there shows a frame with the end of the reply behind the input. Lay the growth
    // out and scroll now, for the same frame.
    projectHistoryCollectionViewDiffableDataSource.apply(snapshot, animatingDifferences: false)
    guard shouldScrollToItem else { return }
    projectHistoryCollectionView.layoutIfNeeded()
    scroll()
  }

  private static func projectHistoryCollectionViewLayout() -> UICollectionViewLayout {
    UICollectionViewCompositionalLayout { _, _ in
      let itemSize = NSCollectionLayoutSize(
        widthDimension: .fractionalWidth(1), heightDimension: .estimated(120))
      let item = NSCollectionLayoutItem(layoutSize: itemSize)
      let group = NSCollectionLayoutGroup.vertical(layoutSize: itemSize, subitems: [item])
      let section = NSCollectionLayoutSection(group: group)
      section.interGroupSpacing = 16
      // The sides of the content inset guide arrive as layout margins.
      section.contentInsetsReference = .layoutMargins
      return section
    }
  }
}

extension ChatViewControllerForiPhone: UITextViewDelegate {
  func textView(
    _ textView: UITextView, shouldInteractWith url: URL, in characterRange: NSRange,
    interaction: UITextItemInteraction
  ) -> Bool {
    delegate?.chatViewController(
      self, shouldInteractWith: url, in: textView, range: characterRange, interaction: interaction)
      ?? true
  }
}

extension ChatViewControllerForiPhone: ProjectHistoryAssistantViewCellDelegate {
  func projectHistoryAssistantViewCellDidSelectCopy(_ cell: ProjectHistoryAssistantViewCell) {
    delegate?.chatViewController(self, didSelectCopyHistoryText: cell.text)
  }

  func projectHistoryAssistantViewCellDidSelectContinue(_ cell: ProjectHistoryAssistantViewCell) {
    delegate?.chatViewControllerDidRequestContinueIncompleteResponse(self)
  }

  func projectHistoryAssistantViewCell(
    _ cell: ProjectHistoryAssistantViewCell, didExpandMedia url: URL, from view: UIView
  ) {
    delegate?.chatViewController(self, didExpandMedia: url, from: view)
  }

  func projectHistoryAssistantViewCell(
    _ cell: ProjectHistoryAssistantViewCell, didSelectChangedFile url: URL, from view: UIView
  ) {
    delegate?.chatViewController(self, didExpandMedia: url, from: view)
  }

  func projectHistoryAssistantViewCellDidSelectAllFiles(_ cell: ProjectHistoryAssistantViewCell) {
    delegate?.chatViewControllerDidRequestProjectFolder(self)
  }
}

extension ChatViewControllerForiPhone: ProjectHistoryUserViewCellDelegate {
  func projectHistoryUserViewCellDidSelectCopy(_ cell: ProjectHistoryUserViewCell) {
    delegate?.chatViewController(self, didSelectCopyHistoryText: cell.text)
  }

  func projectHistoryUserViewCell(
    _ cell: ProjectHistoryUserViewCell, didExpandMedia url: URL, from view: UIView
  ) {
    delegate?.chatViewController(self, didExpandMedia: url, from: view)
  }
}

extension ChatViewControllerForiPhone: QueuedItemViewDelegate {
  func queuedItemView(
    _ view: QueuedItemView, didTapSteerQueuedItem queuedItem: ProjectQueuedItem
  ) {
    delegate?.chatViewController(self, didSteerQueuedItem: queuedItem)
  }

  func queuedItemView(
    _ view: QueuedItemView, didTapDeleteQueuedItem queuedItem: ProjectQueuedItem
  ) {
    delegate?.chatViewController(self, didDeleteQueuedItem: queuedItem)
  }
}

extension ChatViewControllerForiPhone: UICollectionViewDelegate {}

extension ChatViewControllerForiPhone: AnimatingTransitioningPresentable {
  func animate(alongsideTransition transition: SettingsAnimatedTransitioning.Transition) {
    switch transition {
    case .easeIn:
      view.backgroundColor = .primaryBackground
      backgroundView.alpha = 1
      statusBarBackgroundView.alpha = 1
      settingsBorderView.alpha = 1
    case .easeOut:
      view.backgroundColor = .tertiaryBackground
      backgroundView.alpha = 0
      statusBarBackgroundView.alpha = 0
      settingsBorderView.alpha = 0
      // Back in place, the chat takes up any safe area change it sat out. See
      // updateChatSafeArea.
      view.setNeedsLayout()
    }
  }

  func animate(
    alongsideTransition transition: SettingsAnimatedTransitioning.Transition,
    interactivelyWithPercent percent: CGFloat
  ) {
    switch transition {
    case .easeIn:
      view.backgroundColor = UIColor.interpolate(
        from: .tertiaryBackground, to: .primaryBackground, with: percent)
      backgroundView.alpha = percent
      statusBarBackgroundView.alpha = percent
      settingsBorderView.alpha = percent
    case .easeOut:
      view.backgroundColor = UIColor.interpolate(
        from: .primaryBackground, to: .tertiaryBackground, with: percent)
      backgroundView.alpha = 1.0 - percent
      statusBarBackgroundView.alpha = 1.0 - percent
      settingsBorderView.alpha = 1.0 - percent
    }
  }
}
