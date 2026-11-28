import DesktopCore
import Foundation

enum AppDependency: String, CaseIterable, Identifiable {
    case openlist, rclone

    var id: Self { self }
    var title: String { self == .openlist ? "OpenList" : rawValue }
    var preference: WritableKeyPath<Preferences, String> { self == .openlist ? \.openlist : \.rclone }

    func executable(in preferences: Preferences) -> String {
        Locations.executable(rawValue, choice: preferences[keyPath: preference])
    }

    func isAvailable(in preferences: Preferences) -> Bool {
        FileManager.default.isExecutableFile(atPath: executable(in: preferences))
    }
}

struct BrewFormula: Decodable {
    struct Versions: Decodable { let stable: String? }
    struct Installed: Decodable { let version: String }

    let name: String
    let versions: Versions
    let installed: [Installed]
    let linkedKeg: String?
    let outdated: Bool
    let pinned: Bool

    var installedVersion: String? { linkedKeg ?? installed.last?.version }
}

struct BrewSnapshot {
    let prefix: URL
    let formulae: [BrewFormula]

    func formula(_ dependency: AppDependency) -> BrewFormula? {
        formulae.first { $0.name == dependency.rawValue }
    }

    func executable(_ dependency: AppDependency) -> URL {
        prefix.appendingPathComponent("opt/\(dependency.rawValue)/bin/\(dependency.rawValue)")
    }

    func manages(_ dependency: AppDependency, path: String) -> Bool {
        guard !path.isEmpty, formula(dependency)?.installedVersion != nil else { return false }
        return executable(dependency).resolvingSymlinksInPath() == URL(fileURLWithPath: path).resolvingSymlinksInPath()
    }
}

struct Homebrew {
    private struct Info: Decodable { let formulae: [BrewFormula] }

    enum Change: String {
        case install, upgrade
    }

    let executable: URL

    static var detected: Homebrew? {
        let path = Locations.executable("brew")
        return path.isEmpty ? nil : Homebrew(executable: URL(fileURLWithPath: path))
    }

    func snapshot() async throws -> BrewSnapshot {
        let prefix = String(decoding: try await run(["--prefix"]), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard prefix.hasPrefix("/") else { throw DesktopError.message("无法识别 Homebrew 安装位置。") }
        let data = try await run(["info", "--json=v2", "--formula"] + AppDependency.allCases.map(\.rawValue))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return BrewSnapshot(prefix: URL(fileURLWithPath: prefix, isDirectory: true),
                            formulae: try decoder.decode(Info.self, from: data).formulae)
    }

    func perform(_ change: Change, dependency: AppDependency) async throws {
        _ = try await run([change.rawValue, "--formula", dependency.rawValue])
    }

    private func run(_ arguments: [String]) async throws -> Data {
        try await Task.detached(priority: .utility) {
            let files = FileManager.default
            let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try Locations.makePrivate(directory)
            defer { try? files.removeItem(at: directory) }
            let output = directory.appendingPathComponent("stdout")
            let errors = directory.appendingPathComponent("stderr")
            try Data().write(to: output)
            try Data().write(to: errors)
            let stdout = try FileHandle(forWritingTo: output)
            let stderr = try FileHandle(forWritingTo: errors)
            defer { try? stdout.close(); try? stderr.close() }

            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = stdout
            process.standardError = stderr
            var environment = ProcessInfo.processInfo.environment
            let bin = executable.deletingLastPathComponent().path
            environment["PATH"] = bin + ":" + (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            environment["NONINTERACTIVE"] = "1"
            environment["HOMEBREW_NO_ASK"] = "1"
            environment["HOMEBREW_NO_COLOR"] = "1"
            environment["HOMEBREW_NO_INSTALL_CLEANUP"] = "1"
            environment["HOMEBREW_NO_INSTALL_UPGRADE"] = "1"
            environment["HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK"] = "1"
            process.environment = environment

            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let details = try String(decoding: errorTail(errors, fallingBackTo: output), as: UTF8.self)
                throw DesktopError.message("Homebrew 执行失败（\(process.terminationStatus)）。\n\(details)")
            }
            return try Data(contentsOf: output)
        }.value
    }

    private func errorTail(_ errors: URL, fallingBackTo output: URL) throws -> Data {
        for url in [errors, output] {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            guard size > 0 else { continue }
            try handle.seek(toOffset: size > 4_096 ? size - 4_096 : 0)
            return try handle.readToEnd() ?? Data()
        }
        return Data()
    }
}
