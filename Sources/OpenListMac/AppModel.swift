import AppKit
import CryptoKit
import Darwin
import DesktopCore
import Foundation
import ServiceManagement

enum QuitBehavior: String {
    case stopServices, keepRunning
}

private struct SavedLogin: Codable {
    let server: URL
    let username: String
    let passwordHash: String?
    var token: String
}

private final class AgentCall {
    private let lock = NSLock()
    private var completion: ((Result<AgentReply, Error>) -> Void)?
    private let connection: NSXPCConnection

    init(service: String, _ completion: @escaping (Result<AgentReply, Error>) -> Void) {
        connection = NSXPCConnection(machServiceName: service)
        self.completion = completion
    }

    func send(_ data: Data, timeout: Double) {
        connection.remoteObjectInterface = NSXPCInterface(with: DesktopService.self)
        connection.invalidationHandler = { [self] in
            finish(.failure(DesktopError.message("后台助手暂不可用。")))
        }
        connection.resume()
        let proxy = connection.remoteObjectProxyWithErrorHandler { [self] _ in
            finish(.failure(DesktopError.message("无法连接后台助手。")))
        }
        guard let service = proxy as? DesktopService else {
            finish(.failure(DesktopError.message("无法连接后台助手。")))
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.finish(.failure(DesktopError.message("后台助手仍在处理。请稍后刷新状态。")))
        }
        service.perform(data) { [self] result in
            finish(Result { try JSONDecoder().decode(AgentReply.self, from: result) })
        }
    }

    private func finish(_ result: Result<AgentReply, Error>) {
        lock.lock()
        let callback = completion
        completion = nil
        lock.unlock()
        guard let callback else { return }
        connection.invalidate()
        callback(result)
    }

    static func perform(_ request: AgentRequest, timeout: Double,
                        service: String = Locations.service) async throws -> AgentReply {
        let data = try JSONEncoder().encode(request)
        return try await withCheckedThrowingContinuation { continuation in
            AgentCall(service: service) { result in continuation.resume(with: result) }.send(data, timeout: timeout)
        }
    }
}

struct Transfer: Identifiable {
    enum Phase: String {
        case queued = "排队中", active = "进行中", success = "已完成", skipped = "已跳过"
        case failed = "失败", cancelled = "已取消"
        var running: Bool { self == .queued || self == .active }
    }

    let id = UUID()
    let name: String
    let action: String
    var phase: Phase = .active
    var bytes: Int64?
    var total: Int64?
    var remoteFraction: Double?
    var detail: String?
    var completedAt: Date?
    var fraction: Double? {
        if let remoteFraction { return remoteFraction }
        guard let bytes, let total, total > 0 else { return nil }
        return min(1, max(0, Double(bytes) / Double(total)))
    }
}

struct CloudSelection: Codable, Equatable {
    let server: URL
    let account: String
    let basePath: String
    let directory: String
    let items: [Item]

    struct Item: Codable, Equatable {
        let name: String
        let directory: Bool
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var preferences = Preferences()
    @Published private(set) var serverFields = ServerFields()
    @Published private(set) var baseURL: URL?
    @Published private(set) var status = AgentStatus()
    @Published private(set) var helperEnabled = false
    @Published private(set) var helperApproval = false
    @Published private(set) var account: Account?
    @Published private(set) var path = "/"
    @Published private(set) var backPaths: [String] = []
    @Published private(set) var forwardPaths: [String] = []
    @Published private(set) var items: [CloudItem] = []
    @Published private(set) var storages: [Storage] = []
    @Published private(set) var transferring: [Transfer] = []
    @Published private(set) var finderQueues: [UUID: [FinderWriteback]] = [:]
    @Published private(set) var loadingFiles = false
    @Published private(set) var loadingStorages = false
    @Published private(set) var acting = false
    @Published private(set) var brewSnapshot: BrewSnapshot?
    @Published private(set) var brewProgress: String?
    @Published private(set) var brewMessage: String?
    @Published private(set) var quitBehavior = UserDefaults.standard.string(forKey: "quitBehavior")
        .flatMap(QuitBehavior.init(rawValue:)) ?? .stopServices
    @Published private(set) var rememberLogin = UserDefaults.standard.bool(forKey: "rememberLogin")
    @Published private(set) var webSession = WebSession()
    @Published var error: String?
    @Published var blockedUnmount: MountProfile?
    @Published var fileError: String?
    @Published var storageError: String?
    @Published var webRoute = "@manage"
    @Published var showLogin = false
    private var session: SavedLogin?
    private var restoringAccount = false
    private var fileTask: Task<Void, Never>?
    private var storageTask: Task<Void, Never>?
    private var downloadingPreviews: Set<URL> = []
    private var clearingPreviews = false
    private var nextPreviewSweep = Date.distantPast
    private var serviceStopRevision = UUID()
    private let credentials = LocalCredentials()
    private let background = SMAppService.agent(plistName: Locations.plist)
    private let helperRegistrationKey = "backgroundHelperRegistration"
    private lazy var helperRegistrationID: String? = {
        let bundle = Bundle.main.bundleURL
        let executable = bundle.appendingPathComponent("Contents/MacOS/OpenListAgent")
        let plist = bundle.appendingPathComponent("Contents/Library/LaunchAgents/" + Locations.plist)
        guard let binary = try? Data(contentsOf: executable, options: .mappedIfSafe),
              let configuration = try? Data(contentsOf: plist) else { return nil }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return "\(bundle.resolvingSymlinksInPath().path):\(build):\(SHA256.hash(data: binary)):\(SHA256.hash(data: configuration))"
    }()

