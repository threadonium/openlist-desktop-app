import Darwin
import DesktopCore
import Foundation
import OSLog

private let files = FileManager.default
private let startupLog = Logger(subsystem: "local.openlist.mac", category: "OpenList startup")

private struct CommandResult {
    let status: Int32
    let output: String
}

private struct BusyMount: LocalizedError {
    let message: String

    var errorDescription: String? { message }
}

private func run(_ executable: String, _ arguments: [String], input: Data? = nil,
                 environment: [String: String] = [:], timeout: Double = 8) throws -> CommandResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, value in value }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    let stdin = input.map { _ in Pipe() }
    process.standardInput = stdin ?? FileHandle.nullDevice
    try process.run()
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
    if let input, let stdin {
        try stdin.fileHandleForWriting.write(contentsOf: input)
        try stdin.fileHandleForWriting.close()
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return CommandResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
}

private func spawn(_ executable: String, _ arguments: [String], log: URL,
                   directory: URL? = nil, environment: [String: String] = [:]) throws -> Process {
    try Locations.makePrivate(Locations.logs)
    if !files.fileExists(atPath: log.path) {
        files.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
    }
    let output = try FileHandle(forWritingTo: log)
    try output.seekToEnd()
    defer { try? output.close() }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.environment = ProcessInfo.processInfo.environment.merging([
        "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    ].merging(environment) { _, value in value }) { _, value in value }
    process.standardOutput = output
    process.standardError = output
    process.standardInput = FileHandle.nullDevice
    try process.run()
    return process
}

private func waitFor(_ seconds: Double, until predicate: () -> Bool) -> Bool {
    let end = ProcessInfo.processInfo.systemUptime + seconds
    repeat {
        if predicate() { return true }
        Thread.sleep(forTimeInterval: 0.2)
    } while ProcessInfo.processInfo.systemUptime < end
    return false
}

private func healthy(_ url: URL?) -> Bool {
    guard let url, let result = try? run("/usr/bin/curl", [
        "--noproxy", "*", "--silent", "--fail", "--max-time", "1",
        url.appendingPathComponent("ping").absoluteString
    ], timeout: 2) else { return false }
    return result.status == 0 && result.output == "pong"
}

private func nfsMounted(_ url: URL) -> Bool {
    hasMount(at: url, type: "nfs")
}

private func hasMount(at url: URL, type: String? = nil, includingDescendants: Bool = false) -> Bool {
    var entries: UnsafeMutablePointer<statfs>?
    let count = getmntinfo(&entries, MNT_NOWAIT)
    guard let entries, count > 0 else { return false }
    let target = canonical(url.deletingLastPathComponent().path) + "/" + url.lastPathComponent
    for index in 0..<Int(count) {
        let entry = entries[index]
        var path = entry.f_mntonname
        var fsName = entry.f_fstypename
        let name = withUnsafeBytes(of: &path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let fs = withUnsafeBytes(of: &fsName) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if (type == nil || fs == type),
           name == target || (includingDescendants && name.hasPrefix(target + "/")) { return true }
    }
    return false
}

private func canonical(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return URL(fileURLWithPath: path).standardizedFileURL.path }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func executable(of pid: Int32) -> String? {
    var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
    return canonical(String(cString: path))
}

private func arguments(of pid: Int32) -> [String] {
    var selector = [CTL_KERN, KERN_PROCARGS2, pid]
    var count = 0
    guard sysctl(&selector, 3, nil, &count, nil, 0) == 0, count > MemoryLayout<CInt>.size else { return [] }
    var data = Data(count: count)
    guard data.withUnsafeMutableBytes({ sysctl(&selector, 3, $0.baseAddress, &count, nil, 0) }) == 0 else { return [] }
    let argc = data.withUnsafeBytes { $0.loadUnaligned(as: CInt.self) }
    guard argc > 0 else { return [] }
    let bytes = data.prefix(count).dropFirst(MemoryLayout<CInt>.size)
    let argv = bytes.drop { $0 != 0 }.drop { $0 == 0 }.split(separator: 0, omittingEmptySubsequences: false)
    return argv.prefix(Int(argc)).map { String(decoding: $0, as: UTF8.self) }
}

private final class Supervisor {
    private let credentials = LocalCredentials()
    private var server: Process?
    private var workers: [UUID: Process] = [:]
    private var recent: [UUID: MountStatus] = [:]
    private var runningCachePolicies: [UUID: CachePolicy] = [:]
    private var nextCacheSweep = Date.distantPast
    private var desiredServer = false
    private var nextStart = Date.distantPast
    private var lastFailure: String?

    func boot() {
        guard let prefs = try? Preferences.load(), prefs.managed, prefs.startOnLogin else { return }
        desiredServer = true
    }

    func tick() {
        guard let prefs = try? Preferences.load() else { return }
        for profile in prefs.profiles {
            if let process = workers[profile.id], !process.isRunning {
                workers[profile.id] = nil
                runningCachePolicies[profile.id] = nil
                if recent[profile.id]?.mounted == true { recent[profile.id] = MountStatus("挂载已断开") }
            }
        }
        if desiredServer, server?.isRunning != true, Date() >= nextStart {
            do { try start(prefs) } catch {
                lastFailure = error.localizedDescription
                nextStart = Date().addingTimeInterval(15)
            }
        }
        if Date() >= nextCacheSweep {
            nextCacheSweep = Date().addingTimeInterval(30 * 60)
            trimDetachedCaches(prefs)
        }
    }

    func perform(_ request: AgentRequest) -> AgentReply {
        do {
            var prefs = try Preferences.load()
            switch request.action {
            case .status:
                break
            case .opened:
                if prefs.startOnOpen && prefs.managed && server?.isRunning != true {
                    try start(prefs)
                }
            case .start:
                try start(prefs)
                if !prefs.managed, server?.isRunning == true {
                    prefs.managed = true
                    prefs.startOnOpen = true
                    try prefs.save()
                }
            case .stop:
                try stop(prefs)
            case .forceStop:
                try forceStop(prefs)
            case .restart:
                guard server?.isRunning == true else { throw DesktopError.message("请先接管或启动本机服务。") }
                let mounted = prefs.profiles.filter { nfsMounted($0.mountURL) }
                try stop(prefs)
                try start(prefs, restoring: mounted)
            case .takeOver:
                try takeOver(&prefs)
            case .saveConfig:
                guard let fields = request.fields else { throw DesktopError.message("缺少服务配置。") }
                try saveConfig(fields, prefs)
            case .savePreferences:
                guard var updated = request.preferences else { throw DesktopError.message("缺少应用设置。") }
                updated.profiles = prefs.profiles
                updated.managed = prefs.managed
                try validatePreferences(updated, current: prefs)
                try updated.appCachePolicy?.validate()
                try updated.save()
            case .mount:
                try mount(try savedProfile(request, in: prefs), prefs)
            case .unmount:
                try unmount(try savedProfile(request, in: prefs), prefs)
            case .forceUnmount:
                try forceUnmount(try savedProfile(request, in: prefs))
            case .saveMount:
                try saveMount(request, prefs)
            case .removeMount, .removeMountAndClearCache:
                let profile = try savedProfile(request, in: prefs)
                try removeMount(profile, prefs, clearCache: request.action == .removeMountAndClearCache)
            case .clearMountCache:
                guard let id = request.cacheID else { throw DesktopError.message("缺少挂载缓存 ID。") }
                try clearMountCache(id, prefs)
            case .finderQueue:
                return AgentReply(status: AgentStatus(), finderQueues: finderQueues(prefs))
            }
            return AgentReply(status: status())
        } catch let busy as BusyMount {
            return AgentReply(status: status(), error: busy.message,
                              canForceUnmount: request.action == .unmount ? true : nil)
        } catch {
            return AgentReply(status: status(), error: error.localizedDescription)
        }
    }

    private func trimDetachedCaches(_ prefs: Preferences) {
        for profile in prefs.profiles where workers[profile.id]?.isRunning != true {
            let cache = profile.cacheURL
            do {
                guard try cacheExists(cache), !hasMount(at: profile.mountURL, includingDescendants: true),
                      !hasMount(at: cache, includingDescendants: true), try !cacheHasProcess(cache) else { continue }
                try Locations.makePrivate(Locations.cache)
                try LocalCache.trimDetachedMount(at: cache, policy: profile.cachePolicy ?? CachePolicy())
            } catch {
                startupLog.notice("Deferred detached cache cleanup for \(profile.id.uuidString, privacy: .public)")
            }
        }
    }

    private func savedProfile(_ request: AgentRequest, in prefs: Preferences) throws -> MountProfile {
        guard let profile = prefs.profiles.first(where: { $0.id == request.profile?.id }) else {
            throw DesktopError.message("挂载配置不存在。")
        }
        return profile
    }

    private func removeMount(_ profile: MountProfile, _ prefs: Preferences, clearCache: Bool) throws {
        let cache = profile.cacheURL
        let guardCache = "此挂载仍有本机缓存。请选择「清除缓存并移除」，或保留配置以恢复写回。"
        if !clearCache, try cacheExists(cache) { throw DesktopError.message(guardCache) }
        try unmount(profile, prefs, discardingWrites: clearCache)
        guard !hasMount(at: profile.mountURL, includingDescendants: true) else {
            throw DesktopError.message("挂载点仍被占用，请推出后重试。")
        }

        var updated = prefs
        updated.profiles.removeAll { $0.id == profile.id }
        var stagedCache: URL?
        try credentials.updateMount(nil, id: profile.id) {
            if try cacheExists(cache) {
                guard clearCache else { throw DesktopError.message(guardCache) }
                try Locations.makePrivate(Locations.cache)
                try Locations.makePrivate(cache)
                guard !hasMount(at: cache, includingDescendants: true) else {
                    throw DesktopError.message("缓存目录正在作为挂载点使用，请卸载后重试。")
                }
                let staged = Locations.cache.appendingPathComponent(".removing-\(UUID().uuidString)", isDirectory: true)
                try files.moveItem(at: cache, to: staged)
                stagedCache = staged
            }
            do { try updated.save() }
            catch {
                if let stagedCache { try files.moveItem(at: stagedCache, to: cache) }
                throw error
            }
        }
        recent[profile.id] = nil
        if let stagedCache {
            do { try files.removeItem(at: stagedCache) }
            catch {
                throw DesktopError.message("挂载配置已移除。部分缓存清理失败，剩余位置为 \(stagedCache.path)。")
            }
        }
    }

    private func cacheExists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw DesktopError.message("无法检查本机缓存。")
    }

    private func clearMountCache(_ id: UUID, _ prefs: Preferences) throws {
        let cache = Locations.cache.appendingPathComponent(id.uuidString, isDirectory: true)
        guard try cacheExists(cache) else { return }
        try Locations.makePrivate(Locations.cache)
        try Locations.makePrivate(cache)
        let profile = prefs.profiles.first { $0.id == id }
        let mounted = profile.map { nfsMounted($0.mountURL) } ?? false
        if mounted, let profile {
            guard workers[id]?.isRunning == true else {
                throw DesktopError.message("请先在 Finder 中推出此挂载，再清除缓存。")
            }
            try unmount(profile, prefs)
        }
        var cleanupError: Error?
        do {
            let parent = Locations.mounts.appendingPathComponent(id.uuidString, isDirectory: true)
            guard workers[id]?.isRunning != true, !hasMount(at: parent, includingDescendants: true),
                  !hasMount(at: cache, includingDescendants: true), try !cacheHasProcess(cache) else {
                throw DesktopError.message("挂载缓存正在使用，请退出相关挂载后再试。")
            }
            try LocalCache.requireCleanMount(at: cache)
            try files.removeItem(at: cache)
        } catch {
            cleanupError = error
        }
        if mounted, let profile {
            do { try mount(profile, prefs) }
            catch {
                let result = cleanupError.map { $0.localizedDescription } ?? "缓存已清除。"
                throw DesktopError.message("\(result)重新挂载失败：\(error.localizedDescription)")
            }
        }
        if let cleanupError { throw cleanupError }
    }

    private func cacheHasProcess(_ cache: URL) throws -> Bool {
        let capacity = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard capacity > 0 else { throw DesktopError.message("无法检查挂载缓存的占用状态。") }
        var pids = [pid_t](repeating: 0, count: Int(capacity) / MemoryLayout<pid_t>.stride + 128)
        let used = pids.withUnsafeMutableBytes { proc_listpids(UInt32(PROC_ALL_PIDS), 0, $0.baseAddress, Int32($0.count)) }
        guard used > 0, Int(used) < pids.count * MemoryLayout<pid_t>.stride else {
            throw DesktopError.message("无法检查挂载缓存的占用状态。")
        }
        let path = canonical(cache.path)
        return pids.prefix(Int(used) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }.contains { pid in
            let argv = arguments(of: pid)
            if let index = argv.firstIndex(of: "--cache-dir"), argv.indices.contains(index + 1) {
                return canonical(argv[index + 1]) == path
            }
            return argv.contains { $0.hasPrefix("--cache-dir=") && canonical(String($0.dropFirst(12))) == path }
        }
    }

    private func saveMount(_ request: AgentRequest, _ prefs: Preferences) throws {
        guard let profile = request.profile, !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !profile.username.isEmpty else { throw DesktopError.message("请填写名称、路径和 WebDAV 用户名。") }
        _ = try CloudPath.parts(profile.remotePath)
        try profile.cachePolicy?.validate()
        let index = prefs.profiles.firstIndex { $0.id == profile.id }
        let previous = index.map { prefs.profiles[$0] }
        let password = request.password.flatMap { $0.isEmpty ? nil : $0 }
        if previous == nil, password == nil {
            throw DesktopError.message("请填写 WebDAV 密码。")
        }
        if let previous {
            guard previous.remotePath == profile.remotePath else {
                throw DesktopError.message("更换目录时，请新建挂载。")
            }
            guard previous.username == profile.username || password != nil else {
                throw DesktopError.message("更改账号时请输入该账号的密码。")
            }
        }

        var updatingMount: MountProfile?
        if let previous, previous.readOnly != profile.readOnly, nfsMounted(previous.mountURL) {
            try unmount(previous, prefs)
            updatingMount = previous
        }
        var updated = prefs
        if let index { updated.profiles[index] = profile }
        else { updated.profiles.append(profile) }
        do {
            if let previous, !previous.readOnly, profile.readOnly, hasPendingCache(previous) {
                throw DesktopError.message("此挂载有待写回文件。完成上传后再切换为只读。")
            }
            if let password {
                let credential = MountCredential(username: profile.username, password: password)
                try credentials.updateMount(credential, id: profile.id) { try updated.save() }
                if recent[profile.id]?.mounted != true { recent[profile.id] = nil }
            } else { try updated.save() }
        } catch {
            if let updatingMount { restoreMounts([updatingMount], prefs) }
            throw error
        }
        if updatingMount != nil {
            do { try mount(profile, updated) }
            catch { throw DesktopError.message("挂载模式已保存，重新挂载失败：\(error.localizedDescription)") }
        }
        if previous?.cachePolicy != profile.cachePolicy { nextCacheSweep = Date.distantPast }
    }

    private func validatePreferences(_ updated: Preferences, current: Preferences) throws {
        for path in [updated.openlist, updated.rclone] where !path.isEmpty {
            guard path.hasPrefix("/"), files.isExecutableFile(atPath: path) else {
                throw DesktopError.message("请指定可执行文件的绝对路径。")
            }
        }
        if !updated.dataDirectory.isEmpty && !updated.dataDirectory.hasPrefix("/") {
            throw DesktopError.message("请指定数据目录的绝对路径。")
        }
        let connectionChanged = updated.dataURL.path != current.dataURL.path
            || updated.openlistPath != current.openlistPath
        if connectionChanged, server?.isRunning == true {
            throw DesktopError.message("请先停止已接管的服务，再更改 OpenList 路径。")
        }
        if workers.values.contains(where: \.isRunning),
           connectionChanged || updated.rclonePath != current.rclonePath {
            throw DesktopError.message("请先卸载运行中的 Finder 挂载。")
        }
    }

    private func start(_ prefs: Preferences, restoring: [MountProfile] = []) throws {
        if server?.isRunning == true { return }
        guard files.isExecutableFile(atPath: prefs.openlistPath) else {
            throw DesktopError.message("找不到 OpenList。可先运行 brew install openlist。")
        }
        let config = try ServerConfig(directory: prefs.dataURL)
        guard let base = config.baseURL, let port = base.port else { throw DesktopError.message("OpenList 服务地址无效。") }
        if healthy(base) {
            throw DesktopError.message("这个端口上已运行 OpenList。可直接访问，或选择接管。")
        }
        do {
            try launchOpenList(prefs, config: config, base: base, port: port)
        } catch {
            desiredServer = false
            lastFailure = error.localizedDescription
            startupLog.error("\(error.localizedDescription, privacy: .public)")
            throw error
        }
        desiredServer = true
        lastFailure = nil
        let restoreIDs = Set(restoring.map(\.id))
        restoreMounts(prefs.profiles.filter { $0.automatic || restoreIDs.contains($0.id) }, prefs)
    }

    private func launchOpenList(_ prefs: Preferences, config: ServerConfig, base: URL, port: Int) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        var exitMessage = ""
        for attempt in 1...2 {
            let occupied = try run("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"])
            guard occupied.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DesktopError.message("端口 \(port) 已被占用。")
            }
            if !files.fileExists(atPath: config.url.path) {
                try files.createDirectory(at: prefs.dataURL, withIntermediateDirectories: true,
                                          attributes: [.posixPermissions: 0o700])
                try config.data().write(to: config.url, options: .atomic)
            }
            let process = try spawn(prefs.openlistPath, [
                "server", "--data", prefs.dataURL.path, "--config", config.url.path, "--log-std"
            ], log: Locations.logs.appendingPathComponent("OpenList.log"), directory: prefs.dataURL)
            server = process
            startupLog.info("Started OpenList PID \(process.processIdentifier), attempt \(attempt)")
            let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
            let finished = waitFor(remaining, until: { !process.isRunning || healthy(base) })
            if finished, process.isRunning { return }
            if process.isRunning {
                process.terminate()
                guard waitFor(5, until: { !process.isRunning }) else {
                    throw DesktopError.message("OpenList 启动超时，进程仍在退出。")
                }
                server = nil
                throw DesktopError.message("OpenList 在 30 秒内未响应健康检查。请查看服务日志。")
            }
            server = nil
            let reason = process.terminationReason == .uncaughtSignal ? "信号" : "退出码"
            exitMessage = "OpenList 在就绪前退出（\(reason) \(process.terminationStatus)）。请查看服务日志。"
            startupLog.notice("\(exitMessage, privacy: .public)")
            if attempt == 1 {
                // Retry a premature exit once, within the same startup budget.
                guard deadline - ProcessInfo.processInfo.systemUptime > 1 else { break }
                Thread.sleep(forTimeInterval: 1)
            }
        }
        throw DesktopError.message(exitMessage)
    }

    private func restoreMounts(_ profiles: [MountProfile], _ prefs: Preferences) {
        for profile in profiles where !nfsMounted(profile.mountURL) {
            do { try mount(profile, prefs) } catch { recent[profile.id] = MountStatus(error.localizedDescription) }
        }
    }

    private func stop(_ prefs: Preferences) throws {
        try unmountAll(prefs)
        desiredServer = false
        if let process = server, process.isRunning {
            process.terminate()
            guard waitFor(8, until: { !process.isRunning }) else {
                throw DesktopError.message("OpenList 正在停止，请稍后重试。")
            }
        }
        server = nil
        lastFailure = nil
    }

    private var canForceStopServer: Bool { server?.isRunning == true || desiredServer }

    private func forceStop(_ prefs: Preferences) throws {
        guard canForceStopServer else { return }
        desiredServer = false
        if let process = server {
            try killChild(process, failure: "OpenList 进程仍在运行，强制停止失败。")
        }
        server = nil
        lastFailure = nil

        // The stop is complete even if macOS refuses to detach one of the volumes.
        var failures: [String] = []
        for profile in prefs.profiles where workers[profile.id]?.isRunning == true || nfsMounted(profile.mountURL) {
            do { try forceUnmount(profile) }
            catch { failures.append(error.localizedDescription) }
        }
        if !failures.isEmpty {
            throw DesktopError.message("OpenList 已停止，部分挂载未能卸载。\n" + failures.joined(separator: "\n"))
        }
    }

    private func killChild(_ process: Process, failure: String) throws {
        guard process.isRunning else { return }
        guard kill(process.processIdentifier, SIGKILL) == 0 || errno == ESRCH,
              waitFor(5, until: { !process.isRunning }) else {
            throw DesktopError.message(failure)
        }
    }

    private func takeOver(_ prefs: inout Preferences) throws {
        if server?.isRunning == true { return }
        let config = try ServerConfig(directory: prefs.dataURL)
        guard let url = config.baseURL, let port = url.port, healthy(url) else {
            throw DesktopError.message("当前地址没有可接管的 OpenList 实例。")
        }
        let listeners = try run("/usr/sbin/lsof", [
            "-nP", "-t", "-a", "-u", NSUserName(), "-iTCP:\(port)", "-sTCP:LISTEN"
        ]).output.split(whereSeparator: \.isWhitespace)
        guard listeners.count == 1, let pid = Int32(listeners[0]), pid > 1 else {
            throw DesktopError.message("无法唯一识别服务进程。请从原终端停止它，再从 App 启动。")
        }
        let paths = try run("/usr/sbin/lsof", ["-a", "-p", String(pid), "-Fn"]).output
            .split(separator: "\n").filter { $0.hasPrefix("n/") }.map { String($0.dropFirst()) }
        let binary = canonical(prefs.openlistPath)
        let data = canonical(prefs.dataURL.path)
        guard executable(of: pid) == binary else {
            throw DesktopError.message("端口监听进程与所选 OpenList 不匹配。")
        }
        let argv = arguments(of: pid)
        let explicitData = argv.first(where: { $0.hasPrefix("--data=") }).map { String($0.dropFirst(7)) }
            ?? argv.firstIndex(of: "--data").flatMap { argv.dropFirst($0 + 1).first }
        let explicitConfig = argv.first(where: { $0.hasPrefix("--config=") }).map { String($0.dropFirst(9)) }
            ?? argv.firstIndex(of: "--config").flatMap { argv.dropFirst($0 + 1).first }
        let confirmedData = explicitData?.hasPrefix("/") == true && explicitData.map(canonical) == data
        let databaseOpen = ["/data.db", "/data.db-wal", "/data.db-shm"].contains { paths.contains(data + $0) }
        let confirmedConfig = explicitConfig == nil || explicitConfig?.hasPrefix("/") == true
            && explicitConfig.map(canonical) == canonical(config.url.path)
        guard (confirmedData || databaseOpen), confirmedConfig else {
            throw DesktopError.message("无法确认运行进程使用所选数据目录。请从原终端停止它，再从 App 启动。")
        }
        let mounted = prefs.profiles.filter { nfsMounted($0.mountURL) }
        try unmountAll(prefs)
        guard executable(of: pid) == binary else {
            restoreMounts(mounted, prefs)
            throw DesktopError.message("OpenList 进程已经变化，请刷新状态。")
        }
        guard kill(pid, SIGTERM) == 0, waitFor(10, until: { kill(pid, 0) != 0 && errno == ESRCH }) else {
            restoreMounts(mounted, prefs)
            throw DesktopError.message("原 OpenList 进程尚未退出。")
        }
        do {
            try start(prefs, restoring: mounted)
        } catch {
            try? start(prefs, restoring: mounted)
            if server?.isRunning != true { throw error }
        }
        prefs.managed = true
        prefs.startOnOpen = true
        try prefs.save()
    }

    private func saveConfig(_ fields: ServerFields, _ prefs: Preferences) throws {
        var config = try ServerConfig(directory: prefs.dataURL)
        let mounted = prefs.profiles.filter { nfsMounted($0.mountURL) }
        let wasRunning = server?.isRunning == true
        if !wasRunning && healthy(config.baseURL) {
            throw DesktopError.message("接管当前实例后，可以修改服务配置。")
        }
        let original = try? Data(contentsOf: config.url)
        if original == nil && files.fileExists(atPath: config.url.path) {
            throw DesktopError.message("无法读取现有配置。")
        }
        config.fields = fields
        let updated = try config.data()
        if wasRunning { try stop(prefs) }
        do {
            if original == nil {
                try files.createDirectory(at: prefs.dataURL, withIntermediateDirectories: true,
                                          attributes: [.posixPermissions: 0o700])
            }
            try updated.write(to: config.url, options: .atomic)
            if wasRunning { try start(prefs, restoring: mounted) }
        } catch {
            if let original {
                try original.write(to: config.url, options: .atomic)
            } else if files.fileExists(atPath: config.url.path) {
                try files.removeItem(at: config.url)
            }
            if wasRunning { try start(prefs, restoring: mounted) }
            throw DesktopError.message("新配置无法应用，已恢复上一份配置。")
        }
    }

    private func hasPendingCache(_ profile: MountProfile) -> Bool {
        let metadata = profile.cacheURL.appendingPathComponent("vfsMeta")
        guard let exists = try? cacheExists(metadata) else { return true }
        guard exists else { return false }
        guard let attributes = try? files.attributesOfItem(atPath: metadata.path),
              attributes[.type] as? FileAttributeType == .typeDirectory else { return true }
        var unreadable = false
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey]
        guard let entries = files.enumerator(at: metadata, includingPropertiesForKeys: Array(keys),
                                             errorHandler: { _, _ in unreadable = true; return false }) else { return true }
        for case let url as URL in entries {
            guard let values = try? url.resourceValues(forKeys: keys) else { return true }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true else { return true }
            guard let data = try? Data(contentsOf: url),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let dirty = object["Dirty"] as? Bool else { return true }
            if dirty { return true }
        }
        return unreadable
    }

    private func mount(_ profile: MountProfile, _ prefs: Preferences) throws {
        guard files.isExecutableFile(atPath: prefs.rclonePath) else {
            throw DesktopError.message("找不到 rclone。可先运行 brew install rclone。")
        }
        if nfsMounted(profile.mountURL) {
            guard workers[profile.id]?.isRunning == true else { throw DesktopError.message("挂载点仍被占用，请在 Finder 中推出后重试。") }
            return
        }
        guard workers[profile.id]?.isRunning != true else { throw DesktopError.message("此目录正在挂载。") }
        guard let base = try ServerConfig(directory: prefs.dataURL).baseURL, healthy(base) else {
            throw DesktopError.message("请先启动 OpenList。")
        }
        guard let credential = try credentials.load(MountCredential.self, for: .mount(profile.id)),
              credential.username == profile.username, !credential.password.isEmpty else {
            let message = "请在「挂载设置」补填一次 WebDAV 密码。"
            recent[profile.id] = MountStatus(message)
            throw DesktopError.message(message)
        }
        let token = try run(prefs.rclonePath, ["obscure", "-"], input: Data((credential.password + "\n").utf8))
        guard token.status == 0, !token.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DesktopError.message("rclone 无法读取 WebDAV 凭据。")
        }
        let dav = try CloudPath.url(base.appendingPathComponent("dav"), profile.remotePath)
        let environment = [
            "RCLONE_CONFIG_OPENLIST_TYPE": "webdav", "RCLONE_CONFIG_OPENLIST_VENDOR": "other",
            "RCLONE_CONFIG_OPENLIST_URL": dav.absoluteString, "RCLONE_CONFIG_OPENLIST_USER": profile.username,
            "RCLONE_CONFIG_OPENLIST_PASS": token.output.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
        let remote = "openlist:"
        let listed = try run(prefs.rclonePath, [
            "lsf", remote, "--config", "/dev/null", "--max-depth", "1", "--retries", "1",
            "--low-level-retries", "1", "--contimeout", "4s", "--timeout", "6s"
        ], environment: environment, timeout: 9)
        guard listed.status == 0 else {
            throw DesktopError.message("WebDAV 连接失败。请检查账号、权限及目录。")
        }
        try prepareMountPoint(profile.mountURL)
        for directory in [Locations.sockets, profile.cacheURL] { try Locations.makePrivate(directory) }
        if files.fileExists(atPath: profile.socketURL.path) { try files.removeItem(at: profile.socketURL) }
        var args = [
            "nfsmount", remote, profile.mountURL.path, "--config", "/dev/null",
            "--cache-dir", profile.cacheURL.path, "--vfs-cache-mode", "full",
            "--no-modtime", "--dir-cache-time", "30s", "--poll-interval", "0",
            "-o", "soft", "-o", "timeo=10", "-o", "retrans=3",
            "--rc", "--rc-addr", profile.socketURL.path, "--log-level", "INFO"
        ]
        let policy = profile.cachePolicy ?? CachePolicy()
        try policy.validate()
        args += policy.rcloneArguments
        if profile.readOnly { args.append("--read-only") }
        let process = try spawn(prefs.rclonePath, args,
                                log: Locations.logs.appendingPathComponent("rclone-\(profile.id).log"),
                                environment: environment)
        workers[profile.id] = process
        guard waitFor(10, until: { !process.isRunning || nfsMounted(profile.mountURL) }),
              process.isRunning, nfsMounted(profile.mountURL) else {
            if process.isRunning { process.terminate() }
            recent[profile.id] = MountStatus("挂载失败")
            throw DesktopError.message("rclone 未能建立 NFS 挂载。请查看挂载日志。")
        }
        recent[profile.id] = MountStatus("已挂载", mounted: true)
        runningCachePolicies[profile.id] = policy
    }

    private func prepareMountPoint(_ directory: URL) throws {
        guard !hasMount(at: directory) else { throw DesktopError.message("挂载点仍被占用，请推出后重试。") }
        for path in [Locations.mounts, directory.deletingLastPathComponent(), directory] {
            try Locations.makePrivate(path)
        }
        let entries = try files.contentsOfDirectory(atPath: directory.path)
        guard entries.allSatisfy({ $0 == ".DS_Store" }) else {
            throw DesktopError.message("挂载点中已有本地文件。请在 Finder 中将文件移出该目录后重试。")
        }
        if !entries.isEmpty {
            let metadata = directory.appendingPathComponent(".DS_Store")
            let attributes = try files.attributesOfItem(atPath: metadata.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
                throw DesktopError.message("挂载点中的 .DS_Store 无法安全清理。请在 Finder 中检查该目录。")
            }
            try files.removeItem(at: metadata)
        }
    }

    private func cacheStatus(_ profile: MountProfile, _ prefs: Preferences) -> MountStatus {
        guard nfsMounted(profile.mountURL) else { return recent[profile.id] ?? MountStatus("未挂载") }
        guard !profile.readOnly else { return MountStatus("已挂载（只读）", mounted: true, queued: 0, uploading: 0, failed: 0) }
        guard let result = try? run(prefs.rclonePath, [
            "rc", "--unix-socket", profile.socketURL.path, "vfs/stats"
        ], timeout: 1.5), result.status == 0,
            let object = try? JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any],
            let cache = object["diskCache"] as? [String: Any] else {
            return MountStatus("已挂载，正在读取写回状态", mounted: true)
        }
        let failure = cache["erroredFiles"] as? Int ?? 0
        let queued = cache["uploadsQueued"] as? Int ?? 0
        let uploading = cache["uploadsInProgress"] as? Int ?? 0
        let old = recent[profile.id]
        let completed = (old?.queued ?? 0) + (old?.uploading ?? 0) > 0 || old?.state == "写回完成"
        let state = failure > 0 ? "上传失败" : uploading > 0 ? "上传中" : queued > 0 ? "待上传"
            : completed ? "写回完成" : "已挂载 · 写回队列空闲"
        let current = MountStatus(state, mounted: true, queued: queued, uploading: uploading, failed: failure)
        recent[profile.id] = current
        return current
    }

    private func finderQueues(_ prefs: Preferences) -> [UUID: [FinderWriteback]] {
        struct Queue: Decodable { let queue: [FinderWriteback]? }
        struct Stats: Decodable {
            struct Transfer: Decodable { let name: String; let size: Int64; let bytes: Int64 }
            let transferring: [Transfer]?
        }
        func query(_ endpoint: String, profile: MountProfile) -> Data? {
            guard let result = try? run(prefs.rclonePath, ["rc", "--unix-socket", profile.socketURL.path, endpoint],
                                        timeout: 1.5), result.status == 0 else { return nil }
            return Data(result.output.utf8)
        }
        var queues: [UUID: [FinderWriteback]] = [:]
        for profile in prefs.profiles where !profile.readOnly && nfsMounted(profile.mountURL) {
            guard let data = query("vfs/queue", profile: profile), let queue = try? JSONDecoder().decode(Queue.self, from: data) else { continue }
            let items = queue.queue ?? []
            let active = items.contains(where: \.uploading) ? query("core/stats", profile: profile) : nil
            let stats = active.flatMap { try? JSONDecoder().decode(Stats.self, from: $0).transferring } ?? []
            queues[profile.id] = items.map { original in
                var item = original
                if item.uploading, item.size > 0 {
                    let matching = stats.filter { $0.name == item.name && $0.size == item.size }
                    if matching.count == 1, let transfer = matching.first, (0...item.size).contains(transfer.bytes) {
                        item.bytesWritten = transfer.bytes
                    }
                }
                return item
            }
        }
        return queues
    }

    private func checkIdle(_ profile: MountProfile, _ prefs: Preferences) throws {
        let info = cacheStatus(profile, prefs)
        guard info.queued == 0, info.uploading == 0, info.failed == 0 else {
            throw DesktopError.message("「\(profile.name)」有待写回项目，或暂时无法确认写回状态。")
        }
    }

    private func unmount(_ profile: MountProfile, _ prefs: Preferences, discardingWrites: Bool = false) throws {
        if nfsMounted(profile.mountURL) {
            if discardingWrites {
                guard workers[profile.id]?.isRunning == true else {
                    throw DesktopError.message("请先在 Finder 中推出此挂载，再清除缓存。")
                }
            } else {
                try checkIdle(profile, prefs)
            }
            try detachMount(profile, force: false)
        }
        try stopMountWorker(profile, force: false)
    }

    private func forceUnmount(_ profile: MountProfile) throws {
        if nfsMounted(profile.mountURL) { try detachMount(profile, force: true) }
        try stopMountWorker(profile, force: true)
    }

    private func stopMountWorker(_ profile: MountProfile, force: Bool) throws {
        if let process = workers[profile.id], process.isRunning {
            process.terminate()
            if !waitFor(force ? 2 : 5, until: { !process.isRunning }) {
                guard force else { throw DesktopError.message("rclone 正在退出。") }
                try killChild(process, failure: "rclone 进程仍在运行，强制退出失败。")
            }
        }
        workers[profile.id] = nil
        runningCachePolicies[profile.id] = nil
        recent[profile.id] = MountStatus("未挂载")
    }

    private func detachMount(_ profile: MountProfile, force: Bool) throws {
        let path = profile.mountURL.path
        let result = try run("/sbin/umount", force ? ["-f", path] : [path], environment: ["LC_ALL": "C"])
        guard nfsMounted(profile.mountURL) else { return }
        let detail = result.output.split(separator: "\n").first.map { "（\($0)）" } ?? ""
        if force {
            throw DesktopError.message("macOS 未能强制卸载「\(profile.name)」。\(detail)")
        }
        guard result.output.localizedCaseInsensitiveContains("resource busy")
                || result.output.localizedCaseInsensitiveContains("device busy") else {
            throw DesktopError.message("macOS 未能卸载「\(profile.name)」。\(detail)")
        }
        let names = openMountApplications(profile.mountURL)
        let holder = names.isEmpty ? "macOS 报告挂载点仍被占用。" : "「\(names.joined(separator: "、"))」仍在使用此挂载。"
        throw BusyMount(message: "\(holder)请关闭相关应用或文件后重试。")
    }

    private func openMountApplications(_ url: URL) -> [String] {
        guard let result = try? run("/usr/sbin/lsof", ["-nP", "-b", "-w", "-S", "2", "-Fpc", "+f", "--", url.path], timeout: 3) else {
            return []
        }
        let lines = result.output.split(separator: "\n")
        var pid: Int32?
        var names = Set<String>()
        for line in lines {
            if line.first == "p" { pid = Int32(line.dropFirst()) }
            if line.first == "c", let pid {
                let app = executable(of: pid).flatMap { path in
                    URL(fileURLWithPath: path).pathComponents.first { $0.hasSuffix(".app") }
                }
                names.insert(app.map { String($0.dropLast(4)) } ?? String(line.dropFirst()) + " (PID \(pid))")
            }
        }
        return Array(names.sorted().prefix(4))
    }

    private func unmountAll(_ prefs: Preferences) throws {
        let mounted = prefs.profiles.filter { nfsMounted($0.mountURL) }
        for profile in mounted { try checkIdle(profile, prefs) }
        do {
            for profile in mounted { try unmount(profile, prefs) }
        } catch {
            restoreMounts(mounted, prefs)
            throw error
        }
    }

    private func status() -> AgentStatus {
        guard let prefs = try? Preferences.load() else { return AgentStatus(message: "无法读取设置。") }
        let online = healthy((try? ServerConfig(directory: prefs.dataURL))?.baseURL)
        let mode = online ? (server?.isRunning == true ? "后台运行中" : "已连接 · 外部实例") : "离线"
        let mounts = prefs.profiles.map { profile in
            var info = cacheStatus(profile, prefs)
            info.hasCache = try? cacheExists(profile.cacheURL)
            if info.mounted {
                info.cachePolicyApplied = runningCachePolicies[profile.id] == (profile.cachePolicy ?? CachePolicy())
            }
            return (profile.id, info)
        }
        return AgentStatus(mode: mode, message: lastFailure, mounts: Dictionary(uniqueKeysWithValues: mounts),
                           canForceStop: canForceStopServer)
    }
}

private final class Service: NSObject, NSXPCListenerDelegate, DesktopService {
    private let queue = DispatchQueue(label: "local.openlist.mac.agent.work")
    private let supervisor = Supervisor()
    private let timer: DispatchSourceTimer

    override init() {
        timer = DispatchSource.makeTimerSource(queue: queue)
        super.init()
        queue.async { self.supervisor.boot() }
        timer.schedule(deadline: .now() + 1, repeating: 3)
        timer.setEventHandler { [weak self] in self?.supervisor.tick() }
        timer.resume()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == getuid() else { return false }
        connection.exportedInterface = NSXPCInterface(with: DesktopService.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func perform(_ request: Data, reply: @escaping (Data) -> Void) {
        queue.async {
            let result: AgentReply
            if let decoded = try? JSONDecoder().decode(AgentRequest.self, from: request) {
                result = self.supervisor.perform(decoded)
            } else {
                result = AgentReply(status: AgentStatus(), error: "后台请求格式无效。")
            }
            reply((try? JSONEncoder().encode(result)) ?? Data())
        }
    }
}

umask(0o077)
private let service = Service()
let listener = NSXPCListener(machServiceName: Locations.service)
listener.delegate = service
listener.resume()
dispatchMain()
