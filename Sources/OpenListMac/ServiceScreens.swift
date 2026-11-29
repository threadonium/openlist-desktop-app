import AppKit
import DesktopCore
import SwiftUI

struct OverviewScreen: View {
    @ObservedObject var model: AppModel
    let showMounts: () -> Void
    @ViewState private var config = false
    @ViewState private var logs = false
    @ViewState private var takeover = false
    @ViewState private var confirmForceStop = false

    var body: some View {
        VStack(spacing: 0) {
            PageHeading(title: "服务总览", detail: model.baseURL?.absoluteString) {
                Button { logs = true } label: { Label("日志", systemImage: "text.alignleft") }
                Button { config = true } label: { Label("服务配置", systemImage: "slider.horizontal.3") }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    Surface {
                        HStack(alignment: .center, spacing: 13) {
                            Image(systemName: model.available ? "externaldrive.fill.badge.checkmark" : "externaldrive")
                                .font(.system(size: 29)).foregroundStyle(model.available ? Color.accentColor : .secondary)
                                .frame(width: 42)
                            VStack(alignment: .leading, spacing: 5) {
                                Text("OpenList").font(.title3.weight(.semibold))
                                Text(L(model.status.mode)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.acting { ProgressView().controlSize(.small) }
                            if model.status.mode == "后台运行中" {
                                Button("停止") { action(.stop) }.disabled(model.acting)
                                Button("重启") { action(.restart) }.disabled(model.acting)
                            } else if model.available {
                                Button("接管服务…") { takeover = true }.buttonStyle(.borderedProminent).disabled(model.acting)
                            } else if model.status.canForceStop != true {
                                Button("启动服务") { action(.start) }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(model.acting || !AppDependency.openlist.isAvailable(in: model.preferences))
                            }
                            if model.status.canForceStop ?? (model.status.mode == "后台运行中") {
                                Button("强制停止…", role: .destructive) { confirmForceStop = true }.disabled(model.acting)
                            }
                        }
                        if let message = model.status.message {
                            Text(L(message)).font(.callout).foregroundStyle(.orange).padding(.top, 6)
                        }
                        if model.helperApproval {
                            Button("在系统设置中开启后台权限", action: model.openBackgroundSettings)
                                .buttonStyle(.link).padding(.top, 7)
                        }
                    }
                    HStack(alignment: .top, spacing: 13) {
                        Surface {
                            VStack(alignment: .leading, spacing: 10) {
                                Label("本机安装", systemImage: "shippingbox").font(.headline)
                                location("OpenList", model.preferences.openlistPath)
                                location("rclone", model.preferences.rclonePath)
                                location("数据目录", model.preferences.dataURL.path)
                                SettingsLink { Text("安装与更新依赖") }.buttonStyle(.link)
                            }
                        }
                        Surface {
                            VStack(alignment: .leading, spacing: 10) {
                                Label("Finder 挂载", systemImage: "externaldrive.connected.to.line.below").font(.headline)
                                location("已配置", String(model.preferences.profiles.count))
                                location("待写回", String(model.status.mounts.values.reduce(0) { $0 + ($1.queued ?? 0) }))
                                Button("管理挂载", action: showMounts).buttonStyle(.link)
                            }
                        }
                    }
                    Surface {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("传输", systemImage: "arrow.up.arrow.down").font(.headline)
                            if model.transferring.isEmpty {
                                Text("暂无传输记录").font(.callout).foregroundStyle(.secondary)
                            } else {
                                ForEach(model.transferring) { transfer in
                                    HStack {
                                        Text(L(transfer.action)).foregroundStyle(.secondary)
                                        Text(transfer.name).lineLimit(1)
                                        Spacer()
                                        if let fraction = transfer.fraction { ProgressView(value: fraction).frame(width: 100) }
                                        Text(L(transfer.phase.rawValue)).foregroundStyle(transfer.phase == .failed ? .red : .secondary)
                                    }.font(.callout)
                                }
                            }
                        }
                    }
                }
                .padding(22).frame(maxWidth: 1050)
            }
        }
        .sheet(isPresented: $config) { ServerConfigSheet(model: model) }
        .sheet(isPresented: $logs) { LogSheet(model: model) }
        .confirmationDialog("接管当前 OpenList？", isPresented: $takeover, titleVisibility: .visible) {
            Button("接管服务") { action(.takeOver) }
        } message: {
            Text("服务将短暂重启，后台助手会沿用当前安装和数据目录。")
        }
        .alert("强制停止 OpenList？", isPresented: $confirmForceStop) {
            Button("取消", role: .cancel) {}
            Button("强制停止", role: .destructive) { action(.forceStop) }
        } message: {
            Text("将立即停止 OpenList 并尝试卸载 Finder 挂载。正在执行的任务会中断。磁盘上的缓存会保留，仍在写入的数据可能丢失。")
        }
    }

