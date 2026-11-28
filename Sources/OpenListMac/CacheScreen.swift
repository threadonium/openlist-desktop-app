import AppKit
import DesktopCore
import SwiftUI

private struct CacheUsage {
    let previews: Int64?
    let legacyPreviews: Bool
    let mounts: [Mount]

    struct Mount: Identifiable {
        let id: UUID
        let bytes: Int64?
    }

    var total: Int64? {
        guard let previews else { return nil }
        let sizes = mounts.compactMap(\.bytes)
        return sizes.count == mounts.count ? sizes.reduce(previews, +) : nil
    }

    static func load(_ profiles: [MountProfile]) throws -> Self {
        let temporary = FileManager.default.temporaryDirectory
        let previews = try LocalCache.previewFolders(in: Locations.previews, temporary: temporary)
        let previewBytes = try? previews.reduce(Int64(0)) { try $0 + LocalCache.diskBytes(at: $1) }
        let configured = profiles.map(\.id)
        let directories = try LocalCache.directories(in: Locations.cache)
        let previous = directories.compactMap { url -> UUID? in
            guard let id = UUID(uuidString: url.lastPathComponent), id.uuidString == url.lastPathComponent,
                  !configured.contains(id) else { return nil }
            return id
        }.sorted { $0.uuidString < $1.uuidString }
        let mounts = (configured + previous).map { id in
            Mount(id: id, bytes: try? LocalCache.diskBytes(at: Locations.cache.appendingPathComponent(id.uuidString)))
        }
        return Self(previews: previewBytes,
                    legacyPreviews: previews.contains { $0.lastPathComponent.hasPrefix("openlist-preview-") },
                    mounts: mounts)
    }
}

struct CacheScreen: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var usage: CacheUsage?
    @ViewState private var busy = false
    @ViewState private var pending: Target?
    @ViewState private var message: String?
    @ViewState private var failed = false

    private enum Target {
        case previews
        case mount(UUID)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("本机缓存").font(.title2.weight(.semibold))
                if let total = usage?.total {
                    Text(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button { Task { await refresh() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .disabled(busy)
            }.padding(20)
            Divider()
            if let usage {
                Form {
                    Section("文件预览") {
                        row("应用内预览", location: Locations.previews, bytes: usage.previews, target: .previews)
                        if usage.legacyPreviews {
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("包含旧版预览的临时目录").font(.callout)
                                    locationText(FileManager.default.temporaryDirectory)
                                }
                                Spacer()
                                reveal(FileManager.default.temporaryDirectory)
                            }
                        }
                    }
                    Section("Finder 挂载") {
                        if usage.mounts.isEmpty { Text("暂无挂载缓存").foregroundStyle(.secondary) }
                        ForEach(usage.mounts) { mount in
                            let profile = model.preferences.profiles.first { $0.id == mount.id }
                            row(profile?.name ?? "旧挂载", location: Locations.cache.appendingPathComponent(mount.id.uuidString),
                                bytes: mount.bytes, target: .mount(mount.id))
                        }
                    }
                }.formStyle(.grouped)
            } else {
                Spacer()
            }
            Divider()
            HStack {
                if let message {
                    Text(message).font(.callout).foregroundStyle(failed ? Color.red : Color.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction).disabled(busy)
            }.padding(16)
        }
        .frame(width: 640, height: 480)
        .interactiveDismissDisabled(busy)
        .task { await refresh() }
        .confirmationDialog("清除本机缓存？",
                            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { target in
            Button("清除缓存", role: .destructive) { Task { await clear(target) } }
            Button("取消", role: .cancel) {}
        } message: { target in
            switch target {
            case .previews:
                Text("将删除预览的本机副本，正在下载或查看的预览会保留。")
            case .mount(let id):
                let name = model.preferences.profiles.first { $0.id == id }?.name ?? "旧挂载"
                Text("将清除「\(name)」的本机缓存。已挂载的目录会先卸载，清理后重新连接。请先关闭正在使用的文件，并等待上传完成。")
            }
        }
    }

    private func row(_ title: String, location: URL, bytes: Int64?, target: Target) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.medium)
                locationText(location)
            }
            Spacer(minLength: 10)
            Text(bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "无法读取")
                .monospacedDigit().fixedSize().foregroundStyle(.secondary)
            reveal(location)
            Button("清除…") { pending = target }
                .disabled(busy || model.acting || bytes == 0)
        }.buttonStyle(.borderless)
    }

    private func locationText(_ location: URL) -> some View {
        Text(location.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            .help(location.path)
    }

    private func reveal(_ url: URL) -> some View {
        Button { NSWorkspace.shared.open(url) } label: { Label("在 Finder 中打开缓存目录", systemImage: "folder") }
            .labelStyle(.iconOnly).help("在 Finder 中打开缓存目录")
            .disabled(!FileManager.default.fileExists(atPath: url.path))
    }

    private func loadUsage() async throws {
        let profiles = model.preferences.profiles
        usage = try await Task.detached(priority: .utility) { try CacheUsage.load(profiles) }.value
    }

    private func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await loadUsage()
            message = nil
        } catch {
            message = error.localizedDescription
            failed = true
        }
    }

    private func clear(_ target: Target) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            switch target {
            case .previews: try await model.clearPreviewCache()
            case .mount(let id): try await model.clearMountCache(id)
            }
            message = "缓存清理完成。"
            failed = false
        } catch {
            message = error.localizedDescription
            failed = true
        }
        do { try await loadUsage() }
        catch where !failed {
            message = "缓存清理完成。\(error.localizedDescription)"
            failed = true
        } catch {}
    }
}
