import CryptoKit
import DesktopCore
import Foundation

struct APIError: LocalizedError {
    let code: Int
    let message: String
    var errorDescription: String? { message.isEmpty ? "OpenList 请求失败（\(code)）。" : message }
}

enum JSONValue: Codable, Equatable {
    case string(String), integer(Int), decimal(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .integer(value) }
        else if let value = try? container.decode(Double.self) { self = .decimal(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([String: JSONValue].self) { self = .object(value) }
        else { self = .array(try container.decode([JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .decimal(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    var string: String {
        switch self {
        case .string(let value): return value
        case .integer(let value): return String(value)
        case .decimal(let value): return String(value)
        case .bool(let value): return String(value)
        default: return ""
        }
    }

    var int: Int? { if case .integer(let value) = self { return value }; return nil }
    var flag: Bool { if case .bool(let value) = self { return value }; return false }
}

struct CloudItem: Decodable, Identifiable {
    var id: String { name }
    var name: String
    var size: Int64
    var isDir: Bool
    var modified: String?
    var sign: String?
    var rawUrl: String?
}

struct Account: Decodable {
    var username: String
    var basePath: String
    var role: Int
    var permission: Int

    var admin: Bool { role == 2 }
    var davRead: Bool { permission & (1 << 8) != 0 }
    var davWrite: Bool { permission & (1 << 9) != 0 && permission & (1 << 3) != 0 }
}

struct Storage: Identifiable {
    let record: [String: JSONValue]
    var id: Int { record["id"]?.int ?? 0 }
    var path: String { record["mount_path"]?.string ?? "" }
    var driver: String { record["driver"]?.string ?? "" }
    var status: String { record["status"]?.string ?? "" }
    var disabled: Bool { record["disabled"]?.flag ?? false }
}

struct DriverField: Decodable, Identifiable {
    var id: String { name }
    let name: String
    let type: String
    let required: Bool?
    let defaultValue: String?
    let options: String?
    let help: String?

    enum CodingKeys: String, CodingKey {
        case name, type, required, options, help
        case defaultValue = "default"
    }

    var choices: [String] { options?.split(separator: ",").map(String.init) ?? [] }
    var secret: Bool { ["pass", "token", "secret", "cookie", "credential"].contains(where: name.lowercased().contains) }
    var initial: JSONValue {
        switch type {
        case "bool": return .bool(defaultValue == "true")
        case "number": return .integer(Int(defaultValue ?? "") ?? 0)
        default: return .string(defaultValue ?? "")
        }
    }
}

struct DriverInfo: Decodable {
    let common: [DriverField]
    let additional: [DriverField]?
}

struct RemoteFileTask: Decodable {
    let id: String
    let state: Int
    let progress: Double?
    let error: String?
}

struct OpenListAPI {
    let base: URL
    var token = ""
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 60 * 60 * 6
        config.httpCookieStorage = nil
        return URLSession(configuration: config)
    }()

    private struct Envelope<T: Decodable>: Decodable {
        let code: Int
        let message: String?
        let data: T?
    }

    private struct Page<T: Decodable>: Decodable {
        let content: [T]?
        let total: Int?
    }

    private struct Login: Decodable { var token: String }

    private func decode<T: Decodable>(_ payload: Data, _ response: URLResponse, _: T.Type) throws -> T? {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let result = try? decoder.decode(Envelope<T>.self, from: payload) else {
            if let generic = try? decoder.decode(Envelope<JSONValue>.self, from: payload), generic.code != 200 {
                throw APIError(code: generic.code, message: generic.message ?? "")
            }
            throw APIError(code: status, message: "无法解读 OpenList 的响应。")
        }
        guard status == 200, result.code == 200 else {
            throw APIError(code: result.code, message: result.message ?? "")
        }
        return result.data
    }

    private func endpoint(_ path: String, query: [URLQueryItem] = []) -> URL {
        let url = base.appendingPathComponent("api").appendingPathComponent(path)
        guard !query.isEmpty, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        components.queryItems = query
        return components.url ?? url
    }

    private func request(_ path: String, method: String, query: [URLQueryItem] = []) -> URLRequest {
        var request = URLRequest(url: endpoint(path, query: query))
        request.httpMethod = method
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "Authorization") }
        return request
    }

    func call<T: Decodable>(_ path: String, as type: T.Type, method: String = "GET",
                            body: [String: JSONValue]? = nil, query: [URLQueryItem] = []) async throws -> T? {
        var request = request(path, method: method, query: query)
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await Self.session.data(for: request)
        return try decode(data, response, type)
    }

    func value<T: Decodable>(_ path: String, as type: T.Type, body: [String: JSONValue]? = nil,
                             query: [URLQueryItem] = []) async throws -> T {
        guard let data = try await call(path, as: type, method: body == nil ? "GET" : "POST", body: body, query: query) else {
            throw APIError(code: 200, message: "OpenList 响应缺少数据。")
        }
        return data
    }

    func mutate(_ path: String, _ body: [String: JSONValue] = [:], query: [URLQueryItem] = []) async throws {
        _ = try await call(path, as: JSONValue.self, method: "POST", body: body, query: query)
    }

    func relocate(_ operation: FileOperation, name: String, from source: String, to destination: String) async throws -> [RemoteFileTask] {
        struct Receipt: Decodable { let tasks: [RemoteFileTask]? }
        return try await call("fs/\(operation == .move ? "move" : "copy")", as: Receipt.self, method: "POST", body: [
            "src_dir": .string(source), "dst_dir": .string(destination), "names": .array([.string(name)]),
            "overwrite": .bool(false), "skip_existing": .bool(false)
        ])?.tasks ?? []
    }

    func fileTaskInfo(_ id: String, operation: FileOperation) async throws -> RemoteFileTask? {
        try await call("task/\(operation == .move ? "move" : "copy")/info", as: RemoteFileTask.self,
                       method: "POST", query: [URLQueryItem(name: "tid", value: id)])
    }

    func ping() async -> Bool {
        var request = URLRequest(url: base.appendingPathComponent("ping"))
        request.timeoutInterval = 1.5
        guard let (data, response) = try? await Self.session.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200 && data == Data("pong".utf8)
    }

    static func hashPassword(_ password: String) -> String {
        SHA256.hash(data: Data((password + "-https://github.com/alist-org/alist").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    func login(username: String, passwordHash: String, otp: String = "") async throws -> String {
        return try await value("auth/login/hash", as: Login.self, body: [
            "username": .string(username), "password": .string(passwordHash), "otp_code": .string(otp)
        ]).token
    }

    func list(_ path: String, force: Bool) async throws -> [CloudItem] {
        var items: [CloudItem] = []
        var page = 1
        while true {
            let result = try await value("fs/list", as: Page<CloudItem>.self, body: [
                "path": .string(path), "page": .integer(page), "per_page": .integer(200),
                "refresh": .bool(force && page == 1)
            ])
            let content = result.content ?? []
            items.append(contentsOf: content)
            if content.isEmpty || items.count >= (result.total ?? items.count) { return items }
            page += 1
        }
    }

    func storages() async throws -> [Storage] {
        var items: [Storage] = []
        var page = 1
        while true {
            let result = try await value("admin/storage/list", as: Page<[String: JSONValue]>.self, query: [
                .init(name: "page", value: String(page)), .init(name: "per_page", value: "200")
            ])
            let content = result.content ?? []
            items.append(contentsOf: content.map(Storage.init(record:)))
            if content.isEmpty || items.count >= (result.total ?? items.count) { return items }
            page += 1
        }
    }

    func item(_ path: String) async throws -> CloudItem {
        try await value("fs/get", as: CloudItem.self, body: ["path": .string(path)])
    }

    func account(named name: String) async throws -> Account {
        var page = 1
        while true {
            let result = try await value("admin/user/list", as: Page<Account>.self, query: [
                .init(name: "page", value: String(page)), .init(name: "per_page", value: "200")
            ])
            let accounts = result.content ?? []
            if let match = accounts.first(where: { $0.username == name }) { return match }
            if accounts.isEmpty || page * 200 >= (result.total ?? 0) {
                throw DesktopError.message("未找到此 WebDAV 账号。")
            }
            page += 1
        }
    }

    func upload(_ source: URL, into directory: String, progress: UploadProgress) async throws {
        let path = try CloudPath.child(source.lastPathComponent, of: directory)
        var request = request("fs/put", method: "PUT")
        request.setValue(CloudPath.encoded(path), forHTTPHeaderField: "File-Path")
        request.setValue("false", forHTTPHeaderField: "Overwrite")
        request.setValue("false", forHTTPHeaderField: "As-Task")
        let result = try await Self.session.upload(for: request, fromFile: source, delegate: progress)
        _ = try decode(result.0, result.1, JSONValue.self)
    }

    func download(_ path: String, to destination: URL, progress: UploadProgress) async throws {
        let item = try await item(path)
        let proxy = try CloudPath.url(base.appendingPathComponent("p"), path)
        guard var components = URLComponents(url: proxy, resolvingAgainstBaseURL: false) else {
            throw DesktopError.message("无法生成下载地址。")
        }
        if let sign = item.sign, !sign.isEmpty { components.queryItems = [.init(name: "sign", value: sign)] }
        guard let url = components.url else { throw DesktopError.message("无法生成下载地址。") }
        var request = URLRequest(url: url)
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "Authorization") }
        let (temp, response): (URL, URLResponse)
        do { (temp, response) = try await Self.session.download(for: request, delegate: progress) }
        catch where progress.exceededLimit { throw PreviewLimitExceeded() }
        defer { try? FileManager.default.removeItem(at: temp) }
        try Task.checkCancellation()
        if let limit = progress.limit {
            let size = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= limit else { throw PreviewLimitExceeded() }
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw DesktopError.message("OpenList 下载失败（\((response as? HTTPURLResponse)?.statusCode ?? 0)）。")
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: destination)
        }
    }
}

struct PreviewLimitExceeded: LocalizedError {
    var errorDescription: String? { "文件超过快速查看的缓存上限。" }
}

final class UploadProgress: NSObject, URLSessionTaskDelegate, URLSessionDownloadDelegate {
    let limit: Int64?
    private let lock = NSLock()
    private var overLimit = false
    var exceededLimit: Bool { lock.withLock { overLimit } }
    private let update: (Int64, Int64?) -> Void
    init(limit: Int64? = nil, _ update: @escaping (Int64, Int64?) -> Void) {
        self.limit = limit
        self.update = update
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        update(totalBytesSent, totalBytesExpectedToSend > 0 ? totalBytesExpectedToSend : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if let limit, totalBytesWritten > limit || totalBytesExpectedToWrite > limit {
            lock.withLock { overLimit = true }
            update(totalBytesWritten, totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil)
            downloadTask.cancel()
            return
        }
        update(totalBytesWritten, totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
