import Combine
import CoreGraphics

@MainActor protocol SidebarCollapsing: AnyObject {
    func setCollapsed(_ collapsed: Bool, animated: Bool)
    /// One frame of an animated change: 0 shown … 1 hidden (`MeetSidebarMotion`).
    func follow(_ progress: CGFloat)
}
extension SidebarCollapsing {
    func follow(_ progress: CGFloat) {}
}

enum MeetRoute: Hashable {
    case home, note(String), settings, people, person(String), promises, promise(String), companies, company(String), inbox, space(String)
    var isNote: Bool { if case .note = self { return true }; return false }
    /// Pages beside the app sidebar that share the Meetings collapse state.
    var isMainSection: Bool {
        switch self { case .home, .people, .person, .promises, .promise, .companies, .company, .inbox, .space: true; default: false }
    }
}

/// Navigation policy is independent of AppKit; only the adapter performs motion.
@MainActor final class SidebarCoordinator: ObservableObject {
    @Published private(set) var isCollapsed: Bool
    private(set) var route: MeetRoute
    private(set) var homeCollapsed = false
    /// The slide the sidebar column and its neighbours share.
    let motion: MeetSidebarMotion
    private weak var sidebar: (any SidebarCollapsing)?
    private let reduceMotion: () -> Bool

    init(route: MeetRoute = .home, reduceMotion: @escaping () -> Bool) {
        self.route = route
        self.isCollapsed = route.isNote
        self.motion = MeetSidebarMotion(collapsed: route.isNote)
        self.reduceMotion = reduceMotion
    }

    func attach(_ sidebar: any SidebarCollapsing) {
        self.sidebar = sidebar
        motion.onFrame = { [weak sidebar] in sidebar?.follow($0) }
        sidebar.setCollapsed(isCollapsed, animated: false)
    }

    func navigate(to next: MeetRoute) {
        guard next != route else { return }
        route = next
        switch next {
        case .settings:
            setCollapsed(false, animated: false)
        case .home, .people, .person, .promises, .promise, .companies, .company, .inbox, .space:
            setCollapsed(homeCollapsed, animated: false)
        case .note:
            setCollapsed(true, animated: false)
        }
    }

    func toggleOnHome() {
        guard route.isMainSection else { return }
        homeCollapsed.toggle()
        setCollapsed(homeCollapsed, animated: true)
    }

    /// Navigation also lands a slide still under way, even when the state is already right.
    private func setCollapsed(_ collapsed: Bool, animated: Bool) {
        let animated = animated && !reduceMotion()
        if collapsed != isCollapsed {
            isCollapsed = collapsed
            sidebar?.setCollapsed(collapsed, animated: animated)
        }
        motion.move(collapsed: collapsed, animated: animated)
    }
}