    private func action(_ action: AgentRequest.Action) {
        Task { await model.command(.init(action)) }
    }

    private func location(_ label: String, _ value: String) -> some View {
        LabeledContent(L(label)) {
            Text(value.isEmpty ? L("尚未找到") : value).lineLimit(1).truncationMode(.middle)
                .help(value).textSelection(.enabled)
        }.font(.caption)
    }
}

struct ServerConfigSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var draft = ServerFields()

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("服务配置").font(.title2.weight(.semibold))
            Form {
                TextField("监听地址", text: $draft.address)
                TextField("HTTP 端口", value: $draft.httpPort, format: .number.grouping(.never))
                TextField("HTTPS 端口", value: $draft.httpsPort, format: .number.grouping(.never))
                Toggle("启用 OpenList 日志", isOn: $draft.logsEnabled)
                Text("端口填 -1 表示停用。HTTPS 使用已有的证书配置。").font(.caption).foregroundStyle(.secondary)
            }
            if model.status.mode == "已连接 · 外部实例" {
                Text("接管实例后即可保存配置。").font(.callout).foregroundStyle(.secondary)
            }
            if let error = model.error { Text(L(error)).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L(model.status.mode == "后台运行中" ? "保存并重启" : "保存配置")) {
                    Task {
                        model.error = nil
                        await model.command(.init(.saveConfig, fields: draft))
                        if model.error == nil { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.acting || draft == model.serverFields || model.status.mode == "已连接 · 外部实例")
            }
        }
        .padding(23).frame(width: 460)
        .onAppear { draft = model.serverFields }
    }
}

struct MountScreen: View {
    @ObservedObject var model: AppModel
    let add: () -> Void
    @ViewState private var removal: MountProfile?
    @ViewState private var edit: MountProfile?
    @ViewState private var forceDetach: MountProfile?

