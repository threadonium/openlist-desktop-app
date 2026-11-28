import AppKit
import DesktopCore
import Quartz
import SwiftUI

private struct FilePrompt: Identifiable {
    let id = UUID()
    let operation: FileOperation
    let names: [String]
    let initial: String
}

struct FileBrowser: View {
    @ObservedObject var model: AppModel
    let mount: (String) -> Void
    let service: () -> Void
    @ViewState private var selection = Set<String>()
    @ViewState private var filter = ""
    @ViewState private var inspector = false
    @ViewState private var prompt: FilePrompt?
    @ViewState private var dropping = false

    private var displayed: [CloudItem] {
        model.items.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }
    }
    private var selected: CloudItem? { model.items.first { selection.contains($0.id) } }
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
            content
            Divider()
            HStack {
                Text(selection.isEmpty ? "\(displayed.count) 项" : "已选择 \(selection.count) 项")
                Spacer()
                if model.loadingFiles { ProgressView().controlSize(.small) }
                if let active = model.transferring.first(where: { $0.status == "进行中" }) {
                    Text("\(active.action) \(active.name)").lineLimit(1)
                    if let fraction = active.fraction { ProgressView(value: fraction).frame(width: 80) }
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 18).padding(.vertical, 8)
        }
        .inspector(isPresented: $inspector) { fileDetails.inspectorColumnWidth(min: 188, ideal: 215, max: 270) }
        .sheet(item: $prompt) { sheet in
            FilePromptSheet(prompt: sheet) { value in
                Task { await model.editFiles(sheet.operation, names: sheet.names, input: value) }
            }
        }
        .onChange(of: model.path) { _, _ in filter = ""; selection = [] }
    }

    private var navigationBar: some View {
        HStack(spacing: 10) {
            Button {
                let path = (try? CloudPath.parts(model.path)) ?? []
                model.go("/" + path.dropLast().joined(separator: "/"))
            } label: { Label("返回上一级", systemImage: "chevron.left") }
            .labelStyle(.iconOnly).disabled(model.path == "/")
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
                TextField("筛选当前目录", text: $filter).textFieldStyle(.plain)
                if !filter.isEmpty {
                    Button { filter = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
            .frame(width: 145)
            Menu {
                Button("新建文件夹…") { show(.create) }.disabled(!canWrite)
                Button("挂载此目录…") { mount(model.path) }.disabled(!model.available)
            } label: { Image(systemName: "ellipsis.circle") }.fixedSize().help("目录操作")
        }
        .font(.callout).padding(.horizontal, 16).padding(.vertical, 8)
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
                if let error = model.fileError { Text(error).lineLimit(3) }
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
                    Label(item.name, systemImage: item.isDir ? "folder.fill" : "doc")
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(item.isDir ? Color.accentColor : .primary)
                        .lineLimit(1)
                }
                TableColumn("大小") { item in
                    Text(item.isDir ? "—" : ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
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
                Button("下载…") { Task { await model.download(item, preview: false) } }
            }
        }
        if !items.isEmpty, model.account != nil {
            let editable = items.allSatisfy {
                (try? CloudPath.child($0.name, of: model.path)).map(model.canWrite) == true
            }
            Divider()
            if items.count == 1 { Button("重命名…") { show(.rename, ids) }.disabled(!editable) }
            Button("移动…") { show(.move, ids) }.disabled(!editable)
            Button("复制…") { show(.copy, ids) }
            Button("删除…", role: .destructive) { show(.delete, ids) }.disabled(!editable)
        }
        if items.isEmpty && canWrite { Button("新建文件夹…") { show(.create) } }
    }

    @ViewBuilder private var fileDetails: some View {
        if let item = selected {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: item.isDir ? "folder.fill" : "doc")
                    .font(.system(size: 35)).foregroundStyle(Color.accentColor)
                Text(item.name).font(.headline).textSelection(.enabled)
                LabeledContent("类型", value: item.isDir ? "文件夹" : "文件")
                if !item.isDir { LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)) }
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
        let names = displayed.filter { ids.contains($0.id) }.map(\.name)
        let initial = operation == .rename ? (names.first ?? "") : (operation == .move || operation == .copy ? model.path : "")
        prompt = FilePrompt(operation: operation, names: names, initial: initial)
    }

    private func open(_ item: CloudItem) {
        if item.isDir {
            if let path = try? CloudPath.child(item.name, of: model.path) { model.go(path) }
        } else { Task { await model.download(item, preview: true) } }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(prompt.operation.rawValue).font(.title2.weight(.semibold))
            if prompt.operation == .delete {
                Text("从 OpenList 删除这 \(prompt.names.count) 项？").foregroundStyle(.secondary)
            } else {
                TextField(prompt.operation == .copy || prompt.operation == .move ? "目标目录绝对路径" : "名称", text: $value)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(prompt.operation.rawValue, role: prompt.operation == .delete ? .destructive : nil) {
                    apply(value)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(value.isEmpty && prompt.operation != .delete)
            }
        }
        .padding(22).frame(width: 370)
        .onAppear { value = prompt.initial }
    }
}

@MainActor
final class PreviewPanel: NSObject, NSWindowDelegate {
    static let shared = PreviewPanel()
    private var window: NSWindow?
    private var location: URL?
    private var externalFolders: Set<URL> = []

    var protectedFolders: Set<URL> {
        guard let location else { return externalFolders }
        return externalFolders.union([location.deletingLastPathComponent().resolvingSymlinksInPath()])
    }

    func show(_ url: URL) {
        window?.close()
        guard let view = QLPreviewView(frame: NSRect(x: 0, y: 0, width: 720, height: 525), style: .normal) else {
            if NSWorkspace.shared.open(url) {
                externalFolders.insert(url.deletingLastPathComponent().resolvingSymlinksInPath())
            }
            return
        }
        view.previewItem = url as NSURL
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = view
        window.title = url.lastPathComponent
        window.center()
        window.makeKeyAndOrderFront(nil)
        location = url
        self.window = window
    }

    func windowWillClose(_ notification: Notification) {
        if let location { try? FileManager.default.removeItem(at: location.deletingLastPathComponent()) }
        location = nil
        window = nil
    }
}
