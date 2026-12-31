import SwiftUI

/// Window-relative origins shared by native controls and the inert Search replicas.
enum DSWindowLayout: CaseIterable {
    case home, note

    var trafficLightsOrigin: CGPoint {
        switch self {
        case .home:
            // Sidebar padding + Window Controls pl 8; the row is 24 high.
            CGPoint(x: DSSpace.s100 + DSSpace.s100, y: DSSize.rowGap + (DSSpace.s300 - DSSize.iconXs) / 2)
        case .note:
            CGPoint(x: DSSpace.s100 + DSSize.topBarLeading, y: DSSpace.s100 + (DSSize.topBar - DSSize.iconXs) / 2)
        }
    }
}

enum DSWindowChromeMetrics {
    static let collapsedToolbarLeading: CGFloat = 86
    static let toolbarGap = DSSpace.s050
    static var toolbarLeading: CGFloat {
        // Sidebar outer padding 8, then Window Controls pr 4.
        DSLayout.sidebar - DSSpace.s100 - DSSpace.s050 - (2 * DSSize.iconMd + toolbarGap)
    }
}
