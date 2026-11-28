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

let base = URL(string: "http://127.0.0.1:5244/my-server/dav")!
let url = try CloudPath.url(base, "/百度网盘/示例文件夹（测试）/a#b%20.txt")
expect(url.path(percentEncoded: false) == "/my-server/dav/百度网盘/示例文件夹（测试）/a#b%20.txt",
       "The escaped URL must retain the complete directory and filename.")
expect(url.fragment == nil && url.absoluteString.contains("%23"), "A hash is part of the filename.")
expect(url.absoluteString.contains("%2520"), "Literal escape sequences must be encoded again.")

let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try Locations.makePrivate(directory)
defer { try? FileManager.default.removeItem(at: directory) }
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
print("Passed mount defaults, path validation, URL encoding and server configuration checks.")