    var api: OpenListAPI? { baseURL.map { OpenListAPI(base: $0, token: session?.token ?? "") } }
    var available: Bool { status.mode != "离线" }
    private var changingDependency: Bool { acting && brewProgress != nil }

    func canWrite(_ path: String) -> Bool {
        !changingDependency && account != nil && (try? CloudPath.parts(path)) != nil
    }

    private func requireWrite(_ path: String) throws {
        guard !changingDependency else { throw DesktopError.message("正在管理依赖，请稍后重试。") }
        guard account != nil else { throw DesktopError.message("请先登录 OpenList。") }
        _ = try CloudPath.parts(path)
    }

    init() {
        reloadPreferences()
        Task { [weak self] in
            await self?.launch()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await self?.poll()
                await self?.sweepPreviewCacheIfNeeded()
            }
        }
    }

    private func reloadPreferences() {
        do {
            preferences = try Preferences.load()
            let config = try ServerConfig(directory: preferences.dataURL)
            let changed = baseURL != config.baseURL
            if changed {
                fileTask?.cancel()
                storageTask?.cancel()
                setSession(nil)
                items = []
                storages = []
                resetFileNavigation()
            }
            baseURL = config.baseURL
            serverFields = config.fields
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func updateHelper() {
        helperEnabled = background.status == .enabled
        helperApproval = background.status == .requiresApproval
    }

    func openBackgroundSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func launch() async {
        if preferences.managed, preferences.startOnOpen {
            await command(.init(.opened), openApprovalSettings: false)
        } else if !previousHelpers.isEmpty || (preferences.managed && preferences.startOnLogin) {
            await command(.init(.status), openApprovalSettings: false)
        }
        await poll()
    }

    private var previousHelpers: [(name: String, service: SMAppService)] {
        Locations.previousAgentLabels.compactMap { name in
            let service = SMAppService.agent(plistName: name + ".plist")
            guard service.status == .enabled || service.status == .requiresApproval else { return nil }
            return (name, service)
        }
    }

    private func upgradeHelper() async throws {
        var mounted = Set<UUID>()
        var managedServerWasRunning = false
        var previousUnavailable = false
        for previous in previousHelpers {
            let machService = Locations.machService(forAgent: previous.name)
            if try helperIsRunning(previous.name),
               let current = try? await AgentCall.perform(.init(.status), timeout: 5, service: machService).status {
                mounted.formUnion(current.mounts.filter { $0.value.mounted }.keys)
                managedServerWasRunning = managedServerWasRunning || current.mode == "后台运行中"
                try await requireAgentSuccess(.init(.stop), service: machService)
            } else {
                guard try !helperIsRunning(previous.name) else {
                    throw DesktopError.message("旧版后台助手还在运行，暂时无法确认文件已写回。请稍后重试。")
                }
                previousUnavailable = true
            }
            try await previous.service.unregister()
        }
        try await prepareCurrentHelper()
        if managedServerWasRunning || (previousUnavailable && preferences.managed && preferences.startOnOpen) {
            try await requireAgentSuccess(.init(.start))
        }
        var firstFailure: Error?
        for profile in preferences.profiles where mounted.contains(profile.id) {
            do { try await requireAgentSuccess(.init(.mount, profile: profile)) }
            catch { if firstFailure == nil { firstFailure = error } }
        }
        if let firstFailure { throw firstFailure }
    }

    private func prepareCurrentHelper() async throws {
        defer { updateHelper() }
        guard background.status != .requiresApproval else {
            throw DesktopError.message("请在系统设置中启用 OpenList Mac 后台项目。")
        }
        guard let registrationID = helperRegistrationID else {
            throw DesktopError.message("App 中缺少后台助手或其配置，请重新安装 OpenList Mac。")
        }
        if background.status == .enabled {
            if let reply = try? await AgentCall.perform(.init(.status), timeout: 5) {
                // An older helper can continue supervising a running service or mounted volumes.
                if reply.error != nil || reply.status.mode == "后台运行中"
                    || reply.status.mounts.values.contains(where: \.mounted)
                    || UserDefaults.standard.string(forKey: helperRegistrationKey) == registrationID { return }
                try await requireAgentSuccess(.init(.stop))
            } else if try helperIsRunning(Locations.agentLabel) {
                // A running helper may be busy. The request itself allows more time to complete.
                return
            }
            try await background.unregister()
        }
        try background.register()
        guard background.status == .enabled else {
            throw DesktopError.message("请在系统设置中启用 OpenList Mac 后台项目。")
        }
        let ready = try await AgentCall.perform(.init(.status), timeout: 10)
        if let message = ready.error { throw DesktopError.message(message) }
        UserDefaults.standard.set(registrationID, forKey: helperRegistrationKey)
    }

    private func helperIsRunning(_ name: String) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "gui/\(getuid())/" + name]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let description = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return description.split(separator: "\n").contains {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("pid = ")
        }
    }

