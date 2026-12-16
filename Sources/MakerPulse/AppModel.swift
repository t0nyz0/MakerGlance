import AppKit
import Foundation
import MakerPulseCore
import UserNotifications
import SwiftUI

enum Destination: String, CaseIterable, Identifiable {
    case overview = "Dashboard", models = "Models", myPrints = "My Prints", creator = "Analytics", followers = "Followers", activity = "Activity", rewards = "Rewards", settings = "Settings"
    var id: String { rawValue }
    static var sidebar: [Self] { [.overview, .models, .myPrints, .creator, .settings] }
    var sidebarParent: Self { switch self { case .activity, .rewards: .overview; case .followers: .creator; default: self } }
    var symbol: String {
        switch self { case .overview: "square.grid.2x2"; case .models: "cube.transparent"; case .myPrints: "printer"; case .creator: "chart.bar.xaxis"; case .followers: "person.2"; case .activity: "waveform.path"; case .rewards: "sparkles"; case .settings: "slider.horizontal.3" }
    }
}
enum AnalyticsSection: String, CaseIterable, Identifiable {
    case local = "Local trends", creator = "Creator Center", community = "Followers"
    var id: String { rawValue }
}

private struct FirstSetupCredentialError: LocalizedError {
    let ownerID: String
    let underlying: any Error

    var errorDescription: String? {
        "MakerWorld profile \(ownerID) was saved for public monitoring. To enable private data, retry sign-in for that profile. \(underlying.localizedDescription)"
    }
}

