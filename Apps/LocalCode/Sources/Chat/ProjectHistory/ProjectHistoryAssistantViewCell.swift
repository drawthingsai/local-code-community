import Localization
import MarkdownEngine
import MarkdownEngineCodeBlocks
import MarkdownEngineLatex
import SnapKit
import Style
import UIKit
import UniformTypeIdentifiers

protocol ProjectHistoryAssistantViewCellDelegate: AnyObject {
  func projectHistoryAssistantViewCellDidSelectCopy(_ cell: ProjectHistoryAssistantViewCell)
  func projectHistoryAssistantViewCellDidSelectContinue(_ cell: ProjectHistoryAssistantViewCell)
  /// An image or video, which `view` shows, was expanded, to see it full screen.
  func projectHistoryAssistantViewCell(
    _ cell: ProjectHistoryAssistantViewCell, didExpandMedia url: URL, from view: UIView)
  /// A file the reply changed, which `view` shows, was selected, to preview it.
  func projectHistoryAssistantViewCell(
    _ cell: ProjectHistoryAssistantViewCell, didSelectChangedFile url: URL, from view: UIView)
  /// All files was selected, to see the project folder in Finder or the Files app.
  func projectHistoryAssistantViewCellDidSelectAllFiles(_ cell: ProjectHistoryAssistantViewCell)
}

final class ProjectHistoryAssistantViewCell: UICollectionViewCell {
  static let reusableIdentifier = "ProjectHistoryAssistantViewCell"
  // Symbols differ in width; drawn in the same 16 pt square, the file names line up.
  private static let fileIcon = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image {
    _ in
    let symbol = UIImage(
      systemName: "doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13))!
    symbol.draw(at: CGPoint(x: (16 - symbol.size.width) / 2, y: (16 - symbol.size.height) / 2))
  }.withRenderingMode(.alwaysTemplate)
  private static let imageFileIcon = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
    .image { _ in
      let symbol = UIImage(
        systemName: "photo", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11))!
      symbol.draw(at: CGPoint(x: (16 - symbol.size.width) / 2, y: (16 - symbol.size.height) / 2))
    }.withRenderingMode(.alwaysTemplate)

  weak var delegate: ProjectHistoryAssistantViewCellDelegate?

