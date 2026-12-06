import AppKit
import CryptoKit
import Foundation
import ServiceManagement
import UserNotifications

enum AuthState: Equatable {
    case checking
    case valid
    case expired(String)
    case notLoggedIn
    case cliMissing
    case error(String)

    /// Higher is worse; drives the menu bar icon color.
    var severity: Int {
        switch self {
        case .valid: return 0
        case .checking: return 1
        case .cliMissing, .error: return 2
        case .expired, .notLoggedIn: return 3
        }
    }
}

enum ADCState: Equatable {
    case unknown
    case valid
    case notConfigured
    case expired
}

/// When a session ends, and how sure we are about it.
struct Expiry: Equatable {
    enum Kind: Equatable {
        case exact    // the CLI says so (Heroku token, SSO token)
        case atMost   // hard cap from the login time (aws login: 12 h)
        case approx   // our own estimate (gcloud: login time + chosen duration)
    }
    let date: Date
    let kind: Kind
    /// Heroku only reports a day, not a time.
    var hasTime = true
}

struct AWSProfile: Identifiable, Equatable {
    let name: String
    var state: AuthState
    var identity: String?
    var usesSSO: Bool
    var expiry: Expiry?
    /// The profile has never had credentials (e.g. only a region). It doesn't turn the icon red.
    var neverConfigured: Bool { state == .notLoggedIn }
    var id: String { name }
}

/// A cloud whose session Nimbo can monitor. Which ones are on is saved per Mac in UserDefaults
/// (`enabledProviders`), so each machine can watch only the clouds it uses.
enum Provider: String, CaseIterable, Identifiable {
    case gcloud
    case aws
    case heroku

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .gcloud: return "Google Cloud"
        case .aws: return "AWS"
        case .heroku: return "Heroku"
        }
    }

    static let defaultsKey = "enabledProviders"

    /// Saved selection; every provider when nothing has been saved yet.
    static func loadEnabled(_ defaults: UserDefaults = .standard) -> Set<Provider> {
        guard let raw = defaults.stringArray(forKey: defaultsKey) else { return Set(allCases) }
        return Set(raw.compactMap(Provider.init(rawValue:)))
    }

    static func saveEnabled(_ providers: Set<Provider>, _ defaults: UserDefaults = .standard) {
        defaults.set(allCases.filter(providers.contains).map(\.rawValue), forKey: defaultsKey)
    }
}

enum LoginTarget {
    case gcloud(updateADC: Bool)
    case gcloudADC
    case aws(profile: String)
    case heroku
}

@MainActor
final class AuthModel: ObservableObject {
    // Google Cloud
    @Published private(set) var state: AuthState = .checking
    @Published private(set) var adc: ADCState = .unknown
    @Published private(set) var account: String?
    @Published private(set) var project: String?
    @Published private(set) var accounts: [String] = []

    // AWS
    @Published private(set) var awsAvailable = false
    @Published private(set) var awsProfiles: [AWSProfile] = []

    // Heroku
    @Published private(set) var herokuAvailable = false
    @Published private(set) var herokuState: AuthState = .checking
    @Published private(set) var herokuAccount: String?
    @Published private(set) var herokuExpiry: Expiry?

    // gcloud doesn't store when its session ends (a Workspace reauth policy cuts it), so we
    // estimate: last login time we saw + a duration per account chosen in the menu.
    @Published private(set) var gcloudSessionHours: [String: Int] =
        UserDefaults.standard.dictionary(forKey: "gcloudSessionHours") as? [String: Int] ?? [:]
    @Published private(set) var gcloudLoginAt: [String: Double] =
        UserDefaults.standard.dictionary(forKey: "gcloudLoginAt") as? [String: Double] ?? [:]

    @Published private(set) var enabledProviders: Set<Provider> = Provider.loadEnabled()

    @Published private(set) var lastChecked: Date?
    @Published private(set) var isRefreshing = false
    @Published private(set) var loginInProgress = false
    @Published private(set) var loginMessage: String?
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled

    private var loginProcess: CLIProcess?
    private var pendingGCloudLogin = false
    private var timer: Timer?
    private var refreshTask: Task<Void, Never>?
    private let checkInterval: TimeInterval = 5 * 60

    /// Worst state across every provider, for the menu bar icon.
    var overallState: AuthState {
        var states: [AuthState] = []
        if isEnabled(.gcloud) { states.append(state) }
        if isEnabled(.aws) { states += awsProfiles.filter { !$0.neverConfigured }.map(\.state) }
        if isEnabled(.heroku) && herokuAvailable { states.append(herokuState) }
        // Nothing to watch (or AWS without profiles yet): neutral icon.
        return states.max(by: { $0.severity < $1.severity }) ?? (enabledProviders.isEmpty ? .checking : .valid)
    }

