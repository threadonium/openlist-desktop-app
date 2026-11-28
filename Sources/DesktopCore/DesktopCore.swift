import Darwin
import Foundation
import Security

public enum DesktopError: LocalizedError {
    case message(String)
    public var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

public enum Locations {
    public static let service = "local.openlist.mac.background.mounts"
    private static let versionedAgentPrefix = "local.openlist.mac.background.build-"
    public static let agentLabel = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        .map { versionedAgentPrefix + $0 } ?? service
    public static let plist = agentLabel + ".plist"
    public static let previousAgentLabels: [String] = {
        let bundledAgents = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents")
        let files = (try? FileManager.default.contentsOfDirectory(at: bundledAgents, includingPropertiesForKeys: nil)) ?? []
        let versioned = files.filter { $0.pathExtension == "plist" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .filter { $0.hasPrefix(versionedAgentPrefix) && $0 != agentLabel }
        return ["local.openlist.mac.background", "local.openlist.mac.background.v2", service] + versioned.sorted()
    }()

    public static func machService(forAgent label: String) -> String {
        label.hasPrefix(versionedAgentPrefix) ? service : label
    }
    public static let userHome = FileManager.default.homeDirectoryForCurrentUser
    public static let home = ProcessInfo.processInfo.environment["OPENLIST_MAC_HOME"].map {
        URL(fileURLWithPath: $0, isDirectory: true)
    } ?? userHome.appendingPathComponent("Library/Application Support/OpenList Mac", isDirectory: true)
    public static let settings = home.appendingPathComponent("settings.json")
    public static let logs = home.appendingPathComponent("Logs", isDirectory: true)
    public static let mounts = home.appendingPathComponent("Mounts", isDirectory: true)
    public static let cache = home.appendingPathComponent("Upload Cache", isDirectory: true)
    public static let sockets = URL(fileURLWithPath: "/tmp/openlist-mac-\(getuid())", isDirectory: true)

    public static func makePrivate(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let attrs = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let permissions = (attrs[.posixPermissions] as? NSNumber)?.intValue,
              permissions & 0o077 == 0 else {
            throw DesktopError.message("应用目录不可安全使用：\(directory.path)")
        }
    }

    public static func executable(_ name: String, choice: String = "") -> String {
        if !choice.isEmpty { return choice }
        let folders = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return folders.map { $0 + "/" + name }.first(where: FileManager.default.isExecutableFile(atPath:)) ?? ""
    }
}

public struct Preferences: Codable, Equatable {
    public var openlist = ""
    public var rclone = ""
    public var dataDirectory = ""
    public var startOnOpen = false
    public var startOnLogin = false
    public var overviewFirst = false
    public var managed = false
    public var profiles: [MountProfile] = []

    public init() {}

    public var openlistPath: String { Locations.executable("openlist", choice: openlist) }
    public var rclonePath: String { Locations.executable("rclone", choice: rclone) }
    public var dataURL: URL {
        if !dataDirectory.isEmpty { return URL(fileURLWithPath: dataDirectory, isDirectory: true) }
        let candidates = [Locations.userHome.appendingPathComponent(".openlist"), Locations.home.appendingPathComponent("OpenList")]
        return candidates.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("config.json").path) }
            ?? candidates[1]
    }

    public static func load() throws -> Preferences {
        guard FileManager.default.fileExists(atPath: Locations.settings.path) else { return Preferences() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: Locations.settings))
    }

    public func save() throws {
        try Locations.makePrivate(Locations.home)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: Locations.settings, options: .atomic)
    }
}

public struct MountProfile: Codable, Identifiable, Equatable {
    public var id = UUID()
    public var name: String
    public var remotePath: String
    public var readOnly: Bool
    public var automatic: Bool
    public var username: String

    public init(name: String, remotePath: String, readOnly: Bool = false, automatic: Bool, username: String) {
        self.name = name
        self.remotePath = remotePath
        self.readOnly = readOnly
        self.automatic = automatic
        self.username = username
    }

    public var mountURL: URL {
        let folder = (try? CloudPath.parts(remotePath).last) ?? "OpenList"
        return Locations.mounts.appendingPathComponent(id.uuidString, isDirectory: true)
            .appendingPathComponent(folder, isDirectory: true)
    }
    public var cacheURL: URL { Locations.cache.appendingPathComponent(id.uuidString, isDirectory: true) }
    public var socketURL: URL { Locations.sockets.appendingPathComponent(id.uuidString + ".sock") }
}

public enum CloudPath {
    public static func parts(_ path: String) throws -> [String] {
        guard path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else {
            throw DesktopError.message("请输入有效的 OpenList 绝对路径。")
        }
        let components = path.split(separator: "/").map(String.init)
        guard !components.contains("."), !components.contains("..") else {
            throw DesktopError.message("路径不能包含 . 或 ..。")
        }
        return components
    }

    public static func child(_ name: String, of directory: String) throws -> String {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), name != ".", name != ".." else {
            throw DesktopError.message("请输入有效的文件名。")
        }
        return "/" + (try parts(directory) + [name]).joined(separator: "/")
    }

    public static func url(_ base: URL, _ path: String) throws -> URL {
        try parts(path).reduce(base) { $0.appendingPathComponent($1) }
    }

    public static func encoded(_ path: String) -> String {
        path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(.init(charactersIn: "%;"))) ?? path
    }
}