    var body: some View {
        VStack(spacing: 0) {
            PageHeading(title: "挂载", detail: "通过 WebDAV 将目录接入 Finder") {
                Button(action: add) { Label("新建挂载", systemImage: "plus") }
                    .buttonStyle(.borderedProminent).disabled(!model.available)
            }
            Divider()
            if model.preferences.profiles.isEmpty {
                ContentUnavailableView {
                    Label("还没有 Finder 挂载", systemImage: "externaldrive.connected.to.line.below")
                } actions: { Button("新建挂载", action: add).disabled(!model.available) }
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(model.preferences.profiles) { row($0) }
                    }.padding(22)
                }
            }
        }
        .sheet(item: $edit) { profile in MountSheet(model: model, initialPath: profile.remotePath, existing: profile) }
        .confirmationDialog("移除挂载配置？",
                            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            titleVisibility: .visible, presenting: removal) { profile in
            if model.status.mounts[profile.id]?.hasCache == true {
                Button("清除缓存并移除", role: .destructive) { act(.removeMountAndClearCache, profile) }
            } else {
                Button("移除配置", role: .destructive) { act(.removeMount, profile) }
            }
            Button("取消", role: .cancel) {}
        } message: { profile in
            if model.status.mounts[profile.id]?.hasCache == true {
                Text("这会卸载「\(profile.name)」，并删除本机缓存和挂载配置。尚未上传的文件将丢失。")
            } else {
                Text("将移除「\(profile.name)」在这个 App 中的挂载设置。")
            }
        }
        .alert("强制卸载挂载？",
               isPresented: Binding(get: { forceDetach != nil }, set: { if !$0 { forceDetach = nil } }),
               presenting: forceDetach) { profile in
            Button("取消", role: .cancel) {}
            Button("强制卸载", role: .destructive) { act(.forceUnmount, profile) }
        } message: { profile in
            Text(String(format: L("将断开「%@」。%@"), profile.name, L(forceUnmountNotice)))
        }
    }

    private func row(_ profile: MountProfile) -> some View {
        let status = model.status.mounts[profile.id]
        let mounted = status?.mounted == true
        return Surface {
            HStack(spacing: 12) {
                Image(systemName: "externaldrive.connected.to.line.below")
                    .font(.title2).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text(profile.name).font(.headline)
                    Text(profile.remotePath).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Text("\(L(profile.readOnly ? "只读" : "读写 · 可上传")) · \(L(status?.state ?? "未挂载"))")
                        .foregroundStyle(status?.failed ?? 0 > 0 ? .orange : .secondary)
                    if let status, let queued = status.queued, let uploading = status.uploading, queued + uploading > 0 {
                        Text("\(queued) 项待上传 · \(uploading) 项上传中").foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                Spacer()
                if mounted {
                    Button("在 Finder 中打开") { NSWorkspace.shared.open(profile.mountURL) }
                    Button("卸载") { act(.unmount, profile) }.disabled(model.acting)
                } else {
                    Button("挂载") { act(.mount, profile) }.buttonStyle(.borderedProminent)
                        .disabled(!model.available || model.acting)
                }
                Menu {
                    Button("挂载设置…") { edit = profile }
                    if mounted {
                        Button("强制卸载…", role: .destructive) { forceDetach = profile }
                    }
                    Button("移除配置…", role: .destructive) { removal = profile }
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("挂载操作").fixedSize().disabled(model.acting)
            }
        }
    }

    private func act(_ action: AgentRequest.Action, _ profile: MountProfile) {
        Task { await model.command(.init(action, profile: profile)) }
    }
}

let forceUnmountNotice = "正在读写此挂载的应用会失去连接。磁盘上的缓存会保留，仍在写入的数据可能丢失。"

struct MountSheet: View {
    @ObservedObject var model: AppModel
    let initialPath: String
    var existing: MountProfile? = nil
    @Environment(\.dismiss) private var dismiss
    @ViewState private var path = ""
    @ViewState private var name = ""
    @ViewState private var username = ""
    @ViewState private var password = ""
    @ViewState private var readOnly = false
    @ViewState private var browsing = false
    @ViewState private var automatic = false
    @ViewState private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(L(existing == nil ? "新建 Finder 挂载" : "编辑 Finder 挂载")).font(.title2.weight(.semibold))
            Form {
                TextField("名称", text: $name)
                HStack {
                    TextField("OpenList 目录", text: $path, prompt: Text("/网盘/目录")).disabled(existing != nil)
                    if existing == nil {
                        Button(L(browsing ? "收起目录" : "选择目录…")) { browsing.toggle() }
                    }
                }
                if browsing { MountDirectoryPicker(api: model.api, path: $path) }
                TextField("WebDAV 用户名", text: $username)
                SecureField(L(existing == nil ? "WebDAV 密码" : "新密码（可留空）"), text: $password)
                Picker("访问权限", selection: $readOnly) {
                    Text("读写，可上传").tag(false)
                    Text("只读").tag(true)
                }.pickerStyle(.segmented)
                Toggle("OpenList 就绪后自动挂载", isOn: $automatic)
            }
            if let existing, model.status.mounts[existing.id]?.mounted == true {
                Text(L(existing.readOnly != readOnly ? "保存后会重新挂载。请先完成传输并关闭正在使用的文件。"
                     : "账号和密码将在下次挂载时生效。")).font(.caption).foregroundStyle(.secondary)
            }
            if let error { Text(L(error)).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L(existing == nil ? (readOnly ? "只读挂载" : "读写挂载") : "保存")) { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.acting || name.isEmpty || path.isEmpty || username.isEmpty
                              || (existing?.username != username && password.isEmpty))
            }
        }
        .padding(23).frame(width: 530)
        .onAppear {
            path = existing?.remotePath ?? initialPath
            name = existing?.name ?? defaultName(for: path)
            username = existing?.username ?? model.account?.username ?? ""
            readOnly = existing?.readOnly ?? false
            automatic = existing?.automatic ?? false
        }
        .onChange(of: path) { old, new in
            if existing == nil && name == defaultName(for: old) { name = defaultName(for: new) }
        }
    }

    private func defaultName(for path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? "OpenList"
    }

    private func save() async {
        error = nil
        do {
            let normalized = "/" + (try CloudPath.parts(path)).joined(separator: "/")
            if !readOnly && (existing?.readOnly != false || existing?.username != username) {
                guard let api = model.api, let account = model.account else {
                    throw DesktopError.message("启用读写挂载前请登录 OpenList。")
                }
                let user = account.username == username ? account : try await api.account(named: username)
                guard user.davRead, user.davWrite else {
                    throw DesktopError.message("此账号需要 WebDAV 读取、管理和文件写入权限。")
                }
            }
            var profile = existing ?? MountProfile(name: name, remotePath: normalized, readOnly: readOnly,
                                                     automatic: automatic, username: username)
            profile.name = name
            profile.username = username
            profile.automatic = automatic
            profile.readOnly = readOnly
            model.error = nil
            await model.command(.init(.saveMount, profile: profile, password: password.nilIfEmpty))
            if let failure = model.error { throw DesktopError.message(failure) }
            if existing == nil {
                await model.command(.init(.mount, profile: profile))
                if model.status.mounts[profile.id]?.mounted == true { NSWorkspace.shared.open(profile.mountURL) }
            }
            dismiss()
        } catch {
            self.error = error.localizedDescription
            model.error = nil
        }
    }
}

