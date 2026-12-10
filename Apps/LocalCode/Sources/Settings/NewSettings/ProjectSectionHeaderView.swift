import Localization
import SnapKit
import Style
import UIKit

protocol ProjectSectionHeaderViewDelegate: AnyObject {
  func projectSectionHeaderViewDidSelectRename(_ headerView: ProjectSectionHeaderView)
  func projectSectionHeaderViewDidSelectDelete(_ headerView: ProjectSectionHeaderView)
  func projectSectionHeaderViewDidSelectReveal(_ headerView: ProjectSectionHeaderView)
  func projectSectionHeaderView(
    _ headerView: ProjectSectionHeaderView, didSetArchived isArchived: Bool,
    forProjectAt projectPath: String)
  func projectSectionHeaderView(
    _ headerView: ProjectSectionHeaderView,
    showsArchivedThreadsForProjectAt projectPath: String
  ) -> Bool
  func projectSectionHeaderView(
    _ headerView: ProjectSectionHeaderView, didSetShowsArchivedThreads showsArchivedThreads: Bool,
    forProjectAt projectPath: String)
  func projectSectionHeaderViewShowsArchivedProjects(_ headerView: ProjectSectionHeaderView)
    -> Bool
  func projectSectionHeaderView(
    _ headerView: ProjectSectionHeaderView,
    didSetShowsArchivedProjects showsArchivedProjects: Bool)
  func projectSectionHeaderView(
    _ headerView: ProjectSectionHeaderView, hasBrowserData completion: @escaping (Bool) -> Void)
  func projectSectionHeaderViewDidSelectClearBrowserData(_ headerView: ProjectSectionHeaderView)
  func projectSectionHeaderView(
    _ headerView: ProjectSectionHeaderView, contextCacheSizeForProjectAt projectPath: String,
    completion: @escaping (Int) -> Void)
  func projectSectionHeaderView(
    _ headerView: ProjectSectionHeaderView,
    didSelectClearContextCacheForProjectAt projectPath: String)
}

final class ProjectSectionHeaderView: UICollectionReusableView {
  static let reusableIdentifier = "ProjectSectionHeaderView"

  weak var delegate: ProjectSectionHeaderViewDelegate?

  private(set) var projectPath: String?