    /// Estimated end of the active gcloud account's session, if we know enough.
    var gcloudExpiry: Expiry? {
        guard let account, let hours = gcloudSessionHours[account], let loginAt = gcloudLoginAt[account] else { return nil }
        return Expiry(date: Date(timeIntervalSince1970: loginAt).addingTimeInterval(Double(hours) * 3600), kind: .approx)
    }

    func setGCloudSessionHours(_ hours: Int?, for account: String) {
        gcloudSessionHours[account] = hours
        UserDefaults.standard.set(gcloudSessionHours, forKey: "gcloudSessionHours")
    }

    private func recordGCloudLogin(_ account: String, at date: Date = Date()) {
        gcloudLoginAt[account] = date.timeIntervalSince1970
        UserDefaults.standard.set(gcloudLoginAt, forKey: "gcloudLoginAt")
    }

    func isEnabled(_ provider: Provider) -> Bool { enabledProviders.contains(provider) }

    func setProvider(_ provider: Provider, enabled: Bool) {
        if enabled { enabledProviders.insert(provider) } else { enabledProviders.remove(provider) }
        Provider.saveEnabled(enabledProviders)
        if !enabled {
            // Forget the old status so a re-enable starts clean and no stale notifications fire.
            switch provider {
            case .gcloud:
                state = .checking; adc = .unknown; account = nil; project = nil; accounts = []
            case .aws:
                awsAvailable = false; awsProfiles = []
            case .heroku:
                herokuAvailable = false; herokuState = .checking; herokuAccount = nil; herokuExpiry = nil
            }
        }
        Task { await refresh() }
    }