    private func requireAgentSuccess(_ request: AgentRequest, service: String = Locations.service) async throws {
        let reply = try await AgentCall.perform(request, timeout: 90, service: service)
        if let message = reply.error { throw DesktopError.message(message) }
    }

    func prepareToQuit() async throws {
        guard !transferring.contains(where: { $0.phase.running }) else {
            throw DesktopError.message("文件传输仍在进行，请等待完成后再退出。")
        }
        guard !acting else { throw DesktopError.message("正在处理后台操作，请稍后再退出。") }
        guard quitBehavior == .stopServices else { return }
        acting = true
        defer { acting = false }
        let services = [Locations.agentLabel] + Locations.previousAgentLabels
        for service in services where try helperIsRunning(service) {
            let reply = try await AgentCall.perform(.init(.stop), timeout: 90, service: Locations.machService(forAgent: service))
            status = reply.status
            if let message = reply.error { throw DesktopError.message(message) }
        }
    }

    func refreshDependencies() async {
        guard !acting, brewProgress == nil, let brew = Homebrew.detected else { return }
        brewProgress = "正在检查依赖"
        brewMessage = nil
        defer { brewProgress = nil }
        do { brewSnapshot = try await brew.snapshot() }
        catch { brewMessage = error.localizedDescription }
    }

    func changeDependency(_ dependency: AppDependency, _ change: Homebrew.Change) async {
        guard !acting, brewProgress == nil, let brew = Homebrew.detected else { return }
        acting = true
        brewProgress = change == .install ? "正在安装 \(dependency.title)" : "正在更新 \(dependency.title)"
        brewMessage = nil
        defer { acting = false; brewProgress = nil }

        var paused: AgentStatus?
        var failures: [String] = []
        do {
            let current = try await brew.snapshot()
            brewSnapshot = current
            if change == .upgrade {
                guard let formula = current.formula(dependency),
                      current.manages(dependency, path: dependency.executable(in: preferences)) else {
                    throw DesktopError.message("当前的 \(dependency.title) 由其他方式安装。")
                }
                guard !formula.pinned else { throw DesktopError.message("Homebrew 已锁定此依赖版本。") }
                guard formula.outdated else { brewMessage = "\(dependency.title) 已是最新版本。"; return }
                paused = try await pauseForDependencyUpgrade(dependency)
                try await brew.perform(.upgrade, dependency: dependency)
                try await selectInstalledDependency(dependency, from: current)
            } else if !dependency.isAvailable(in: preferences) {
                if !FileManager.default.isExecutableFile(atPath: current.executable(dependency).path) {
                    try await brew.perform(.install, dependency: dependency)
                }
                try await selectInstalledDependency(dependency, from: current)
            }
            brewMessage = "\(dependency.title) 已就绪。"
        } catch { failures.append(error.localizedDescription) }

        if let paused {
            if paused.mode == "后台运行中" {
                do { try await applyDependencyAgentRequest(.init(.start)) }
                catch { failures.append("恢复 OpenList 失败：\(error.localizedDescription)") }
            }
            for profile in preferences.profiles where paused.mounts[profile.id]?.mounted == true
                && status.mounts[profile.id]?.mounted != true {
                do { try await applyDependencyAgentRequest(.init(.mount, profile: profile)) }
                catch { failures.append("恢复「\(profile.name)」失败：\(error.localizedDescription)") }
            }
        }
        do { brewSnapshot = try await brew.snapshot() }
        catch { failures.append(error.localizedDescription) }
        if !failures.isEmpty { brewMessage = failures.joined(separator: "\n") }
    }

    private func pauseForDependencyUpgrade(_ dependency: AppDependency) async throws -> AgentStatus? {
        guard previousHelpers.isEmpty else { throw DesktopError.message("旧版后台助手仍在运行，请先完成助手迁移。") }
        let hasHelper = try background.status == .enabled || helperIsRunning(Locations.agentLabel)
        if hasHelper {
            try await applyDependencyAgentRequest(.init(.status))
        } else {
            let online = await api?.ping() ?? false
            status = AgentStatus(mode: online ? "已连接 · 外部实例" : "离线")
        }
        if dependency == .openlist, status.mode == "已连接 · 外部实例" {
            throw DesktopError.message("外部 OpenList 实例正在运行。请先停止或接管它。")
        }
        guard hasHelper, dependency == .openlist || status.mounts.values.contains(where: \.mounted) else { return nil }
        guard !transferring.contains(where: { $0.phase.running }) else {
            throw DesktopError.message("文件传输仍在进行，请等待完成后更新依赖。")
        }
        let prior = status
        try await applyDependencyAgentRequest(.init(.stop))
        return prior
    }

