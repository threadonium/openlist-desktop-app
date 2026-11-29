import AppKit
import DesktopCore
import SwiftUI
import UniformTypeIdentifiers

enum FileKind: String {
    case directory = "文件夹", document = "文档", spreadsheet = "表格", presentation = "演示文稿"
    case pdf = "PDF", image = "图片", audio = "音频", video = "视频", archive = "压缩包", other = "普通文件"

    var icon: String {
        switch self {
        case .directory: return "folder.fill"
        case .document: return "doc.text"
        case .spreadsheet: return "tablecells"
        case .presentation: return "play.rectangle"
        case .pdf: return "doc.richtext"
        case .image: return "photo"
        case .audio: return "waveform"
        case .video: return "film"
        case .archive: return "archivebox"
        case .other: return "doc"
        }
    }

    var canPreview: Bool {
        switch self {
        case .document, .spreadsheet, .presentation, .pdf, .image, .audio, .video: return true
        case .directory, .archive, .other: return false
        }
    }
}

extension CloudItem {
    var kind: FileKind {
        if isDir { return .directory }
        let ext = (name as NSString).pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)
        if type?.conforms(to: .pdf) == true { return .pdf }
        if type?.conforms(to: .image) == true { return .image }
        if type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true { return .video }
        if type?.conforms(to: .audio) == true { return .audio }
        if type?.conforms(to: .spreadsheet) == true || ["xls", "xlsx", "numbers", "csv", "ods"].contains(ext) { return .spreadsheet }
        if type?.conforms(to: .presentation) == true || ["ppt", "pptx", "key", "odp"].contains(ext) { return .presentation }
        if type?.conforms(to: .text) == true || ["doc", "docx", "pages", "odt"].contains(ext) { return .document }
        if type?.conforms(to: .archive) == true || ["zip", "7z", "rar", "tar", "gz"].contains(ext) { return .archive }
        return .other
    }
}

@MainActor
enum FilePasteboard {
    private static let cloud = NSPasteboard.PasteboardType("local.openlist.mac.cloud-selection")

    static var cloudSelection: CloudSelection? {
        guard let data = NSPasteboard.general.data(forType: cloud) else { return nil }
        return try? JSONDecoder().decode(CloudSelection.self, from: data)
    }

    static var localFiles: [URL] {
        NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    static func copy(_ selection: CloudSelection) {
        guard let data = try? JSONEncoder().encode(selection) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setData(data, forType: cloud)
    }

    static func copyPaths(_ paths: [String]) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(paths.joined(separator: "\n"), forType: .string)
    }
}

enum FileShortcut {
    case copy, paste, movePaste, paths, delete, back, forward, up, preview, open, rename, selectAll, find, newFolder

    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        switch (flags, key, event.keyCode) {
        case (.command, "c", _): self = .copy
        case (.command, "v", _): self = .paste
        case ([.command, .option], "v", _): self = .movePaste
        case ([.command, .option], "c", _): self = .paths
        case (.command, _, 51): self = .delete
        case (.command, "[", _): self = .back
        case (.command, "]", _): self = .forward
        case (.command, _, 126): self = .up
        case ([], _, 49): self = .preview
        case (.command, "o", _), (.command, _, 125): self = .open
        case ([], _, 36), ([], _, 76): self = .rename
        case (.command, "a", _): self = .selectAll
        case (.command, "f", _): self = .find
        case ([.command, .shift], "n", _): self = .newFolder
        default: return nil
        }
    }
}

struct FileKeyMonitor: NSViewRepresentable {
    let handle: (FileShortcut) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView {
        let anchor = NSView()
        let coordinator = context.coordinator
        coordinator.handle = handle
        coordinator.token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak anchor, weak coordinator] event in
            guard let anchor, let window = anchor.window, let coordinator, window.isKeyWindow,
                  (event.window ?? NSApp.keyWindow) === window,
                  window.attachedSheet == nil, NSApp.modalWindow == nil,
                  let key = FileShortcut(event: event) else { return event }
            var view = window.firstResponder as? NSView
            while let responder = view {
                if responder is NSTextView || responder is NSTextField { return event }
                if let list = responder as? NSTableView {
                    // SwiftUI may use NSOutlineView for both the file table and the sidebar.
                    let viewport = list.enclosingScrollView ?? list
                    let center = NSPoint(x: viewport.bounds.midX, y: viewport.bounds.midY)
                    guard anchor.bounds.contains(viewport.convert(center, to: anchor)) else { return event }
                }
                if responder is NSButton, key == .preview || key == .rename { return event }
                view = responder.superview
            }
            if event.isARepeat {
                // Prevent repeated mutations and preview toggles while a key is held down.
                switch key {
                case .back, .forward, .up: break
                default: return nil
                }
            }
            return coordinator.handle?(key) == true ? nil : event
        }
        return anchor
    }

    func updateNSView(_ view: NSView, context: Context) { context.coordinator.handle = handle }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let token = coordinator.token { NSEvent.removeMonitor(token) }
        coordinator.token = nil
    }

    final class Coordinator {
        var token: Any?
        var handle: ((FileShortcut) -> Bool)?
    }
}

struct CloudDestinationSheet: View {
    @ObservedObject var model: AppModel
    let selection: CloudSelection
    let operation: FileOperation
    let apply: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var directory = "/"
    @ViewState private var loaded: String?
    @ViewState private var folders: [CloudItem] = []
    @ViewState private var error: String?
    @ViewState private var retry = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(operation == .move ? L("移动到…") : L("复制到…")).font(.title2.weight(.semibold))
            HStack {
                Button {
                    if let parent = try? CloudPath.parent(directory) { directory = parent }
                } label: { Label("上一级", systemImage: "arrow.up") }.disabled(directory == "/")
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        Button("根目录") { directory = "/" }
                        let parts = (try? CloudPath.parts(directory)) ?? []
                        ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                            Button(part) { directory = "/" + parts.prefix(index + 1).joined(separator: "/") }
                        }
                    }.buttonStyle(.plain)
                }
            }
            if let error {
                ContentUnavailableView {
                    Label("无法读取目录", systemImage: "folder.badge.questionmark")
                } description: { Text(L(error)) } actions: {
                    Button("重试") { retry += 1 }
                }
            } else if loaded != directory {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if folders.isEmpty {
                ContentUnavailableView("没有子目录", systemImage: "folder")
            } else {
                List(folders) { folder in
                    if let child = try? CloudPath.child(folder.name, of: directory) {
                        Button { directory = child } label: {
                            HStack {
                                Label(folder.name, systemImage: "folder.fill")
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(invalid(child))
                    }
                }
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(operation == .move ? L("移到这里") : L("复制到这里")) {
                    let target = directory
                    dismiss()
                    apply(target)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(directory == selection.directory || invalid(directory) || loaded != directory || !model.isCurrent(selection))
            }
        }
        .padding(20).frame(width: 560, height: 450)
        .onAppear { directory = selection.directory }
        .task(id: directory + "#" + String(retry)) {
            let requested = directory
            loaded = nil
            error = nil
            guard model.isCurrent(selection), let api = model.api else {
                error = "登录状态已变化，请重新选择文件。"
                return
            }
            do {
                let listing = try await api.list(requested, force: false)
                guard !Task.isCancelled else { return }
                folders = listing.filter(\.isDir)
                loaded = requested
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func invalid(_ path: String) -> Bool {
        selection.items.contains { item in
            guard item.directory, let original = try? CloudPath.child(item.name, of: selection.directory) else { return false }
            return (try? CloudPath.isWithin(path, directory: original)) == true
        }
    }
}