private struct MountDirectoryPicker: View {
    let api: OpenListAPI?
    @Binding var path: String
    @ViewState private var directory = "/"
    @ViewState private var folders: [CloudItem] = []
    @ViewState private var loading = false
    @ViewState private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button {
                    let parent = (try? CloudPath.parts(directory))?.dropLast().joined(separator: "/") ?? ""
                    select("/" + parent)
                } label: { Label("上一级", systemImage: "chevron.up") }
                    .disabled(directory == "/")
                Text(directory).lineLimit(1).truncationMode(.middle)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
            }
            if let error {
                Text(L(error)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if !loading && folders.isEmpty {
                Text("没有子目录").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(folders) { folder in
                            Button {
                                if let child = try? CloudPath.child(folder.name, of: directory) { select(child) }
                            } label: {
                                HStack {
                                    Label(folder.name, systemImage: "folder")
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption)
                                }
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: 125)
            }
        }
        .font(.callout)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 7))
        .onAppear { directory = (try? CloudPath.parts(path)).map { "/" + $0.joined(separator: "/") } ?? "/" }
        .task(id: directory) { await load(directory) }
    }

    private func select(_ directory: String) {
        path = directory
        self.directory = directory
    }

    private func load(_ selected: String) async {
        folders = []
        error = nil
        guard let api else { error = "OpenList 当前不可用。"; return }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            let items = try await api.list(selected, force: false)
            if !Task.isCancelled { folders = items.filter(\.isDir) }
        } catch {
            if !Task.isCancelled { self.error = "无法浏览目录。请先登录 OpenList，或直接填写目录路径。" }
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private struct LogSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var source = "OpenList.log"
    @ViewState private var contents = ""

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Picker("日志", selection: $source) {
                    Text("OpenList").tag("OpenList.log")
                    ForEach(model.preferences.profiles) { profile in
                        Text(profile.name).tag("rclone-\(profile.id).log")
                    }
                }
                Button("刷新", action: load)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView([.vertical, .horizontal]) {
                Text(contents).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8).background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
        }
        .padding(17).frame(width: 690, height: 435)
        .onAppear(perform: load)
        .onChange(of: source) { _, _ in load() }
    }

    private func load() {
        var url = Locations.logs.appendingPathComponent(source)
        if source == "OpenList.log", !FileManager.default.fileExists(atPath: url.path) {
            url = model.preferences.dataURL.appendingPathComponent("log/log.log")
        }
        guard let file = try? FileHandle(forReadingFrom: url) else { contents = "暂无此来源的日志。"; return }
        defer { try? file.close() }
        let size = (try? file.seekToEnd()) ?? 0
        try? file.seek(toOffset: size > 128_000 ? size - 128_000 : 0)
        contents = String(decoding: (try? file.readToEnd()) ?? Data(), as: UTF8.self)
    }
}