    private func selectInstalledDependency(_ dependency: AppDependency, from brew: BrewSnapshot) async throws {
        let installed = brew.executable(dependency).path
        guard FileManager.default.isExecutableFile(atPath: installed) else {
            throw DesktopError.message("Homebrew 完成安装，但找不到 \(dependency.title) 的可执行文件。")
        }
        let selected = dependency.executable(in: preferences)
        if FileManager.default.isExecutableFile(atPath: selected),
           URL(fileURLWithPath: selected).resolvingSymlinksInPath()
             == URL(fileURLWithPath: installed).resolvingSymlinksInPath() { return }
        var updated = preferences
        updated[keyPath: dependency.preference] = installed
        if background.status == .enabled {
            try await applyDependencyAgentRequest(.init(.savePreferences, preferences: updated))
        } else {
            try updated.save()
        }
        reloadPreferences()
    }

    private func applyDependencyAgentRequest(_ request: AgentRequest) async throws {
        let reply = try await AgentCall.perform(request, timeout: 90)
        status = reply.status
        if let message = reply.error { throw DesktopError.message(message) }
    }

    private func poll() async {
        guard !acting else { return }
        let wasAvailable = available
        let oldURL = baseURL
        updateHelper()
        if helperEnabled, let reply = try? await AgentCall.perform(.init(.status), timeout: 5) {
            status = reply.status
            if let updated = try? Preferences.load(), updated != preferences { reloadPreferences() }
        } else {
            let online = await api?.ping() ?? false
            status = AgentStatus(mode: online ? "已连接 · 外部实例" : "离线")
        }
        if available, !wasAvailable || oldURL != baseURL {
            await restoreAccount()
            loadFiles()
        }
    }

    func command(_ request: AgentRequest, openApprovalSettings: Bool = true) async {
        guard !acting else { return }
        blockedUnmount = nil
        do {
            try await performCommand(request)
        } catch {
            if helperApproval, openApprovalSettings { openBackgroundSettings() }
            self.error = error.localizedDescription
        }
    }

    private func performCommand(_ request: AgentRequest) async throws {
        guard !acting else { throw DesktopError.message("App 正在处理另一项操作，请稍后重试。") }
        acting = true
        defer { acting = false }
        if previousHelpers.isEmpty { try await prepareCurrentHelper() }
        else { try await upgradeHelper() }
        let reply = try await AgentCall.perform(request, timeout: 90)
        let wasAvailable = available
        let oldURL = baseURL
        status = reply.status
        if request.action == .forceStop, reply.status.canForceStop == false, !available {
            serviceStopRevision = UUID()
            finderQueues = [:]
        }
        reloadPreferences()
        if available, !wasAvailable || oldURL != baseURL {
            await restoreAccount()
            loadFiles()
        }
        if let message = reply.error {
            if reply.canForceUnmount == true { blockedUnmount = request.profile }
            throw DesktopError.message(message)
        }
    }

    func clearMountCache(_ id: UUID) async throws {
        try await performCommand(.init(.clearMountCache, cacheID: id))
    }

    func clearPreviewCache() async throws {
        guard !clearingPreviews else { throw DesktopError.message("正在清理预览缓存，请稍后重试。") }
        clearingPreviews = true
        defer { clearingPreviews = false }
        let protected = downloadingPreviews.union(PreviewPanel.shared.protectedFolders)
        try await Task.detached(priority: .utility) {
            try LocalCache.clearPreview(in: Locations.previews, temporary: FileManager.default.temporaryDirectory,
                                        keeping: protected)
        }.value
    }

    private func sweepPreviewCacheIfNeeded() async {
        guard !clearingPreviews, Date() >= nextPreviewSweep else { return }
        nextPreviewSweep = Date().addingTimeInterval(30 * 60)
        clearingPreviews = true
        defer { clearingPreviews = false }
        let protected = downloadingPreviews.union(PreviewPanel.shared.protectedFolders)
        let policy = preferences.appCachePolicy ?? CachePolicy()
        do {
            try await Task.detached(priority: .utility) {
                try LocalCache.trimPreviews(in: Locations.previews, temporary: FileManager.default.temporaryDirectory,
                                            keeping: protected, policy: policy)
            }.value
        } catch {
            NSLog("OpenList Mac: %@", error.localizedDescription)
        }
    }