  var text: String = "" {
    didSet {
      guard text != oldValue else { return }
      markdownTextView.string = text
      setNeedsLayout()
    }
  }
  var localPathResolver: LocalPathResolver? {
    didSet {
      guard localPathResolver != oldValue else { return }
      markdownTextView.configuration = ProjectHistoryMarkdownConfiguration.make(
        localPathResolver: localPathResolver)
      setNeedsLayout()
    }
  }
  /// The files the reply created or modified. With any, the row under the reply counts them, and
  /// opens into the list of the most recently changed few.
  var changedFiles = ChangedFiles() {
    didSet {
      guard changedFiles != oldValue else { return }
      for case let row as UIButton in changedFilesStackView.arrangedSubviews
      where row !== allFilesButton {
        row.removeFromSuperview()
      }
      for (index, path) in changedFiles.paths.enumerated() {
        let name = (path as NSString).lastPathComponent
        let folder = (path as NSString).deletingLastPathComponent
        let isImage =
          UTType(filenameExtension: (path as NSString).pathExtension)?.conforms(to: .image) == true
        let row = UIButton(type: .custom)
        var configuration = UIButton.Configuration.plain()
        configuration.image = isImage ? Self.imageFileIcon : Self.fileIcon
        configuration.imagePadding = 8
        configuration.contentInsets = NSDirectionalEdgeInsets(
          top: 0, leading: 8, bottom: 0, trailing: 8)
        configuration.baseForegroundColor = .senaryText
        configuration.titleLineBreakMode = .byTruncatingTail
        row.configuration = configuration
        row.contentHorizontalAlignment = .leading
        // The name and its folder differ in size, which a title font transformer would undo.
        FontMetrics.default.scaleFont(.systemFont(ofSize: 15), bindTo: row) { row, font in
          var title = AttributedString(name + "\u{2002}")
          title.font = font
          title.foregroundColor = .label
          var folderTitle = AttributedString(folder)
          folderTitle.font = font.withSize(font.pointSize * 13 / 15)
          folderTitle.foregroundColor = .quaternaryText
          row.configuration?.attributedTitle = title + folderTitle
        }
        row.addAction(
          UIAction { [weak self, weak row] _ in
            // The file opens only if it is still in the project: a folder on its path may have
            // become a link since.
            guard let self, let row,
              let resolution = self.localPathResolver?.resolve(projectRelativePath: path)
            else { return }
            self.delegate?.projectHistoryAssistantViewCell(
              self, didSelectChangedFile: resolution.url, from: row)
          }, for: .touchUpInside)
        changedFilesStackView.insertArrangedSubview(row, at: index)
        row.snp.makeConstraints { make in
          make.width.equalToSuperview()
          // Yields while the collection view still has the height from before the list opened.
          make.height.equalTo(32).priority(999)
        }
      }
      var title = AttributedString("· ")
      title.foregroundColor = .quaternaryText
      var countTitle = AttributedString(
        changedFiles.count == 1
          ? LocalizedString.forKey("one_file")
          : LocalizedString.format(key: "files", changedFiles.count))
      countTitle.foregroundColor = .senaryText
      changedFilesButton.configuration?.attributedTitle = title + countTitle
      changedFilesButton.isHidden = changedFiles.count == 0
      if changedFiles.count == 0 {
        copyButtonLeadingToChangedFilesConstraint?.deactivate()
      } else {
        copyButtonLeadingToChangedFilesConstraint?.activate()
      }
      isChangedFilesExpanded = false
    }
  }
  private var isChangedFilesExpanded = false {
    didSet {
      guard isChangedFilesExpanded != oldValue else { return }
      let chevron =
        isChangedFilesExpanded
        ? #imageLiteral(resourceName: "chevron-up-16")
        : #imageLiteral(resourceName: "chevron-down-16")
      changedFilesButton.configuration?.image = chevron.withRenderingMode(.alwaysTemplate)
      changedFilesStackView.isHidden = !isChangedFilesExpanded
      if isChangedFilesExpanded {
        metadataBottomConstraint?.deactivate()
        changedFilesBottomConstraint?.activate()
      } else {
        changedFilesBottomConstraint?.deactivate()
        metadataBottomConstraint?.activate()
      }
      setNeedsLayout()
    }
  }
  private lazy var markdownTextView: MarkdownTextView = {
    let textView = MarkdownTextView(frame: .zero, textContainer: nil)
    textView.onExpandMedia = { [weak self] url, view in
      guard let self else { return }
      self.delegate?.projectHistoryAssistantViewCell(self, didExpandMedia: url, from: view)
    }
    textView.backgroundColor = .clear
    textView.tintColor = .primaryColor
    textView.isEditable = false
    // Read-only history text: let file drops reach the conversation's attachment drop.
    if let textDropInteraction = textView.textDropInteraction {
      textView.removeInteraction(textDropInteraction)
    }
    textView.isSelectable = true
    textView.isScrollEnabled = false
    textView.alwaysBounceVertical = false
    textView.isUserInteractionEnabled = true
    FontMetrics.default.scaleFont(.systemFont(ofSize: 15), bindTo: textView) {
      $0.baseFont = MarkdownFonts.default.messageFont(replacing: $1)
    }
    textView.configuration = ProjectHistoryMarkdownConfiguration.make(localPathResolver: nil)
    return textView
  }()
  private lazy var datetimeLabel: UILabel = {
    let label = UILabel(frame: .zero)
    label.textColor = .quaternaryText
    // In a narrow row the date truncates, so the buttons after it stay in the row and tappable.
    // Below the copy button's low priority leading, which would otherwise yield first.
    label.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
    FontMetrics.default.scaleFont(.systemFont(ofSize: 13), bindTo: label)
    return label
  }()
  private lazy var copyButton: UIButton = {
    let button = UIButton(type: .custom)
    var configuration = UIButton.Configuration.plain()
    configuration.contentInsets = .zero
    configuration.baseForegroundColor = .senaryText
    configuration.image = #imageLiteral(resourceName: "copy-16").withRenderingMode(
      .alwaysTemplate)
    button.configuration = configuration
    button.accessibilityLabel = LocalizedString.forKey("copy")
    button.addSubview(copyCheckImageView)
    copyCheckImageView.snp.makeConstraints { make in
      make.center.equalToSuperview()
    }
    button.addAction(
      UIAction { [weak self] _ in
        guard let self else { return }
        self.delegate?.projectHistoryAssistantViewCellDidSelectCopy(self)
        self.copyResetTimer?.invalidate()
        self.setCopyCompleted(true, animated: true)
        let timer = Timer(timeInterval: 5, repeats: false) { [weak self] _ in
          guard let self else { return }
          self.copyResetTimer = nil
          self.setCopyCompleted(false, animated: true)
        }
        self.copyResetTimer = timer
        RunLoop.main.add(timer, forMode: .common)
      }, for: .touchUpInside)
    return button
  }()
  private lazy var copyCheckImageView: UIImageView = {
    let imageView = UIImageView(
      image: #imageLiteral(resourceName: "check-16").withRenderingMode(.alwaysTemplate))
    imageView.tintColor = .senaryText
    imageView.alpha = 0
    imageView.transform = CGAffineTransform(scaleX: 0.25, y: 0.25)
    return imageView
  }()
  private lazy var continueButton: UIButton = {
    let button = UIButton(type: .custom)
    var configuration = UIButton.Configuration.filled()
    configuration.title = LocalizedString.forKey("continue")
    configuration.image = #imageLiteral(resourceName: "arrow-right-thick-16").withRenderingMode(
      .alwaysTemplate)
    configuration.imagePlacement = .trailing
    configuration.imagePadding = 2
    configuration.contentInsets = NSDirectionalEdgeInsets(
      top: 0, leading: 8, bottom: 0, trailing: 6)
    configuration.baseBackgroundColor = .clear
    configuration.baseForegroundColor = .shadePalette(for: .blue)
    configuration.background.backgroundColor = .overlayPalette(for: .blue)
    configuration.background.cornerRadius = 8
    button.configuration = configuration
    button.isHidden = true
    FontMetrics.default.scaleFont(
      .systemFont(ofSize: 12, weight: .medium), bindTo: button)
    button.addAction(
      UIAction { [weak self] _ in
        guard let self else { return }
        self.delegate?.projectHistoryAssistantViewCellDidSelectContinue(self)
      }, for: .touchUpInside)
    return button
  }()
  /// The count of changed files in the row under the reply, which opens and closes their list.
  private lazy var changedFilesButton: UIButton = {
    let button = UIButton(type: .custom)
    var configuration = UIButton.Configuration.plain()
    configuration.contentInsets = NSDirectionalEdgeInsets(
      top: 0, leading: 4, bottom: 0, trailing: 4)
    configuration.baseForegroundColor = .senaryText
    configuration.image = #imageLiteral(resourceName: "chevron-down-16").withRenderingMode(
      .alwaysTemplate)
    configuration.imagePlacement = .trailing
    configuration.imagePadding = 4
    button.configuration = configuration
    button.isHidden = true
    FontMetrics.default.scaleFont(.systemFont(ofSize: 13), bindTo: button)
    button.addAction(
      UIAction { [weak self] _ in
        guard let self else { return }
        self.isChangedFilesExpanded.toggle()
        (self.superview as? UICollectionView)?.collectionViewLayout.invalidateLayout()
      }, for: .touchUpInside)
    return button
  }()
  private lazy var allFilesButton: UIButton = {
    let button = UIButton(type: .custom)
    var configuration = UIButton.Configuration.plain()
    configuration.title = LocalizedString.forKey("all_files_dot")
    configuration.contentInsets = NSDirectionalEdgeInsets(
      top: 0, leading: 8, bottom: 0, trailing: 8)
    configuration.baseForegroundColor = .senaryText
    button.configuration = configuration
    FontMetrics.default.scaleFont(.systemFont(ofSize: 13, weight: .medium), bindTo: button)
    button.addAction(
      UIAction { [weak self] _ in
        guard let self else { return }
        self.delegate?.projectHistoryAssistantViewCellDidSelectAllFiles(self)
      }, for: .touchUpInside)
    return button
  }()
  private lazy var changedFilesStackView: UIStackView = {
    let stackView = UIStackView(arrangedSubviews: [allFilesButton])
    stackView.axis = .vertical
    stackView.alignment = .leading
    stackView.isHidden = true
    return stackView
  }()
  private lazy var metadataView = UIView(frame: .zero)
  private var metadataBottomConstraint: Constraint?
  private var changedFilesBottomConstraint: Constraint?
  private var copyButtonTrailingConstraint: Constraint?
  private var copyButtonLeadingToChangedFilesConstraint: Constraint?
  private var continueButtonTrailingConstraint: Constraint?
  private var remoteImageDidLoadObserver: NSObjectProtocol?
  private var copyResetTimer: Timer?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    contentView.backgroundColor = .clear
    contentView.addSubview(markdownTextView)
    contentView.addSubview(metadataView)
    contentView.addSubview(changedFilesStackView)
    metadataView.addSubview(datetimeLabel)
    metadataView.addSubview(changedFilesButton)
    metadataView.addSubview(copyButton)
    metadataView.addSubview(continueButton)
    markdownTextView.snp.makeConstraints { make in
      make.top.leading.trailing.equalToSuperview()
      make.bottom.equalTo(metadataView.snp.top).offset(-8)
    }
    metadataView.snp.makeConstraints { make in
      make.height.equalTo(24)
      make.leading.equalToSuperview()
      // Yields only in a row narrower than its buttons, such as before the cell has its width.
      make.trailing.lessThanOrEqualToSuperview().priority(999)
      metadataBottomConstraint = make.bottom.equalToSuperview().constraint
    }
    // The rows' insets line their icons up with the reply's text.
    changedFilesStackView.snp.makeConstraints { make in
      make.top.equalTo(metadataView.snp.bottom).offset(4)
      make.leading.equalToSuperview().offset(-8)
      make.trailing.equalToSuperview()
    }
    // Made inactive: until the list opens, the metadata row ends the cell.
    changedFilesBottomConstraint =
      changedFilesStackView.snp.prepareConstraints { make in
        make.bottom.equalToSuperview()
      }.first
    allFilesButton.snp.makeConstraints { make in
      // Yields while the collection view still has the height from before the list opened.
      make.height.equalTo(32).priority(999)
    }
    datetimeLabel.snp.makeConstraints { make in
      make.leading.centerY.equalToSuperview()
    }
    changedFilesButton.snp.makeConstraints { make in
      make.height.equalTo(24)
      // The title's inset spaces its dot like the date's own separators.
      make.leading.equalTo(datetimeLabel.snp.trailing)
      make.centerY.equalToSuperview()
    }
    copyButton.snp.makeConstraints { make in
      make.size.equalTo(24)
      make.leading.equalTo(datetimeLabel.snp.trailing).offset(8).priority(.low)
      copyButtonLeadingToChangedFilesConstraint =
        make.leading.equalTo(changedFilesButton.snp.trailing).offset(4).constraint
      make.centerY.equalToSuperview()
      copyButtonTrailingConstraint = make.trailing.equalToSuperview().constraint
    }
    copyButtonLeadingToChangedFilesConstraint?.deactivate()
    continueButton.snp.makeConstraints { make in
      make.height.equalTo(24)
      make.leading.equalTo(datetimeLabel.snp.trailing).offset(8)
      make.centerY.equalToSuperview()
      continueButtonTrailingConstraint = make.trailing.equalToSuperview().priority(.high).constraint
    }
    continueButtonTrailingConstraint?.deactivate()
    remoteImageDidLoadObserver = NotificationCenter.default.addObserver(
      forName: .projectHistoryRemoteImageDidLoad, object: nil, queue: .main
    ) { [weak self] _ in
      guard let self, self.window != nil else { return }
      self.markdownTextView.configuration = ProjectHistoryMarkdownConfiguration.make(
        localPathResolver: self.localPathResolver)
      self.setNeedsLayout()
      (self.superview as? UICollectionView)?.collectionViewLayout.invalidateLayout()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func preferredLayoutAttributesFitting(
    _ layoutAttributes: UICollectionViewLayoutAttributes
  ) -> UICollectionViewLayoutAttributes {
    // Resolve markdown image sizes at the row width before measuring its height.
    setNeedsLayout()
    layoutIfNeeded()
    return super.preferredLayoutAttributesFitting(layoutAttributes)
  }

  override func apply(_ layoutAttributes: UICollectionViewLayoutAttributes) {
    super.apply(layoutAttributes)
    // A margin change can move the row without resizing it, which skips layoutSubviews.
    updateTableOverflowInsets()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    updateTableOverflowInsets()
  }

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    if let view = super.hitTest(point, with: event) {
      return view
    }
    // Wide tables scroll out past the row's sides, where the row's own bounds check drops touches.
    guard isUserInteractionEnabled, !isHidden, alpha > 0.01 else { return nil }
    return markdownTextView.hitTest(convert(point, to: markdownTextView), with: event)
  }

  override func prepareForReuse() {
    super.prepareForReuse()
    copyResetTimer?.invalidate()
    copyResetTimer = nil
    setCopyCompleted(false, animated: false)
    markdownTextView.removeEmbeddedMedia()
    markdownTextView.resignFirstResponder()
    markdownTextView.selectedTextRange = nil
    isChangedFilesExpanded = false
  }

  deinit {
    copyResetTimer?.invalidate()
    if let remoteImageDidLoadObserver {
      NotificationCenter.default.removeObserver(remoteImageDidLoadObserver)
    }
  }

  // Wide tables rest on the text column but scroll out to the transcript's edges, like a document
  // page. The row's side gaps are the margins the collection view lays it out in.
  private func updateTableOverflowInsets() {
    guard let superview else { return }
    markdownTextView.tableOverflowInsets = UIEdgeInsets(
      top: 0, left: frame.minX - superview.bounds.minX, bottom: 0,
      right: superview.bounds.maxX - frame.maxX)
  }

  private func setCopyCompleted(_ completed: Bool, animated: Bool) {
    copyButton.accessibilityValue =
      completed ? LocalizedString.forKey("copied_to_clipboard") : nil
    let updateIcons = {
      let hiddenTransform = CGAffineTransform(scaleX: 0.25, y: 0.25)
      self.copyButton.imageView?.alpha = completed ? 0 : 1
      self.copyButton.imageView?.transform = completed ? hiddenTransform : .identity
      self.copyCheckImageView.alpha = completed ? 1 : 0
      self.copyCheckImageView.transform = completed ? .identity : hiddenTransform
    }
    if animated {
      UIView.animate(
        withDuration: 0.25, delay: 0,
        options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction],
        animations: updateIcons)
    } else {
      copyButton.imageView?.layer.removeAllAnimations()
      copyCheckImageView.layer.removeAllAnimations()
      UIView.performWithoutAnimation(updateIcons)
    }
  }

  func setDatetime(_ datetime: Date, duration: TimeInterval, isIncomplete: Bool = false) {
    continueButton.isHidden = !isIncomplete
    copyButton.isHidden = isIncomplete
    if isIncomplete {
      copyButtonTrailingConstraint?.deactivate()
      continueButtonTrailingConstraint?.activate()
      datetimeLabel.text = formatDatetime(datetime)
    } else if duration > 0 {
      continueButtonTrailingConstraint?.deactivate()
      copyButtonTrailingConstraint?.activate()
      datetimeLabel.text =
        formatDatetime(datetime) + " · " + LocalizedString.forKey("worked") + " "
        + formatElapsedTime(duration)
    } else {
      continueButtonTrailingConstraint?.deactivate()
      copyButtonTrailingConstraint?.activate()
      datetimeLabel.text = formatDatetime(datetime)
    }
  }
}
