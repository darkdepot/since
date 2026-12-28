import SwiftUI

/// Window-relative origins shared by native controls and the inert Search replicas.
enum MeetWindowLayout: CaseIterable {
    case home, note

    var trafficLightsOrigin: CGPoint {
        switch self {
        case .home:
            // Sidebar padding + Window Controls pl 8; the row is 24 high.
            CGPoint(x: MeetSpace.s100 + MeetSpace.s100, y: MeetSize.rowGap + (MeetSpace.s300 - MeetSize.iconXs) / 2)
        case .note:
            CGPoint(x: MeetSpace.s100 + MeetSize.topBarLeading, y: MeetSpace.s100 + (MeetSize.topBar - MeetSize.iconXs) / 2)
        }
    }
}

enum MeetWindowChromeMetrics {
    static let collapsedToolbarLeading: CGFloat = 86
    static let toolbarGap = MeetSpace.s050
    static var toolbarLeading: CGFloat {
        // Sidebar outer padding 8, then Window Controls pr 4.
        MeetLayout.sidebar - MeetSpace.s100 - MeetSpace.s050 - (2 * MeetSize.iconMd + toolbarGap)
    }
}