    func saveCachePolicy(_ policy: CachePolicy, mountID: UUID? = nil) async throws {
        try policy.validate()
        if let mountID {
            guard var profile = preferences.profiles.first(where: { $0.id == mountID }) else {
                throw DesktopError.message("挂载配置不存在。")
            }
            profile.cachePolicy = policy
            try await performCommand(.init(.saveMount, profile: profile))
        } else {
            var updated = preferences
            updated.appCachePolicy = policy
            updateHelper()
            if helperEnabled { try await performCommand(.init(.savePreferences, preferences: updated)) }
            else {
                try updated.save()
                reloadPreferences()
            }
            nextPreviewSweep = .distantPast
            await sweepPreviewCacheIfNeeded()
        }
    }

    func refreshFinderQueue() async {
        guard helperEnabled else { finderQueues = [:]; return }
        guard !acting else { return }
        let reply = try? await AgentCall.perform(.init(.finderQueue), timeout: 15)
        if !Task.isCancelled { finderQueues = reply?.finderQueues ?? [:] }
    }

    func dismissCommandError() {
        blockedUnmount = nil
        error = nil
    }

    func save(_ updated: Preferences) async {
        updateHelper()
        if helperEnabled {
            await command(.init(.savePreferences, preferences: updated))
        } else {
            do {
                for path in [updated.openlist, updated.rclone] where !path.isEmpty {
                    guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else {
                        throw DesktopError.message("请指定可执行文件的绝对路径。")
                    }
                }
                guard updated.dataDirectory.isEmpty || updated.dataDirectory.hasPrefix("/") else {
                    throw DesktopError.message("请指定数据目录的绝对路径。")
                }
                try updated.save()
                reloadPreferences()
                status = AgentStatus()
                await poll()
            } catch { self.error = error.localizedDescription }
        }
    }

    func setQuitBehavior(_ value: QuitBehavior) {
        UserDefaults.standard.set(value.rawValue, forKey: "quitBehavior")
        quitBehavior = value
    }

    func setRememberLogin(_ value: Bool) {
        do { try updateRememberLogin(value, storing: session) }
        catch { self.error = error.localizedDescription }
    }

    private func updateRememberLogin(_ value: Bool, storing login: SavedLogin?) throws {
        if value, let login { try credentials.save(login, for: .login) }
        UserDefaults.standard.set(value, forKey: "rememberLogin")
        rememberLogin = value
        if !value { try credentials.remove(.login) }
    }

    private func discardSavedLogin() {
        do { try credentials.remove(.login) }
        catch {
            UserDefaults.standard.set(false, forKey: "rememberLogin")
            rememberLogin = false
            self.error = error.localizedDescription
        }
    }

    private func restoreAccount() async {
        guard !restoringAccount, let baseURL else { return }
        var restored = session
        if restored == nil, rememberLogin {
            do { restored = try credentials.load(SavedLogin.self, for: .login) }
            catch {
                self.error = error.localizedDescription
                return
            }
        }
        guard var login = restored, login.server == baseURL else { return }
        restoringAccount = true
        defer { restoringAccount = false }
        let revision = webSession.id
        let user: Account
        var renewed = false
        do {
            do {
                user = try await OpenListAPI(base: baseURL, token: login.token).value("me", as: Account.self)
            } catch {
                guard (error as? APIError)?.code == 401, rememberLogin, let hash = login.passwordHash else {
                    throw error
                }
                guard webSession.id == revision else { return }
                login.token = try await OpenListAPI(base: baseURL).login(username: login.username, passwordHash: hash)
                user = try await OpenListAPI(base: baseURL, token: login.token).value("me", as: Account.self)
                renewed = true
            }
        } catch {
            guard webSession.id == revision else { return }
            if let code = (error as? APIError)?.code, code == 401 || code == 402 {
                if rememberLogin { discardSavedLogin() }
                setSession(nil)
            }
            return
        }
        guard webSession.id == revision, session != nil || rememberLogin else { return }
        setSession(login, user: user)
        if renewed, rememberLogin { setRememberLogin(true) }
    }

    private func checkSession(_ error: Error, api used: OpenListAPI) {
        guard (error as? APIError)?.code == 401, !used.token.isEmpty,
              used.base == api?.base, used.token == api?.token, !restoringAccount else { return }
        Task {
            await restoreAccount()
            if api?.token != used.token {
                loadFiles()
                loadStorages()
            }
        }
    }

    private func setSession(_ login: SavedLogin?, user: Account? = nil) {
        if webSession.token != (login?.token ?? "") || login == nil {
            webSession = WebSession(token: login?.token ?? "")
        }
        if account?.username != user?.username || account?.basePath != user?.basePath {
            storages = []
            items = []
            fileTask?.cancel()
            storageTask?.cancel()
            resetFileNavigation()
        }
        session = login
        account = user
    }

    func signOut() {
        fileTask?.cancel()
        storageTask?.cancel()
        discardSavedLogin()
        setSession(nil)
        items = []
        go("/")
    }

