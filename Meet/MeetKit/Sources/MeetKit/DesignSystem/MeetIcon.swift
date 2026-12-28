import SwiftUI

enum MeetIcon: String, CaseIterable {
    case actionClose = "action-close"
    case actionEnter = "action-enter"
    case actionMore = "action-more"
    case actionSearch = "action-search"
    case refreshCw = "lucide-refresh-cw"
    case navBack = "nav-back"
    case navHome = "nav-home"
    case navSettings = "nav-settings"
    case navSidebar = "nav-sidebar"
    case objectCalendar = "object-calendar"
    case objectCloud = "object-cloud"
    case objectDocument = "object-document"
    case objectImage = "object-image"
    case objectFolder = "object-folder"
    case objectLock = "object-lock"
    case objectMic = "object-mic"
    case objectSliders = "object-sliders"
    case objectWaveform = "object-waveform"
    case statusAlert = "status-alert"
    case statusLoader = "status-loader"
    case arrowDown = "arrow-down"
    case arrowUp = "arrow-up"
    case check = "check"
    case chevronRight = "chevron-right"
    case chevronsUpDown = "chevrons-up-down"
    case copy = "copy"
    case link = "lucide-link"
    case arrowUpRight = "lucide-arrow-up-right"
    case unlink = "lucide-unlink"
    case pencil = "pencil"
    case trash2 = "trash-2"
    static let bundle = Bundle.module
    var image: Image { Image(rawValue, bundle: Self.bundle) }
}

struct MeetIconView: View {
    let icon: MeetIcon
    var size: CGFloat = MeetSize.iconMd
    var body: some View {
        icon.image.renderingMode(.template).resizable().scaledToFit()
            .frame(width: size, height: size).accessibilityHidden(true)
    }
}
