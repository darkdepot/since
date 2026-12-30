import AppKit
import SwiftUI
import MeetKit

@main
enum MeetEntry {
    @MainActor static func main() {
        #if DEBUG
        let args = Array(CommandLine.arguments.dropFirst())
        if QAVerificationConfiguration.isRequested() {
            if let command = args.first, MeetRecordingProbe.commands.contains(command) {
                FileHandle.standardError.write(Data("Since QA verification mode cannot be combined with recording probe command \(command).\n".utf8))
                exit(2)
            }
            switch QAVerificationConfiguration.validate() {
            case .success(let configuration):
                MeetApplicationSession.pendingQAConfiguration = configuration
            case .failure(let error):
                FileHandle.standardError.write(Data("Since QA verification mode refused to start: \(error.localizedDescription)\n".utf8))
                exit(2)
            }
        } else if let command = args.first, MeetRecordingProbe.commands.contains(command) {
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
    #if DEBUG
    init() { MeetTextRendering.configure(defaults: session.defaults) }
    #else
    init() { MeetTextRendering.configure() }
    #endif
    var body: some Scene {
        Window("Since", id: "main") {
            Group {
                if ProcessInfo.processInfo.environment["MEET_UNIT_TESTING"] == "1" {
                    EmptyView()
                } else {
                    #if DEBUG
                    if let qa = session.qa {
                        MeetView(model: qa.model, calendars: qa.calendars, general: qa.general,
                                 people: qa.people, promises: qa.promises, companies: qa.companies,
                                 profile: qa.profile, agent: qa.agent)
                            .defaultAppStorage(qa.defaults)
                            .background { QAReadinessObserver(session: qa) }
                    } else {
                        MeetView(model: session.model, calendars: session.calendars, general: session.general, profile: session.profile,
                                 agent: session.agent)
                    }
                    #else
                    MeetView(model: session.model, calendars: session.calendars, general: session.general, profile: session.profile,
                             agent: session.agent)
                    #endif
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
        MenuBarExtra(isInserted: .constant(session.showsMenuBarExtra)) {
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
    #if DEBUG
    static var pendingQAConfiguration: QAVerificationConfiguration?
    let qa: QAVerificationSession?
    #endif
    static let shared = MeetApplicationSession()
    let model: MeetModel
    let calendars: CalendarModel
    let general: GeneralSettingsModel
    let updater: AppUpdater
    let defaults: UserDefaults
    let showsMenuBarExtra: Bool
    /// The owner's profile with its run-time name sources (Contacts only when already allowed).
    let profile: OwnerProfileModel
    /// nil only in unit tests or when another Meet holds the lock.
    private(set) var agent: AgentConnection?
    private var lease: AgentInstanceLock?
    private init() {
        #if DEBUG
        if let configuration = Self.pendingQAConfiguration {
            do {
                let qa = try QAVerificationSession(configuration: configuration)
                self.qa = qa
                self.model = qa.model
                self.calendars = qa.calendars
                self.general = qa.general
                self.profile = qa.profile
                self.defaults = qa.defaults
                self.agent = qa.agent
                self.lease = qa.lease
                self.updater = AppUpdater(configuration: nil, relaunchCoordinator: qa.model.updateRelaunchCoordinator)
                self.showsMenuBarExtra = false
                Task { @MainActor in
                    do {
                        try await qa.seedIfNeeded()
                    } catch {
                        FileHandle.standardError.write(Data("Since QA verification mode failed to seed fixtures: \(error.localizedDescription)\n".utf8))
                        exit(2)
                    }
                }
                return
            } catch {
                FileHandle.standardError.write(Data("Since QA verification mode failed to initialize: \(error.localizedDescription)\n".utf8))
                exit(2)
            }
        }
        self.qa = nil
        #endif
        defaults = .standard
        profile = OwnerProfileModel.app()
        calendars = CalendarModel.live()
        let isUnitTesting = ProcessInfo.processInfo.environment["MEET_UNIT_TESTING"] == "1"
        #if DEBUG
        let cloudSyncConfiguration: CloudSyncConfiguration? = nil
        #else
        let cloudSyncConfiguration = CloudSyncConfiguration.resolve(
            infoDictionary: Bundle.main.infoDictionary,
            bundleIdentifier: Bundle.main.bundleIdentifier,
            isDebug: false,
            isUnitTesting: isUnitTesting
        )
        #endif
        general = GeneralSettingsModel.live(iCloudSyncAvailable: cloudSyncConfiguration != nil)
        showsMenuBarExtra = !isUnitTesting
        if isUnitTesting {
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
        model.startBackgroundWork(calendars: calendars, general: general, cloudSyncConfiguration: cloudSyncConfiguration)
    }
}
