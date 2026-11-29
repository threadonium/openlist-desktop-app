import Darwin
import Foundation

public struct CachePolicy: Codable, Equatable {
    public var maxMiB: Int?
    public var retentionHours: Int

    public init(maxMiB: Int? = nil, retentionHours: Int = 24) {
        self.maxMiB = maxMiB
        self.retentionHours = retentionHours
    }

    public var maxBytes: Int64? { maxMiB.map { Int64(clamping: $0).multipliedReportingOverflow(by: 1_048_576) }
        .flatMap { $0.overflow ? nil : $0.partialValue } }

    public func validate() throws {
        guard (1...8760).contains(retentionHours), maxMiB.map({ (1...100_000_000).contains($0) }) ?? true else {
            throw DesktopError.message("请输入有效的缓存上限与保留时间。")
        }
    }

    public var rcloneArguments: [String] {
        var arguments = ["--vfs-cache-max-age", "\(retentionHours)h"]
        if let maxMiB { arguments += ["--vfs-cache-max-size", "\(maxMiB)Mi"] }
        return arguments
    }
}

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

    private struct Entry {
        let url: URL
        let metadata: URL?
        let lastAccess: Date
        let bytes: Int64
    }

    public static func trimPreviews(in root: URL, temporary: URL, keeping protected: Set<URL>,
                                    policy: CachePolicy, now: Date = Date()) throws {
        var total: Int64 = 0
        var candidates: [Entry] = []
        for url in try previewFolders(in: root, temporary: temporary) {
            let size = try diskBytes(at: url)
            total += size
            guard !protected.contains(url), let attributes = try info(url) else { continue }
            // Each preview gets a fresh directory. Measuring it must not extend its retention.
            let timestamp = attributes.st_mtimespec.tv_sec
            candidates.append(Entry(url: url, metadata: nil, lastAccess: Date(timeIntervalSince1970: Double(timestamp)), bytes: size))
        }
        try trim(candidates, total: total, policy: policy, now: now)
    }

    // Call only while the mount is detached and no process is using this cache.
    public static func trimDetachedMount(at root: URL, policy: CachePolicy, now: Date = Date()) throws {
        guard let rootInfo = try info(root) else { return }
        try Locations.makePrivate(root)
        let data = root.appendingPathComponent("vfs", isDirectory: true)
        let meta = root.appendingPathComponent("vfsMeta", isDirectory: true)
        guard let dataInfo = try info(data), dataInfo.st_mode & S_IFMT == S_IFDIR,
              let metaInfo = try info(meta), metaInfo.st_mode & S_IFMT == S_IFDIR else { return }
        var candidates: [Entry] = []
        let plainDate = ISO8601DateFormatter()
        let fractionalDate = ISO8601DateFormatter()
        fractionalDate.formatOptions.insert(.withFractionalSeconds)
        _ = try walk(data, device: rootInfo.st_dev) { url, relative, entry in
            guard entry.st_mode & S_IFMT == S_IFREG else { return 0 }
            // Check each ancestor before inspecting the paired metadata file.
            var metadata = meta
            let parts = relative.split(separator: "/")
            for component in parts.dropLast() {
                metadata.appendPathComponent(String(component), isDirectory: true)
                guard let entry = try info(metadata), entry.st_mode & S_IFMT == S_IFDIR,
                      entry.st_dev == rootInfo.st_dev else { return 0 }
            }
            guard let name = parts.last else { return 0 }
            metadata.appendPathComponent(String(name))
            guard let metadataInfo = try info(metadata), metadataInfo.st_mode & S_IFMT == S_IFREG,
                  metadataInfo.st_dev == rootInfo.st_dev, metadataInfo.st_size <= 1_048_576,
                  let data = try? Data(contentsOf: metadata),
                  let snapshot = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  snapshot["Dirty"] as? Bool == false, let atime = snapshot["ATime"] as? String,
                  let access = fractionalDate.date(from: atime) ?? plainDate.date(from: atime) else { return 0 }
            candidates.append(Entry(url: url, metadata: metadata, lastAccess: access,
                                    bytes: Int64(entry.st_blocks + metadataInfo.st_blocks) * 512))
            return 0
        }
        try trim(candidates, total: diskBytes(at: root), policy: policy, now: now)
    }

    private static func trim(_ candidates: [Entry], total: Int64, policy: CachePolicy, now: Date) throws {
        try policy.validate()
        let cutoff = now.addingTimeInterval(-Double(policy.retentionHours) * 3600)
        var used = total
        for entry in candidates.sorted(by: { $0.lastAccess < $1.lastAccess }) {
            guard entry.lastAccess <= cutoff || policy.maxBytes.map({ used > $0 }) == true else { break }
            try files.removeItem(at: entry.url)
            if let metadata = entry.metadata { try files.removeItem(at: metadata) }
            used -= entry.bytes
        }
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
