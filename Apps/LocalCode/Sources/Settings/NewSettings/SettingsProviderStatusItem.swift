import Components
import SnapKit
import Style
import UIKit

/// A provider's row under Where Models Run, shaped like a button as the Compute Units row is in
/// Draw Things, but showing a status. Connected, its gear has the account's menu; signed out, its
/// capsule signs in.
struct SettingsProviderStatusItem: SettingsViewObservable {
  final class ViewModifier: SettingsViewModifying {
    typealias Item = SettingsProviderStatusItem
    var view: UIView?
    private var borderView: BorderView?
    private var iconView: UIImageView?
    private var titleLabel: UILabel?
    private var actionButton: UIButton?
    private var menuImageView: UIImageView?
    private var menuButton: UIButton?
    // The title stops short of whichever of the capsule and the gear is showing.
    private var titleTrailingToActionConstraint: Constraint?
    private var titleTrailingToMenuConstraint: Constraint?
    private let buttonAction: (UIView) -> Void

    init(buttonAction: @escaping (UIView) -> Void) {
      self.buttonAction = buttonAction
    }

    func updateViews(_ updatingItem: Item, with newItem: Item) -> Item {
      var updatingItem = updatingItem
      updatingItem.title = newItem.title
      updatingItem.isConnected = newItem.isConnected
      updatingItem.actionTitle = newItem.actionTitle
      updatingItem.accessoryMenu = newItem.accessoryMenu
      // A hidden row is made without its account, so one going hidden keeps its look as it fades.
      if !newItem.isHidden {
        setItem(newItem)
      }
      if updatingItem.isHidden != newItem.isHidden {
        hideView = newItem.isHidden
        updatingItem.isHidden = newItem.isHidden
      }
      return updatingItem
    }

    func makeViews(from item: Item) -> ([UIView], any SettingsViewModifying) {
      let borderView = BorderView.defaultBorderView(cornerRadius: Theme.current.itemCornerRadius)
      self.borderView = borderView
      self.view = borderView
      let iconView = UIImageView()
      self.iconView = iconView
      borderView.addSubview(iconView)
      iconView.snp.makeConstraints { make in
        make.leading.equalToSuperview().offset(Theme.current.sectionContentMargin)
        make.centerY.equalToSuperview()
        make.size.equalTo(16)
      }
      let actionButton = UIButton(type: .custom)
      var configuration = UIButton.Configuration.filled()
      configuration.cornerStyle = .capsule
      configuration.image = UIImage(imageLiteralResourceName: "arrow-right-16").withTintColor(
        .octonaryText)
      configuration.imagePlacement = .trailing
      configuration.imagePadding = 4
      configuration.background.backgroundColor = Theme.current.primaryContentBackgroundColor
      configuration.background.strokeColor = .primaryBorder
      configuration.background.strokeWidth = 1
      configuration.baseForegroundColor = .octonaryText
      configuration.contentInsets = .init(top: 6, leading: 12, bottom: 6, trailing: 8)
      actionButton.configuration = configuration
      FontMetrics.default.scaleFont(.systemFont(ofSize: 12, weight: .medium), bindTo: actionButton)
      actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
      actionButton.addAction(
        UIAction { [weak self] action in
          guard let self, let sourceView = action.sender as? UIView else { return }
          self.buttonAction(sourceView)
        }, for: .touchUpInside)
      self.actionButton = actionButton
      borderView.addSubview(actionButton)
      actionButton.snp.makeConstraints { make in
        make.trailing.equalToSuperview().inset(6)
        make.centerY.equalToSuperview()
      }
      let menuImageView = UIImageView(
        image: #imageLiteral(resourceName: "gear-24").withTintColor(
          Theme.current.primaryContentColor))
      menuImageView.contentMode = .scaleAspectFit
      self.menuImageView = menuImageView
      borderView.addSubview(menuImageView)
      menuImageView.snp.makeConstraints { make in
        make.trailing.equalToSuperview().inset(Theme.current.sectionContentMargin)
        make.centerY.equalToSuperview()
        make.size.equalTo(16)
      }
      let menuButton = UIButton(type: .custom)
      menuButton.showsMenuAsPrimaryAction = true
      self.menuButton = menuButton
      borderView.addSubview(menuButton)
      menuButton.snp.makeConstraints { make in
        make.top.bottom.trailing.equalToSuperview()
        // Centered on the gear, which is its margin in from the trailing edge.
        make.width.equalTo(Theme.current.sectionContentMargin * 2 + 16)
      }
      let titleLabel = UILabel()
      FontMetrics.default.scaleFont(Theme.current.primaryContentFont, bindTo: titleLabel)
      // A long name truncates rather than push the capsule out.
      titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      self.titleLabel = titleLabel
      borderView.addSubview(titleLabel)
      titleLabel.snp.makeConstraints { make in
        make.leading.equalTo(iconView.snp.trailing).offset(8)
        make.centerY.equalToSuperview()
        make.trailing.lessThanOrEqualToSuperview().inset(Theme.current.sectionContentMargin)
        titleTrailingToActionConstraint =
          make.trailing.lessThanOrEqualTo(actionButton.snp.leading).offset(-8).constraint
        titleTrailingToMenuConstraint =
          make.trailing.lessThanOrEqualTo(menuImageView.snp.leading).offset(-8).constraint
      }
      borderView.snp.makeConstraints { make in
        make.height.equalTo(Theme.current.buttonHeight)
      }
      setItem(item)
      return ([borderView], self)
    }

