import AppKit
import DesktopCore
import SwiftUI

private struct StorageDraft: Identifiable {
    let id = UUID()
    let storage: Storage?
}

struct StorageScreen: View {
    @ObservedObject var model: AppModel
    let browse: (String) -> Void
    let mount: (String) -> Void
    let web: (String) -> Void
    @ViewState private var draft: StorageDraft?
    @ViewState private var selected: Int?

    var body: some View {
        VStack(spacing: 0) {
            PageHeading(title: "存储", detail: "配置 OpenList 网盘和本地存储") {
                Button { model.loadStorages() } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .labelStyle(.iconOnly).help("刷新存储状态").disabled(model.account?.admin != true)
                Button { draft = StorageDraft(storage: nil) } label: { Label("添加存储", systemImage: "plus") }
                    .buttonStyle(.borderedProminent).disabled(model.account?.admin != true)
            }
            Divider()
            if model.account?.admin != true {
                ContentUnavailableView {
                    Label("需要管理员账号", systemImage: "externaldrive.badge.person.crop")
                } actions: {
                    Button("登录") { model.showLogin = true }.disabled(!model.available)
                }
            } else if model.loadingStorages && model.storages.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = model.storageError, model.storages.isEmpty {
                ContentUnavailableView("无法读取存储", systemImage: "exclamationmark.triangle", description: Text(L(error)))
            } else if model.storages.isEmpty {
                ContentUnavailableView {
                    Label("还没有存储", systemImage: "externaldrive")
                } actions: {
                    Button("添加存储") { draft = StorageDraft(storage: nil) }
                }
            } else {
                Table(model.storages, selection: $selected) {
                    TableColumn("挂载路径") { item in Label(item.path, systemImage: "externaldrive").lineLimit(1) }
                    TableColumn("驱动", value: \.driver).width(min: 100, ideal: 150)
                    TableColumn("状态") { item in
                        HStack(spacing: 7) {
                            Circle().fill(item.disabled ? Color.gray : working(item) ? Color.green : Color.orange)
                                .frame(width: 7, height: 7)
                            Text(item.disabled ? L("已停用") : working(item) ? L("工作中") : item.status)
                                .lineLimit(1).help(item.status)
                        }
                    }.width(min: 90, ideal: 120)
                }
                .alternatingRowBackgrounds(.disabled)
                .contextMenu(forSelectionType: Int.self) { ids in
                    if let item = model.storages.first(where: { ids.contains($0.id) }) {
                        Button("浏览文件") { browse(item.path) }.disabled(item.disabled)
                        Button("挂载到 Finder…") { mount(item.path) }.disabled(item.disabled)
                        Button("编辑…") { draft = StorageDraft(storage: item) }
                        Button(L(item.disabled ? "启用" : "停用")) {
                            Task { await model.changeStorage(item, action: item.disabled ? "enable" : "disable") }
                        }
                    }
                } primaryAction: { ids in
                    if let item = model.storages.first(where: { ids.contains($0.id) }) { draft = StorageDraft(storage: item) }
                }
                Divider()
                HStack {
                    Text("\(model.storages.count) 个存储").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("打开网页管理") { web("@manage/storages") }
                    if let item = model.storages.first(where: { $0.id == selected }) {
                        Button("浏览") { browse(item.path) }.disabled(item.disabled)
                        Button("编辑…") { draft = StorageDraft(storage: item) }
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 8)
            }
        }
        .task { model.loadStorages() }
        .onChange(of: model.account?.username) { _, _ in model.loadStorages() }
        .sheet(item: $draft) { item in
            StorageEditor(model: model, existing: item.storage) { route in
                draft = nil
                web(route)
            }
        }
    }

    private func working(_ item: Storage) -> Bool { item.status.lowercased() == "work" }
}

private struct StorageEditor: View {
    @ObservedObject var model: AppModel
    let existing: Storage?
    let web: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var driver = ""
    @ViewState private var drivers: [String] = []
    @ViewState private var info: DriverInfo?
    @ViewState private var common: [String: JSONValue] = [:]
    @ViewState private var extra: [String: JSONValue] = [:]
    @ViewState private var busy = false
    @ViewState private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            PageHeading(title: existing == nil ? "添加存储" : "编辑存储", detail: existing?.path) {
                Button("网页管理") { web("@manage/storages") }
            }
            Divider()
            Form {
                Section("驱动") {
                    Picker("存储类型", selection: $driver) {
                        Text("选择驱动").tag("")
                        ForEach(drivers, id: \.self) { Text(driverName($0)).tag($0) }
                    }.disabled(existing != nil || drivers.isEmpty)
                }
                if let info {
                    Section("通用设置") {
                        ForEach(info.common) { field($0, values: $common) }
                    }
                    if let additional = info.additional, !additional.isEmpty {
                        Section(driver.lowercased().contains("baidu") ? "百度网盘授权" : "驱动设置") {
                            if driver.lowercased().contains("baidu") {
                                Link("获取或更新百度网盘授权", destination: URL(string: "https://doc.oplist.org/guide/drivers/baidu")!)
                            }
                            ForEach(additional) { field($0, values: $extra) }
                        }
                    }
                } else if !driver.isEmpty && error == nil {
                    ProgressView().controlSize(.small)
                }
            }
            .formStyle(.grouped)
            if let error {
                Text(L(error)).font(.callout).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.bottom, 8)
            }
            Divider()
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { Task { await save() } }
                    .keyboardShortcut(.defaultAction).disabled(busy || info == nil)
            }.padding(16)
        }
        .frame(width: 560, height: 555)
        .task {
            do {
                guard let api = model.api else { return }
                if let existing {
                    drivers = [existing.driver]
                    driver = existing.driver
                } else {
                    drivers = try await api.value("admin/driver/names", as: [String].self).sorted()
                }
            } catch { self.error = error.localizedDescription }
        }
        .task(id: driver) { await loadDriver() }
    }

    @ViewBuilder private func field(_ field: DriverField, values: Binding<[String: JSONValue]>) -> some View {
        let label = L(title(field.name))
        let current = Binding(
            get: { values.wrappedValue[field.name] ?? field.initial },
            set: { values.wrappedValue[field.name] = $0 }
        )
        let text = Binding(get: { current.wrappedValue.string }, set: { current.wrappedValue = .string($0) })
        Group {
            if field.type == "bool" {
                Toggle(label, isOn: Binding(get: { current.wrappedValue.flag }, set: { current.wrappedValue = .bool($0) }))
            } else if field.type == "number" {
                TextField(label, value: Binding(get: { current.wrappedValue.int ?? 0 },
                                                set: { current.wrappedValue = .integer($0) }), format: .number.grouping(.never))
            } else if !field.choices.isEmpty {
                Picker(label, selection: text) {
                    if !field.choices.contains(text.wrappedValue) { Text(text.wrappedValue.isEmpty ? L("默认") : text.wrappedValue).tag(text.wrappedValue) }
                    ForEach(field.choices, id: \.self) { Text(L(title($0))).tag($0) }
                }
            } else if field.secret {
                SecureField(label, text: text)
            } else {
                TextField(label, text: text, axis: field.type == "text" ? .vertical : .horizontal)
            }
        }
        .help(field.help ?? field.name)
    }

    private func loadDriver() async {
        info = nil
        error = nil
        guard !driver.isEmpty, let api = model.api else { return }
        do {
            let schema = try await api.value("admin/driver/info", as: DriverInfo.self, query: [.init(name: "driver", value: driver)])
            var record: [String: JSONValue] = [:]
            if let existing {
                record = try await api.value("admin/storage/get", as: [String: JSONValue].self,
                                             query: [.init(name: "id", value: String(existing.id))])
            }
            guard !Task.isCancelled else { return }
            let addition = Data((record.removeValue(forKey: "addition")?.string ?? "{}").utf8)
            let additionalValues = (try? JSONDecoder().decode([String: JSONValue].self, from: addition)) ?? [:]
            common = Dictionary(uniqueKeysWithValues: schema.common.map { ($0.name, $0.initial) }).merging(record) { _, value in value }
            extra = Dictionary(uniqueKeysWithValues: (schema.additional ?? []).map { ($0.name, $0.initial) })
                .merging(additionalValues) { _, value in value }
            info = schema
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    private func save() async {
        guard let api = model.api, let info else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            guard let path = common["mount_path"]?.string, !(try CloudPath.parts(path)).isEmpty else {
                throw DesktopError.message("请填写存储挂载路径，例如 /百度网盘。")
            }
            let required = info.common.filter { $0.required == true && common[$0.name]?.string.isEmpty != false }
                + (info.additional ?? []).filter { $0.required == true && extra[$0.name]?.string.isEmpty != false }
            if let field = required.first { throw DesktopError.message("请填写「\(title(field.name))」。") }
            var body = common
            body["driver"] = .string(driver)
            body["mount_details"] = nil
            body["addition"] = .string(String(decoding: try JSONEncoder().encode(extra), as: UTF8.self))
            try await api.mutate(existing == nil ? "admin/storage/create" : "admin/storage/update", body)
            model.loadStorages()
            model.loadFiles(force: true)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    private func driverName(_ name: String) -> String {
        name == "BaiduNetdisk" ? "百度网盘" : name == "Local" ? "本地存储" : name
    }

    private func title(_ name: String) -> String {
        [
            "mount_path": "挂载路径", "order": "排序", "remark": "备注", "cache_expiration": "缓存时间（分钟）",
            "web_proxy": "网页代理", "webdav_policy": "WebDAV 策略", "root_folder_path": "根文件夹路径",
            "refresh_token": "刷新令牌", "client_id": "Client ID", "client_secret": "Client Secret",
            "use_online_api": "使用在线 API", "native_proxy": "本机代理", "302_redirect": "302 重定向",
            "use_proxy_url": "代理 URL"
        ][name] ?? name.replacingOccurrences(of: "_", with: " ")
    }
}