    func login(_ username: String, _ password: String, _ otp: String, remember: Bool) async throws {
        guard let api = api else { throw DesktopError.message("OpenList 地址不可用。") }
        let hash = OpenListAPI.hashPassword(password)
        let authenticated = try await api.login(username: username, passwordHash: hash, otp: otp)
        let user = try await OpenListAPI(base: api.base, token: authenticated).value("me", as: Account.self)
        guard baseURL == api.base else { throw DesktopError.message("OpenList 地址已经变化，请重新登录。") }
        let login = SavedLogin(server: api.base, username: username, passwordHash: otp.isEmpty ? hash : nil,
                               token: authenticated)
        do { try updateRememberLogin(remember, storing: login) }
        catch { self.error = error.localizedDescription }
        setSession(login, user: user)
        showLogin = false
        go("/")
        loadStorages()
    }

    private func resetFileNavigation() {
        backPaths = []
        forwardPaths = []
        path = "/"
        PreviewPanel.shared.close()
    }

    func go(_ directory: String) {
        guard let parts = try? CloudPath.parts(directory) else { return }
        let destination = "/" + parts.joined(separator: "/")
        if path == destination { loadFiles(); return }
        backPaths.append(path)
        forwardPaths = []
        openDirectory(destination)
    }

    func goBack() {
        guard let previous = backPaths.popLast() else { return }
        forwardPaths.append(path)
        openDirectory(previous)
    }

    func goForward() {
        guard let next = forwardPaths.popLast() else { return }
        backPaths.append(path)
        openDirectory(next)
    }

    func goUp() { if path != "/", let parent = try? CloudPath.parent(path) { go(parent) } }

    private func openDirectory(_ directory: String) {
        path = directory
        items = []
        PreviewPanel.shared.close()
        loadFiles()
    }

    func loadFiles(force: Bool = false) {
        fileTask?.cancel()
        guard let api else { return }
        let directory = path
        fileError = nil
        loadingFiles = true
        fileTask = Task {
            defer { if !Task.isCancelled { loadingFiles = false } }
            do {
                let target = try await api.list(directory, force: force)
                if !Task.isCancelled { items = target }
            } catch {
                if !Task.isCancelled {
                    checkSession(error, api: api)
                    fileError = error.localizedDescription
                }
            }
        }
    }

    func loadStorages() {
        storageTask?.cancel()
        guard let api, account?.admin == true else { return }
        loadingStorages = true
        storageError = nil
        storageTask = Task {
            defer { if !Task.isCancelled { loadingStorages = false } }
            do {
                let records = try await api.storages()
                if !Task.isCancelled { storages = records }
            } catch {
                if !Task.isCancelled {
                    checkSession(error, api: api)
                    storageError = error.localizedDescription
                }
            }
        }
    }

    func selection(of items: [CloudItem]) -> CloudSelection? {
        guard let baseURL, let account else { return nil }
        return CloudSelection(server: baseURL, account: account.username, basePath: account.basePath, directory: path,
                              items: items.map { .init(name: $0.name, directory: $0.isDir) })
    }

    func isCurrent(_ selection: CloudSelection) -> Bool {
        selection.server == baseURL && selection.account == account?.username && selection.basePath == account?.basePath
    }

