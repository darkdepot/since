import AppKit
import SwiftUI
import MeetKit

@main
enum MeetEntry {
    @MainActor static func main() {
        #if DEBUG
        let args = Array(CommandLine.arguments.dropFirst())
        if let command = args.first, MeetRecordingProbe.commands.contains(command) {
            guard args.count == 2, let id = UUID(uuidString: args[1]) else { exit(2) }
            Task { exit(await MeetRecordingProbe.run(command, id: id)) }
            dispatchMain()
        }
        #endif
        MeetApp.main()
    }
}

struct MeetApp: App {
    @NSApplicationDelegateAdaptor(MeetAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var phase
    /// Created with the app, before any scene: the agent channel and the sync timers start
    /// with the app and live until it quits, window or not.
    private let session = MeetApplicationSession.shared
    init() { MeetTextRendering.configure() }
    var body: some Scene {
        Window("Since", id: "main") {
            Group {
                if ProcessInfo.processInfo.environment["MEET_UNIT_TESTING"] == "1" {
                    EmptyView()
                } else {
                    MeetView(model: session.model, calendars: session.calendars, general: session.general, profile: session.profile,
                             agent: session.agent)
                }
            }
            .frame(minWidth: MeetWindowDimensions.minimumWidth, minHeight: MeetWindowDimensions.minimumHeight)
        }
        .defaultSize(width: MeetWindowDimensions.width, height: MeetWindowDimensions.height)
        .windowStyle(.hiddenTitleBar)
        .commands {
            NotesFormatCommands()
            MeetWindowCommands(model: session.model)
            if session.updater.isEnabled {
                AppUpdateCommands(updater: session.updater)
            }
        }
        MenuBarExtra(isInserted: .constant(ProcessInfo.processInfo.environment["MEET_UNIT_TESTING"] != "1")) {
            MeetRecordingMenu(model: session.model)
        } label: {
            MeetRecordingMenu.icon
        }
        .menuBarExtraStyle(.menu)
        .onChange(of: phase, initial: true) { _, _ in
            guard session.model.runsInBackground else { return }
            session.model.updateRecordingPanel { [openWindow] in
                openWindow(id: "main")
                NSApp.activate()
            }
        }
        #if DEBUG
        Window("Components", id: "component-gallery") {
            ComponentGallery()
        }
        .defaultSize(width: MeetWindowDimensions.galleryWidth, height: MeetWindowDimensions.galleryHeight)
        #endif
    }
}

@MainActor private final class MeetAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MeetApplicationSession.shared.model.requestTermination { shouldQuit in
            sender.reply(toApplicationShouldTerminate: shouldQuit)
        }
    }
}

/// App-owned state for the whole process: it survives a closed Window. Order matters:
/// the instance lock, then agent.sock (answering since_starting at once), then the
/// database, then serving agents and the background timers. Lock acquisition precedes
/// every working database opener, including the retry path in MeetModel.
@MainActor private final class MeetApplicationSession {
    static let shared = MeetApplicationSession()
    let model: MeetModel
    let calendars: CalendarModel
    let general: GeneralSettingsModel
    let updater: AppUpdater
    /// The owner's profile with its run-time name sources (Contacts only when already allowed).
    let profile = OwnerProfileModel.app()
    /// nil only in unit tests or when another Meet holds the lock.
    private(set) var agent: AgentConnection?
    private var lease: AgentInstanceLock?
    private init() {
        calendars = CalendarModel.live()
        general = GeneralSettingsModel.live()
        if ProcessInfo.processInfo.environment["MEET_UNIT_TESTING"] == "1" {
            let model = MeetModel(databaseOpener: { try MeetDatabase(url: nil) })
            self.model = model
            self.updater = AppUpdater(configuration: nil, relaunchCoordinator: model.updateRelaunchCoordinator)
            return
        }
        do {
            let lease = try AgentInstanceLock()
            self.lease = lease
            let agent = AgentConnection(lease: lease)
            self.agent = agent
            let model = MeetModel(databaseOpener: { try MeetDatabase(instanceLock: lease) })
            self.model = model
            self.updater = AppUpdater(relaunchCoordinator: model.updateRelaunchCoordinator)
            let calendars = self.calendars
            agent.serve { [weak model] request in
                guard let model else { throw AgentChannelError(code: "open_since", message: "\(MeetApplication.displayName) is closing. Open it again and try again.") }
                return try await model.respondToAgent(request, calendars: calendars)
            }
        } catch {
            // No fallback writer after a lost lock. The existing error surface
            // shows the reason; retry repeats the same failure without opening DB.
            let failure = error
            let model = MeetModel(databaseOpener: { throw failure })
            self.model = model
            self.updater = AppUpdater(configuration: nil, relaunchCoordinator: model.updateRelaunchCoordinator)
        }
        model.startBackgroundWork(calendars: calendars, general: general)
    }
}
