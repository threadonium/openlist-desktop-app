import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}

func expectError(_ action: () throws -> Void, _ message: String) {
    do {
        try action()
        expect(false, message)
    } catch {}
}

let rootProfile = MountProfile(name: "网盘", remotePath: "/百度网盘", automatic: false, username: "user")
expect(!rootProfile.readOnly, "A new root mount must default to read-write.")
let readOnlyProfile = MountProfile(name: "只读", remotePath: "/百度网盘", readOnly: true, automatic: false, username: "user")
let restored = try JSONDecoder().decode(MountProfile.self, from: JSONEncoder().encode(readOnlyProfile))
expect(restored.readOnly, "An explicitly read-only profile must stay read-only after decoding.")
let rootParts = try CloudPath.parts("/")
expect(rootParts.isEmpty, "The OpenList root is a valid path.")
let rootChild = try CloudPath.child("文件.pdf", of: "/百度网盘")
expect(rootChild == "/百度网盘/文件.pdf", "A file can be addressed directly under a storage root.")
let libraryParts = try CloudPath.parts("/百度网盘/Example Library/文件.pdf")
expect(libraryParts == ["百度网盘", "Example Library", "文件.pdf"], "Folder names must not restrict path access.")
expectError({ _ = try CloudPath.parts("/百度网盘/测试/../文件.pdf") }, "Traversal must fail validation.")
expectError({ _ = try CloudPath.child("../文件", of: "/百度网盘/测试") }, "Traversal in a name must fail.")
let parent = try CloudPath.parent("/网盘/文件夹/")
let descendant = try CloudPath.isWithin("/网盘/文件夹/子目录", directory: "/网盘/文件夹")
let samePrefix = try CloudPath.isWithin("/网盘/文件夹补充", directory: "/网盘/文件夹")
expect(parent == "/网盘" && descendant && !samePrefix, "Destination checking must compare complete path components.")

let base = URL(string: "http://127.0.0.1:5244/my-server/dav")!
let url = try CloudPath.url(base, "/百度网盘/示例文件夹（测试）/a#b%20.txt")
expect(url.path(percentEncoded: false) == "/my-server/dav/百度网盘/示例文件夹（测试）/a#b%20.txt",
       "The escaped URL must retain the complete directory and filename.")
expect(url.fragment == nil && url.absoluteString.contains("%23"), "A hash is part of the filename.")
expect(url.absoluteString.contains("%2520"), "Literal escape sequences must be encoded again.")

let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try Locations.makePrivate(directory)
defer { try? FileManager.default.removeItem(at: directory) }

let previews = directory.appendingPathComponent("previews", isDirectory: true)
let temporary = directory.appendingPathComponent("temporary", isDirectory: true)
let activePreview = previews.appendingPathComponent(UUID().uuidString, isDirectory: true)
let oldPreview = temporary.appendingPathComponent("openlist-preview-\(UUID().uuidString)", isDirectory: true)
let unrelated = temporary.appendingPathComponent("openlist-preview-backup", isDirectory: true)
let symlink = temporary.appendingPathComponent("openlist-preview-\(UUID().uuidString)")
for folder in [previews, temporary, activePreview, oldPreview, unrelated] { try Locations.makePrivate(folder) }
try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: unrelated)
let sparse = oldPreview.appendingPathComponent("sparse.bin")
try Data([1]).write(to: sparse)
let sparseWriter = try FileHandle(forWritingTo: sparse)
try sparseWriter.truncate(atOffset: 64 * 1024 * 1024)
try sparseWriter.close()
let previewSize = try LocalCache.diskBytes(at: oldPreview)
expect(previewSize > 0 && previewSize < 1024 * 1024, "Count allocated blocks when a cache file is sparse.")
try LocalCache.clearPreview(in: previews, temporary: temporary, keeping: [activePreview.resolvingSymlinksInPath()])
let remainingPreviews = try LocalCache.previewFolders(in: previews, temporary: temporary)
expect(remainingPreviews == [activePreview.resolvingSymlinksInPath()], "Clear legacy previews while retaining an active preview.")
expect(FileManager.default.fileExists(atPath: unrelated.path) && FileManager.default.fileExists(atPath: symlink.path),
       "Unrelated directories and symbolic links must be ignored.")

