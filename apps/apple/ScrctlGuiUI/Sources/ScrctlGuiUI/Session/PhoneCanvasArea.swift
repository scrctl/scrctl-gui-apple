#if os(iOS)
import UIKit
import SwiftUI

/// Shared by adaptive resolution negotiation and the fitted local viewport.
/// Leave the physical sensor side clear, not its mirrored layout margin.
@MainActor
public enum PhoneCanvasArea {
    public static func expansion(in window: UIWindow) -> UIEdgeInsets {
        guard window.traitCollection.userInterfaceIdiom == .phone,
              let orientation = window.windowScene?.effectiveGeometry.interfaceOrientation else { return .zero }
        let safe = window.safeAreaInsets
        switch orientation {
        case .landscapeRight: // Home button on the right, sensors on the left.
            return UIEdgeInsets(top: 0, left: 0, bottom: safe.bottom, right: safe.right)
        case .landscapeLeft:
            return UIEdgeInsets(top: 0, left: safe.left, bottom: safe.bottom, right: 0)
        case .portrait:
            return UIEdgeInsets(top: 0, left: 0, bottom: safe.bottom, right: 0)
        default:
            return .zero
        }
    }

    public static func size(in window: UIWindow) -> CGSize {
        let safe = window.bounds.inset(by: window.safeAreaInsets).size
        let extra = expansion(in: window)
        return CGSize(width: safe.width + extra.left + extra.right, height: safe.height + extra.bottom)
    }

    static func fittedInsets(direction: LayoutDirection) -> EdgeInsets {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow else { return EdgeInsets() }
        let extra = expansion(in: window)
        let ltr = direction == .leftToRight
        return EdgeInsets(top: 0, leading: -(ltr ? extra.left : extra.right),
                          bottom: -extra.bottom, trailing: -(ltr ? extra.right : extra.left))
    }
}
#endif