public struct ServerFields: Codable, Equatable {
    public var address: String
    public var httpPort: Int
    public var httpsPort: Int
    public var logsEnabled: Bool

    public init(address: String = "127.0.0.1", httpPort: Int = 5244, httpsPort: Int = -1, logsEnabled: Bool = true) {
        self.address = address
        self.httpPort = httpPort
        self.httpsPort = httpsPort
        self.logsEnabled = logsEnabled
    }

    public func validate() throws {
        for port in [httpPort, httpsPort] where port != -1 && !(1...65535).contains(port) {
            throw DesktopError.message("端口应在 1–65535 之间，或填 -1 停用。")
        }
        guard httpPort != httpsPort, [httpPort, httpsPort].contains(where: { $0 != -1 }),
              !address.isEmpty, !address.contains(where: \.isWhitespace), !address.contains("/") else {
            throw DesktopError.message("请填写监听地址，并启用至少一个独立端口。")
        }
    }
}

public struct ServerConfig {
    public let url: URL
    public var fields: ServerFields
    private var content: [String: Any]

    public init(directory: URL) throws {
        url = directory.appendingPathComponent("config.json")
        if FileManager.default.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw DesktopError.message("OpenList 配置格式无效。")
            }
            content = object
        } else {
            content = [:]
        }
        let scheme = content["scheme"] as? [String: Any] ?? [:]
        let log = content["log"] as? [String: Any] ?? [:]
        fields = ServerFields(address: scheme["address"] as? String ?? "127.0.0.1",
                              httpPort: scheme["http_port"] as? Int ?? 5244,
                              httpsPort: scheme["https_port"] as? Int ?? -1,
                              logsEnabled: log["enable"] as? Bool ?? true)
    }

    public var baseURL: URL? {
        let scheme = content["scheme"] as? [String: Any] ?? [:]
        let usesTLS = fields.httpPort == -1 || (fields.httpsPort != -1 && scheme["force_https"] as? Bool == true)
        var components = URLComponents()
        components.scheme = usesTLS ? "https" : "http"
        let address = fields.address
        components.host = address.contains(":")
            ? (address == "::" ? "[::1]" : "[\(address)]")
            : (address.isEmpty || address == "0.0.0.0" ? "127.0.0.1" : address)
        components.port = usesTLS ? fields.httpsPort : fields.httpPort
        if let site = content["site_url"] as? String, let url = URL(string: site), url.path != "/" {
            components.path = url.path
        }
        guard let port = components.port, (1...65535).contains(port) else { return nil }
        return components.url
    }

    public func data() throws -> Data {
        try fields.validate()
        var object = content
        var service = object["scheme"] as? [String: Any] ?? [:]
        var log = object["log"] as? [String: Any] ?? [:]
        service["address"] = fields.address
        service["http_port"] = fields.httpPort
        service["https_port"] = fields.httpsPort
        log["enable"] = fields.logsEnabled
        object["scheme"] = service
        object["log"] = log
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }
}

public enum Secrets {
    private static let service = "local.openlist.mac.mounts"

    public static func disableSystemPrompts() {
        SecKeychainSetUserInteractionAllowed(false)
    }

    public static func save(_ value: String, key: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: key]
        let data = Data(value.utf8)
        var result = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if result == errSecItemNotFound {
            result = SecItemAdd(query.merging([kSecValueData as String: data]) { _, value in value } as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw DesktopError.message("钥匙串保存失败（\(result)）。") }
    }

    public static func read(_ key: String, previous: Bool = false) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: previous ? "local.openlist.mac" : service,
                                    kSecAttrAccount as String: key, kSecReturnData as String: true]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    public static func remove(_ key: String) -> Bool {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: key]
        let result = SecItemDelete(query as CFDictionary)
        return result == errSecSuccess || result == errSecItemNotFound
    }
}

public struct AgentRequest: Codable {
    public enum Action: String, Codable {
        case status, opened, start, stop, restart, takeOver, saveConfig, savePreferences
        case mount, unmount, saveMount, removeMount
    }
    public var action: Action
    public var profile: MountProfile?
    public var password: String?
    public var fields: ServerFields?
    public var preferences: Preferences?
    public init(_ action: Action, profile: MountProfile? = nil, password: String? = nil,
                fields: ServerFields? = nil, preferences: Preferences? = nil) {
        self.action = action
        self.profile = profile
        self.password = password
        self.fields = fields
        self.preferences = preferences
    }
}

public struct MountStatus: Codable, Equatable {
    public var state: String
    public var mounted: Bool
    public var queued: Int?
    public var uploading: Int?
    public var failed: Int?
    public init(_ state: String, mounted: Bool = false, queued: Int? = nil, uploading: Int? = nil, failed: Int? = nil) {
        self.state = state
        self.mounted = mounted
        self.queued = queued
        self.uploading = uploading
        self.failed = failed
    }
}

public struct AgentStatus: Codable, Equatable {
    public var mode: String
    public var message: String?
    public var mounts: [UUID: MountStatus]
    public init(mode: String = "离线", message: String? = nil, mounts: [UUID: MountStatus] = [:]) {
        self.mode = mode
        self.message = message
        self.mounts = mounts
    }
}

public struct AgentReply: Codable {
    public var status: AgentStatus
    public var error: String?
    public init(status: AgentStatus, error: String? = nil) {
        self.status = status
        self.error = error
    }
}

@objc public protocol DesktopService {
    func perform(_ request: Data, reply: @escaping (Data) -> Void)
}