let mountCache = directory.appendingPathComponent("mount-cache", isDirectory: true)
let mountData = mountCache.appendingPathComponent("vfs/openlist", isDirectory: true)
let mountMeta = mountCache.appendingPathComponent("vfsMeta/openlist", isDirectory: true)
try Locations.makePrivate(mountCache)
try Locations.makePrivate(mountData)
try Locations.makePrivate(mountMeta)
let cachedFile = mountData.appendingPathComponent("文件.zip")
let metadataFile = mountMeta.appendingPathComponent("文件.zip")
try Data([1]).write(to: cachedFile)
expectError({ try LocalCache.requireCleanMount(at: mountCache) }, "Reject cached data missing its writeback metadata.")
try Data("{\"Dirty\":true}".utf8).write(to: metadataFile)
expectError({ try LocalCache.requireCleanMount(at: mountCache) }, "Preserve dirty cached files.")
try Data("invalid".utf8).write(to: metadataFile)
expectError({ try LocalCache.requireCleanMount(at: mountCache) }, "Reject unreadable writeback metadata.")
try Data("{\"Dirty\":false}".utf8).write(to: metadataFile)
try Data([0, 0, 0, 1, 0x42, 0x75, 0x64, 0x31]).write(to: mountMeta.appendingPathComponent(".DS_Store"))
try LocalCache.requireCleanMount(at: mountCache)
try Data("{\"Dirty\":true}".utf8).write(to: mountMeta.appendingPathComponent(".DS_Store"))
expectError({ try LocalCache.requireCleanMount(at: mountCache) }, "A dirty remote .DS_Store must be retained.")
let cacheRequest = AgentRequest(.clearMountCache, cacheID: UUID())
let decodedCacheRequest = try JSONDecoder().decode(AgentRequest.self, from: JSONEncoder().encode(cacheRequest))
expect(decodedCacheRequest.action == .clearMountCache && decodedCacheRequest.cacheID == cacheRequest.cacheID,
       "Cache requests must carry a UUID across the background helper interface.")

let legacyProfile = try JSONDecoder().decode(MountProfile.self, from: Data("""
{"id":"2342AD21-939A-49E3-97D4-B3407463E375","name":"Fixture","remotePath":"/Fixture","readOnly":false,"automatic":true,"username":"test"}
""".utf8))
expect(legacyProfile.cachePolicy == nil && legacyProfile.automatic, "Older mounts must decode with their original settings.")
let legacyPreferences = try JSONDecoder().decode(Preferences.self, from: Data("""
{"openlist":"","rclone":"","dataDirectory":"","startOnOpen":true,"startOnLogin":false,"overviewFirst":false,"managed":true,"profiles":[]}
""".utf8))
expect(legacyPreferences.appCachePolicy == nil && legacyPreferences.startOnOpen, "Older app preferences must decode without a policy.")
let limited = CachePolicy(maxMiB: 2, retentionHours: 6)
expect(limited.maxBytes == 2_097_152 && limited.rcloneArguments == ["--vfs-cache-max-age", "6h", "--vfs-cache-max-size", "2Mi"],
       "The app and rclone must use the same byte and age units.")
expectError({ try CachePolicy(maxMiB: 0, retentionHours: 6).validate() }, "Invalid limits must not enter persisted policy.")

