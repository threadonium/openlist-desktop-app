import Darwin
import Foundation

public enum LocalCache {
    private static let files = FileManager.default

    public static func directories(in root: URL) throws -> [URL] {
        guard try info(root) != nil else { return [] }
        try Locations.makePrivate(root)
        return try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    }

    public static func diskBytes(at root: URL) throws -> Int64 {
        guard let rootInfo = try info(root) else { return 0 }
        return try walk(root, device: rootInfo.st_dev) { _, _, entry in
            Int64(entry.st_blocks) * 512
        }
    }

    public static func clearPreview(in root: URL, temporary: URL, keeping protected: Set<URL>) throws {
        for folder in try previewFolders(in: root, temporary: temporary) where !protected.contains(folder) {
            try Locations.makePrivate(folder)
            _ = try diskBytes(at: folder)
            try files.removeItem(at: folder)
        }
    }

    public static func previewFolders(in root: URL, temporary: URL) throws -> [URL] {
        let prefix = "openlist-preview-"
        let current = try directories(in: root).filter { UUID(uuidString: $0.lastPathComponent) != nil }
        let legacy = try files.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil).filter {
            let name = $0.lastPathComponent
            return name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
        }
        return try (current + legacy).filter {
            guard let entry = try info($0) else { return false }
            return entry.st_mode & S_IFMT == S_IFDIR && entry.st_uid == getuid()
        }.map { $0.resolvingSymlinksInPath() }
    }

    // rclone stores data and JSON metadata in parallel trees. Unpaired data may be a lost write.
    public static func requireCleanMount(at root: URL) throws {
        guard try info(root) != nil else { return }
        let error = DesktopError.message("缓存中有未上传的文件，或无法核实写回状态。请重新挂载并确认写回完成后再清理。")
        let data = root.appendingPathComponent("vfs", isDirectory: true)
        let metadata = root.appendingPathComponent("vfsMeta", isDirectory: true)
        for url in try directories(in: root) where !["vfs", "vfsMeta"].contains(url.lastPathComponent) {
            guard let entry = try info(url), entry.st_mode & S_IFMT == S_IFREG, try isFinderMetadata(url) else {
                throw error
            }
        }
        for (folder, checksMetadata) in [(metadata, true), (data, false)] {
            guard let folderInfo = try info(folder) else { continue }
            guard folderInfo.st_mode & S_IFMT == S_IFDIR else { throw error }
            _ = try walk(folder, device: folderInfo.st_dev) { url, relative, entry in
                if entry.st_mode & S_IFMT == S_IFDIR { return 0 }
                guard entry.st_mode & S_IFMT == S_IFREG else { throw error }
                if checksMetadata {
                    if try isFinderMetadata(url) { return 0 }
                    let object = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
                    guard object?["Dirty"] as? Bool == false else { throw error }
                } else {
                    let counterpart = metadata.appendingPathComponent(relative)
                    if let other = try info(counterpart), other.st_mode & S_IFMT == S_IFREG,
                       try !isFinderMetadata(counterpart) { return 0 }
                    guard try isFinderMetadata(url) else { throw error }
                }
                return 0
            }
        }
    }

    private static func isFinderMetadata(_ url: URL) throws -> Bool {
        guard url.lastPathComponent == ".DS_Store" else { return false }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: 8) == Data([0, 0, 0, 1, 0x42, 0x75, 0x64, 0x31])
    }

    private static func info(_ url: URL) throws -> stat? {
        var entry = stat()
        if lstat(url.path, &entry) == 0 { return entry }
        if errno == ENOENT { return nil }
        throw DesktopError.message("无法检查本机缓存：\(url.path)")
    }

    private static func walk(_ url: URL, device: dev_t, relative: String = "",
                             _ visit: (URL, String, stat) throws -> Int64) throws -> Int64 {
        guard let entry = try info(url) else { return 0 }
        guard entry.st_dev == device else { throw DesktopError.message("缓存目录中有其他卷的挂载点。") }
        let size = try visit(url, relative, entry)
        guard entry.st_mode & S_IFMT == S_IFDIR else { return size }
        return try files.contentsOfDirectory(at: url, includingPropertiesForKeys: nil).reduce(size) {
            let child = relative.isEmpty ? $1.lastPathComponent : relative + "/" + $1.lastPathComponent
            return try $0 + walk($1, device: device, relative: child, visit)
        }
    }
}