    private func setItem(_ item: Item) {
      titleLabel?.text = item.title
      titleLabel?.textColor = item.isConnected ? .primaryText : Theme.current.primaryContentColor
      iconView?.image =
        item.isConnected
        ? #imageLiteral(resourceName: "check-circle-filled-16").withTintColor(
          .shadePalette(for: .green))
        : #imageLiteral(resourceName: "circle-dashed-16").withTintColor(.septenaryText)
      borderView?.backgroundColor = item.isConnected ? .overlayPalette(for: .green) : .duodenaryFill
      borderView?.borderColor = item.isConnected ? .tintPalette(for: .green) : .tertiaryBorder
      actionButton?.configuration?.title = item.actionTitle
      actionButton?.isHidden = item.isConnected
      titleTrailingToActionConstraint?.isActive = !item.isConnected
      menuButton?.menu = item.accessoryMenu
      menuButton?.isHidden = item.accessoryMenu == nil
      menuImageView?.isHidden = item.accessoryMenu == nil
      titleTrailingToMenuConstraint?.isActive = item.accessoryMenu != nil
    }
  }

  var isHidden = false
  var isEnabled = true
  /// What the row says: "Signed into OpenAI", or the provider's name while it's signed out.
  var title: String
  var isConnected: Bool
  /// On the capsule while signed out, such as "Sign in".
  var actionTitle: String
  /// The gear's menu; with none, the row has no gear.
  var accessoryMenu: UIMenu?
  private(set) var viewModifying: any SettingsViewModifying

  /// `buttonAction` is the capsule's.
  init(
    title: String, isConnected: Bool, actionTitle: String, accessoryMenu: UIMenu?,
    buttonAction: @escaping (UIView) -> Void
  ) {
    self.title = title
    self.isConnected = isConnected
    self.actionTitle = actionTitle
    self.accessoryMenu = accessoryMenu
    self.viewModifying = ViewModifier(buttonAction: buttonAction)
  }

  func isEquivalent(to other: any SettingsViewObservable) -> Bool {
    guard let other = other as? SettingsProviderStatusItem else { return false }
    return title == other.title && isConnected == other.isConnected
      && actionTitle == other.actionTitle && isHidden == other.isHidden
      && isEnabled == other.isEnabled
  }
}
