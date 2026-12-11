import Components
import Localization
import SnapKit
import Style
import UIKit

/// A text field in a bordered box under its caption, with what is wrong with it underneath. A
/// secret one pastes while it is empty, and shows or hides what was typed after that.
final class FormFieldController {
  let view = UIView()

  var text: String { textField.text ?? "" }

  /// Shown under the box, which turns red, until the text changes.
  var error: String? {
    didSet {
      errorLabel.text = error
      errorLabel.isHidden = error == nil
      // Without an error the box is the bottom, by its fallback constraint.
      errorBottomConstraint?.isActive = error != nil
      updateBox()
    }
  }

  private let isSecret: Bool
  private var errorBottomConstraint: Constraint?

  private lazy var captionLabel: UILabel = {
    let label = UILabel()
    label.textColor = .secondaryText
    FontMetrics.default.scaleFont(.systemFont(ofSize: 11, weight: .medium), bindTo: label)
    return label
  }()

  private lazy var boxView: BorderView = {
    let view = BorderView.defaultBorderView(cornerRadius: 12)
    view.backgroundColor = .tertiaryBackground
    return view
  }()

  private lazy var textField: UITextField = {
    let textField = UITextField()
    textField.textColor = .primaryText
    textField.isSecureTextEntry = isSecret
    if isSecret {
      textField.textContentType = .password
    }
    textField.autocapitalizationType = .none
    textField.autocorrectionType = .no
    FontMetrics.default.scaleFont(.systemFont(ofSize: 14), bindTo: textField) {
      $0.font = $1
    }
    textField.addAction(
      UIAction { [weak self] _ in
        guard let self else { return }
        error = nil
        updateAccessoryButton()
      }, for: .editingChanged)
    textField.addAction(
      UIAction { [weak self] _ in self?.updateBox() }, for: [.editingDidBegin, .editingDidEnd])
    return textField
  }()

  private lazy var accessoryButton: UIButton = {
    let button = UIButton(type: .custom)
    var configuration = UIButton.Configuration.plain()
    configuration.baseBackgroundColor = .clear
    configuration.baseForegroundColor = .senaryText
    configuration.contentInsets = .init(top: 8, leading: 8, bottom: 8, trailing: 8)
    button.configuration = configuration
    FontMetrics.default.scaleFont(.systemFont(ofSize: 12, weight: .medium), bindTo: button)
    // As wide as its title and no wider: the text field takes the rest of the box.
    button.setContentCompressionResistancePriority(.required, for: .horizontal)
    button.setContentHuggingPriority(.required, for: .horizontal)
    button.isHidden = !isSecret
    button.addAction(
      UIAction { [weak self] _ in
        guard let self else { return }
        if text.isEmpty {
          textField.text = UIPasteboard.general.string?.trimmingCharacters(
            in: .whitespacesAndNewlines)
          error = nil
        } else {
          textField.isSecureTextEntry.toggle()
        }
        updateAccessoryButton()
      }, for: .touchUpInside)
    return button
  }()

  private lazy var errorLabel: UILabel = {
    let label = UILabel()
    label.textColor = .shadePalette(for: .red)
    label.numberOfLines = 0
    label.isHidden = true
    FontMetrics.default.scaleFont(.systemFont(ofSize: 12), bindTo: label)
    return label
  }()

  init(caption: String, placeholder: String, text: String, isSecret: Bool) {
    self.isSecret = isSecret
    captionLabel.text = caption
    textField.placeholder = placeholder
    textField.text = text
    updateAccessoryButton()

    view.addSubview(captionLabel)
    view.addSubview(boxView)
    view.addSubview(errorLabel)
    boxView.addSubview(textField)
    boxView.addSubview(accessoryButton)
    captionLabel.snp.makeConstraints { make in
      // The caption starts where the text in the box does.
      make.top.equalToSuperview()
      make.leading.equalToSuperview().offset(12)
      make.trailing.lessThanOrEqualToSuperview().inset(12)
    }
    boxView.snp.makeConstraints { make in
      make.top.equalTo(captionLabel.snp.bottom).offset(6)
      make.leading.trailing.equalToSuperview()
      make.height.equalTo(44)
      make.bottom.equalToSuperview().priority(.low)
    }
    errorLabel.snp.makeConstraints { make in
      make.top.equalTo(boxView.snp.bottom).offset(6)
      make.leading.trailing.equalToSuperview().inset(12)
      errorBottomConstraint = make.bottom.equalToSuperview().constraint
    }
    errorBottomConstraint?.deactivate()
    textField.snp.makeConstraints { make in
      make.leading.equalToSuperview().offset(12)
      make.top.bottom.equalToSuperview()
      // The whole box takes the tap, up to the button a secret field has.
      if isSecret {
        make.trailing.equalTo(accessoryButton.snp.leading)
      } else {
        make.trailing.equalToSuperview().inset(12)
      }
    }
    accessoryButton.snp.makeConstraints { make in
      make.trailing.equalToSuperview().inset(4)
      make.centerY.equalToSuperview()
    }
  }

  private func updateBox() {
    if error != nil {
      boxView.backgroundColor = .overlayPalette(for: .red)
      boxView.borderColor = .tintPalette(for: .red)
    } else {
      boxView.backgroundColor = .tertiaryBackground
      boxView.borderColor = textField.isFirstResponder ? .octonaryText : .primaryBorder
    }
  }

  private func updateAccessoryButton() {
    guard isSecret else { return }
    if text.isEmpty {
      // An empty field hides what is pasted or typed next.
      textField.isSecureTextEntry = true
      accessoryButton.configuration?.image = nil
      accessoryButton.configuration?.title = LocalizedString.forKey("paste")
    } else {
      accessoryButton.configuration?.title = nil
      accessoryButton.configuration?.image = UIImage(
        imageLiteralResourceName: textField.isSecureTextEntry ? "eye-24" : "eye-slash-24"
      ).withTintColor(.senaryText)
    }
  }
}
