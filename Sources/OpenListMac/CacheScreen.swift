import AppKit
import DesktopCore
import SwiftUI
import WebKit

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
    @ViewState private var expanded: Set<Category> = [.app]
    @ViewState private var policyDraft: PolicyDraft?

    private enum Target {
        case previews
        case web
        case mount(UUID)
    }

    private enum Category: String, CaseIterable {
        case app = "应用内预览", finder = "Finder 挂载", previous = "旧挂载"

        var tint: Color {
            switch self {
            case .app: return .blue
            case .finder: return .teal
            case .previous: return .orange
            }
        }
    }

    private struct PolicyDraft: Identifiable {
        let id = UUID()
        let mountID: UUID?
        let title: String
        let current: CachePolicy
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("本机缓存").font(.title2.weight(.semibold))
                if let total = usage?.total {
                    Text(formatBytes(total))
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
                    Section("磁盘占用") { chart(usage) }
                    ForEach(Category.allCases, id: \.self) { category in
                        DisclosureGroup(isExpanded: Binding(get: { expanded.contains(category) }, set: { value in
                            if value { expanded.insert(category) } else { expanded.remove(category) }
                        })) {
                            switch category {
                            case .app:
                                row("应用内预览", location: Locations.previews, bytes: usage.previews, target: .previews)
                                policyButton(nil, title: "应用内预览", bytes: usage.previews)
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
                            case .finder, .previous:
                                let list = mounts(in: category, usage: usage)
                                if list.isEmpty { Text("暂无挂载缓存").foregroundStyle(.secondary) }
                                ForEach(list) { mount in
                                    let profile = model.preferences.profiles.first { $0.id == mount.id }
                                    let title = profile?.name ?? "旧挂载"
                                    row(title, location: Locations.cache.appendingPathComponent(mount.id.uuidString),
                                        bytes: mount.bytes, target: .mount(mount.id), translateTitle: profile == nil)
                                    if let profile { policyButton(profile, title: title, bytes: mount.bytes) }
                                }
                            }
                        } label: {
                            HStack {
                                Label(L(category.rawValue), systemImage: "circle.fill").foregroundStyle(category.tint)
                                Spacer()
                                if let size = bytes(in: category, usage: usage) {
                                    if let total = usage.total, total > 0 {
                                        let share = (Double(size) / Double(total)).formatted(.percent.precision(.fractionLength(0...1)))
                                        Text("\(formatBytes(size)) · \(share)").foregroundStyle(.secondary)
                                    } else { Text(formatBytes(size)).foregroundStyle(.secondary) }
                                } else { Text(L("无法读取")).foregroundStyle(.secondary) }
                            }
                        }
                    }
                    LabeledContent("应用内网页缓存") {
                        HStack {
                            Text("由 WebKit 管理").foregroundStyle(.secondary)
                            Button("清除…") { pending = .web }.buttonStyle(.borderless).disabled(busy)
                        }
                    }
                }.formStyle(.grouped)
            } else {
                Spacer()
            }
            Divider()
            HStack {
                if let message {
                    Text(L(message)).font(.callout).foregroundStyle(failed ? Color.red : Color.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction).disabled(busy)
            }.padding(16)
        }
        .frame(width: 640, height: 480)
        .interactiveDismissDisabled(busy)
        .task { await refresh() }
        .sheet(item: $policyDraft) { draft in
            CachePolicySheet(title: draft.title, current: draft.current) { policy in
                try await model.saveCachePolicy(policy, mountID: draft.mountID)
                await refresh()
            }
        }
        .confirmationDialog("清除本机缓存？",
                            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { target in
            Button("清除缓存", role: .destructive) { Task { await clear(target) } }
            Button("取消", role: .cancel) {}
        } message: { target in
            switch target {
            case .previews:
                Text("将删除预览的本机副本，正在下载或查看的预览会保留。")
            case .web:
                Text("清除高级管理的网页缓存，保留登录状态。")
            case .mount(let id):
                let name = model.preferences.profiles.first { $0.id == id }?.name ?? "旧挂载"
                Text("将清除「\(name)」的本机缓存。已挂载的目录会先卸载，清理后重新连接。请先关闭正在使用的文件，并等待上传完成。")
            }
        }
    }

    private func row(_ title: String, location: URL, bytes: Int64?, target: Target, translateTitle: Bool = true) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(translateTitle ? L(title) : title).fontWeight(.medium)
                locationText(location)
            }
            Spacer(minLength: 10)
            Text(bytes.map(formatBytes) ?? L("无法读取"))
                .monospacedDigit().fixedSize().foregroundStyle(.secondary)
            reveal(location)
            Button("清除…") { pending = target }
                .disabled(busy || model.acting || bytes == 0)
        }.buttonStyle(.borderless)
    }

    private func mounts(in category: Category, usage: CacheUsage) -> [CacheUsage.Mount] {
        let ids = Set(model.preferences.profiles.map(\.id))
        return usage.mounts.filter { ids.contains($0.id) == (category == .finder) }
    }

    private func bytes(in category: Category, usage: CacheUsage) -> Int64? {
        if category == .app { return usage.previews }
        let entries = mounts(in: category, usage: usage)
        let known = entries.compactMap(\.bytes)
        return entries.count == known.count ? known.reduce(0, +) : nil
    }

    private func chart(_ usage: CacheUsage) -> some View {
        let segments = Category.allCases.compactMap { category -> (Category, Int64)? in
            guard let size = bytes(in: category, usage: usage), size > 0 else { return nil }
            return (category, size)
        }
        let knownTotal = segments.reduce(Int64(0)) { $0 + $1.1 }
        return VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    ForEach(segments, id: \.0) { category, size in
                        Button { expanded.insert(category) } label: { Rectangle().fill(category.tint) }
                            .buttonStyle(.plain)
                            .frame(width: geometry.size.width * CGFloat(Double(size) / Double(knownTotal)))
                            .accessibilityLabel(L(category.rawValue)).help(formatBytes(size))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 12).background(.quaternary, in: Capsule()).clipShape(Capsule())
            if usage.total == nil { Text("图表仅显示已测量的缓存").font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func policyButton(_ profile: MountProfile?, title: String, bytes: Int64?) -> some View {
        let policy = profile.map { $0.cachePolicy ?? CachePolicy() } ?? (model.preferences.appCachePolicy ?? CachePolicy())
        let pending = profile.flatMap { model.status.mounts[$0.id] }?.cachePolicyApplied == false
        let over = policy.maxBytes.map { (bytes ?? 0) > $0 } == true
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("上限 \(policy.maxBytes.map(formatBytes) ?? L("不限")) · 保留 \(policy.retentionHours) 小时")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("清理策略…") {
                    policyDraft = PolicyDraft(mountID: profile?.id, title: title, current: policy)
                }.buttonStyle(.borderless).disabled(busy || model.acting)
            }
            if pending { Text("新策略将在下次挂载时生效。").font(.caption).foregroundStyle(.secondary) }
            if over { Text("缓存暂时超过上限。正在使用或等待写回的内容会保留。").font(.caption).foregroundStyle(.orange) }
        }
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
            case .web:
                await model.webSession.dataStore.removeData(ofTypes: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache],
                                                            modifiedSince: .distantPast)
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