let now = Date()
let expired = previews.appendingPathComponent(UUID().uuidString, isDirectory: true)
let older = previews.appendingPathComponent(UUID().uuidString, isDirectory: true)
let newer = previews.appendingPathComponent(UUID().uuidString, isDirectory: true)
for (folder, hours) in [(expired, 48.0), (older, 6), (newer, 3), (activePreview, 72)] {
    try Locations.makePrivate(folder)
    try Data(repeating: 65, count: 700 * 1024).write(to: folder.appendingPathComponent("preview"))
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-hours * 3600)], ofItemAtPath: folder.path)
    let seconds = Int(now.timeIntervalSince1970 - hours * 3600)
    var times = [timespec(tv_sec: seconds, tv_nsec: 0), timespec(tv_sec: seconds, tv_nsec: 0)]
    expect(utimensat(AT_FDCWD, folder.path, &times, 0) == 0, "The preview fixture must have a controlled access date.")
}
try LocalCache.trimPreviews(in: previews, temporary: temporary, keeping: [activePreview.resolvingSymlinksInPath()],
                            policy: CachePolicy(maxMiB: 2), now: now)
expect(FileManager.default.fileExists(atPath: activePreview.path), "Expiration and quota must never evict the active preview.")
expect(!FileManager.default.fileExists(atPath: expired.path) && !FileManager.default.fileExists(atPath: older.path)
       && FileManager.default.fileExists(atPath: newer.path),
       "Remove expired previews first and then the oldest unprotected previews until the quota is met.")

let timestamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-48 * 3600))
try Data("{\"Dirty\":false,\"ATime\":\"\(timestamp)\"}".utf8).write(to: metadataFile)
let unknown = mountData.appendingPathComponent("unknown.dat")
let dirty = mountData.appendingPathComponent("dirty.dat")
try Data([1]).write(to: unknown)
try Data([1]).write(to: dirty)
try Data("{\"Dirty\":true,\"ATime\":\"\(timestamp)\"}".utf8).write(to: mountMeta.appendingPathComponent("dirty.dat"))
try LocalCache.trimDetachedMount(at: mountCache, policy: CachePolicy(), now: now)
expect(!FileManager.default.fileExists(atPath: cachedFile.path) && !FileManager.default.fileExists(atPath: metadataFile.path),
       "A confirmed clean expired mount entry must be evicted with its metadata.")
expect(FileManager.default.fileExists(atPath: unknown.path) && FileManager.default.fileExists(atPath: dirty.path),
       "Detached cleanup must preserve unpaired and dirty data.")

let configURL = directory.appendingPathComponent("config.json")
try Data("""
{ "site_url": "https://example.com/op", "scheme": { "address": "0.0.0.0", "http_port": 5244, "https_port": -1, "cert_file": "path" }, "other": 3 }
""".utf8).write(to: configURL)
var config = try ServerConfig(directory: directory)
expect(config.baseURL?.absoluteString == "http://127.0.0.1:5244/op", "The local URL must retain the base path.")
config.fields.httpPort = 5700
let saved = try JSONSerialization.jsonObject(with: config.data()) as? [String: Any]
let scheme = saved?["scheme"] as? [String: Any]
expect(saved?["other"] as? Int == 3, "Other server settings must be preserved.")
expect(scheme?["cert_file"] as? String == "path", "Other scheme settings must be preserved.")
expect(scheme?["http_port"] as? Int == 5700, "The new port must be saved.")
config.fields.httpsPort = 5700
expectError({ _ = try config.data() }, "HTTP and HTTPS must use separate ports.")

let credentials = LocalCredentials(home: directory)
let credentialDirectory = directory.appendingPathComponent("Credentials")
let loginFile = credentialDirectory.appendingPathComponent("login.json")
let login = ["token": "fixture-token"]
let absent = try credentials.load([String: String].self, for: .login)
expect(absent == nil && !FileManager.default.fileExists(atPath: credentialDirectory.path),
       "Reading missing credentials must leave the directory absent.")
try credentials.save(login, for: .login)
let restoredLogin = try LocalCredentials(home: directory).load([String: String].self, for: .login)
expect(restoredLogin == login, "Another client must read the saved login.")
let folderMode = try FileManager.default.attributesOfItem(atPath: credentialDirectory.path)[.posixPermissions] as? NSNumber
let loginMode = try FileManager.default.attributesOfItem(atPath: loginFile.path)[.posixPermissions] as? NSNumber
expect(folderMode?.intValue == 0o700 && loginMode?.intValue == 0o600, "Credentials must have private POSIX modes.")

