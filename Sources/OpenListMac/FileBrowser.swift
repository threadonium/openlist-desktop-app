import AppKit
import DesktopCore
import SwiftUI

private struct FilePrompt: Identifiable {
    let id = UUID()
    let operation: FileOperation
    let selection: CloudSelection
    let initial: String
}

struct FileBrowser: View {
    @ObservedObject var model: AppModel
    let mount: (String) -> Void
    let service: () -> Void
    let transfers: () -> Void
    @ViewState private var selection = Set<String>()
    @ViewState private var filter = ""
    @ViewState private var inspector = false
    @ViewState private var prompt: FilePrompt?
    @ViewState private var dropping = false
    @ViewState private var result: String?
    @FocusState private var searching: Bool

    private var displayed: [CloudItem] {
        model.items.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }
    }
    private var selected: CloudItem? { model.items.first { selection.contains($0.id) } }
    private var selectedItems: [CloudItem] { displayed.filter { selection.contains($0.id) } }
    private var canWrite: Bool {
        (try? CloudPath.child("文件", of: model.path)).map(model.canWrite) == true
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeading(title: "文件", detail: model.account?.username ?? model.baseURL?.host) {
                HStack(spacing: 8) {
                    Button { model.loadFiles(force: true) } label: { Label("刷新", systemImage: "arrow.clockwise") }
                        .help("刷新目录").labelStyle(.iconOnly).disabled(!model.available)
                    Button { inspector.toggle() } label: { Label("详情", systemImage: "sidebar.right") }
                        .help("显示文件详情").labelStyle(.iconOnly)
                    Button { chooseUploads() } label: { Label("上传", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.borderedProminent).disabled(!canWrite)
                }
            }
            Divider()
            navigationBar
            Divider()
            if let result {
                HStack {
                    Text(L(result)).font(.callout).textSelection(.enabled)
                    Spacer()
                    Button { self.result = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("关闭结果")
                }.padding(.horizontal, 16).padding(.vertical, 8)
                Divider()
            }
            content
            Divider()
            HStack {
                Text(selection.isEmpty ? "\(displayed.count) 项" : "已选择 \(selection.count) 项")
                Spacer()
                if model.loadingFiles { ProgressView().controlSize(.small) }
                if let active = model.transferring.first(where: { $0.phase.running }) {
                    Button { transfers() } label: { Text("\(L(active.action)) \(active.name)").lineLimit(1) }.buttonStyle(.link)
                    if let fraction = active.fraction { ProgressView(value: fraction).frame(width: 80) }
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 18).padding(.vertical, 8)
        }
        .inspector(isPresented: $inspector) { fileDetails.inspectorColumnWidth(min: 188, ideal: 215, max: 270) }
        .sheet(item: $prompt) { sheet in
            if sheet.operation == .move || sheet.operation == .copy {
                CloudDestinationSheet(model: model, selection: sheet.selection, operation: sheet.operation) { value in
                    run(sheet.operation, sheet.selection, into: value)
                }
            } else {
                FilePromptSheet(prompt: sheet) { run(sheet.operation, sheet.selection, into: $0) }
            }
        }
        .background(FileKeyMonitor(handle: shortcut))
        .onChange(of: model.path) { _, _ in filter = ""; selection = [] }
        .onChange(of: filter) { _, _ in selection.formIntersection(displayed.map(\.id)) }
        .onDisappear { PreviewPanel.shared.close() }
    }

    private var navigationBar: some View {
        HStack(spacing: 10) {
            Button(action: model.goBack) { Label("后退", systemImage: "chevron.left") }
                .help("后退 (⌘[)").disabled(model.backPaths.isEmpty)
            Button(action: model.goForward) { Label("前进", systemImage: "chevron.right") }
                .help("前进 (⌘])").disabled(model.forwardPaths.isEmpty)
            Button(action: model.goUp) { Label("返回上一级", systemImage: "arrow.up") }
                .help("返回上一级 (⌘↑)").disabled(model.path == "/")
            ScrollView(.horizontal) {
                HStack(spacing: 7) {
                    Button("根目录") { model.go("/") }.buttonStyle(.plain)
                    let parts = (try? CloudPath.parts(model.path)) ?? []
                    ForEach(Array(parts.enumerated()), id: \.offset) { index, component in
                        Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(.tertiary)
                        Button(component) { model.go("/" + parts.prefix(index + 1).joined(separator: "/")) }
                            .buttonStyle(.plain)
                            .fontWeight(index == parts.count - 1 ? .semibold : .regular)
                    }
                }
                .lineLimit(1).padding(.vertical, 3)
            }
            .scrollIndicators(.hidden)
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("筛选当前目录", text: $filter).textFieldStyle(.plain).focused($searching)
                if !filter.isEmpty {
                    Button { filter = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
            .frame(width: 145)
            Menu {
                Button("新建文件夹…") { show(.create) }.disabled(!canWrite)
                Button("粘贴") { _ = paste(moving: false) }.disabled(!canWrite)
                Button("复制当前目录路径") { copyPaths([]) }
                Button("挂载此目录…") { mount(model.path) }.disabled(!model.available)
            } label: { Image(systemName: "ellipsis.circle") }.fixedSize().help("目录操作")
        }
        .font(.callout).labelStyle(.iconOnly).padding(.horizontal, 16).padding(.vertical, 8)
    }

    @ViewBuilder private var content: some View {
        if !model.available {
            ContentUnavailableView {
                Label("连接 OpenList", systemImage: "externaldrive.badge.wifi")
            } description: {
                Text("打开服务总览，检测或启动本机 OpenList。")
            } actions: { Button("服务总览", action: service) }
        } else if model.items.isEmpty && (model.fileError != nil || model.account == nil) {
            ContentUnavailableView {
                Label(model.account == nil ? "登录以查看网盘" : "无法读取目录", systemImage: "folder.badge.questionmark")
            } description: {
                if let error = model.fileError { Text(L(error)).lineLimit(3) }
            } actions: {
                if model.account == nil { Button("登录") { model.showLogin = true }.buttonStyle(.borderedProminent) }
                else { Button("重试") { model.loadFiles(force: true) } }
            }
        } else if displayed.isEmpty {
            if model.loadingFiles { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else {
                ContentUnavailableView(filter.isEmpty ? "目录为空" : "未找到匹配项",
                                       systemImage: filter.isEmpty ? "folder" : "magnifyingglass")
                    .dropDestination(for: URL.self) { urls, _ in receive(urls) } isTargeted: { dropping = $0 }
            }
        } else {
            Table(displayed, selection: $selection) {
                TableColumn("名称") { item in
                    Label(item.name, systemImage: item.kind.icon)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(item.isDir ? Color.accentColor : .primary)
                        .lineLimit(1)
                }
                TableColumn("大小") { item in
                    Text(item.isDir ? "—" : formatBytes(item.size))
                        .foregroundStyle(.secondary).monospacedDigit()
                }.width(min: 65, ideal: 85, max: 110)
                TableColumn("修改日期") { item in
                    Text(dateString(item.modified)).foregroundStyle(.secondary).lineLimit(1)
                }.width(min: 105, ideal: 155, max: 180)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                context(ids)
            } primaryAction: { ids in
                guard let item = displayed.first(where: { ids.contains($0.id) }) else { return }
                open(item)
            }
            .dropDestination(for: URL.self) { urls, _ in receive(urls) } isTargeted: { dropping = $0 }
            .overlay {
                if dropping && canWrite {
                    RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [5]))
                        .padding(4).allowsHitTesting(false)
                }
            }
        }
    }

    @ViewBuilder private func context(_ ids: Set<String>) -> some View {
        let items = displayed.filter { ids.contains($0.id) }
        if let item = items.first, items.count == 1 {
            Button(item.isDir ? "打开" : "预览") { open(item) }
            if item.isDir {
                Button("挂载到 Finder…") {
                    if let path = try? CloudPath.child(item.name, of: model.path) { mount(path) }
                }
            } else {
                Button("下载…") { Task { await model.download(item) } }
            }
        }
        if !items.isEmpty {
            Button("复制") { copy(items) }.disabled(model.account == nil)
            Button("复制路径") { copyPaths(items) }
        }
        if !items.isEmpty, model.account != nil {
            let editable = items.allSatisfy {
                (try? CloudPath.child($0.name, of: model.path)).map(model.canWrite) == true
            }
            Divider()
            if items.count == 1 { Button("重命名…") { show(.rename, ids) }.disabled(!editable) }
                Button("移动到…") { show(.move, ids) }.disabled(!editable)
                Button("复制到…") { show(.copy, ids) }
            Button("删除…", role: .destructive) { show(.delete, ids) }.disabled(!editable)
        }
        if items.isEmpty && canWrite { Button("新建文件夹…") { show(.create) } }
    }

    @ViewBuilder private var fileDetails: some View {
        if let item = selected {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: item.kind.icon)
                    .font(.system(size: 35)).foregroundStyle(Color.accentColor)
                Text(item.name).font(.headline).textSelection(.enabled)
                LabeledContent("类型", value: L(item.kind.rawValue))
                if !item.isDir { LabeledContent("大小", value: formatBytes(item.size)) }
                LabeledContent("修改日期", value: dateString(item.modified))
                Spacer()
            }
            .font(.callout).padding(16)
        } else {
            ContentUnavailableView("选择文件", systemImage: "info.circle")
        }
    }

    private func dateString(_ date: String?) -> String {
        guard let date, !date.hasPrefix("0001"), date.count >= 16 else { return "—" }
        return String(date.prefix(16)).replacingOccurrences(of: "T", with: " ")
    }

    private func show(_ operation: FileOperation, _ ids: Set<String> = []) {
        let items = displayed.filter { ids.contains($0.id) }
        guard (operation == .create || !items.isEmpty), let selection = model.selection(of: items) else { return }
        prompt = FilePrompt(operation: operation, selection: selection, initial: operation == .rename ? (items.first?.name ?? "") : "")
    }

    private func open(_ item: CloudItem) {
        if item.isDir {
            if let path = try? CloudPath.child(item.name, of: model.path) { model.go(path) }
        } else { model.preview(item, toggle: false) }
    }

    private func run(_ operation: FileOperation, _ selection: CloudSelection, into destination: String = "") {
        result = nil
        Task { result = await model.editFiles(operation, selection: selection, input: destination) }
    }

    private func copy(_ items: [CloudItem]) {
        guard !items.isEmpty, let selection = model.selection(of: items) else { return }
        FilePasteboard.copy(selection)
    }

    private func copyPaths(_ items: [CloudItem]) {
        let paths = items.compactMap { try? CloudPath.child($0.name, of: model.path) }
        FilePasteboard.copyPaths(paths.isEmpty ? [model.path] : paths)
    }

    private func paste(moving: Bool) -> Bool {
        guard canWrite else { return false }
        if let source = FilePasteboard.cloudSelection {
            guard model.isCurrent(source) else {
                result = "剪贴板中的文件属于其他 OpenList 实例或账号。"
                return true
            }
            run(moving ? .move : .copy, source, into: model.path)
            return true
        }
        if !moving, !FilePasteboard.localFiles.isEmpty { return receive(FilePasteboard.localFiles) }
        return false
    }

    private func shortcut(_ key: FileShortcut) -> Bool {
        switch key {
        case .copy: guard model.account != nil, !selectedItems.isEmpty else { return false }; copy(selectedItems)
        case .paste: return paste(moving: false)
        case .movePaste: return paste(moving: true)
        case .paths: copyPaths(selectedItems)
        case .delete: guard canWrite, !selectedItems.isEmpty else { return false }; show(.delete, selection)
        case .back: model.goBack()
        case .forward: model.goForward()
        case .up: model.goUp()
        case .preview: guard selectedItems.count == 1, let item = selectedItems.first, !item.isDir else { return false }
            model.preview(item, toggle: true)
        case .open: guard selectedItems.count == 1, let item = selectedItems.first else { return false }; open(item)
        case .rename: guard canWrite, selectedItems.count == 1 else { return false }; show(.rename, selection)
        case .selectAll: selection = Set(displayed.map(\.id))
        case .find: searching = true
        case .newFolder: guard canWrite else { return false }; show(.create)
        }
        return true
    }

    private func receive(_ urls: [URL]) -> Bool {
        guard canWrite, !urls.isEmpty else { return false }
        Task { await model.upload(urls) }
        return true
    }

    private func chooseUploads() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { _ = receive(panel.urls) }
    }
}

private struct FilePromptSheet: View {
    let prompt: FilePrompt
    let apply: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var value = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(L(prompt.operation.rawValue)).font(.title2.weight(.semibold))
            if prompt.operation == .delete {
                Text("从 OpenList 删除这 \(prompt.selection.items.count) 项？").foregroundStyle(.secondary)
            } else {
                TextField("名称", text: $value).focused($editing)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L(prompt.operation.rawValue), role: prompt.operation == .delete ? .destructive : nil) {
                    apply(value)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(value.isEmpty && prompt.operation != .delete)
            }
        }
        .padding(22).frame(width: 370)
        .onAppear {
            value = prompt.initial
            editing = prompt.operation != .delete
        }
    }
}