@MainActor final class AppModel: ObservableObject {
    @Published var state = LibraryState()
    @Published var performanceSamples: [Sample] = []
    @Published var histories: [String: [Sample]] = [:]
    @Published var modelActivityReports: [ModelActivityWindow: [ObservedModelActivity]] = [:]
    @Published var latestModelIncreases: [String: [Metric: LatestMetricIncrease]] = [:]
    private var modelCheckRecency = ModelCheckRecency()
    @Published var dashboardActivityWindow: ModelActivityWindow = .today
    @Published var dashboardShowsAllModels = false
    var dashboardModelSelection: WatchedModelSelection {
        WatchedModelSelection(ranked: WatchedModelSorting.ordered(modelActivityReports[dashboardActivityWindow] ?? [], by: state.preferences.dashboardSort, basis: state.preferences.dashboardSortBasis), watches: state.watches, expanded: dashboardShowsAllModels)
    }
    private var modelActivitySamples: [String: [Sample]] = [:]
    private var modelActivityTask: Task<Void, Never>?
    @Published var destination: Destination = .overview
    @Published var analyticsSection: AnalyticsSection = .local
    @Published var analyticsMetric: Metric = .likes
    @Published var syncing = false
    @Published var loaded = false
    @Published var status = "Opening your local library…"
    @Published var issues: [String] = []
    @Published var connection = "Public API"
    @Published var selectedModel: Design?
    @Published var auditWatchFilter: ModelWatchFilter?
    @Published var nextRefreshDate: Date?
    @Published var privateIssues: [String] = []
    var openWindowAction: (() -> Void)?
    @Published var notificationStatus = "Not enabled"
    @Published var auditScheme: ColorScheme? { didSet { applyAppearance() } }
    @Published var auditAppearance: AppearanceChoice? { didSet { applyAppearance() } }
    @Published var accountSessionAvailable = false
    @Published var restoringSession = true
    @Published private(set) var accountOperationInProgress = false
    @Published var profileLive = false
    @Published var printSearch = ""
    @Published var printOutcome = PrintOutcome.all
    @Published var printPrinter = ""
    @Published var printRange = PrintHistoryRange.all
    @Published var printOrder = PrintHistoryOrder.newest
    var visiblePrintJobs: [PrintJob] { PrintHistoryQuery.select(myPrints?.jobs ?? [], search: printSearch, outcome: printOutcome, printer: printPrinter.isEmpty ? nil : printPrinter, range: printRange, order: printOrder) }
    @Published var printsLoading = false
    @Published var printsStatus = "Connect your existing Bambu session to load private cloud print history."
    private var livePrintHistory = false
    var myPrints: PrintHistory? { state.printHistory?.accountID == state.preferences.userID ? state.printHistory : nil }
    @Published var privateSyncing = false
    @Published var inboxStatus = "Connect a Bambu session in Settings to load the private inbox."
    @Published var directMessagesStatus = "Connect direct messages in Settings to check for new messages."
    @Published var directMessagesConnected = false
    @Published private(set) var canRemoveSavedDirectMessageCredential = false
    @Published private(set) var removingDirectMessageCredential = false
    @Published var connectingDirectMessages = false
    private var directMessagesSyncing = false
    private var directMessageCredential: DirectMessageCredential?
    private var directMessageGeneration = 0
    private var directMessageAuthorization: Task<DirectMessageCredential, any Error>?
    private var directMessageSnapshot: Task<DirectMessageBatch, any Error>?
    private var directMessageSaveTask: Task<Void, any Error>?
    private let directMessageAPI = DirectMessageService()
    @Published var rewardsStatus = "Connect a Bambu session in Settings to load private balances."
    @Published var walletStatus = "Wallet data has not been verified."
    @Published var balanceHistory: [BalanceSample] = []
    @Published var dailyBaselines: [String: [Metric: Sample]] = [:]
    @Published var authenticationStatus = "Public data works without signing in."
    @Published var creatorLoading = false
    @Published var creatorStatus = "Choose a UTC period to load the private Creator Center report."
    private var auditInProgress = false
    private var liveInbox = false, liveRewards = false, livePointsLedger = false, liveWalletLedger = false, liveCreator = false, liveCreatorDaily = false, liveCreatorProfiles = false, liveCreatorProfilesDaily = false
    var api = MakerWorldAPI()
    let databaseURL: URL
    var isolatedQA: Bool { usingFixture || CommandLine.arguments.contains("--qa-library") }
    var isDemo: Bool { CommandLine.arguments.contains("--demo") }
    private var storage: Storage?
    private let libraryWrites = LibraryWriteQueue()
    private var accountSessionGeneration: UInt64 = 0
    private var connectionRefresh = ConnectionRefresh()
    private var privateRefreshAttempt: UInt64?
    private var retrySessionToken: String?
    private var rewardDeadlineTask: Task<Void, Never>?
    private var rewardDeadline: Date?
    private var saving: Task<Void, Never>?
    private var saveRequested = false
    private var saveFailed = false
    private var usingFixture = false
    var libraryAvailable: Bool { loaded && storage != nil }
    private var verificationWindow: NSWindow?
    private var pollingTask: Task<Void, Never>?
    private var calendarObservers: [NSObjectProtocol] = []
    private var wakeObserver: NSObjectProtocol?
    private var scheduledRefreshQueued = false
    private var markReadWhenLibraryLoads = false
    var unread: Int { state.activity.filter { !$0.isRead }.count }
    var watching: Int { ModelWatchFilter.watched.count(state.models, watches: state.watches) }
    var isRefreshing: Bool { syncing || privateSyncing || printsLoading || connectingDirectMessages || directMessagesSyncing }
    var menuStatus: MenuStatus { MenuStatus(unread: unread, refreshing: isRefreshing || restoringSession, attention: !issues.isEmpty || !privateIssues.isEmpty) }
    func showMain(_ section: Destination = .overview, modelID: String? = nil) {
        destination = section
        selectedModel = modelID.flatMap { id in state.models.first { $0.id == id } }
        if let window = NSApp.windows.first(where: { $0.title == AppIdentity.displayName && $0.contentView != nil && !($0 is NSPanel) }) ?? verificationWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            activitySurfaceOpened()
        } else {
            openWindowAction?()
        }
        NSApp.activate(ignoringOtherApps: true)
    }
    func activitySurfaceOpened() {
        guard !isDemo else { return }
        guard loaded else {
            markReadWhenLibraryLoads = true
            return
        }
        if unread > 0 { markAllRead() }
    }
    func openNotification(_ identifier: String) {
        guard !isDemo, !isolatedQA else { return }
        switch ActivityLinks.notificationDestination(for: identifier, activities: state.activity, followers: state.followers,
                                                     events: state.account?.events ?? [], profileHandle: state.profile?.handle) {
        case .profile(let url), .website(let url):
            if NSWorkspace.shared.open(url) {
                let ids = Set(identifier.split(separator: "|").map(String.init))
                if ActivityAlerts.markRead(ids, in: &state) { save(); scheduleRewardDeadline() }
                removeSystemNotifications(for: ids)
            } else {
                showMain(.activity)
            }
        case .followers:
            analyticsSection = .community; showMain(.creator)
        case .activity:
            showMain(.activity)
        }
    }
    var activeFollowers: [Follower] { state.followers.filter(\.isFollowing) }
    var appearance: AppearanceChoice { state.preferences.appearance }
    var effectiveColorScheme: ColorScheme? {
        let choice = auditAppearance ?? appearance
        return auditScheme ?? (choice == .system ? nil : choice == .light ? .light : .dark)
    }
    func setAppearance(_ choice: AppearanceChoice) { state.preferences.appearanceChoice = choice; applyAppearance(); save() }
    func setTextSize(_ percent: Int) { state.preferences.textScalePercent = TextScalePolicy.normalized(percent); save() }
    func setDashboardSort(_ sort: WatchedModelSort) { state.preferences.watchedModelSort = sort; save() }
    func setDashboardSortBasis(_ basis: WatchedSortBasis) { state.preferences.watchedSortBasis = basis; save() }
    func setWatchedLayout(_ layout: WatchedModelLayout) { state.preferences.watchedModelLayout = layout; save() }
    private func applyAppearance() {
        NSApp.appearance = effectiveColorScheme.map { NSAppearance(named: $0 == .dark ? .darkAqua : .aqua)! }
    }
    func openAnalytics(_ metric: Metric? = nil) {
        if metric == .followers { analyticsSection = .community }
        else { analyticsSection = .local; analyticsMetric = metric ?? .likes }
        destination = .creator
    }

    // Exercise the same refresh and write paths against an isolated database
    // without starting the app, observing macOS or opening the user's Keychain.
    init(isolatedStorage: Storage, url: URL, state: LibraryState, api: MakerWorldAPI) {
        databaseURL = url
        usingFixture = true
        storage = isolatedStorage
        self.state = state
        self.api = api
        loaded = true
        restoringSession = false
    }

    init() {
        if CommandLine.arguments.contains("--demo") {
            databaseURL = FileManager.default.temporaryDirectory.appendingPathComponent("MakerGlance-Demo-\(UUID().uuidString)").appendingPathComponent("analytics.sqlite")
        } else if let flag = CommandLine.arguments.firstIndex(of: "--qa-library"), CommandLine.arguments.indices.contains(flag + 1) {
            databaseURL = URL(fileURLWithPath: CommandLine.arguments[flag + 1]).appendingPathComponent("analytics.sqlite")
        } else {
            databaseURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(AppIdentity.supportDirectoryName, isDirectory: true).appendingPathComponent("analytics.sqlite")
        }
        Task { await start() }
        for name in [Notification.Name.NSCalendarDayChanged, NSNotification.Name.NSSystemTimeZoneDidChange] {
            calendarObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.loadDailyBaselines(); self?.rebuildModelActivity() }
            })
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.scheduleRewardDeadline(force: true)
                if self.nextRefreshDate.map({ $0 <= Date() }) ?? true { self.performScheduledRefresh() }
            }
        }
    }
    func start() async {
        if let flag = CommandLine.arguments.firstIndex(of: "--print-history-probe"), CommandLine.arguments.indices.contains(flag + 1) {
            await PrintHistoryProbe.run(output: URL(fileURLWithPath: CommandLine.arguments[flag+1]), library: databaseURL)
            NSApp.terminate(nil); return
        }
        do {
            let store = try Storage(url: databaseURL)
            if isDemo {
                try await DemoScene.install(in: self, store: store)
                storage = store
                if let flag = CommandLine.arguments.firstIndex(of: "--demo-capture"), CommandLine.arguments.indices.contains(flag + 1) {
                    try await DemoScene.capture(in: self, directory: URL(fileURLWithPath: CommandLine.arguments[flag + 1]))
                    NSApp.terminate(nil)
                }
                return
            }
            if isolatedQA, CommandLine.arguments.contains("--qa-demo-fixture") {
                try await DemoScene.seedVerificationLibrary(store)
            }
            let saved = try await store.load()
            let rewardsHistory = try await store.balanceHistory()
            state = await Task.detached(priority: .userInitiated) {
                var repaired = saved
                RewardLedger.repair(&repaired, history: rewardsHistory)
                AccountAnalytics.repairEventDescriptions(in: &repaired)
                await AccountAnalytics.repairLedgerBoosts(in: &repaired, storage: store)
                return repaired
            }.value
            if !(state.account?.preferences.eventNotifications.contains(.device) ?? false) {
                state.activity.removeAll { $0.presentation?.kind == .device || $0.title == "Printer update" }
            }
            let migratePolling = state.preferences.pollingSelectionVersion == nil
            if state.preferences.pollingSelectionVersion == nil {
                if state.preferences.pollingMinutes == 15 { state.preferences.pollingMinutes = 10 }
                state.preferences.pollingSelectionVersion = 1
            }
            if state.account != nil || migratePolling { try await store.commit(state) }
            storage = store
            balanceHistory = rewardsHistory
            loaded = true
            if !isolatedQA { AppDelegate.current?.connectNotificationHandler(to: self) }
            if markReadWhenLibraryLoads {
                markReadWhenLibraryLoads = false
                activitySurfaceOpened()
            }
            if CommandLine.arguments.contains("--open-settings") { destination = .settings }
            applyAppearance()
            await loadHistory()
            var previousChecks: [String: [Metric: MetricObservation]] = [:]
            for design in state.models { previousChecks[design.id] = try await store.latestMetricObservations(entity: "model:\(design.id)") }
            modelCheckRecency = ModelCheckRecency(baselines: previousChecks)
            await refreshNotificationStatus()
            if isolatedQA {
                api = MakerWorldAPI(transport: UIReplayTransport(state: state), minimumInterval: 0)
                restoringSession = false; connection = "Isolated UI verification"
                authenticationStatus = "Isolated UI verification. No session is loaded."
                inboxStatus = "Local verification fixtures. No credentials loaded."
                rewardsStatus = "Local verification fixtures. No credentials loaded."
                status = "Showing local observations for UI verification"
                if let flag = CommandLine.arguments.firstIndex(of: "--model-badge-audit"), CommandLine.arguments.indices.contains(flag + 1) {
                    let output = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
                    do { try FreshPillAuditView.render(model: self, to: output) }
                    catch { try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true); try? Data(error.localizedDescription.utf8).write(to: output.appendingPathComponent("error.txt")) }
                } else if let flag = CommandLine.arguments.firstIndex(of: "--sidebar-money-audit"), CommandLine.arguments.indices.contains(flag + 1) {
                    let output = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
                    do { try await SidebarMoneyAudit.run(model: self, directory: output) }
                    catch { try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true); try? Data(error.localizedDescription.utf8).write(to: output.appendingPathComponent("error.txt")) }
                } else if let flag=CommandLine.arguments.firstIndex(of:"--dashboard-pointer-audit"),CommandLine.arguments.indices.contains(flag+1) {
                    let output=URL(fileURLWithPath:CommandLine.arguments[flag+1])
                    do {try await DashboardPointerAudit.run(model:self,directory:output)}
                    catch {try? FileManager.default.createDirectory(at:output,withIntermediateDirectories:true);try? Data(error.localizedDescription.utf8).write(to:output.appendingPathComponent("error.txt"))}
                } else if let directory = auditDirectory { await captureAudit(directory: directory) }
                NSApp.terminate(nil); return
            }
            if state.preferences.userID.isEmpty {
                await restoreDirectMessages()
                restoringSession = false; connection = "Choose a profile"; destination = .settings
                status = "Set up your creator profile in Settings"
                authenticationStatus = "Connect your own account below, or enter its public numeric user ID."
                return
            }
            status = "Opening saved analytics · checking Keychain access…"
            connection = "Checking saved Keychain session…"
            inboxStatus = "Checking Keychain access. Saved inbox history remains available."
            rewardsStatus = "Checking Keychain access. Balances show the last verified observation."
            authenticationStatus = "Waiting for macOS Keychain access to your saved session…"
            creatorStatus = "Waiting for Keychain access to the saved session."
            await writeConnectionDiagnostics()
            let publicRefresh = Task { await refresh(forceFollowers: false, forceLedgers: auditDirectory != nil) }
            schedulePolling()
            if let directory = auditDirectory {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(5))
                    guard let self, !self.accountSessionAvailable else { return }
                    // Render saved/public UI even if macOS is waiting for user
                    // Keychain consent. The report distinguishes cached data
                    // from private feeds actually verified in this process.
                    await self.captureAudit(directory: directory)
                }
            }
            do {
                if let token = try await Task.detached(priority: .userInitiated, operation: { try SessionKeychain.read() }).value {
                    await verifySavedSession(token)
                } else {
                    connection = "Public API"
                    authenticationStatus = "No saved session is available. Connect below to refresh private data."
                }
            } catch {
                connection = "Public API · Keychain unavailable"
                authenticationStatus = "Saved session unavailable: \(error.localizedDescription)"
                privateIssues.append(authenticationStatus)
            }
            await restoreDirectMessages()
            restoringSession = false
            if !accountSessionAvailable {
                inboxStatus = authenticationStatus
                rewardsStatus = authenticationStatus
                creatorStatus = authenticationStatus
            }
            await publicRefresh.value
            if accountSessionAvailable, !syncing, privateRefreshAttempt != accountSessionGeneration {
                await refreshPrivateAndNotify(forceLedgers: auditDirectory != nil)
            }
            if let flag = CommandLine.arguments.firstIndex(of: "--ui-audit"), CommandLine.arguments.indices.contains(flag + 1) {
                if accountSessionAvailable { await loadCreator(scope: .models, period: CreatorPeriod()) }
                await captureAudit(directory: URL(fileURLWithPath: CommandLine.arguments[flag + 1]))
            }
        } catch {
            storage = nil
            loaded = true; restoringSession = false; issues = [error.localizedDescription]; status = "Local storage needs attention"
            if isDemo, CommandLine.arguments.contains("--demo-capture") {
                let output = FileManager.default.temporaryDirectory.appendingPathComponent("MakerGlance-Demo-CaptureFailure.txt")
                try? Data((error.localizedDescription + "\nOwned windows: " + NSApp.windows.map(\.title).joined(separator: ", ")).utf8).write(to: output)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
                if let flag = CommandLine.arguments.firstIndex(of: "--demo-capture"), CommandLine.arguments.indices.contains(flag + 1) {
                    let directory = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
                    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try? Data(error.localizedDescription.utf8).write(to: directory.appendingPathComponent("CAPTURE-ERROR.txt"))
                }
                NSApp.terminate(nil)
            }
        }
    }

    // Keep a successfully read credential in memory only while verification
    // can recover. Network failure must not trigger another Keychain prompt.
    func verifySavedSession(_ token: String) async {
        retrySessionToken = nil
        let owner = state.preferences.userID
        guard !owner.isEmpty else { return }
        let generation = accountSessionGeneration
        do {
            _ = try await SessionConnection.validateOwner(token: token, expectedUserID: owner, backend: api)
            guard generation == accountSessionGeneration, state.preferences.userID == owner else { return }
            await activateAccountSession(token)
            connection = "Keychain session available"
            authenticationStatus = "Your saved session is available. Private feeds refresh in the background."
        } catch {
            guard generation == accountSessionGeneration else { return }
            let retryable: Bool
            if case PulseError.http(let status) = error {
                retryable = status == 408 || status == 429 || (500...599).contains(status)
            } else {
                retryable = (error as? URLError).map {
                    [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                     .dnsLookupFailed, .notConnectedToInternet, .dataNotAllowed,
                     .internationalRoamingOff, .callIsActive, .resourceUnavailable].contains($0.code)
                } ?? false
            }
            if retryable { retrySessionToken = token }
            connection = retryable ? "Public API · verification pending" : "Public API · reconnect in Settings"
            authenticationStatus = retryable
                ? "Could not reach MakerWorld to verify the saved session. The next refresh will retry."
                : "Saved session could not be verified: \(error.localizedDescription)"
            privateIssues = [authenticationStatus]
            inboxStatus = authenticationStatus
            rewardsStatus = authenticationStatus
            creatorStatus = authenticationStatus
        }
    }

    func refresh(forceFollowers: Bool = true, forceLedgers: Bool = false) async {
        if isDemo { status = "Offline demo · fictional observations"; return }
        guard !syncing, !privateSyncing, !printsLoading, !connectingDirectMessages,
              !state.preferences.userID.isEmpty, libraryAvailable else { return }
        syncing = true
        ImageRefresh.shared.retry()
        issues = []
        defer {
            syncing = false
            launchPendingConnectionRefresh()
        }
        if !restoringSession, !accountOperationInProgress, !accountSessionAvailable, let token = retrySessionToken {
            restoringSession = true
            await verifySavedSession(token)
            if accountSessionAvailable && !isolatedQA { await restoreDirectMessages() }
            restoringSession = false
        }
        let userID = state.preferences.userID
        var freshEvents: [Activity] = []
        var successful = 0
        status = "Updating profile…"
        do {
            let profile = try await api.profile(userID: userID)
            guard profile.id == userID else { throw PulseError.accountMismatch }
            let date = Date()
            let events = try await updateLibrary(samples: ["profile": Sample(date: date, counts: profile.counts)]) {
                Analytics.ingestProfile(profile, into: &$0, at: date)
            }
            freshEvents += events; successful += 1
            profileLive = !isolatedQA
        } catch { issues.append("Profile: \(error.localizedDescription)") }
        status = "Updating model library…"
        do {
            let models = try await api.models(userID: userID)
            let date = Date()
            let samples = Dictionary(models.map { ("model:\($0.id)", Sample(date: date, counts: $0.counts)) }, uniquingKeysWith: { a, _ in a })
            let events = try await updateLibrary(samples: samples) {
                Analytics.ingestModels(models, into: &$0, at: date)
            }
            for design in models { modelActivitySamples[design.id, default: []].append(Sample(date: date, counts: design.counts)) }
            rebuildModelActivity()
            freshEvents += events; successful += 1
            modelCheckRecency.recordSuccessful(models, at: date)
            latestModelIncreases = modelCheckRecency.increases
        } catch { issues.append("Models: \(error.localizedDescription)") }
        let followersDue = forceFollowers || state.lastFollowerSync.map { Date().timeIntervalSince($0) >= 3600 } ?? true
        if followersDue {
            status = "Checking all follower pages…"
            do {
                let followers = try await api.followers(userID: userID)
                let events = try await updateLibrary {
                    Analytics.ingestFollowers(followers, into: &$0, at: Date())
                }
                freshEvents += events; successful += 1
            } catch { issues.append("Followers: \(error.localizedDescription)") }
        }
        let sessionGeneration = accountSessionGeneration
        let directGeneration = directMessageGeneration
        let privateEvents = await refreshPrivate(forceLedgers: forceLedgers, withinFullRefresh: true)
        if sessionGeneration == accountSessionGeneration {
            freshEvents += privateEvents.filter { directGeneration == directMessageGeneration || !$0.id.hasPrefix("direct:") }
        }
        await notify(freshEvents)
        await loadHistory()
        status = issues.isEmpty && privateIssues.isEmpty ? "Up to date · saved on this Mac" : successful > 0 ? "Partially updated · saved history preserved" : "Offline · showing saved history"
        schedulePolling()
        await writeConnectionDiagnostics()
    }

    private func loadHistory() async {
        guard let storage else { return }
        do { balanceHistory = try await storage.balanceChartHistory() }
        catch { issues.append(error.localizedDescription) }
        do {
            histories["profile"] = try await storage.history(entity: "profile", limit: 2000)
            // Period comparisons need actual boundary observations rather than
            // the chart's 2,000-bucket display series. This is local data only.
            performanceSamples = try await storage.activityHistory(entity: "profile", since: Date().addingTimeInterval(-366 * 86400))
            var activity: [String: [Sample]] = [:]
            for design in state.models {
                activity[design.id] = try await storage.activityHistory(entity: "model:\(design.id)", since: Date().addingTimeInterval(-7 * 86400))
            }
            modelActivitySamples = activity
            rebuildModelActivity()
            loadDailyBaselines()
        } catch { issues.append(error.localizedDescription) }
    }
    private func loadDailyBaselines() {
        dailyBaselines = DailyBaselineIndex.build(profile: performanceSamples, models: modelActivitySamples)
    }

    // Charts for an individual model are only needed by its detail sheet.
    // Cache the most recently opened chart until a different sample is saved.
    private var detailCache: (id: String, observation: Date?, samples: [Sample])?
    func modelHistory(for id: String) async throws -> [Sample] {
        let key = "model:\(id)"
        if isDemo { return histories[key] ?? [] }
        let observation = state.lastModelSync
        if let detailCache, detailCache.id == id, detailCache.observation == observation { return detailCache.samples }
        guard let storage else { throw PulseError.database("Model history is unavailable.") }
        let samples = try await storage.history(entity: key, limit: 2000)
        try Task.checkCancellation()
        if state.lastModelSync == observation { detailCache = (id, observation, samples) }
        return samples
    }
    func dayGrowth(for design: Design, metric: Metric) -> DayGrowth {
        DayGrowth.evaluate(metric: metric, baseline: dailyBaselines["model:\(design.id)"]?[metric], current: design.counts)
    }
    func profileDayGrowth(_ metric: Metric) -> DayGrowth {
        DayGrowth.evaluate(metric: metric, baseline: dailyBaselines["profile"]?[metric], current: state.profile?.counts ?? Counts())
    }
    private func requireAccountSession(_ generation: UInt64) throws {
        try Task.checkCancellation()
        guard accountSessionAvailable, generation == accountSessionGeneration else { throw CancellationError() }
    }

    private func refreshPrivateAndNotify(forceLedgers: Bool = false) async {
        let generation = accountSessionGeneration
        let directGeneration = directMessageGeneration
        let events = await refreshPrivate(forceLedgers: forceLedgers)
        guard generation == accountSessionGeneration else { return }
        await notify(events.filter { directGeneration == directMessageGeneration || !$0.id.hasPrefix("direct:") })
    }

    @discardableResult func refreshPrivate(forceLedgers: Bool = false, withinFullRefresh: Bool = false) async -> [Activity] {
        guard !privateSyncing, !restoringSession, !accountOperationInProgress, let storage, accountSessionAvailable else { return [] }
        let generation = accountSessionGeneration
        let userID = state.preferences.userID
        privateRefreshAttempt = generation
        connectionRefresh.started(withinFullRefresh ? .full : .privateFeeds, generation: generation)
        privateSyncing = true
        defer {
            privateSyncing = false
            launchPendingConnectionRefresh()
        }
        privateIssues = []
        var alerts: [Activity] = []
        inboxStatus = "Loading account activity…"
        do {
            let batch = try await api.inboxBatch(known: state.account?.inboxCheckpoints, forceFull: forceLedgers)
            let fresh = try await updateLibrary(validate: { try requireAccountSession(generation) }) {
                return AccountAnalytics.ingestInbox(batch, into: &$0, at: Date())
            }
            try requireAccountSession(generation)
            alerts += fresh
            liveInbox = batch.failures.isEmpty
            privateIssues += batch.failures
            inboxStatus = liveInbox ? "Private inbox synced. Read status is local to MakerGlance."
                : "Some inbox categories could not refresh. Their saved history is preserved. " + batch.failures.joined(separator: " ")
        } catch {
            guard generation == accountSessionGeneration, !(error is CancellationError) else { return [] }
            inboxStatus = error.localizedDescription
            privateIssues.append("Inbox: \(error.localizedDescription)")
        }
        alerts += await refreshDirectMessages()
        guard generation == accountSessionGeneration else { return [] }
        rewardsStatus = "Loading points and cash estimate…"
        do {
            var balance = try await api.pointsBalance()
            let balanceObservedAt = Date()
            var warnings: [String] = []
            var walletObservedAt: Date?
            try requireAccountSession(generation)
            do { balance = try await api.cashEstimate(into: balance) }
            catch { warnings.append("Cash estimate unavailable: \(error.localizedDescription)") }
            try requireAccountSession(generation)
            do {
                balance = try await api.walletBalance(into: balance)
                walletObservedAt = Date()
                try requireAccountSession(generation)
                walletStatus = "Wallet updated. Each balance shows its own verification time."
            } catch {
                try requireAccountSession(generation)
                walletStatus = "Wallet unavailable: \(error.localizedDescription)"
                privateIssues.append(walletStatus)
            }
            var transactions: [RewardTransaction]?
            let account = state.account
            let pointsChanged = [RewardMetric.regularPoints, .exclusivePoints].contains { balance[$0] != nil && balance[$0] != account?.balance?.balance[$0] }
            let pendingRetry = RewardLedger.shouldRetry(in: state, at: Date())
            let pointsDue = pendingRetry || account?.ledgerReasonVersion != RewardLedger.version || pointsChanged || account?.transactionsImported != true || (account?.lastTransactionSync.map { Date().timeIntervalSince($0) >= 3600 } ?? true) || (account?.transactions.contains { $0.localIdentity == true && $0.id.split(separator: ":").count == 3 } ?? false)
            if pointsDue || forceLedgers {
                do {
                    transactions = try await api.rewardTransactions(userID: userID)
                    try requireAccountSession(generation)
                    livePointsLedger = true
                }
                catch { warnings.append("Points ledger unavailable: \(error.localizedDescription)") }
            }
            try requireAccountSession(generation)
            var walletTransactions: [WalletTransaction]?
            let walletChanged = [RewardMetric.cashAvailable, .cashPending, .cashIncome].contains { balance[$0] != nil && balance[$0] != account?.balance?.balance[$0] }
            let walletDue = walletChanged || (account?.lastWalletSync.map { Date().timeIntervalSince($0) >= 3600 } ?? true)
            if walletDue || forceLedgers {
                do {
                    walletTransactions = try await api.walletTransactions()
                    try requireAccountSession(generation)
                    liveWalletLedger = true
                    walletStatus += " Income ledger verified."
                } catch {
                    try requireAccountSession(generation)
                    walletStatus += " Income ledger unavailable: \(error.localizedDescription)"
                    privateIssues.append("Wallet income ledger: \(error.localizedDescription)")
                }
            }
            let observedBalance = balance, ledger = transactions, walletLedger = walletTransactions
            let date = balanceObservedAt, ledgerTime = Date()
            let metricTimes: [RewardMetric: Date] = walletObservedAt.map { time in
                [.cashAvailable: time, .cashPending: time, .cashIncome: time, .cashTransferred: time, .cashWithdrawing: time]
            } ?? [:]
            let fresh = try await commitLibrary(balance: BalanceSample(date: date, balance: balance),
                                                 validate: { try requireAccountSession(generation) }) { current in
                try requireAccountSession(generation)
                return await Task.detached(priority: .utility) {
                    var next = current
                    let fresh = AccountAnalytics.ingestRewards(observedBalance, transactions: ledger,
                        walletTransactions: walletLedger, into: &next, at: date, ledgerObservedAt: ledgerTime, metricObservedAt: metricTimes)
                    if ledger != nil { await AccountAnalytics.repairLedgerBoosts(in: &next, storage: storage) }
                    return (next, fresh)
                }.value
            }
            try requireAccountSession(generation)
            alerts += fresh
            liveRewards = true
            if !withinFullRefresh {
                let history = try await storage.balanceChartHistory()
                try requireAccountSession(generation)
                balanceHistory = history
            }
            rewardsStatus = warnings.isEmpty ? "Balances refreshed. Pending point changes can alert after 30 minutes while connected." : warnings.joined(separator: "\n")
            privateIssues += warnings
        } catch {
            guard generation == accountSessionGeneration, !(error is CancellationError) else { return [] }
            rewardsStatus = error.localizedDescription
            privateIssues.append("Rewards: \(error.localizedDescription)")
        }
        guard generation == accountSessionGeneration else { return [] }
        await refreshPrintHistory(forceFull: forceLedgers, withinPrivateRefresh: true)
        await writeConnectionDiagnostics()
        return generation == accountSessionGeneration ? alerts : []
    }
    func refreshPrintHistory(forceFull: Bool = false, withinPrivateRefresh: Bool = false) async {
        guard !printsLoading, libraryAvailable, accountSessionAvailable, !isDemo else { return }
        if !withinPrivateRefresh && (syncing || privateSyncing) { return }
        let generation = accountSessionGeneration
        let userID = state.preferences.userID
        printsLoading = true
        printsStatus = "Reading cloud print history…"
        defer {
            printsLoading = false
            launchPendingConnectionRefresh()
        }
        do {
            let known = myPrints
            let full = forceFull || known?.lastFullSync.map { Date().timeIntervalSince($0) >= 3600 } ?? true
            let batch = try await api.printTasks(known: known, forceFull: full)
            let history = try await updateLibrary(validate: { try requireAccountSession(generation) }) { next in
                var history = next.printHistory ?? PrintHistory(accountID: userID)
                try history.merge(batch, accountID: userID, at: Date())
                next.printHistory = history
                return history
            }
            try requireAccountSession(generation)
            livePrintHistory = true
            printsStatus = "Last checked " + (history.lastSync?.formatted(date: .abbreviated, time: .shortened) ?? "just now") + (batch.complete ? " · complete cloud crawl saved." : " · recent and unfinished jobs checked. Full history refreshes on the first poll after an hour.")
        } catch {
            guard generation == accountSessionGeneration, !(error is CancellationError) else { return }
            printsStatus = "Print history could not refresh: " + error.localizedDescription + " Saved jobs are preserved."
            privateIssues.append("My Prints: " + error.localizedDescription)
        }
        await writeConnectionDiagnostics()
    }
    func setEventNotification(_ kind: EventKind, enabled: Bool) {
        var account = state.account ?? AccountState()
        if enabled { account.preferences.eventNotifications.insert(kind) } else { account.preferences.eventNotifications.remove(kind) }
        state.account = account
        if !enabled {
            let ids = LocalControls.removeRemoteActivities(for: [kind], in: &state)
            removeSystemNotifications(for: ids)
            if !ids.isEmpty { rebuildModelActivity() }
        }
        save()
    }
    func setBalanceNotification(_ metric: RewardMetric, enabled: Bool) {
        var account = state.account ?? AccountState()
        if enabled { account.preferences.balanceNotifications.insert(metric) } else { account.preferences.balanceNotifications.remove(metric) }
        state.account = account; save()
        scheduleRewardDeadline()
    }
    func setDirectMessageNotifications(_ enabled: Bool) {
        var account = state.account ?? AccountState()
        account.preferences.directMessageNotifications = enabled
        state.account = account; save()
    }

    func connectDirectMessages() async {
        guard !isDemo, !isolatedQA, !isRefreshing, !restoringSession, !removingDirectMessageCredential,
              !accountOperationInProgress, accountSessionAvailable else { return }
        connectingDirectMessages = true; directMessageGeneration += 1
        directMessageCredential = nil; directMessagesConnected = false
        let generation = directMessageGeneration
        defer {
            connectingDirectMessages = false
            launchPendingConnectionRefresh()
        }
        directMessagesStatus = "Connecting direct messages… Complete any normal macOS Keychain prompt."
        do {
            let profileID = state.preferences.userID
            let authorize = Task { try await api.authorizeDirectMessages(using: directMessageAPI, profileID: profileID) }
            directMessageAuthorization = authorize
            defer { directMessageAuthorization = nil }
            let session = try await authorize.value
            guard generation == directMessageGeneration else { return }
            let save = Task.detached(priority: .userInitiated) { try DirectMessageKeychain.save(session) }
            directMessageSaveTask = save
            defer { directMessageSaveTask = nil }
            try await save.value
            guard generation == directMessageGeneration else { return }
            canRemoveSavedDirectMessageCredential = true
            directMessageCredential = session; directMessagesConnected = true
            let alerts = await refreshDirectMessages()
            await notify(alerts)
        } catch {
            if generation == directMessageGeneration { directMessagesStatus = "Direct messages could not connect: " + error.localizedDescription }
        }
        await writeConnectionDiagnostics()
    }

    private func restoreDirectMessages() async {
        guard !removingDirectMessageCredential else { return }
        let generation = directMessageGeneration
        do {
            if accountSessionAvailable {
                let saved = try await Task.detached(priority: .userInitiated) { try DirectMessageKeychain.read() }.value
                guard generation == directMessageGeneration, accountSessionAvailable else { return }
                canRemoveSavedDirectMessageCredential = saved != nil
                guard let saved else { return }
                if saved.profileID == state.preferences.userID, saved.expiresAt > Date() {
                    directMessageCredential = saved
                    directMessagesConnected = true
                    directMessagesStatus = "Saved direct-message connection available."
                } else {
                    directMessagesStatus = "Reconnect direct messages in Settings. Saved activity is preserved."
                }
            } else {
                let exists = try await Task.detached(priority: .userInitiated) { try DirectMessageKeychain.exists() }.value
                guard generation == directMessageGeneration else { return }
                canRemoveSavedDirectMessageCredential = exists
            }
        } catch {
            guard generation == directMessageGeneration else { return }
            canRemoveSavedDirectMessageCredential = true
            directMessagesStatus = error.localizedDescription
        }
    }

    @discardableResult private func refreshDirectMessages() async -> [Activity] {
        guard !isDemo, !isolatedQA, !directMessagesSyncing, let session = directMessageCredential else { return [] }
        guard session.expiresAt > Date() else {
            directMessageCredential = nil; directMessagesConnected = false
            directMessagesStatus = "Direct-message connection expired. Reconnect in Settings; saved activity is preserved."
            return []
        }
        directMessagesSyncing = true; defer { directMessagesSyncing = false }
        let generation = directMessageGeneration
        directMessagesStatus = "Checking direct messages…"
        do {
            let date = Date()
            let known = state.account?.directMessages
            let snapshot = Task { try await directMessageAPI.snapshot(session: session, known: known, at: date) }
            directMessageSnapshot = snapshot
            defer { directMessageSnapshot = nil }
            let batch = try await snapshot.value
            guard generation == directMessageGeneration else { return [] }
            let alerts = try await updateLibrary(validate: {
                guard generation == directMessageGeneration else { throw CancellationError() }
            }) { next in
                var account = next.account ?? AccountState()
                var metadata = account.directMessages
                let result = try DirectMessageAnalytics.ingest(batch, profileID: next.preferences.userID,
                    metadata: &metadata, into: &next, at: date, notificationsEnabled: account.preferences.allowsDirectMessageAlerts)
                account.directMessages = metadata
                next.account = account
                return result
            }
            guard generation == directMessageGeneration else { return [] }
            directMessagesStatus = batch.hasMoreHistory
                ? "Direct-message catch-up saved. The next refresh will continue checking older messages."
                : "Direct messages checked. Read status stays local; message bodies are not stored."
            return alerts
        } catch {
            guard generation == directMessageGeneration else { return [] }
            if error as? DirectMessageServiceError == .authentication {
                directMessageCredential = nil; directMessagesConnected = false
            }
            directMessagesStatus = "Direct messages could not refresh: " + error.localizedDescription
            privateIssues.append(directMessagesStatus); return []
        }
    }

    // Register synchronously with the button press. A subsequent Quit must
    // wait even when the asynchronous Keychain work has not started yet.
    @Published private(set) var removingCredentials = false
    private var credentialRemoval: Task<Bool, Never>?

    func removeCredentials(directMessagesOnly: Bool) {
        guard !isDemo, !isolatedQA, !accountOperationInProgress, !restoringSession else { return }
        beginCredentialRemoval {
            if directMessagesOnly { return await self.disconnectDirectMessages() }
            return await self.disconnect()
        }
    }

    func beginCredentialRemoval(_ operation: @escaping @MainActor () async -> Bool) {
        guard credentialRemoval == nil else { return }
        removingCredentials = true
        credentialRemoval = Task {
            defer {
                credentialRemoval = nil
                removingCredentials = false
            }
            return await operation()
        }
    }

    func finishCredentialRemoval() async -> Bool {
        guard let task = credentialRemoval else { return true }
        return await task.value
    }

    private func disconnectDirectMessages() async -> Bool {
        guard !isDemo, !isolatedQA, !removingDirectMessageCredential else { return false }
        removingDirectMessageCredential = true
        defer { removingDirectMessageCredential = false }
        invalidateDirectMessageSession()
        if let save = directMessageSaveTask { _ = try? await save.value }
        await finishPendingLibraryWrite()
        do {
            try await Task.detached(priority: .userInitiated) { try DirectMessageKeychain.delete() }.value
            canRemoveSavedDirectMessageCredential = false
            directMessagesStatus = "Direct-message connection removed. Saved activity is preserved."
            return true
        } catch {
            canRemoveSavedDirectMessageCredential = true
            directMessagesStatus = error.localizedDescription
            return false
        }
    }

    private func invalidateDirectMessageSession() {
        directMessageGeneration += 1
        directMessageAuthorization?.cancel()
        directMessageSnapshot?.cancel()
        directMessageCredential = nil
        directMessagesConnected = false
    }
    private func scheduleRewardDeadline(force: Bool = false, minimumDelay: TimeInterval = 0) {
        let date = accountSessionAvailable && !isDemo && !isolatedQA
            ? RewardLedger.nextNotificationDate(in: state, at: Date()) : nil
        guard force || rewardDeadline != date else { return }
        rewardDeadlineTask?.cancel()
        rewardDeadlineTask = nil
        rewardDeadline = date
        guard let date else { return }
        let generation = accountSessionGeneration
        rewardDeadlineTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(minimumDelay, date.timeIntervalSinceNow))) }
            catch { return }
            guard let self, !Task.isCancelled, generation == self.accountSessionGeneration else { return }
            self.rewardDeadline = nil
            self.rewardDeadlineTask = nil
            do {
                let alerts = try await self.issueRewardNotifications(at: Date(), generation: generation)
                try self.requireAccountSession(generation)
                await self.notify(alerts)
            } catch is CancellationError { return }
            catch {
                self.issues.append("Could not save pending rewards: \(error.localizedDescription)")
                self.scheduleRewardDeadline(force: true, minimumDelay: 60)
            }
        }
    }

    func issueRewardNotifications(at date: Date, generation: UInt64? = nil) async throws -> [Activity] {
        let expected = generation ?? accountSessionGeneration
        return try await updateLibrary(validate: { try requireAccountSession(expected) }) { next in
            RewardLedger.issueDueNotifications(in: &next, at: date)
        }
    }

    private func rebuildModelActivity() {
        modelActivityTask?.cancel()
        let now = Date(), designs = state.models, samples = modelActivitySamples, events = state.activity
        modelActivityTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let job = Task.detached(priority: .utility) {
                var output: [ModelActivityWindow: [ObservedModelActivity]] = [:]
                for window in ModelActivityWindow.allCases {
                    if Task.isCancelled { break }
                    output[window] = ModelActivity.ranked(designs: designs, samples: samples, events: events, window: window, now: now)
                }
                return output
            }
            let reports = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            self?.modelActivityReports = reports
        }
    }

    func waitForModelActivity() async { await modelActivityTask?.value }

    // Collapse edits made during another write into one additional commit.
    // Read the state inside the write turn so that a newer import always wins.
    func save() {
        guard let storage else { return }
        saveRequested = true
        guard saving == nil else { return }
        saving = Task {
            defer { saving = nil }
            while saveRequested {
                do {
                    try await libraryWrites.perform {
                        saveRequested = false
                        try await storage.commit(state)
                    }
                    saveFailed = false
                } catch {
                    saveFailed = true
                    issues.append("Could not save your changes: \(error.localizedDescription)")
                    break
                }
            }
        }
    }

    var hasPendingEdits: Bool { saving != nil || saveFailed }

    func flushEdits() async -> Bool {
        if saveFailed && saving == nil { save() }
        while let task = saving { await task.value }
        return !saveFailed
    }

    func auditStoredWatches() async throws -> [String: WatchRule] {
        guard isolatedQA, let storage else { throw PulseError.incomplete("isolated watch persistence verification") }
        _ = await flushEdits()
        return try await storage.load().watches
    }
    func auditStoredActivity() async throws -> [Activity] {
        guard isolatedQA, let storage else { throw PulseError.incomplete("isolated activity persistence verification") }
        _ = await flushEdits()
        return try await storage.load().activity
    }
    func auditStoredDirectMessagePreference() async throws -> Bool? {
        guard isolatedQA, let storage else { throw PulseError.incomplete("isolated direct-message preference verification") }
        _ = await flushEdits()
        return try await storage.load().account?.preferences.directMessageNotifications
    }
    func auditStoredTextSize() async throws -> Int {
        guard isolatedQA, let storage else { throw PulseError.incomplete("isolated text size verification") }
        _ = await flushEdits()
        return try await storage.load().preferences.textSizePercent
    }
    func auditStoredDashboardSort() async throws -> Preferences {
        guard isolatedQA, let storage else { throw PulseError.incomplete("isolated dashboard sort verification") }
        _ = await flushEdits()
        return try await storage.load().preferences
    }
    func auditStoredWatchedLayout() async throws -> WatchedModelLayout {
        guard isolatedQA, let storage else { throw PulseError.incomplete("isolated layout persistence verification") }
        _ = await flushEdits()
        return try await storage.load().preferences.watchedLayout
    }
    func setPollingMinutes(_ minutes: Int) {
        guard PollingPolicy.valid(minutes) else { return }
        state.preferences.pollingMinutes = minutes; state.preferences.pollingSelectionVersion = 1
        save(); schedulePolling()
    }
    private func schedulePolling(after delay: TimeInterval? = nil) {
        pollingTask?.cancel()
        let seconds = delay ?? PollingPolicy.delay(minutes: state.preferences.pollingMinutes)
        nextRefreshDate = Date().addingTimeInterval(seconds)
        guard !isolatedQA else { return }
        pollingTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.performScheduledRefresh()
        }
    }
    private func performScheduledRefresh() {
        guard !scheduledRefreshQueued else { return }
        if isRefreshing { schedulePolling(after: 30); return }
        pollingTask?.cancel(); pollingTask = nil; nextRefreshDate = nil; scheduledRefreshQueued = true
        // The timer owns only its sleep. Changing an interval cannot cancel an
        // in-flight network import or start an overlapping refresh.
        Task { [weak self] in
            guard let self else { return }
            await self.refresh(forceFollowers: false)
            self.scheduledRefreshQueued = false
            // A private import may have started between queuing this task and
            // entering refresh. Never leave a configured profile without a timer.
            if self.nextRefreshDate == nil, self.libraryAvailable, !self.state.preferences.userID.isEmpty {
                self.schedulePolling(after: 30)
            }
        }
    }
    func setAllWatches(enabled: Bool) {
        for design in state.models { var rule = state.watches[design.id] ?? WatchRule(); rule.enabled = enabled; state.watches[design.id] = rule }
        save()
    }
    private func updateLibrary<Result: Sendable>(samples: [String: Sample] = [:],
        validate: @MainActor () throws -> Void = {},
        _ update: @MainActor (inout LibraryState) throws -> Result) async throws -> Result {
        try await commitLibrary(samples: samples, validate: validate) { current in
            try validate()
            var next = current
            let result = try update(&next)
            return (next, result)
        }
    }

    private func finishPendingLibraryWrite() async {
        // A write already handed to SQLite can finish. Disconnect waits for
        // it to drain and generation checks reject any later responses.
        _ = await flushEdits()
        await Task { @MainActor in try? await libraryWrites.perform {} }.value
    }

    private func commitLibrary<Result: Sendable>(samples: [String: Sample] = [:], balance: BalanceSample? = nil,
        validate: @MainActor () throws -> Void = {},
        _ prepare: @MainActor (LibraryState) async throws -> (LibraryState, Result)) async throws -> Result {
        guard let storage else { throw PulseError.database("The library is unavailable for saving") }
        return try await libraryWrites.perform {
            let (observation, result) = try await prepare(state)
            try Task.checkCancellation()
            try validate()
            try await storage.commit(observation, samples: samples, balance: balance)
            var next = observation
            // Preserve any local read, dismiss or preference edits made while
            // SQLite was saving. Profile setup alone establishes the owner.
            var editedWhileSaving = false
            if next.account == nil, let preferences = state.account?.preferences {
                next.account = AccountState()
                next.account?.preferences = preferences
                editedWhileSaving = true
            }
            if LocalControls.preserve(from: state, in: &next) { editedWhileSaving = true }
            if next.preferences.userID != observation.preferences.userID {
                next.preferences.userID = observation.preferences.userID
                next.preferences.handle = observation.preferences.handle
                editedWhileSaving = true
            }
            let activityChanged = state.activity != next.activity
            state = next
            if activityChanged && samples.isEmpty { rebuildModelActivity() }
            scheduleRewardDeadline()
            if editedWhileSaving { save() }
            return result
        }
    }
    func loadCreator(scope: CreatorScope, period: CreatorPeriod) async {
        guard !creatorLoading, libraryAvailable, accountSessionAvailable else { return }
        let generation = accountSessionGeneration
        creatorLoading = true; creatorStatus = "Loading \(scope.title.lowercased()) for \(period.startText) through \(period.endText) UTC…"
        defer { creatorLoading = false }
        switch scope {
        case .models: liveCreator = false; liveCreatorDaily = false
        case .profiles: liveCreatorProfiles = false; liveCreatorProfilesDaily = false
        }
        do {
            let report = try await api.creatorReport(scope: scope, period: period)
            try await updateLibrary(validate: { try requireAccountSession(generation) }) {
                $0.creatorReport = report.preservingDailyHistory(from: $0.creatorReport)
            }
            try requireAccountSession(generation)
            let dailyVerified = !(report.history?.isEmpty ?? true)
            switch scope {
            case .models: liveCreator = true; liveCreatorDaily = dailyVerified
            case .profiles: liveCreatorProfiles = true; liveCreatorProfilesDaily = dailyVerified
            }
            creatorStatus = "Verified read-only report · \(report.rows.count) rows returned by MakerWorld."
        } catch {
            guard generation == accountSessionGeneration, !(error is CancellationError) else { return }
            creatorStatus = error.localizedDescription + " Your last saved report is preserved."
        }
        await writeConnectionDiagnostics()
    }
    func updateWatch(_ id: String, _ change: (inout WatchRule) -> Void) {
        var rule = state.watches[id] ?? WatchRule(); change(&rule); state.watches[id] = rule; save()
    }
    func clearActivity(_ id: String? = nil) {
        let ids = Set(state.activity.filter { id == nil || $0.id == id }.map(\.id))
        guard id == nil || !ids.isEmpty else { return }
        state.dismissedActivityIDs = (state.dismissedActivityIDs ?? []).union(ids)
        state.activity.removeAll { ids.contains($0.id) }
        rebuildModelActivity()
        scheduleRewardDeadline()
        save()
        if id == nil {
            removeAllSystemNotifications()
        } else {
            removeSystemNotifications(for: ids)
        }
    }
    func markAllRead() {
        if ActivityAlerts.markRead(in: &state) { save(); scheduleRewardDeadline() }
        removeAllSystemNotifications()
    }
    private func removeAllSystemNotifications() {
        guard !isolatedQA, !isDemo else { return }
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }
    private func removeSystemNotifications(for ids: Set<String>) {
        guard !isolatedQA, !isDemo, !ids.isEmpty else { return }
        // A summary is one system notification. Remove it if it contains a
        // dismissed row, leaving unrelated summaries and local rows intact.
        let matchingIDs: @Sendable ([UNNotificationRequest]) -> [String] = { requests in
            requests.compactMap { request -> String? in
                let recorded = request.content.userInfo[ActivityAlerts.requestActivityIDsKey] as? [String]
                return ActivityAlerts.requestIncludesActivity(identifier: request.identifier, recordedIDs: recorded, matching: ids)
                    ? request.identifier : nil
            }
        }
        UNUserNotificationCenter.current().getPendingNotificationRequests { @Sendable requests in
            let matching = matchingIDs(requests)
            if !matching.isEmpty {
                UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: matching)
            }
        }
        UNUserNotificationCenter.current().getDeliveredNotifications { @Sendable notifications in
            let matching = matchingIDs(notifications.map(\.request))
            if !matching.isEmpty {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: matching)
            }
        }
    }
    func enableNotifications() async {
        guard !isolatedQA, !isDemo else { return }
        do {
            state.preferences.notificationsEnabled = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
            save(); await refreshNotificationStatus()
        } catch { issues.append("Notifications: \(error.localizedDescription)") }
    }
    func refreshNotificationStatus() async {
        guard !isolatedQA, !isDemo else { return }
        let s = await UNUserNotificationCenter.current().notificationSettings()
        notificationStatus = switch s.authorizationStatus { case .authorized, .provisional: "Allowed"; case .denied: "Disabled in System Settings"; default: "Not enabled" }
    }
    private func notify(_ events: [Activity]) async {
        let events = ActivityAlerts.pending(events, in: state).filter {
            !$0.id.hasPrefix("direct:") || (directMessageCredential?.expiresAt ?? .distantPast) > Date()
        }
        guard !isolatedQA, !isDemo, state.preferences.notificationsEnabled, !events.isEmpty else { return }
        // Coalesce a busy polling cycle into one notification; every event remains
        // inspectable in Activity. Initial import produces no events.
        let content = UNMutableNotificationContent()
        content.title = events.count == 1 ? events[0].notificationTitle : "\(events.count) MakerWorld updates"
        content.body = events.count == 1 ? events[0].notificationDetail : events.prefix(3).map { "\($0.notificationTitle): \($0.notificationDetail)" }.joined(separator: "\n")
        content.sound = .default
        let activityIDs = events.map(\.id).sorted()
        content.userInfo[ActivityAlerts.requestActivityIDsKey] = activityIDs
        let id = activityIDs.joined(separator: "|")
        let accountGeneration = accountSessionGeneration
        let messageGeneration = directMessageGeneration
        let includesAccountEvents = activityIDs.contains { $0.hasPrefix("remote:") || $0.hasPrefix("balance:") }
        let includesDirectMessages = activityIDs.contains { $0.hasPrefix("direct:") }
        let center = UNUserNotificationCenter.current()
        do {
            try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
            let sessionChanged = (includesAccountEvents && accountSessionGeneration != accountGeneration)
                || (includesDirectMessages && directMessageGeneration != messageGeneration)
            // A click, settings change, or disconnect can race system delivery.
            if sessionChanged || !state.preferences.notificationsEnabled || ActivityAlerts.pending(events, in: state).count != events.count {
                center.removePendingNotificationRequests(withIdentifiers: [id])
                center.removeDeliveredNotifications(withIdentifiers: [id])
            }
        }
        catch { issues.append("Update saved, notification delivery failed: \(error.localizedDescription)") }
    }
    private func beginAccountOperation() throws {
        guard !isDemo, !isolatedQA else { throw PulseError.database("Account setup is unavailable in preview mode") }
        guard libraryAvailable else { throw PulseError.database("The library is unavailable. Reopen MakerGlance after resolving the storage error.") }
        guard !accountOperationInProgress, !restoringSession else {
            throw PulseError.database("Wait for the current account operation to finish")
        }
        accountOperationInProgress = true
    }

    private var canStartConnectionRefresh: Bool {
        libraryAvailable && accountSessionAvailable && !accountOperationInProgress && !isRefreshing
    }

    private func launchPendingConnectionRefresh() {
        guard connectionRefresh.isPending, canStartConnectionRefresh else { return }
        Task {
            guard let scope = connectionRefresh.readyScope(generation: accountSessionGeneration,
                                                            ready: canStartConnectionRefresh) else { return }
            switch scope {
            case .full: await refresh()
            case .privateFeeds: await refreshPrivateAndNotify()
            }
        }
    }

    private func activateAccountSession(_ token: String, refresh: ConnectionRefresh.Scope? = nil) async {
        accountSessionGeneration &+= 1
        accountSessionAvailable = false
        scheduleRewardDeadline()
        connectionRefresh.cancel()
        await api.useSession(token)
        if let refresh { connectionRefresh.request(refresh, generation: accountSessionGeneration) }
        accountSessionAvailable = true
        retrySessionToken = nil
        creatorStatus = "Choose a UTC period to load the private Creator Center report."
        privateIssues.removeAll()
        scheduleRewardDeadline()
    }

    func connect(token raw: String) async throws {
        try beginAccountOperation()
        defer {
            accountOperationInProgress = false
            launchPendingConnectionRefresh()
        }
        let ownerID = state.preferences.userID
        let isFirstSetup = ownerID.isEmpty
        do {
            _ = try await SessionConnection.connect(raw: raw, expectedUserID: ownerID, backend: api,
                storage: KeychainSessionStorage(), prepareOwner: { profile in
                    try await self.bindSessionOwner(profile, existingOwner: ownerID)
                }, activate: { token in
                    await self.activateAccountSession(token, refresh: isFirstSetup ? .full : .privateFeeds)
                }, progress: { stage in
                    await self.reportConnectionStage(stage)
                })
            connection = "Connected securely"
            if isFirstSetup { destination = .overview }
            if directMessageCredential == nil { await restoreDirectMessages() }
            await writeConnectionDiagnostics()
        } catch {
            var failure: any Error = error
            if isFirstSetup && !state.preferences.userID.isEmpty && !accountSessionAvailable {
                connection = "Public API"
                failure = FirstSetupCredentialError(ownerID: state.preferences.userID, underlying: error)
                Task { await refresh() }
            }
            authenticationStatus = failure.localizedDescription
            await writeConnectionDiagnostics()
            throw failure
        }
    }

    private func bindSessionOwner(_ profile: Profile, existingOwner: String) async throws {
        guard state.preferences.userID == existingOwner else { throw PulseError.accountMismatch }
        // Commit ownership before Keychain changes. A failed adoption leaves
        // both the saved token and the API session untouched.
        if existingOwner.isEmpty {
            try await updateLibrary { try ProfileSetup.adopt(profile, into: &$0) }
        }
    }

    private func reportConnectionStage(_ stage: ConnectionStage) {
        authenticationStatus = stage.message
    }

    func configurePublicProfile(id raw: String) async throws {
        try beginAccountOperation()
        defer { accountOperationInProgress = false }
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ProfileSetup.validID(input), state.preferences.userID.isEmpty else { throw PulseError.malformed("numeric user ID") }
        let digits = input.drop(while: { $0 == "0" })
        let id = digits.isEmpty ? "0" : String(digits)
        let profile = try await api.profile(userID: id)
        guard profile.id == id else { throw PulseError.accountMismatch }
        try await updateLibrary { try ProfileSetup.adopt(profile, into: &$0) }
        connection = "Public API"; destination = .overview
        Task { await refresh() }
    }
    private func writeConnectionDiagnostics() async {
        let report: [String: Any] = ["version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Dev",
            "rewardReasonParserVerified": state.account?.transactions.allSatisfy { $0.parserVersion == RewardLedger.version } == true,
            "rewardReasonVersion": state.account?.ledgerReasonVersion ?? 0, "sessionAvailable": accountSessionAvailable, "connection": connection, "authenticationStatus": authenticationStatus,
            "inboxStatus": inboxStatus, "directMessagesConnected": directMessagesConnected, "directMessagesStatus": directMessagesStatus,
            "directMessagesVerified": state.account?.directMessages?.lastSync != nil,
            "rewardsStatus": rewardsStatus, "walletStatus": walletStatus, "schemas": await api.schemaDiagnostics,
            "inboxVerified": state.account?.lastEventSync != nil, "rewardsVerified": state.account?.balance != nil, "ledgerVerified": state.account?.transactionsImported == true,
            "creatorStatus": creatorStatus, "creatorVerified": state.creatorReport != nil, "creatorDailyVerified": !(state.creatorReport?.history?.isEmpty ?? true), "walletLedgerVerified": state.account?.lastWalletSync != nil,
            "myPrintsVerifiedThisRun": livePrintHistory, "myPrintsSaved": myPrints?.jobs.count ?? 0, "privateFeedsVerifiedThisRun": ["inbox": liveInbox, "rewards": liveRewards, "pointsLedger": livePointsLedger, "walletLedger": liveWalletLedger, "creator": liveCreator, "creatorDaily": liveCreatorDaily, "creatorProfiles": liveCreatorProfiles, "creatorProfilesDaily": liveCreatorProfilesDaily]]
        let path = databaseURL.deletingLastPathComponent().appendingPathComponent("connection-status.json")
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: path, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        }
    }
    private func disconnect() async -> Bool {
        guard !isDemo, !isolatedQA, !accountOperationInProgress, !restoringSession else { return false }
        accountOperationInProgress = true
        defer { accountOperationInProgress = false }
        accountSessionGeneration &+= 1
        connectionRefresh.cancel()
        invalidateDirectMessageSession()
        accountSessionAvailable = false
        retrySessionToken = nil
        scheduleRewardDeadline()
        privateIssues.removeAll()
        liveInbox = false; liveRewards = false; livePointsLedger = false; liveWalletLedger = false
        livePrintHistory = false; liveCreator = false; liveCreatorDaily = false
        liveCreatorProfiles = false; liveCreatorProfilesDaily = false
        connection = "Public API"
        inboxStatus = "Connect in Settings to refresh the private inbox."
        rewardsStatus = "Connect in Settings to refresh private balances."
        printsStatus = "Connect in Settings to refresh cloud print history."
        walletStatus = "Connect in Settings to refresh the wallet."
        creatorStatus = "Connect in Settings to refresh Creator Center reports."
        await api.useSession(nil)
        let removedMessages = await disconnectDirectMessages()
        await finishPendingLibraryWrite()
        do {
            try await Task.detached(priority: .userInitiated) { try SessionKeychain.delete() }.value
            authenticationStatus = "Saved Bambu session removed."
        } catch {
            authenticationStatus = "Could not remove the saved Bambu session from Keychain. Try removing it again."
            privateIssues.append(authenticationStatus)
            await writeConnectionDiagnostics()
            return false
        }
        await writeConnectionDiagnostics()
        return removedMessages
    }

    // Explicit developer verification mode captures this app's own rendered
    // window; it never inspects other apps or changes real watch preferences.
    private func prepareVerificationWindow() {
        guard isolatedQA else { return }
        if let existing = NSApp.windows.first(where: { $0.title == AppIdentity.displayName && $0.contentView != nil && !($0 is NSPanel) }) {
            verificationWindow = existing
        } else {
            // A fresh accessory-only QA bundle has no restored WindowGroup.
            // Host the same production root explicitly, without live data.
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 860), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = AppIdentity.displayName
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: RootView().environmentObject(self).appFont(.body)
                .environment(\.appTextScale, state.preferences.textScaleFactor).tint(Palette.controlFill))
            verificationWindow = window
        }
        AppDelegate.current?.reopenHandler = { [weak self] in self?.showMain() }
        verificationWindow?.center()
        verificationWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    private func captureAudit(directory: URL) async {
        while auditInProgress { try? await Task.sleep(for: .milliseconds(100)) }
        auditInProgress = true; defer { auditInProgress = false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            if isolatedQA { prepareVerificationWindow() }
            let nativeControls = isolatedQA ? try await NativeControlAudit.run(directory: directory) : [:]
            guard let window = NSApp.windows.first(where: { $0.title == AppIdentity.displayName }), let view = window.contentView else {
                throw PulseError.incomplete("native window verification")
            }
            var renderSizes: [String: [String: Double]] = [:]
            func snapshot(_ name: String) throws {
                view.layoutSubtreeIfNeeded(); view.displayIfNeeded()
                guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw PulseError.incomplete("window capture") }
                view.cacheDisplay(in: view.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("\(name).png"))
                renderSizes[name] = ["width": view.bounds.width, "height": view.bounds.height]
            }
            func firstScroll(in node: NSView) -> NSScrollView? {
                if let scroll = node as? NSScrollView { return scroll }
                for child in node.subviews { if let scroll = firstScroll(in: child) { return scroll } }
                return nil
            }
            func watchControl(in node: NSView) -> NSSegmentedControl? {
                if let control = node as? NSSegmentedControl, control.identifier?.rawValue == "model-watch-filter" { return control }
                for child in node.subviews { if let found = watchControl(in: child) { return found } }
                return nil
            }
            func scroll(_ y: CGFloat) {
                guard let scroll = firstScroll(in: view), let document = scroll.documentView else { return }
                let limit = max(0, document.bounds.height - scroll.contentView.bounds.height)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: min(y, limit)))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            func preview<V: View>(_ content: V, name: String, size: NSSize) throws {
                let host = NSHostingView(rootView: content.appFont(.body).environment(\.appTextScale, state.preferences.textScaleFactor))
                host.frame = NSRect(origin: .zero, size: size); host.appearance = NSApp.appearance
                host.layoutSubtreeIfNeeded()
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw PulseError.incomplete("preview capture") }
                host.cacheDisplay(in: host.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("\(name).png"))
            }
            func previewRewardRows<V: View>(_ content: V, name: String) async throws {
                let host = NSHostingView(rootView: content.appFont(.body).environment(\.appTextScale, state.preferences.textScaleFactor))
                host.frame = NSRect(x: 0, y: 0, width: 950, height: 1450); host.appearance = NSApp.appearance
                host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(650))
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw PulseError.incomplete("reward row preview") }
                host.cacheDisplay(in: host.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent(name + ".png"))
            }
            window.setContentSize(NSSize(width: 1280, height: 860)); window.makeKeyAndOrderFront(nil)
            let configurations: [(String, Destination, ColorScheme, AnalyticsSection)] = [
                ("overview-light", .overview, .light, .local), ("models-light", .models, .light, .local),
                ("history-light", .creator, .light, .local), ("creator-light", .creator, .light, .creator),
                ("followers-light", .creator, .light, .community), ("settings-light", .settings, .light, .local),
                ("activity-light", .activity, .light, .local), ("rewards-light", .rewards, .light, .local),
                ("overview-dark", .overview, .dark, .local), ("models-dark", .models, .dark, .local), ("history-dark", .creator, .dark, .local),
                ("creator-dark", .creator, .dark, .creator), ("followers-dark", .creator, .dark, .community),
                ("settings-dark", .settings, .dark, .local), ("activity-dark", .activity, .dark, .local), ("rewards-dark", .rewards, .dark, .local)]
            for (name, section, scheme, analytics) in configurations {
                destination = section; analyticsSection = analytics; auditScheme = scheme
                try await Task.sleep(for: .milliseconds(900)); scroll(0)
                try snapshot(name)
                if section == .overview {
                    scroll(550); try await Task.sleep(for: .milliseconds(400)); try snapshot("dashboard-models-\(scheme == .dark ? "dark" : "light")")
                    if isolatedQA, let item = modelActivityReports[.today]?.first(where: { entry in entry.changedMetrics.contains { (entry.deltas[$0] ?? 0) > 0 } }),
                       let metric = item.changedMetrics.first(where: { (item.deltas[$0] ?? 0) > 0 }) {
                        let saved = latestModelIncreases
                        latestModelIncreases[item.id, default: [:]][metric] = LatestMetricIncrease(delta: 1, checkedAt: Date(), previousCheckAt: Date().addingTimeInterval(-600))
                        try await Task.sleep(for: .milliseconds(120)); try snapshot("dashboard-fresh-pill-fixture-\(scheme == .dark ? "dark" : "light")")
                        latestModelIncreases = saved
                    }
                    scroll(1100); try await Task.sleep(for: .milliseconds(400)); try snapshot("dashboard-more-models-\(scheme == .dark ? "dark" : "light")")
                    scroll(1900); try await Task.sleep(for: .milliseconds(400)); try snapshot("dashboard-inbox-\(scheme == .dark ? "dark" : "light")")
                    scroll(0)
                    try preview(MenuSummary().environmentObject(self).preferredColorScheme(scheme).tint(Palette.controlFill), name: "menu-\(scheme == .dark ? "dark" : "light")", size: NSSize(width: 420, height: 590))
                    try preview(GrowthStatesAuditView().preferredColorScheme(scheme), name: "growth-states-\(scheme == .dark ? "dark" : "light")", size: NSSize(width: 750, height: 350))
                    try preview(FreshPillAuditView().environmentObject(self).preferredColorScheme(scheme), name: "fresh-pills-\(scheme == .dark ? "dark" : "light")", size: NSSize(width: 750, height: 470))
                }
                if name == "creator-light" { scroll(430); try await Task.sleep(for: .milliseconds(300)); try snapshot("creator-history-light"); scroll(0) }
                if section == .settings {
                    scroll(1500); try await Task.sleep(for: .milliseconds(300))
                    try snapshot("settings-direct-messages-\(scheme == .dark ? "dark" : "light")"); scroll(0)
                }
            }
            var mainFilterClicks = false
            var dashboardWindowClicks = false
            var watchedLayoutControls: [String: Bool] = [:]
            if isolatedQA {
                destination = .overview; auditScheme = .dark
                try await Task.sleep(for: .milliseconds(350)); scroll(550)
                func activityControl(_ node: NSView) -> NSSegmentedControl? {
                    if let control = node as? NSSegmentedControl, control.segmentCount == 3, control.label(forSegment: 0) == "Today" { return control }
                    for child in node.subviews { if let found = activityControl(child) { return found } }
                    return nil
                }
                guard let control = activityControl(view), let action = control.action else { throw PulseError.incomplete("dashboard activity window control") }
                for (index, interval) in ModelActivityWindow.allCases.enumerated() {
                    control.selectedSegment = index
                    guard control.sendAction(action, to: control.target) else { throw PulseError.incomplete("dashboard window click") }
                    try await Task.sleep(for: .milliseconds(180))
                    guard dashboardActivityWindow == interval else { throw PulseError.incomplete("dashboard window binding") }
                    try snapshot("dashboard-window-\(interval.rawValue)")
                }
                dashboardActivityWindow = .today; dashboardWindowClicks = true
                let savedLayout = state.preferences.watchedModelLayout
                let originalRows = WatchedModelSelection(ranked: modelActivityReports[.today] ?? [], watches: state.watches, expanded: dashboardShowsAllModels).visible
                func layoutControl(_ node: NSView) -> NSSegmentedControl? {
                    if let control = node as? NSSegmentedControl, control.identifier?.rawValue == "watched-model-layout" { return control }
                    return node.subviews.compactMap(layoutControl).first
                }
                guard let layout = layoutControl(view), let layoutAction = layout.action else { throw PulseError.incomplete("watched model layout control") }
                for (index, style) in WatchedModelLayout.allCases.enumerated() {
                    layout.selectedSegment = index
                    guard layout.sendAction(layoutAction, to: layout.target) else { throw PulseError.incomplete("watched layout click") }
                    try await Task.sleep(for: .milliseconds(300))
                    guard state.preferences.watchedLayout == style, try await auditStoredWatchedLayout() == style else { throw PulseError.incomplete("watched layout persistence") }
                    guard WatchedModelSelection(ranked: modelActivityReports[.today] ?? [], watches: state.watches, expanded: dashboardShowsAllModels).visible == originalRows else { throw PulseError.incomplete("shared watched model data") }
                    for scheme in [ColorScheme.dark, .light] {
                        auditScheme = scheme; scroll(480); try await Task.sleep(for: .milliseconds(200))
                        try snapshot("watched-\(style.rawValue)-\(scheme == .dark ? "dark" : "light")")
                    }
                }
                watchedLayoutControls = ["nativeCardsClick": true, "nativeCompactClick": true, "choicePersists": true, "sameOrderedObservations": true]
                for size in [NSSize(width: 950, height: 760), NSSize(width: 1600, height: 960)] {
                    window.setContentSize(size)
                    for scheme in [ColorScheme.dark, .light] {
                        auditScheme = scheme; scroll(480); try await Task.sleep(for: .milliseconds(250))
                        try snapshot("watched-compact-\(Int(size.width))-\(scheme == .dark ? "dark" : "light")")
                    }
                }
                state.preferences.watchedModelLayout = savedLayout; save()
                window.setContentSize(NSSize(width: 1280, height: 860))
                destination = .models; auditScheme = .light; auditWatchFilter = .all
                try await Task.sleep(for: .milliseconds(400))
                guard let control = watchControl(in: view), let action = control.action else { throw PulseError.incomplete("main model watch filter") }
                for filter in [ModelWatchFilter.paused, .watched, .all] {
                    control.selectedSegment = ModelWatchFilter.allCases.firstIndex(of: filter)!
                    guard control.sendAction(action, to: control.target) else { throw PulseError.incomplete("main filter click") }
                    try await Task.sleep(for: .milliseconds(200))
                    guard auditWatchFilter == filter else { throw PulseError.incomplete("main filter binding") }
                    try snapshot("models-filter-\(filter.rawValue)")
                }
                mainFilterClicks = true; auditWatchFilter = nil
            }
            if accountSessionAvailable, let original = state.creatorReport {
                await loadCreator(scope: .profiles, period: original.period)
                destination = .creator; analyticsSection = .creator; auditScheme = .light
                try await Task.sleep(for: .milliseconds(800)); scroll(0); try snapshot("creator-profiles")
                state.creatorReport = original; save()
            }
            window.setContentSize(NSSize(width: 950, height: 660))
            for scheme in [ColorScheme.light, .dark] {
                destination = .overview; auditScheme = scheme
                try await Task.sleep(for: .milliseconds(600)); scroll(0); try snapshot("dashboard-compact-\(scheme == .dark ? "dark" : "light")")
                scroll(460); try await Task.sleep(for: .milliseconds(200)); try snapshot("dashboard-models-compact-\(scheme == .dark ? "dark" : "light")")
                for section in [Destination.models, .creator, .settings] {
                    destination = section; analyticsSection = .local
                    try await Task.sleep(for: .milliseconds(350)); scroll(0); try snapshot("\(section.rawValue.lowercased())-compact-\(scheme == .dark ? "dark" : "light")")
                }
            }
            destination = .creator; analyticsSection = .community; auditScheme = .light
            try await Task.sleep(for: .milliseconds(500)); try snapshot("followers-compact")
            window.setContentSize(NSSize(width: 1600, height: 960))
            for scheme in [ColorScheme.dark, .light] {
                for section in [Destination.overview, .models, .creator, .settings] {
                    destination = section; analyticsSection = .local; auditScheme = scheme
                    try await Task.sleep(for: .milliseconds(450)); scroll(0); try snapshot("\(section.rawValue.lowercased())-wide-\(scheme == .dark ? "dark" : "light")")
                    if section == .overview { scroll(400); try await Task.sleep(for: .milliseconds(200)); try snapshot("models-wide-dashboard-\(scheme == .dark ? "dark" : "light")") }
                }
            }
            var textSizeAudit: [String: Bool] = [:]
            if isolatedQA {
                let savedTextSize = state.preferences.textScalePercent
                destination = .settings; window.setContentSize(NSSize(width: 950, height: 760))
                try await Task.sleep(for: .milliseconds(450)); scroll(0)
                func sliderIn(_ node: NSView) -> NSSlider? { if let slider = node as? NSSlider { return slider }; return node.subviews.compactMap(sliderIn).first }
                guard let slider = sliderIn(view), let action = slider.action else { throw PulseError.incomplete("native text-size slider") }
                slider.doubleValue = slider.maxValue
                guard slider.sendAction(action, to: slider.target) else { throw PulseError.incomplete("text size slider action") }
                try await Task.sleep(for: .milliseconds(250))
                guard state.preferences.textSizePercent == 150, try await auditStoredTextSize() == 150 else { throw PulseError.incomplete("text size persistence") }
                for scheme in [ColorScheme.dark, .light] {
                    auditScheme = scheme
                    for section in [Destination.overview, .models, .creator, .activity, .rewards, .settings] {
                        destination = section; analyticsSection = .local
                        try await Task.sleep(for: .milliseconds(450)); scroll(0); try snapshot("text150-\(section.rawValue.lowercased())-\(scheme == .dark ? "dark" : "light")")
                        if section == .overview { scroll(920); try await Task.sleep(for: .milliseconds(250)); try snapshot("text150-model-cards-\(scheme == .dark ? "dark" : "light")") }
                        if section == .overview {
                            let savedLayout = state.preferences.watchedModelLayout
                            setWatchedLayout(.compact); scroll(1100); try await Task.sleep(for: .milliseconds(250)); try snapshot("text150-watched-compact-\(scheme == .dark ? "dark" : "light")")
                            state.preferences.watchedModelLayout = savedLayout; save()
                        }
                    }
                    destination = .creator; analyticsSection = .community
                    try await Task.sleep(for: .milliseconds(400)); try snapshot("text150-followers-\(scheme == .dark ? "dark" : "light")")
                    analyticsSection = .creator
                    try await Task.sleep(for: .milliseconds(400)); scroll(0); try snapshot("text150-creator-report-\(scheme == .dark ? "dark" : "light")")
                    try preview(MenuSummary().environmentObject(self).preferredColorScheme(scheme).tint(Palette.controlFill), name: "text150-menu-\(scheme == .dark ? "dark" : "light")", size: NSSize(width: 630, height: 720))
                }
                if let first = state.models.first {
                    selectedModel = first; try await Task.sleep(for: .milliseconds(450))
                    if let sheetView = window.attachedSheet?.contentView, let rep = sheetView.bitmapImageRepForCachingDisplay(in: sheetView.bounds) {
                        sheetView.cacheDisplay(in: sheetView.bounds, to: rep); try rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("text150-model-details.png"))
                    }
                    selectedModel = nil
                }
                destination = .settings; try await Task.sleep(for: .milliseconds(250)); scroll(0)
                func resetButton(_ node: NSView) -> NSButton? { if let button = node as? NSButton, button.title == "Reset to 100%" { return button }; return node.subviews.compactMap(resetButton).first }
                if let reset = resetButton(view) { reset.performClick(nil) } else { setTextSize(100) }
                try await Task.sleep(for: .milliseconds(250))
                guard state.preferences.textSizePercent == 100, try await auditStoredTextSize() == 100 else { throw PulseError.incomplete("text size reset") }
                textSizeAudit = ["nativeSliderChangesTo150": true, "saved150Restores": true, "reset100Persists": true]
                state.preferences.textScalePercent = savedTextSize; save()
            }
            if isolatedQA {
                let savedScale = state.preferences.textScalePercent
                let rows = ["design_reward_v2", "boost_exchange_point", "instance_reward_v2"].compactMap { type in state.account?.transactions.first { $0.type == type } }
                for theme in [ColorScheme.dark, .light] {
                    auditScheme = theme
                    for scale in [100, 150] {
                        state.preferences.textScalePercent = scale
                        let content = VStack(alignment: .leading, spacing: 18) {
                            Text("Reward reasons · native verification").appFont(.title, weight: .semibold)
                            ForEach(rows) { RewardTransactionRow(transaction: $0); Divider() }
                        }.padding(24).frame(width: 950, alignment: .leading).background(Palette.canvas).environmentObject(self).preferredColorScheme(theme)
                        try await previewRewardRows(content, name: "reward-reasons-\(scale)-\(theme == .dark ? "dark" : "light")")
                    }
                }
                state.preferences.textScalePercent = savedScale
            }
            window.setContentSize(NSSize(width: 1280, height: 860))
            auditScheme = nil; auditAppearance = .system; destination = .overview; analyticsSection = .local
            try await Task.sleep(for: .milliseconds(600)); scroll(0); try snapshot("dashboard-system")
            try preview(MenuSummary().environmentObject(self).preferredColorScheme(nil).tint(Palette.controlFill), name: "menu-system", size: NSSize(width: 420, height: 590))
            auditAppearance = nil; auditScheme = nil; destination = .overview
            var dashboardSortAudit: [String: Bool] = [:]
            if isolatedQA { dashboardSortAudit = try await DashboardSortAudit.run(model: self, view: view, directory: directory) }
            var pointerAudit: [String: Bool] = [:]
            if isolatedQA { pointerAudit = try await DashboardPointerAudit.verify(model:self,view:view,directory:directory) }
            var myPrintsAudit: [String: Bool] = [:]
            if isolatedQA { myPrintsAudit = try await MyPrintsAudit.run(model:self,view:view,directory:directory) }
            var menuActions: [String: Bool] = [:]
            if isolatedQA {
                menuActions = try await MenuActionsAudit.run(model: self)
                let oldIssues = issues; issues = ["Isolated offline/attention visual fixture"]
                try preview(MenuSummary().environmentObject(self).preferredColorScheme(.light).tint(Palette.controlFill), name: "menu-attention", size: NSSize(width: 420, height: 590))
                issues = oldIssues; syncing = true
                try preview(MenuSummary().environmentObject(self).preferredColorScheme(.dark).tint(Palette.controlFill), name: "menu-syncing", size: NSSize(width: 420, height: 590))
                syncing = false
            }
            if let icon = NSApp.applicationIconImage, let data = icon.tiffRepresentation, let rep = NSBitmapImageRep(data: data) {
                try rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("running-app-icon.png"))
            }
            let report: [String: Any] = ["profile": state.profile?.handle ?? "", "models": state.models.count,
                "followers": activeFollowers.count, "baselineDatesUnknown": state.followers.filter(\.baseline).allSatisfy { $0.firstObservedAt == nil },
                "unread": unread, "issues": issues, "windowTitle": window.title, "notificationAuthorization": notificationStatus,
                "captured": Date().ISO8601Format(), "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Dev", "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Dev", "rewardReasonParserVerified": state.account?.transactions.allSatisfy { $0.parserVersion == RewardLedger.version } == true,
            "rewardReasonVersion": state.account?.ledgerReasonVersion ?? 0, "sessionAvailable": accountSessionAvailable,
                "inboxVerified": state.account?.lastEventSync != nil, "rewardsVerified": state.account?.balance != nil, "ledgerVerified": state.account?.transactionsImported == true,
                "creatorVerified": state.creatorReport != nil, "creatorDailyVerified": !(state.creatorReport?.history?.isEmpty ?? true)]
            var verified = report
            verified["appearancePreference"] = appearance.rawValue
            verified["isolatedQA"] = isolatedQA
            verified["nativeControls"] = nativeControls
            verified["mainModelFilterClicks"] = mainFilterClicks
            verified["dashboardWindowClicks"] = dashboardWindowClicks
            verified["watchedLayoutControls"] = watchedLayoutControls
            verified["dashboardSortControls"] = dashboardSortAudit
            verified["dashboardPointerControls"] = pointerAudit
            verified["myPrintsControls"] = myPrintsAudit
            verified["dashboardModelsWatched"] = watching
            verified["dashboardRankedModelCount"] = modelActivityReports[.today]?.count ?? 0
            verified["menuActions"] = menuActions
            verified["textSizeControls"] = textSizeAudit
            verified["renderSizes"] = renderSizes
            verified["pollingMinutes"] = state.preferences.pollingMinutes
            verified["contrastRatios"] = ["lightMinimumText": ThemeColors.lightTextColors.map { $0.contrast(with: ThemeColors.lightSurface) }.min()!, "darkMinimumText": ThemeColors.darkTextColors.map { $0.contrast(with: ThemeColors.darkSurface) }.min()!]
            verified["appearanceRestoredFromStorage"] = try await storage?.load().preferences.appearance == appearance
            verified["sidebarDestinations"] = Destination.sidebar.map(\.rawValue)
            verified["activityMedia"] = ["actorImages": state.activity.filter { $0.presentation?.actorAvatar != nil }.count,
                "modelImages": state.activity.filter { $0.presentation?.modelCover != nil || $0.modelID.flatMap { id in state.models.first { $0.id == id }?.cover } != nil }.count]

            verified["privateFeedsVerifiedThisRun"] = ["inbox": liveInbox, "rewards": liveRewards, "pointsLedger": livePointsLedger, "walletLedger": liveWalletLedger, "creator": liveCreator, "creatorDaily": liveCreatorDaily, "creatorProfiles": liveCreatorProfiles, "creatorProfilesDaily": liveCreatorProfilesDaily]
            let rewardAudit: [String: Any] = ["rows": state.account?.transactions.count ?? 0,
                "parserCurrent": state.account?.transactions.allSatisfy { $0.parserVersion == RewardLedger.version } ?? false,
                "modelReferences": state.account?.transactions.filter { $0.modelID != nil }.count ?? 0,
                "donorMetadata": state.account?.transactions.filter { $0.presentation?.actorName != nil }.count ?? 0,
                "matchedChanges": state.account?.rewardChanges?.filter { !$0.matchedIDs.isEmpty }.count ?? 0,
                "misleadingNoIDMessages": state.activity.filter { $0.detail.contains("does not expose transaction IDs") }.count]
            verified["rewardReasons"] = rewardAudit
            try JSONSerialization.data(withJSONObject: verified, options: [.prettyPrinted, .sortedKeys]).write(to: directory.appendingPathComponent("audit.json"), options: .atomic)
            await writeConnectionDiagnostics()
        } catch {
            try? Data(error.localizedDescription.utf8).write(to: directory.appendingPathComponent("audit-error.txt"))
        }
    }
    private var auditDirectory: URL? {
        guard let flag = CommandLine.arguments.firstIndex(of: "--ui-audit"), CommandLine.arguments.indices.contains(flag + 1) else { return nil }
        return URL(fileURLWithPath: CommandLine.arguments[flag + 1])
    }
}
