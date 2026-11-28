import Darwin
import Foundation

public struct MountCredential: Codable, Equatable {
    public let username: String
    public let password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

public struct LocalCredentials {
    public enum Entry {
        case login
        case mount(UUID)

        fileprivate var filename: String {
            switch self {
            case .login: return "login.json"
            case .mount(let id): return "mount-\(id.uuidString).json"
            }
        }
    }

    private let home: URL

    public init(home: URL = Locations.home) {
        self.home = home
    }

    public func load<Value: Decodable>(_ type: Value.Type, for entry: Entry) throws -> Value? {
        guard let directory = try openDirectory() else { return nil }
        defer { close(directory) }
        guard let data = try read(entry, in: directory) else { return nil }
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw DesktopError.message("本地凭据格式损坏，请重新保存。") }
    }

    public func save<Value: Encodable>(_ value: Value, for entry: Entry) throws {
        try write(try JSONEncoder().encode(value), for: entry)
    }

    public func remove(_ entry: Entry) throws {
        try write(nil, for: entry)
    }

    public func updateMount(_ credential: MountCredential?, id: UUID, commit: () throws -> Void) throws {
        let entry = Entry.mount(id)
        let replacement = try credential.map { try JSONEncoder().encode($0) }
        guard let directory = try openDirectory(create: replacement != nil) else {
            try commit()
            return
        }
        defer { close(directory) }
        let previous = try read(entry, in: directory)
        try replace(entry, with: replacement, in: directory)
        do {
            try commit()
        } catch let commitError {
            do { try replace(entry, with: previous, in: directory) }
            catch { throw DesktopError.message("挂载配置保存失败，且无法恢复原凭据。请检查本地凭据目录。") }
            throw commitError
        }
    }

    private func openDirectory(create: Bool = false) throws -> Int32? {
        if create { try Locations.makePrivate(home) }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parent = open(home.path, flags)
        guard parent >= 0 else {
            if !create, errno == ENOENT { return nil }
            throw DesktopError.message("无法打开应用数据目录。")
        }
        defer { close(parent) }
        if create, mkdirat(parent, "Credentials", 0o700) != 0, errno != EEXIST {
            throw DesktopError.message("无法创建本地凭据目录。")
        }
        let directory = openat(parent, "Credentials", flags)
        guard directory >= 0 else {
            if !create, errno == ENOENT { return nil }
            throw DesktopError.message("无法打开本地凭据目录。")
        }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700 else {
            close(directory)
            throw DesktopError.message("本地凭据目录需由当前用户拥有，权限为 0700。")
        }
        return directory
    }

    private func validateFile(_ info: stat) throws {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o600 else {
            throw DesktopError.message("本地凭据需为当前用户拥有的普通文件，权限为 0600。")
        }
    }

    private func read(_ entry: Entry, in directory: Int32) throws -> Data? {
        let fd = openat(directory, entry.filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw DesktopError.message("无法读取本地凭据文件。")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw DesktopError.message("无法检查本地凭据文件。") }
        try validateFile(info)
        return try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
    }

    private func write(_ data: Data?, for entry: Entry) throws {
        guard let directory = try openDirectory(create: data != nil) else { return }
        defer { close(directory) }
        try replace(entry, with: data, in: directory)
    }

    private func replace(_ entry: Entry, with data: Data?, in directory: Int32) throws {
        var info = stat()
        let exists = fstatat(directory, entry.filename, &info, AT_SYMLINK_NOFOLLOW) == 0
        if exists {
            try validateFile(info)
        } else if errno != ENOENT {
            throw DesktopError.message("无法检查本地凭据文件。")
        }
        guard let data else {
            if exists, unlinkat(directory, entry.filename, 0) != 0, errno != ENOENT {
                throw DesktopError.message("无法删除本地凭据。")
            }
            return
        }

        let temporary = "." + UUID().uuidString
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DesktopError.message("无法创建本地凭据文件。") }
        defer {
            close(fd)
            unlinkat(directory, temporary, 0)
        }
        guard fchmod(fd, 0o600) == 0 else { throw DesktopError.message("无法设置本地凭据文件权限。") }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try output.write(contentsOf: data)
        try output.synchronize()
        guard renameat(directory, temporary, directory, entry.filename) == 0 else {
            throw DesktopError.message("无法保存本地凭据。")
        }
    }
}