    init() {
        Task { await refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: checkInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        // Tokens often die while the Mac sleeps; re-check right after wake.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5)) // give the network a moment
                await self?.refresh()
            }
        }
    }

    // MARK: - Checking

    /// Runs a check, or waits for the one already in flight.
    func refresh() async {
        if let refreshTask { return await refreshTask.value }
        guard !loginInProgress else { return }
        let task = Task { await performRefresh() }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    private func performRefresh() async {
        isRefreshing = true
        defer { isRefreshing = false; lastChecked = Date() }

        async let gcloud: Void = isEnabled(.gcloud) ? refreshGCloud() : ()
        async let aws: Void = isEnabled(.aws) ? refreshAWS() : ()
        async let heroku: Void = isEnabled(.heroku) ? refreshHeroku() : ()
        _ = await (gcloud, aws, heroku)
    }

    private func refreshGCloud() async {
        let previous = state
        let previousAccount = account

        let config = await CLIProcess.run("gcloud", ["config", "list", "--format=json"])
        if config.status == 127 || config.stderr.contains("command not found") {
            state = .cliMissing
            return
        }
        if let json = try? JSONSerialization.jsonObject(with: Data(config.stdout.utf8)) as? [String: Any],
           let core = json["core"] as? [String: Any] {
            account = core["account"] as? String
            project = core["project"] as? String
        } else {
            account = nil
            project = nil
        }

        let list = await CLIProcess.run("gcloud", ["auth", "list", "--format=value(account)"])
        accounts = list.stdout.split(separator: "\n").map(String.init).filter { !$0.isEmpty }

        async let adcResult = CLIProcess.run("gcloud", ["auth", "application-default", "print-access-token"])

        if let account, accounts.contains(account) {
            let token = await CLIProcess.run("gcloud", ["auth", "print-access-token"])
            state = Self.classify(token, tool: "gcloud")
        } else {
            state = .notLoggedIn
        }

        let adcToken = await adcResult
        if adcToken.ok {
            adc = .valid
        } else if adcToken.stderr.contains("not found") || adcToken.stderr.contains("could not find") {
            adc = .notConfigured
        } else {
            adc = .expired
        }

        // A session that came back to life without Nimbo's login button means a login from the
        // Terminal since the last check: remember it (±5 min) so the estimate works.
        if let account, state == .valid, !loginInProgress,
           previousAccount == account, previous != .valid, previous != .checking {
            recordGCloudLogin(account)
        }

        if previous == .valid, case .expired = state {
            notifyExpired(title: "Tu sesión de gcloud expiró", id: "gcloud", userInfo: ["provider": "gcloud"])
        }
    }

    private func refreshAWS() async {
        let list = await CLIProcess.run("aws", ["configure", "list-profiles"])
        if list.status == 127 || list.stderr.contains("command not found") {
            awsAvailable = false
            awsProfiles = []
            return
        }
        awsAvailable = true
        let names = list.stdout.split(separator: "\n").map(String.init).filter { !$0.isEmpty }.prefix(10)

        let results = await withTaskGroup(of: AWSProfile.self) { group in
            for name in names {
                group.addTask { await Self.checkAWSProfile(name) }
            }
            var out: [AWSProfile] = []
            for await p in group { out.append(p) }
            return out
        }
        let previous = Dictionary(uniqueKeysWithValues: awsProfiles.map { ($0.name, $0.state) })
        awsProfiles = names.compactMap { name in results.first { $0.name == name } }

        for profile in awsProfiles {
            if previous[profile.name] == .valid, case .expired = profile.state {
                notifyExpired(title: "Tu sesión de AWS (\(profile.name)) expiró",
                              id: "aws-\(profile.name)",
                              userInfo: ["provider": "aws", "profile": profile.name])
            }
        }
    }

    private func refreshHeroku() async {
        let previous = herokuState
        let result = await CLIProcess.run("heroku", ["auth:whoami"])
        if result.status == 127 || result.stderr.contains("command not found") {
            // Like AWS: without the CLI the section is hidden and doesn't affect the icon.
            herokuAvailable = false
            herokuState = .cliMissing
            herokuAccount = nil
            return
        }
        herokuAvailable = true
        if result.ok {
            herokuState = .valid
            herokuAccount = result.stdout.split(separator: "\n").last.map(String.init)?
                .trimmingCharacters(in: .whitespaces)
            // `heroku auth:token` warns "token will expire 12/27/2026" on stderr. Its stdout
            // (the token itself) is discarded right here and never kept.
            let token = await CLIProcess.run("heroku", ["auth:token"])
            herokuExpiry = Self.parseHerokuExpiry(token.stderr)
        } else {
            herokuAccount = nil
            herokuExpiry = nil
            let s = result.stderr.lowercased()
            if s.contains("not logged in") {
                herokuState = .notLoggedIn
            } else if s.contains("invalid credentials") || s.contains("unauthorized") {
                herokuState = .expired(result.errorSummary)
            } else {
                herokuState = Self.classify(result, tool: "heroku")
            }
        }
        if previous == .valid, case .expired = herokuState {
            notifyExpired(title: "Tu sesión de Heroku expiró", id: "heroku", userInfo: ["provider": "heroku"])
        }
    }

    /// "token will expire 12/27/2026" -> that day (local time).
    nonisolated static func parseHerokuExpiry(_ text: String) -> Expiry? {
        guard let match = text.firstMatch(of: #/expire[sd]?\s+(?:on\s+)?(\d{1,2})\/(\d{1,2})\/(\d{4})/#),
              let month = Int(match.1), let day = Int(match.2), let year = Int(match.3),
              let date = Calendar.current.date(from: DateComponents(year: year, month: month, day: day))
        else { return nil }
        return Expiry(date: date, kind: .exact, hasTime: false)
    }

    nonisolated private static func checkAWSProfile(_ name: String) async -> AWSProfile {
        async let identity = CLIProcess.run("aws", ["sts", "get-caller-identity", "--profile", name, "--output", "json"], timeout: 30)
        async let ssoURL = CLIProcess.run("aws", ["configure", "get", "sso_start_url", "--profile", name])
        async let ssoSession = CLIProcess.run("aws", ["configure", "get", "sso_session", "--profile", name])
        async let loginSession = CLIProcess.run("aws", ["configure", "get", "login_session", "--profile", name])

        let result = await identity
        let url = await ssoURL.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let session = await ssoSession.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let login = await loginSession.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesSSO = !url.isEmpty || !session.isEmpty

        var state: AuthState
        var display: String?
        if result.ok {
            state = .valid
            if let json = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any],
               let arn = json["Arn"] as? String {
                // arn:aws:sts::123456789012:assumed-role/Role/session -> "123456789012 · assumed-role/Role/session"
                let parts = arn.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)
                display = parts.count == 6 ? "\(parts[4]) · \(parts[5])" : arn
            }
        } else if result.stderr.contains("Unable to locate credentials") {
            state = .notLoggedIn
        } else {
            state = classify(result, tool: "aws")
        }
        var expiry: Expiry?
        if state == .valid {
            if usesSSO {
                expiry = ssoExpiry(cacheKey: session.isEmpty ? url : session)
            } else if !login.isEmpty {
                expiry = loginExpiry(loginSession: login)
            }
        }
        return AWSProfile(name: name, state: state, identity: display, usesSSO: usesSSO, expiry: expiry)
    }

    nonisolated private static var awsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".aws")
    }

    nonisolated private static func hex<D: Digest>(_ digest: D) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// `aws login` (console credentials): ~/.aws/login/cache/<sha256(login_session)>.json.
    /// The credentials there last 15 min and renew themselves, but the idToken keeps the login
    /// time (`iat`) and AWS ends the session at most 12 h after it.
    nonisolated private static func loginExpiry(loginSession: String) -> Expiry? {
        let file = awsDir.appendingPathComponent("login/cache/\(hex(SHA256.hash(data: Data(loginSession.utf8)))).json")
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let idToken = json["idToken"] as? String,
              let iat = jwtClaims(idToken)?["iat"] as? Double else { return nil }
        return Expiry(date: Date(timeIntervalSince1970: iat).addingTimeInterval(12 * 3600), kind: .atMost)
    }

    /// IAM Identity Center: ~/.aws/sso/cache/<sha1(sso_session name or start URL)>.json -> expiresAt.
    nonisolated private static func ssoExpiry(cacheKey: String) -> Expiry? {
        let file = awsDir.appendingPathComponent("sso/cache/\(hex(Insecure.SHA1.hash(data: Data(cacheKey.utf8)))).json")
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = json["expiresAt"] as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        guard let date = formatter.date(from: raw.replacingOccurrences(of: "UTC", with: "Z")) else { return nil }
        return Expiry(date: date, kind: .exact)
    }

    /// Payload of a JWT, without verifying it (we only read timestamps).
    nonisolated private static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    nonisolated private static func classify(_ result: CommandResult, tool: String) -> AuthState {
        if result.ok { return .valid }
        if result.timedOut { return .error("\(tool) tardó demasiado en responder") }
        let s = result.stderr.lowercased()
        let expiredHints = ["reauthenticat", "refresh", "invalid_grant", "invalid_rapt", "auth login",
                            "expired", "aws login", "sso login", "token is invalid"]
        return expiredHints.contains(where: s.contains) ? .expired(result.errorSummary) : .error(result.errorSummary)
    }

    // MARK: - Login

    func login(_ target: LoginTarget) {
        guard !loginInProgress else { return }
        let tool: String, args: [String], label: String
        var input: String?
        switch target {
        case .gcloud(let updateADC):
            tool = "gcloud"; label = "gcloud"
            args = ["auth", "login"] + (updateADC ? ["--update-adc"] : [])
        case .gcloudADC:
            tool = "gcloud"; label = "ADC"
            args = ["auth", "application-default", "login"]
        case .aws(let profile):
            tool = "aws"; label = "AWS (\(profile))"
            let usesSSO = awsProfiles.first { $0.name == profile }?.usesSSO ?? false
            args = (usesSSO ? ["sso", "login"] : ["login"]) + ["--profile", profile]
        case .heroku:
            tool = "heroku"; label = "Heroku"
            args = ["login"]
            // Without a terminal, `heroku login` waits for Enter before opening the browser.
            input = "\n"
        }

        loginInProgress = true
        loginMessage = "Completa el login de \(label) en tu navegador…"
        let process = CLIProcess(tool, args, interactive: true, input: input)
        loginProcess = process

        Task {
            // No timeout: the CLI waits for the browser redirect. Use "Cancelar login" to abort.
            let result = await process.run(timeout: nil)
            loginProcess = nil
            loginInProgress = false
            if result.ok {
                loginMessage = nil
                if case .gcloud = target { pendingGCloudLogin = true }
            } else if result.status == 15 {
                loginMessage = "Login cancelado"
            } else {
                loginMessage = "Login de \(label) falló: \(result.errorSummary)"
            }
            await refresh()
            // Record after the refresh, so it's stored under the account gcloud just logged in.
            if pendingGCloudLogin, let account, state == .valid { recordGCloudLogin(account) }
            pendingGCloudLogin = false
        }
    }

    func cancelLogin() {
        loginProcess?.cancel()
    }

    func switchAccount(_ newAccount: String) {
        Task {
            _ = await CLIProcess.run("gcloud", ["config", "set", "account", newAccount])
            await refresh()
        }
    }

    // MARK: - Launch at login

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            loginMessage = "No se pudo cambiar el inicio automático: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: - Notifications

    private func notifyExpired(title: String, id: String, userInfo: [String: String]) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = "Haz clic para volver a iniciar sesión."
        content.sound = .default
        content.userInfo = userInfo
        let request = UNNotificationRequest(identifier: "expired-\(id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
