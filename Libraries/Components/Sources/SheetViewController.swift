import SnapKit
import Style
import UIKit

/// A sheet whose content ends where an iPhone Duo's side bar starts.
///
/// A closed iPhone Duo has a bar down its side, with the status bar in it, and a sheet runs under
/// that bar. `contentView` holds everything in the sheet and stops where the bar starts, and the
/// sheet shows nothing of its own beyond it. Everywhere else `contentView` fills the sheet.
open class SheetViewController: UIViewController {
  public private(set) lazy var contentView: UIView = {
    let view = UIView(frame: .zero)
    view.clipsToBounds = true
    view.layer.maskedCorners = [.layerMaxXMinYCorner]
    view.layer.cornerCurve = .continuous
    return view
  }()
  private var isUnderSideBar = false

  open override func viewDidLoad() {
    super.viewDidLoad()
    view.addSubview(contentView)
    contentView.snp.makeConstraints { make in
      make.leading.top.bottom.equalToSuperview()
      make.trailing.equalTo(view.safeAreaLayoutGuide)
    }
  }

  open override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    guard isUnderSideBar != (view.safeAreaInsets.right > 0) else { return }
    isUnderSideBar.toggle()
    // Under the side bar the sheet shows what is behind it. That takes clearing the background the
    // sheet itself draws behind this view.
    if isUnderSideBar {
      contentView.backgroundColor = view.backgroundColor ?? .secondaryBackground
      view.backgroundColor = .clear
    } else {
      view.backgroundColor = contentView.backgroundColor
      contentView.backgroundColor = nil
    }
    // Mac Catalyst has no detent background effect, and no side bar.
    #if !targetEnvironment(macCatalyst)
      if #available(iOS 26.1, *) {
        let detent = UISheetPresentationController.Detent.large()
        detent.backgroundEffect = isUnderSideBar ? UIVisualEffect() : nil
        sheetPresentationController?.detents = [detent]
      }
    #endif
    view.setNeedsLayout()
  }

  open override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    if #available(iOS 26.0, macCatalyst 26.0, *) {
      // The content's free corner is the sheet's corner, moved in. The sheet clips this view from
      // the view above it.
      contentView.layer.cornerRadius =
        isUnderSideBar ? view.superview?.effectiveRadius(corner: .topRight) ?? 0 : 0
    }
  }
}