  /// The root project can't be renamed, archived or deleted, and is where the archived ones are
  /// shown from.
  func set(
    projectPath: String, title: String, isRootProject: Bool, isArchived: Bool, revealTitle: String,
    isBotModeEnabled: Bool
  ) {
    self.projectPath = projectPath
    titleLabel.text = title
    imageView.image = UIImage(
      named: isArchived ? "archive-16" : isBotModeEnabled ? "monkey-filled-16" : "folder-filled-16"
    )?.withRenderingMode(.alwaysTemplate)
    var actions: [UIMenuElement] = [
      UIAction(
        title: revealTitle,
        image: UIImage(systemName: "folder")
      ) { [weak self] _ in
        guard let self else { return }
        self.delegate?.projectSectionHeaderViewDidSelectReveal(self)
      }
    ]
    if !isRootProject {
      actions.append(
        UIAction(
          title: LocalizedString.forKey(
            isBotModeEnabled ? "rename_bot_dot" : "rename_directory_dot"),
          image: UIImage(imageLiteralResourceName: "edit-16").withRenderingMode(.alwaysTemplate)
        ) { [weak self] _ in
          guard let self else { return }
          self.delegate?.projectSectionHeaderViewDidSelectRename(self)
        })
      actions.append(
        UIAction(
          title: LocalizedString.forKey(
            isBotModeEnabled
              ? (isArchived ? "unarchive_bot" : "archive_bot")
              : (isArchived ? "unarchive_directory" : "archive_directory")),
          image: UIImage(systemName: "archivebox")
        ) { [weak self] _ in
          guard let self else { return }
          self.delegate?.projectSectionHeaderView(
            self, didSetArchived: !isArchived, forProjectAt: projectPath)
        })
    }
    // Checked while the project shows its archived threads, so the menu asks each time it opens.
    actions.append(
      UIDeferredMenuElement.uncached { [weak self] completion in
        guard let self, let delegate = self.delegate else {
          completion([])
          return
        }
        let showsArchivedThreads = delegate.projectSectionHeaderView(
          self, showsArchivedThreadsForProjectAt: projectPath)
        completion([
          UIAction(
            title: LocalizedString.forKey("show_archived_threads"),
            image: UIImage(systemName: "archivebox"), state: showsArchivedThreads ? .on : .off
          ) { [weak self] _ in
            guard let self else { return }
            self.delegate?.projectSectionHeaderView(
              self, didSetShowsArchivedThreads: !showsArchivedThreads, forProjectAt: projectPath)
          }
        ])
      })
    if isRootProject {
      // Checked while the archived projects are shown, so the menu asks each time it opens.
      actions.append(
        UIDeferredMenuElement.uncached { [weak self] completion in
          guard let self, let delegate = self.delegate else {
            completion([])
            return
          }
          let showsArchivedProjects = delegate.projectSectionHeaderViewShowsArchivedProjects(self)
          completion([
            UIAction(
              title: LocalizedString.forKey(
                isBotModeEnabled ? "show_archived_bots" : "show_archived_directories"),
              image: UIImage(systemName: "archivebox"), state: showsArchivedProjects ? .on : .off
            ) { [weak self] _ in
              guard let self else { return }
              self.delegate?.projectSectionHeaderView(
                self, didSetShowsArchivedProjects: !showsArchivedProjects)
            }
          ])
        })
    }
    // Shown only once the project's browsers have saved data, so the menu asks each time it
    // opens.
    actions.append(
      UIDeferredMenuElement.uncached { [weak self] completion in
        guard let self, let delegate = self.delegate else {
          completion([])
          return
        }
        delegate.projectSectionHeaderView(self) { [weak self] hasBrowserData in
          guard let self, hasBrowserData else {
            completion([])
            return
          }
          completion([
            UIAction(
              title: LocalizedString.forKey("clear_browser_data_dot"),
              image: UIImage(imageLiteralResourceName: "sign-out-16").withRenderingMode(
                .alwaysTemplate)
            ) { [weak self] _ in
              guard let self else { return }
              self.delegate?.projectSectionHeaderViewDidSelectClearBrowserData(self)
            }
          ])
        }
      })
    // Shown only once the project's context cache takes space worth clearing, so the menu measures
    // it each time it opens. What it clears is what it measured, even if the header has since been
    // reused for another project.
    actions.append(
      UIDeferredMenuElement.uncached { [weak self] completion in
        guard let self, let delegate = self.delegate else {
          completion([])
          return
        }
        delegate.projectSectionHeaderView(self, contextCacheSizeForProjectAt: projectPath) {
          [weak self] contextCacheSize in
          let gibibytes = Double(contextCacheSize) / 1024 / 1024 / 1024
          guard let self, gibibytes >= 0.1 else {
            completion([])
            return
          }
          completion([
            UIAction(
              title: String(
                format: LocalizedString.forKey("clear_context_cache_dot"),
                String(format: "%.1fGiB", gibibytes)),
              image: UIImage(imageLiteralResourceName: "prompt-processing-16").withRenderingMode(
                .alwaysTemplate)
            ) { [weak self] _ in
              guard let self else { return }
              self.delegate?.projectSectionHeaderView(
                self, didSelectClearContextCacheForProjectAt: projectPath)
            }
          ])
        }
      })
    if !isRootProject {
      actions.append(
        UIAction(
          title: LocalizedString.forKey(
            isBotModeEnabled ? "delete_bot_dot" : "delete_directory_dot"),
          image: UIImage(imageLiteralResourceName: "trash-16").withRenderingMode(.alwaysTemplate),
          attributes: .destructive
        ) { [weak self] _ in
          guard let self else { return }
          self.delegate?.projectSectionHeaderViewDidSelectDelete(self)
        })
    }
    button.menu = UIMenu(children: actions)
  }

  override func prepareForReuse() {
    super.prepareForReuse()
    // A menu left open would become the next project's.
    button.contextMenuInteraction?.dismissMenu()
  }

  private lazy var imageView: UIImageView = {
    let imageView = UIImageView(
      image: #imageLiteral(resourceName: "folder-filled-16").withRenderingMode(.alwaysTemplate))
    imageView.tintColor = .secondaryText
    imageView.contentMode = .scaleAspectFit
    return imageView
  }()
  private lazy var titleLabel: UILabel = {
    let label = UILabel(frame: .zero)
    label.textColor = .secondaryText
    label.lineBreakMode = .byTruncatingTail
    FontMetrics.default.scaleFont(.systemFont(ofSize: 14, weight: .semibold), bindTo: label)
    return label
  }()
  private lazy var button: UIButton = {
    let button = UIButton(type: .custom)
    var configuration = UIButton.Configuration.plain()
    configuration.background.backgroundColor = .clear
    configuration.contentInsets = .zero
    configuration.image = #imageLiteral(resourceName: "overflow").withRenderingMode(.alwaysTemplate)
    button.configuration = configuration
    button.tintColor = .senaryText
    button.showsMenuAsPrimaryAction = true
    return button
  }()

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .secondaryBackground
    addSubview(imageView)
    addSubview(titleLabel)
    addSubview(button)
    imageView.snp.makeConstraints { make in
      make.leading.equalToSuperview().offset(12)
      make.centerY.equalToSuperview()
      make.size.equalTo(16)
    }
    titleLabel.snp.makeConstraints { make in
      make.leading.equalTo(imageView.snp.trailing).offset(4)
      make.centerY.equalToSuperview()
      make.trailing.lessThanOrEqualTo(button.snp.leading).offset(-8)
    }
    button.snp.makeConstraints { make in
      make.centerY.equalToSuperview()
      make.size.equalTo(36)
      make.trailing.equalToSuperview().offset(-2)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }
}