let mountID = UUID()
let mountFile = credentialDirectory.appendingPathComponent("mount-\(mountID.uuidString).json")
let oldMount = MountCredential(username: "first", password: "fixture-password")
let newMount = MountCredential(username: "second", password: "fixture-new-password")
let configFailure = DesktopError.message("Simulated settings write failure.")
expectError({ try credentials.updateMount(oldMount, id: mountID) { throw configFailure } },
            "A failed new profile save must report its settings error.")
expect(!FileManager.default.fileExists(atPath: mountFile.path), "A failed new profile must leave no credential.")
try credentials.updateMount(oldMount, id: mountID) {}
let oldHandle = try FileHandle(forReadingFrom: mountFile)
defer { try? oldHandle.close() }
try credentials.updateMount(newMount, id: mountID) {}
let previousBytes = try oldHandle.readToEnd() ?? Data()
let previousMount = try JSONDecoder().decode(MountCredential.self, from: previousBytes)
expect(previousMount == oldMount, "A reader of the old file must see the complete previous record.")
expectError({ try credentials.updateMount(oldMount, id: mountID) { throw configFailure } },
            "A failed mount edit must report its settings error.")
expectError({ try credentials.updateMount(nil, id: mountID) { throw configFailure } },
            "A failed mount deletion must report its settings error.")
let rolledBack = try credentials.load(MountCredential.self, for: .mount(mountID))
expect(rolledBack == newMount, "Failed profile changes must restore the previous credential.")

try Data("malformed fixture".utf8).write(to: mountFile)
expectError({ _ = try credentials.load(MountCredential.self, for: .mount(mountID)) },
            "Invalid credential data must produce an error.")
try credentials.updateMount(newMount, id: mountID) {}
let repaired = try credentials.load(MountCredential.self, for: .mount(mountID))
expect(repaired == newMount, "Providing a password must replace a corrupt private record.")
try credentials.updateMount(nil, id: mountID) {}
try credentials.remove(.login)
expect(!FileManager.default.fileExists(atPath: mountFile.path) && !FileManager.default.fileExists(atPath: loginFile.path),
       "Deleting local credentials must remove their files.")

try credentials.save(login, for: .login)
try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: loginFile.path)
expectError({ _ = try credentials.load([String: String].self, for: .login) }, "Reject exposed credential files.")
expectError({ try credentials.save(login, for: .login) }, "Reject replacement of exposed credential files.")
expectError({ try credentials.remove(.login) }, "Reject deletion through an unsafe credential path.")
try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: loginFile.path)
try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: credentialDirectory.path)
expectError({ _ = try credentials.load([String: String].self, for: .login) }, "Reject exposed credential directories.")
try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: credentialDirectory.path)

let linkTarget = directory.appendingPathComponent("link-target.json")
try FileManager.default.moveItem(at: loginFile, to: linkTarget)
let targetBytes = try Data(contentsOf: linkTarget)
try FileManager.default.createSymbolicLink(at: loginFile, withDestinationURL: linkTarget)
expectError({ _ = try credentials.load([String: String].self, for: .login) }, "Reject symbolic links on read.")
expectError({ try credentials.save(login, for: .login) }, "Reject symbolic links on write.")
expectError({ try credentials.remove(.login) }, "Reject symbolic links on delete.")
let unchangedTarget = try Data(contentsOf: linkTarget)
expect(unchangedTarget == targetBytes, "A rejected symbolic link must leave its target intact.")
let movedDirectory = directory.appendingPathComponent("credential-target")
try FileManager.default.moveItem(at: credentialDirectory, to: movedDirectory)
try FileManager.default.createSymbolicLink(at: credentialDirectory, withDestinationURL: movedDirectory)
expectError({ try credentials.save(login, for: .login) }, "Reject a symbolic link to the credential directory.")
print("Passed mount defaults, path validation, URL encoding, server configuration, local credentials, and cache checks.")
