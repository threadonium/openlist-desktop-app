import AppKit
import DesktopCore
import Quartz
import SwiftUI

@MainActor
final class PreviewPanel: NSObject, NSWindowDelegate {
    static let shared = PreviewPanel()

    private var window: PreviewWindow?
    private var task: Task<Void, Never>?
    private var active: UUID?
    private var key: String?
    private var location: URL?
    private var quickLook: QLPreviewView?
    private var download: (() -> Void)?
    private let state = PreviewState()

    var protectedFolders: Set<URL> {
        guard let location else { return [] }
        return [location.deletingLastPathComponent().resolvingSymlinksInPath()]
    }

    func present(_ item: CloudItem, key: String, toggle: Bool, limit: Int64, download: @escaping () -> Void,
                 prepare: @escaping (UUID) async -> Void) {
        if self.key == key, window != nil {
            if toggle { close() }
            else { window?.makeKeyAndOrderFront(nil) }
            return
        }
        close()
        let request = UUID()
        active = request
        self.key = key
        self.download = download
        state.message = nil
        state.bytes = 0
        state.total = nil
        let window = PreviewWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 525),
                                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = item.name
        window.minSize = NSSize(width: 360, height: 235)
        window.contentView = NSHostingView(rootView: PreviewLoading(state: state, download: { [weak self] in
            self?.save()
        }))
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)

        guard item.kind.canPreview else {
            fail("系统无法预览此文件。", request: request)
            return
        }
        guard item.size <= limit else {
            fail("文件超过快速查看的缓存上限。", request: request)
            return
        }
        task = Task { await prepare(request) }
    }

    func update(bytes: Int64, total: Int64?, request: UUID) {
        guard active == request else { return }
        state.bytes = bytes
        state.total = total
    }

    func fail(_ message: String, request: UUID) {
        guard active == request else { return }
        state.message = message
    }

    func show(_ url: URL, request: UUID) -> Bool {
        guard active == request, let window,
              let view = QLPreviewView(frame: window.contentView?.bounds ?? .zero, style: .normal) else { return false }
        view.shouldCloseWithWindow = false
        view.previewItem = url as NSURL
        let footer = NSHostingView(rootView: HStack {
            Spacer()
            Button(L("下载…")) { [weak self] in self?.save() }
        }.padding(8))
        let container = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        footer.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        container.addSubview(footer)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.leftAnchor.constraint(equalTo: container.leftAnchor),
            view.rightAnchor.constraint(equalTo: container.rightAnchor),
            view.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leftAnchor.constraint(equalTo: container.leftAnchor),
            footer.rightAnchor.constraint(equalTo: container.rightAnchor),
            footer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 42)
        ])
        quickLook = view
        window.contentView = container
        location = url
        return true
    }

    func close() { window?.close() }

    private func save() {
        let action = download
        close()
        action?()
    }

    func windowWillClose(_ notification: Notification) {
        task?.cancel()
        task = nil
        quickLook?.close()
        quickLook = nil
        if let location { try? FileManager.default.removeItem(at: location.deletingLastPathComponent()) }
        location = nil
        key = nil
        active = nil
        download = nil
        window = nil
    }
}

private final class PreviewWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           event.keyCode == 53 || event.keyCode == 49 {
            if !event.isARepeat { close() }
            return
        }
        super.sendEvent(event)
    }
}

private final class PreviewState: ObservableObject {
    @Published var message: String?
    @Published var bytes: Int64 = 0
    @Published var total: Int64?
}

private struct PreviewLoading: View {
    @ObservedObject var state: PreviewState
    let download: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            if let message = state.message {
                Image(systemName: "doc.badge.ellipsis").font(.largeTitle).foregroundStyle(.secondary)
                Text(L(message)).font(.headline)
            } else {
                Text(L("正在准备快速查看…")).font(.headline)
                if let total = state.total, total > 0 {
                    ProgressView(value: min(Double(state.bytes), Double(total)), total: Double(total)).frame(width: 220)
                } else { ProgressView().controlSize(.small) }
                if state.bytes > 0 { Text(formatBytes(state.bytes)).font(.caption).foregroundStyle(.secondary) }
            }
            Button(L("下载…"), action: download)
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
