import Components
import SnapKit
import Style
import UIKit

/// Hides the end of the transcript behind the input, in the chat's own color. The transcript shows
/// in full above `fadeLayoutGuide`, fades out down it, and stays hidden below.
///
/// `view` goes in the transcript's scroll view, on the sides and the bottom of its frame layout
/// guide. There it is over the rows and under the scroll indicator, stays in place as the rows
/// scroll, and takes the touches the rows under it would. Its top is the guide's, which is left to
/// constrain.
final class ProjectHistoryBottomFadeController {
  let view: UIView
  /// Where the transcript fades out, from its top to its bottom.
  let fadeLayoutGuide = UILayoutGuide()

  // The curve of the chat's top fade, upside down: clear at the top, 80% of the color four fifths
  // of the way down, and all of it at the bottom.
  private lazy var fadeView: GradientView = {
    let view = GradientView(frame: .zero)
    view.colors = [
      .tertiaryBackground.withAlphaComponent(0), .tertiaryBackground.withAlphaComponent(0.8),
      .tertiaryBackground,
    ]
    view.gradientLayer.locations = [0, 0.8, 1]
    return view
  }()
  private lazy var coverView: UIView = {
    let view = UIView(frame: .zero)
    view.backgroundColor = .tertiaryBackground
    return view
  }()

  init() {
    view = UIView(frame: .zero)
    view.layer.zPosition = 1
    view.addLayoutGuide(fadeLayoutGuide)
    view.addSubview(fadeView)
    view.addSubview(coverView)
    fadeLayoutGuide.snp.makeConstraints { make in
      make.top.leading.trailing.equalTo(view)
    }
    fadeView.snp.makeConstraints { make in
      make.edges.equalTo(fadeLayoutGuide)
    }
    coverView.snp.makeConstraints { make in
      make.top.equalTo(fadeLayoutGuide.snp.bottom)
      make.leading.trailing.bottom.equalToSuperview()
    }
  }
}