    func editFiles(_ operation: FileOperation, selection: CloudSelection, input: String) async -> String? {
        guard let api, isCurrent(selection) else { return "登录状态已变化，请重新选择文件。" }
        let source = selection.directory
        let relocating = operation == .move || operation == .copy
        let destination: String
        do {
            destination = relocating ? "/" + (try CloudPath.parts(input)).joined(separator: "/") : source
        } catch { return error.localizedDescription }

        let targets: [CloudSelection.Item] = operation == .create
            ? [.init(name: input, directory: true)] : selection.items
        var existing = Set<String>()
        if relocating, destination != source {
            do { existing = Set(try await api.list(destination, force: true).map(\.name)) }
            catch {
                checkSession(error, api: api)
                for item in targets {
                    let id = beginTransfer(item.name, action: operation.rawValue)
                    finish(id, phase: .failed, detail: error.localizedDescription)
                }
                return error.localizedDescription
            }
        }

        var success = 0, skipped = 0, failed = 0, queued = 0
        var firstError: String?
        for item in targets {
            let id = beginTransfer(item.name, action: operation.rawValue)
            do {
                guard isCurrent(selection) else { throw DesktopError.message("登录状态已变化，请重新选择文件。") }
                let original = try CloudPath.child(item.name, of: source)
                if operation != .copy { try requireWrite(original) }
                switch operation {
                case .create:
                    try await api.mutate("fs/mkdir", ["path": .string(original)])
                case .rename:
                    try requireWrite(CloudPath.child(input, of: source))
                    try await api.mutate("fs/rename", ["path": .string(original), "name": .string(input), "overwrite": .bool(false)])
                case .delete:
                    try await api.mutate("fs/remove", ["dir": .string(source), "names": .array([.string(item.name)])])
                case .move, .copy:
                    if item.directory, try CloudPath.isWithin(destination, directory: original) {
                        throw DesktopError.message("无法将文件夹放进自身或其子目录。")
                    }
                    try requireWrite(CloudPath.child(item.name, of: destination))
                    if source == destination || existing.contains(item.name) {
                        finish(id, phase: .skipped, detail: "目标位置已有同名项目。")
                        skipped += 1
                        continue
                    }
                    let tasks = try await api.relocate(operation, name: item.name, from: source, to: destination)
                    if !tasks.isEmpty {
                        queued += 1
                        watchTasks(tasks, operation: operation, transfer: id, selection: selection, destination: destination)
                        continue
                    }
                }
                finish(id, phase: .success)
                success += 1
            } catch {
                checkSession(error, api: api)
                if relocating, let apiError = error as? APIError, apiError.code == 403,
                   apiError.message.lowercased().hasSuffix(" exists") {
                    skipped += 1
                    finish(id, phase: .skipped, detail: "目标位置已有同名项目。")
                } else {
                    failed += 1
                    firstError = firstError ?? error.localizedDescription
                    finish(id, phase: .failed, detail: error.localizedDescription)
                }
            }
        }
        if isCurrent(selection), path == source || path == destination { loadFiles(force: true) }
        if targets.count > 1 || skipped > 0 || queued > 0 {
            return String(format: L("完成 %1$ld 项，排队 %2$ld 项，跳过 %3$ld 项，失败 %4$ld 项。"), success, queued, skipped, failed)
        }
        return firstError
    }

    private func watchTasks(_ initial: [RemoteFileTask], operation: FileOperation, transfer: UUID,
                            selection: CloudSelection, destination: String) {
        let revision = serviceStopRevision
        Task { [weak self] in
            var tasks = initial
            let terminal = [2, 4, 7]
            while let self, self.serviceStopRevision == revision, self.isCurrent(selection) {
                if tasks.allSatisfy({ terminal.contains($0.state) }) {
                    if let failure = tasks.first(where: { $0.state == 7 }) {
                        self.finish(transfer, phase: .failed, detail: failure.error)
                    } else if tasks.contains(where: { $0.state == 4 }) {
                        self.finish(transfer, phase: .cancelled)
                    } else {
                        self.finish(transfer, phase: .success)
                    }
                    if self.path == selection.directory || self.path == destination { self.loadFiles(force: true) }
                    return
                }
                let reports = tasks.compactMap(\.progress).filter { $0.isFinite && (0...100).contains($0) }
                if let index = self.transferring.firstIndex(where: { $0.id == transfer }) {
                    self.transferring[index].phase = tasks.allSatisfy { $0.state == 0 } ? .queued : .active
                    self.transferring[index].remoteFraction = reports.count == tasks.count
                        ? reports.reduce(0, +) / Double(tasks.count) / 100 : nil
                }
                try? await Task.sleep(for: .seconds(2))
                guard self.serviceStopRevision == revision, self.isCurrent(selection), let api = self.api else { break }
                for index in tasks.indices where !terminal.contains(tasks[index].state) {
                    do {
                        if let updated = try await api.fileTaskInfo(tasks[index].id, operation: operation) { tasks[index] = updated }
                    } catch let error as APIError where error.code == 404 {
                        self.finish(transfer, phase: .failed, detail: "OpenList 任务状态已不可用。")
                        return
                    } catch { self.checkSession(error, api: api) }
                }
            }
            guard let self else { return }
            self.finish(transfer, phase: .cancelled, detail: self.serviceStopRevision == revision
                        ? "登录状态已变化，请在高级管理中查看后续进度。" : "OpenList 已强制停止。")
        }
    }

