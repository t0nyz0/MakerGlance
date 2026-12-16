import SwiftUI
import MakerPulseCore

struct PreferencesView: View {
    @Environment(\.appTextScale) private var textScale
    @EnvironmentObject var model: AppModel
    @State private var token = ""
    @State private var email = ""
    @State private var code = ""
    @State private var emailChallenge: EmailChallenge?
    @State private var authenticating = false
    @State private var authMessage: String?
    @State private var customPolling = 10
    @State private var pollingError: String?
    @State private var publicUserID = ""
    @State private var settingUpProfile = false
    @State private var profileSetupError: String?

    private struct EmailChallenge: Equatable {
        let address: String
        var authenticatorKey: String?
    }

    private var enteredEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var enteredCode: String { code.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) { Text("Settings").appFont(size: 32, weight: .semibold); Text("MakerGlance \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development") · build \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—")").foregroundStyle(Palette.secondaryText) }
                if model.loaded && !model.libraryAvailable {
                    Label("Local preferences are unavailable while MakerGlance can’t open the library.", systemImage: "exclamationmark.triangle")
                        .appFont(.callout).foregroundStyle(Palette.secondaryText)
                }
                TextSizeSettings().disabled(!model.libraryAvailable)
                AppearanceSettings().disabled(!model.libraryAvailable)
                Surface {
                    HStack {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Images", systemImage: "photo").appFont(.headline)
                            Text("Connection failures retry automatically. Reload images fetches fresh copies, including cached images.").appFont(size: 12).foregroundStyle(Palette.secondaryText)
                        }
                        Spacer()
                        Button("Reload images") { ImageRefresh.shared.reload() }
                    }
                }
                Surface {
                    VStack(alignment: .leading, spacing: 18) {
                        Label("Monitoring", systemImage: "antenna.radiowaves.left.and.right").appFont(.headline)
                        if model.state.preferences.userID.isEmpty {
                            Text("Choose your creator profile").appFont(.headline)
                            Text("Connect your own Bambu account below to identify your profile, or use its numeric public user ID without signing in. A library monitors one creator so histories cannot be mixed.").appFont(.callout).foregroundStyle(Palette.secondaryText)
                            HStack {
                                TextField("Numeric MakerWorld user ID", text: $publicUserID).textFieldStyle(.roundedBorder).accessibilityLabel("Public MakerWorld numeric user ID")
                                Button("Use public profile") { Task {
                                    settingUpProfile = true; defer { settingUpProfile = false }
                                    do { try await model.configurePublicProfile(id: publicUserID); profileSetupError = nil }
                                    catch { profileSetupError = error.localizedDescription }
                                } }.disabled(settingUpProfile || authenticating || model.accountOperationInProgress || model.restoringSession
                                             || !model.libraryAvailable || !ProfileSetup.validID(publicUserID.trimmingCharacters(in: .whitespacesAndNewlines)))
                            }
                            if settingUpProfile { ProgressView().controlSize(.small) }
                            if let profileSetupError { Text(profileSetupError).appFont(.callout).foregroundStyle(Palette.negative) }
                        } else {
                            HStack { Text("Profile"); Spacer(); Text("@\(model.state.preferences.handle)").foregroundStyle(Palette.secondaryText) }
                        }
                        Picker("Refresh profile and models", selection: Binding(get: { model.state.preferences.pollingMinutes }, set: { model.setPollingMinutes($0) })) {
                            ForEach(PollingPolicy.presets, id: \.self) { Text(PollingPolicy.title($0)).tag($0) }
                            if !PollingPolicy.presets.contains(model.state.preferences.pollingMinutes) { Text(PollingPolicy.title(model.state.preferences.pollingMinutes) + " · custom").tag(model.state.preferences.pollingMinutes) }
                        }.frame(maxWidth: 450, alignment: .leading).disabled(!model.libraryAvailable)
                        HStack {
                            Text("Custom minutes")
                            TextField("10", value: $customPolling, format: .number.grouping(.never)).textFieldStyle(.roundedBorder).frame(width: 80)
                            Button("Apply") { if PollingPolicy.valid(customPolling) { model.setPollingMinutes(customPolling); pollingError = nil } else { pollingError = "Choose 5–1440 minutes (up to 24 hours)." } }
                            Text("5 minutes to 24 hours").appFont(size: 12).foregroundStyle(Palette.secondaryText)
                        }.disabled(!model.libraryAvailable)
                        if let pollingError { Text(pollingError).appFont(size: 12).foregroundStyle(Palette.negative) }
                        if let next = model.nextRefreshDate { Text("Next automatic check around \(next.formatted(date: .omitted, time: .shortened)) · brief pacing jitter avoids request bursts").appFont(size: 12).foregroundStyle(Palette.secondaryText) }
                        DisclosureGroup("How background monitoring works") { Text("Followers are checked on the first poll after an hour or when you click Refresh. Requests are paced and backed off after rate limits. Monitoring continues when the window is closed, while MakerGlance is running; quitting or sleeping this Mac pauses checks. These are local notifications, not server push.").appFont(size: 12).foregroundStyle(Palette.secondaryText).padding(.top, 8) }.appFont(size: 12).foregroundStyle(Palette.secondaryText).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Surface {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack { Label("Notifications & milestones", systemImage: "bell.badge").appFont(.headline); Spacer(); Text(model.notificationStatus).appFont(size: 12).foregroundStyle(Palette.secondaryText) }
                        HStack { Toggle("Send local notifications", isOn: preference(\.notificationsEnabled)).toggleStyle(.switch); Spacer(); Button("Allow notifications…") { Task { await model.enableNotifications() } } }
                            .disabled(!model.libraryAvailable)
                        Toggle("Newly observed followers", isOn: preference(\.notifyFollowers)).disabled(!model.libraryAvailable)
                        Toggle("Profile count milestones", isOn: preference(\.notifyMilestones)).disabled(!model.libraryAvailable)
                        HStack { Text("Milestone interval"); TextField("1000", value: milestone, format: .number.grouping(.never)).textFieldStyle(.roundedBorder).frame(width: 100); Text("likes, design downloads/prints, boosts, saves & followers").appFont(size: 12).foregroundStyle(Palette.secondaryText) }
                            .disabled(!model.libraryAvailable)
                        DisclosureGroup("Milestone behavior") { Text("Choose any positive interval, such as 1000. Crossing several intervals in one refresh creates a single alert. Initial imports stay quiet, and counts that drop and recover do not repeat old alerts. Model alerts are configured on each model.").appFont(size: 12).foregroundStyle(Palette.secondaryText).padding(.top, 8) }.appFont(size: 12).foregroundStyle(Palette.secondaryText)
                    }
                }
                Surface {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack { Label("Bambu connection", systemImage: "lock.shield").appFont(.headline); Spacer(); Text(model.connection).appFont(size: 12).foregroundStyle(Palette.accent) }
                        DisclosureGroup("About your connection") { Text("Your public profile, models, and followers work without signing in. If Bambu later restricts access, you can connect using the existing Bambu email-code flow or a MakerWorld session token. Sessions are validated and stored only in your Mac's Keychain.").appFont(size: 12).foregroundStyle(Palette.secondaryText).padding(.top, 8) }.appFont(size: 12).foregroundStyle(Palette.secondaryText)
                        DisclosureGroup("Connect with email code") {
                            VStack(alignment: .leading, spacing: 12) {
                                if let challenge = emailChallenge {
                                    Text("Signing in as \(challenge.address)")
                                        .appFont(size: 12).foregroundStyle(Palette.secondaryText)
                                    SecureField(challenge.authenticatorKey == nil ? "Email verification code" : "Authenticator code", text: $code)
                                        .textFieldStyle(.roundedBorder).frame(maxWidth: 350)
                                    Button(challenge.authenticatorKey == nil ? "Verify and save session" : "Verify MFA") {
                                        Task { await verifyCode(for: challenge) }
                                    }.disabled(enteredCode.isEmpty)
                                    if challenge.authenticatorKey == nil {
                                        Button("Resend email code") {
                                            Task { await sendCode(to: challenge.address, replacing: challenge) }
                                        }
                                    }
                                    Button(challenge.authenticatorKey == nil ? "Change email" : "Restart sign-in") {
                                        resetEmailSignIn()
                                    }
                                    Button("Cancel sign-in") { resetEmailSignIn(clearAddress: true) }
                                } else {
                                    TextField("Bambu account email", text: $email).textFieldStyle(.roundedBorder).frame(maxWidth: 350)
                                    Button("Send email code") {
                                        let address = enteredEmail
                                        Task { await sendCode(to: address) }
                                    }.disabled(!enteredEmail.contains("@"))
                                }
                            }.padding(.top, 12)
                        }.disabled(!model.libraryAvailable || model.isolatedQA)
                        DisclosureGroup("Connect with an existing session token") {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Paste the token cookie from your own signed-in MakerWorld session. The existing BambuBoard fallback uses the same bearer-token format. Never share it or commit it to GitHub.").appFont(size: 12).foregroundStyle(Palette.secondaryText)
                                SecureField("Session token", text: $token).textFieldStyle(.roundedBorder)
                                Button("Validate & save to Keychain") { Task { await saveToken() } }.disabled(token.isEmpty || authenticating)
                            }.padding(.top, 12)
                        }.disabled(!model.libraryAvailable || model.isolatedQA)
                        if authenticating || model.restoringSession { ProgressView().controlSize(.small) }
                        Text(model.authenticationStatus).appFont(size: 12).foregroundStyle(Palette.secondaryText)
                        if model.privateSyncing { Label("Session is saved. Inbox and rewards are loading in the background…", systemImage: "arrow.triangle.2.circlepath").appFont(size: 12).foregroundStyle(Palette.accent) }
                        if let authMessage { Text(authMessage).appFont(size: 12).foregroundStyle(Palette.secondaryText).textSelection(.enabled) }
                        Button("Remove saved session", role: .destructive) { model.removeCredentials(directMessagesOnly: false) }
                    }.disabled(authenticating || model.accountOperationInProgress || model.restoringSession || model.isDemo || model.removingCredentials)
                }
                Surface {
                    VStack(alignment: .leading, spacing: 14) {
                        Label("Direct messages", systemImage: "bubble.left.and.bubble.right").appFont(.headline)
                        Text(model.isDemo ? "Offline demo · no chat connection" : model.directMessagesStatus).appFont(size: 12).foregroundStyle(Palette.secondaryText)
                        Text("Connecting may sign another MakerWorld chat session out. Message bodies are not saved or included in alerts.").appFont(size: 12).foregroundStyle(Palette.secondaryText)
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Button(model.directMessagesConnected ? "Reconnect direct messages" : "Connect direct messages") { Task { await model.connectDirectMessages() } }
                                    .disabled(!model.accountSessionAvailable || model.accountOperationInProgress || model.isRefreshing || model.restoringSession || model.isDemo || model.isolatedQA || model.removingCredentials)
                                if model.connectingDirectMessages { ProgressView().controlSize(.small) }
                            }
                            if model.canRemoveSavedDirectMessageCredential {
                                Button("Remove saved direct-message credential", role: .destructive) {
                                    model.removeCredentials(directMessagesOnly: true)
                                }.disabled(model.removingCredentials || model.accountOperationInProgress || model.restoringSession)
                            }
                            Link("Open MakerWorld messages ↗", destination: URL(string: "https://makerworld.com/en/my/message")!)
                        }
                        Toggle("Send direct-message alerts", isOn: Binding(get: { model.state.account?.preferences.allowsDirectMessageAlerts ?? true }, set: { model.setDirectMessageNotifications($0) }))
                            .toggleStyle(.checkbox)
                            .disabled(!model.libraryAvailable)
                        Text("New incoming messages appear in Activity when checked. The first sync stays quiet. Read and dismissed status stay local; turning alerts back on does not replay old messages. An expired connection requires reconnecting here.").appFont(size: 12).foregroundStyle(Palette.secondaryText)
                    }
                }
                Surface {
                    VStack(alignment: .leading, spacing: 16) {
                        Label("Activity & inbox notifications", systemImage: "tray").appFont(.headline)
                        Text("Choose which events appear in Activity and send alerts. Printer/device updates are off by default. These preferences are local. MakerGlance never marks notifications read or changes notification settings on MakerWorld.").appFont(size: 12).foregroundStyle(Palette.secondaryText)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 210 * CGFloat(max(1, textScale))))], alignment: .leading, spacing: 12) {
                            ForEach(EventKind.allCases) { kind in
                                Toggle(kind.title, isOn: Binding(get: { (model.state.account?.preferences ?? AccountPreferences()).eventNotifications.contains(kind) }, set: { model.setEventNotification(kind, enabled: $0) }))
                            }
                        }.toggleStyle(.checkbox).disabled(!model.libraryAvailable)
                        DisclosureGroup("How duplicate events are handled") { Text("Boost events that provide the same model ID and resulting boost count as a metric alert are merged. Other feed categories remain identifiable by their API event type.").appFont(size: 12).foregroundStyle(Palette.secondaryText).padding(.top, 8) }.appFont(size: 12).foregroundStyle(Palette.secondaryText)
                    }
                }
                Surface {
                    VStack(alignment: .leading, spacing: 16) {
                        Label("Rewards notifications", systemImage: "sparkles").appFont(.headline)
                        DisclosureGroup("Balance changes and reasons") { Text("Notify on increases and decreases after the first verified baseline. Reasons use transaction IDs and exact decimal reconciliation. Missing or unmatched reasons stay unavailable.").appFont(size: 12).foregroundStyle(Palette.secondaryText).padding(.top, 8) }.appFont(size: 12).foregroundStyle(Palette.secondaryText)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 245 * CGFloat(max(1, textScale))))], alignment: .leading, spacing: 12) {
                            ForEach(RewardMetric.allCases) { metric in
                                Toggle(metric.title, isOn: Binding(get: { (model.state.account?.preferences ?? AccountPreferences()).balanceNotifications.contains(metric) }, set: { model.setBalanceNotification(metric, enabled: $0) }))
                            }
                        }.toggleStyle(.checkbox).disabled(!model.libraryAvailable)
                    }
                }
                Surface {
                    VStack(alignment: .leading, spacing: 14) {
                        Label("Your data belongs here", systemImage: "internaldrive").appFont(.headline)
                        Text("SQLite stores snapshots, watch preferences, first-observed follower dates, and activity locally. One year of observations is retained. No analytics or credentials are uploaded to the app's repository.").appFont(size: 12).foregroundStyle(Palette.secondaryText)
                        Text(model.isDemo ? "Demo library · temporary local storage" : model.databaseURL.path).appFont(.caption2, design: .monospaced).textSelection(.enabled).foregroundStyle(Palette.secondaryText)
                        HStack { Button("Show local database") { NSWorkspace.shared.activateFileViewerSelecting([model.databaseURL]) }.disabled(model.isDemo); Link("View source ↗", destination: URL(string: "https://github.com/t0nyz0/MakerGlance")!) }
                        Divider()
                        Text("API limitations").appFont(.callout, weight: .semibold)
                        Text("Historical data begins with this installation. Collection counts do not reveal individual collections or events. Follow dates are unavailable. MakerWorld endpoints are undocumented and may change; failed or incomplete crawls never replace the last complete follower baseline.").appFont(size: 12).foregroundStyle(Palette.secondaryText)
                    }
                }
            }.padding(30).frame(maxWidth: 930, alignment: .leading).frame(maxWidth: .infinity, alignment: .center)
        }.onAppear { customPolling = model.state.preferences.pollingMinutes }
    }
    var milestone: Binding<Int> {
        Binding(get: { model.state.preferences.milestoneStep }, set: { model.state.preferences.milestoneStep = max(1, min(1_000_000_000, $0)); model.save() })
    }
    func preference<T>(_ key: WritableKeyPath<Preferences, T>) -> Binding<T> {
        Binding(get: { model.state.preferences[keyPath: key] }, set: { model.state.preferences[keyPath: key] = $0; model.save() })
    }
    private func resetEmailSignIn(clearAddress: Bool = false) {
        if clearAddress { email = "" }
        emailChallenge = nil
        code = ""
        authMessage = nil
    }
    private func sendCode(to address: String, replacing challenge: EmailChallenge? = nil) async {
        guard emailChallenge == challenge, !authenticating, !model.accountOperationInProgress else { return }
        authenticating = true
        defer { authenticating = false }
        do {
            try await model.api.sendEmailCode(email: address)
            email = address
            emailChallenge = EmailChallenge(address: address)
            code = ""
            authMessage = "Check your Bambu account email for the verification code."
        } catch {
            authMessage = error.localizedDescription
        }
    }
    private func verifyCode(for challenge: EmailChallenge) async {
        let submittedCode = enteredCode
        guard emailChallenge == challenge, !submittedCode.isEmpty,
              !authenticating, !model.accountOperationInProgress else { return }
        authenticating = true
        defer { authenticating = false }
        do {
            let result: AuthResult
            if let key = challenge.authenticatorKey {
                result = try await model.api.mfa(key: key, code: submittedCode)
            } else {
                result = try await model.api.login(email: challenge.address, code: submittedCode)
            }
            code = ""
            if let token = result.token {
                try await model.connect(token: token)
                resetEmailSignIn(clearAddress: true)
                authMessage = "Session validated and saved securely."
            } else if let key = result.tfaKey {
                emailChallenge = EmailChallenge(address: challenge.address, authenticatorKey: key)
                authMessage = "Enter your authenticator code to complete MFA."
            }
        } catch {
            code = ""
            authMessage = error.localizedDescription
        }
    }
    func saveToken() async {
        authenticating = true; defer { authenticating = false; token = "" }
        do {
            try await model.connect(token: token)
            resetEmailSignIn(clearAddress: true)
            authMessage = "Session validated and saved securely. Private feeds load in the background."
        }
        catch { authMessage = error.localizedDescription }
    }
}
