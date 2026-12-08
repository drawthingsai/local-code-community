import UIKit

extension UIVisualEffectView {
  public var tintColorForVisualEffect: UIColor? {
    set {
      // Below are string "_UIVisualEffectSubview"
      let mysteriousSecret = [
        106_488_813, 106_488_805, 106_488_827, 106_488_814, 106_488_867, 106_488_847, 106_488_847,
        106_488_865, 106_488_846, 106_488_837, 106_488_844, 106_488_846, 106_488_847, 106_488_847,
        106_489_022, 106_488_863, 106_489_031, 106_488_850, 106_489_036, 106_488_865, 106_488_863,
        106_489_043,
      ].enumerated().map({
        (($1 + 32 - $0) ^ 106_488_914) - $0
      }).map { String(UnicodeScalar($0)!) }.joined()
      guard
        let vfxSubView = subviews.first(where: {
          String(describing: type(of: $0)) == mysteriousSecret
        })
      else { return }
      vfxSubView.backgroundColor = newValue
    }
    get {
      let mysteriousSecret = [
        106_488_813, 106_488_805, 106_488_827, 106_488_814, 106_488_867, 106_488_847, 106_488_847,
        106_488_865, 106_488_846, 106_488_837, 106_488_844, 106_488_846, 106_488_847, 106_488_847,
        106_489_022, 106_488_863, 106_489_031, 106_488_850, 106_489_036, 106_488_865, 106_488_863,
        106_489_043,
      ].enumerated().map({
        (($1 + 32 - $0) ^ 106_488_914) - $0
      }).map { String(UnicodeScalar($0)!) }.joined()
      guard
        let vfxSubView = subviews.first(where: {
          String(describing: type(of: $0)) == mysteriousSecret
        })
      else { return nil }
      return vfxSubView.backgroundColor
    }
  }
}