private struct CachePolicySheet: View {
    let title: String
    let current: CachePolicy
    let save: (CachePolicy) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var limited = false
    @ViewState private var maximum = "1024"
    @ViewState private var hours = "24"
    @ViewState private var busy = false
    @ViewState private var error: String?

    private var policy: CachePolicy? {
        guard let retentionHours = Int(hours), (1...8760).contains(retentionHours) else { return nil }
        if !limited { return CachePolicy(retentionHours: retentionHours) }
        guard let capacity = Int(maximum), (1...100_000_000).contains(capacity) else { return nil }
        return CachePolicy(maxMiB: capacity, retentionHours: retentionHours)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("清理策略").font(.title2.weight(.semibold))
            Text(title == "应用内预览" ? L(title) : title).foregroundStyle(.secondary)
            Form {
                Toggle("限制缓存大小", isOn: $limited)
                if limited { TextField("容量上限 (MiB)", text: $maximum) }
                TextField("保留时间（小时）", text: $hours)
            }.disabled(busy)
            if let error { Text(L(error)).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button("保存") {
                    guard let policy else { return }
                    busy = true
                    Task {
                        defer { busy = false }
                        do { try await save(policy); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction).disabled(busy || policy == nil)
            }
        }.padding(22).frame(width: 410)
        .interactiveDismissDisabled(busy)
        .onAppear {
            limited = current.maxMiB != nil
            maximum = String(current.maxMiB ?? 1024)
            hours = String(current.retentionHours)
        }
    }
}