    func upload(_ files: [URL]) async {
        guard let api, let selection = selection(of: []) else { return }
        let target = selection.directory
        let jobs = files.map { ($0, beginTransfer($0.lastPathComponent, action: "上传", phase: .queued)) }
        for (file, transfer) in jobs {
            let scoped = file.startAccessingSecurityScopedResource()
            defer { if scoped { file.stopAccessingSecurityScopedResource() } }
            do {
                guard isCurrent(selection) else { throw DesktopError.message("登录状态已变化，请重新选择文件。") }
                guard file.isFileURL, try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw DesktopError.message("请选择可读取的本地文件。")
                }
                try requireWrite(CloudPath.child(file.lastPathComponent, of: target))
                updateTransfer(transfer, phase: .active)
                try await api.upload(file, into: target, progress: progress(transfer))
                finish(transfer, phase: .success)
            } catch {
                checkSession(error, api: api)
                finish(transfer, phase: .failed, detail: error.localizedDescription)
                self.error = error.localizedDescription
            }
        }
        if isCurrent(selection), path == target { loadFiles(force: true) }
    }

    func download(_ item: CloudItem, from directory: String? = nil) async {
        guard let api, !changingDependency else { return }
        let remotePath: String
        do { remotePath = try CloudPath.child(item.name, of: directory ?? path) }
        catch { self.error = error.localizedDescription; return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.name
        guard await panel.begin() == .OK, let url = panel.url, !changingDependency,
              api.base == self.api?.base, api.token == self.api?.token else { return }
        let transfer = beginTransfer(item.name, action: "下载")
        do {
            try await api.download(remotePath, to: url, progress: progress(transfer))
            finish(transfer, phase: .success)
        } catch {
            checkSession(error, api: api)
            finish(transfer, phase: .failed, detail: error.localizedDescription)
            self.error = error.localizedDescription
        }
    }

    func preview(_ item: CloudItem, toggle: Bool) {
        guard let api, !changingDependency, !item.isDir,
              let remotePath = try? CloudPath.child(item.name, of: path) else { return }
        let source = path
        let limit = min(Int64(512 * 1024 * 1024), preferences.appCachePolicy?.maxBytes ?? .max)
        PreviewPanel.shared.present(item, key: remotePath, toggle: toggle, limit: limit,
                                    download: { [weak self] in Task { await self?.download(item, from: source) } }) {
            [weak self] request in
            await self?.preparePreview(item, remotePath: remotePath, api: api, limit: limit, request: request)
        }
    }

    private func preparePreview(_ item: CloudItem, remotePath: String, api: OpenListAPI, limit: Int64, request: UUID) async {
        let panel = PreviewPanel.shared
        guard !clearingPreviews else {
            panel.fail("正在清理预览缓存，请稍后重试。", request: request)
            return
        }
        let folder = Locations.previews.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try Locations.makePrivate(Locations.previews)
            try Locations.makePrivate(folder)
        } catch {
            panel.fail(error.localizedDescription, request: request)
            return
        }
        let resolved = folder.resolvingSymlinksInPath()
        downloadingPreviews.insert(resolved)
        defer { downloadingPreviews.remove(resolved) }
        let destination = resolved.appendingPathComponent(item.name)
        let transfer = beginTransfer(item.name, action: "预览")
        do {
            try await api.download(remotePath, to: destination, progress: progress(transfer, limit: limit, preview: request))
            try Task.checkCancellation()
            guard panel.show(destination, request: request) else {
                throw DesktopError.message("系统无法预览此文件。")
            }
            finish(transfer, phase: .success)
        } catch {
            let cancelled = Task.isCancelled
            if !cancelled {
                checkSession(error, api: api)
                panel.fail(error.localizedDescription, request: request)
            }
            finish(transfer, phase: cancelled ? .cancelled : .failed, detail: cancelled ? nil : error.localizedDescription)
            try? FileManager.default.removeItem(at: resolved)
        }
    }

    private func beginTransfer(_ name: String, action: String, phase: Transfer.Phase = .active) -> UUID {
        let transfer = Transfer(name: name, action: action, phase: phase)
        transferring.insert(transfer, at: 0)
        return transfer.id
    }

    private func updateTransfer(_ id: UUID, phase: Transfer.Phase) {
        if let index = transferring.firstIndex(where: { $0.id == id }) { transferring[index].phase = phase }
    }

    private func progress(_ id: UUID, limit: Int64? = nil, preview: UUID? = nil) -> UploadProgress {
        UploadProgress(limit: limit) { [weak self] bytes, total in
            Task { @MainActor [weak self] in
                guard let self, let index = self.transferring.firstIndex(where: { $0.id == id }),
                      self.transferring[index].phase.running else { return }
                self.transferring[index].bytes = bytes
                self.transferring[index].total = total
                if let preview { PreviewPanel.shared.update(bytes: bytes, total: total, request: preview) }
            }
        }
    }

    private func finish(_ id: UUID, phase: Transfer.Phase, detail: String? = nil) {
        guard let index = transferring.firstIndex(where: { $0.id == id }) else { return }
        transferring[index].phase = phase
        transferring[index].detail = detail
        transferring[index].completedAt = Date()
        let completed = transferring.filter { $0.completedAt != nil }
        guard completed.count > 100 else { return }
        let recent = completed.sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
        let expired = Set(recent.dropFirst(100).map(\.id))
        transferring.removeAll { expired.contains($0.id) }
    }

    func changeStorage(_ storage: Storage, action: String) async {
        guard let api else { return }
        do {
            try await api.mutate("admin/storage/" + action, query: [.init(name: "id", value: String(storage.id))])
            loadStorages()
            loadFiles(force: true)
        } catch {
            checkSession(error, api: api)
            self.error = error.localizedDescription
        }
    }
}

enum FileOperation: String {
    case create = "新建文件夹"
    case rename = "重命名"
    case move = "移动"
    case copy = "复制"
    case delete = "删除"
}
