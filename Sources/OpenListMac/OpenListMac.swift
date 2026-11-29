import AppKit
import DesktopCore
import SwiftUI

// The property wrapper is available with the Command Line Tools SDK as well as Xcode.
typealias ViewState<Value> = State<Value>

enum DesktopPage: String, CaseIterable, Identifiable {
    case files = "文件", storages = "存储", mounts = "挂载", transfers = "传输", overview = "服务总览", web = "高级管理"
    var id: Self { self }
    var icon: String {
        switch self {
        case .files: return "folder"
        case .storages: return "externaldrive"
        case .mounts: return "network"
        case .transfers: return "arrow.up.arrow.down"
        case .overview: return "waveform.path.ecg"
        case .web: return "gearshape.2"
        }
    }
}

@main
struct OpenListMac: App {
    @NSApplicationDelegateAdaptor(DesktopAppDelegate.self) private var delegate
    @AppStorage(AppLanguage.preference) private var language = AppLanguage.chinese

    private var model: AppModel { delegate.model }

    var body: some Scene {
        Window("OpenList Mac", id: "main") {
            DesktopWindow(model: model) { delegate.openWindow = $0 }.environment(\.locale, language.locale)
        }
        .defaultSize(width: 1080, height: 710)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appSettings) {
                CheckForUpdatesButton(updates: delegate.updates)
                Button(L("刷新文件列表")) { model.loadFiles(force: true) }.keyboardShortcut("r")
                Button(L("连接 OpenList…")) { model.showLogin = true }
            }
        }

        MenuBarExtra {
            DesktopMenu(model: model).environment(\.locale, language.locale)
        } label: {
            DesktopMenuLabel(model: model)
        }

        Settings {
            DesktopSettings(model: model, updates: delegate.updates).padding(20).environment(\.locale, language.locale)
        }
    }
}

@MainActor
private final class DesktopAppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    let updates = AppUpdates()
    var openWindow: OpenWindowAction?
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil)
        center.addObserver(self, selector: #selector(windowDidBecomeMain(_:)), name: NSWindow.didBecomeMainNotification, object: nil)
        updates.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard let openWindow else { return true }
        presentDesktopWindow { openWindow(id: "main") }
        return false
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window.styleMask.contains(.titled) else { return }
        // AppKit posts this notification before removing the window from the screen.
        DispatchQueue.main.async {
            let hasOpenWindow = NSApp.windows.contains {
                $0.styleMask.contains(.titled) && ($0.isVisible || $0.isMiniaturized)
            }
            if !hasOpenWindow { NSApp.setActivationPolicy(.accessory) }
        }
    }

    @objc private func windowDidBecomeMain(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window.styleMask.contains(.titled),
              NSApp.activationPolicy() != .regular else { return }
        NSApp.setActivationPolicy(.regular)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        Task {
            do {
                try await model.prepareToQuit()
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                terminating = false
                sender.reply(toApplicationShouldTerminate: false)
                let alert = NSAlert()
                alert.messageText = L("暂时无法退出 OpenList Mac")
                alert.informativeText = L(error.localizedDescription)
                alert.addButton(withTitle: L("好"))
                sender.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
        return .terminateLater
    }
}

@MainActor
private func presentDesktopWindow(_ open: () -> Void) {
    if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
    open()
    NSApp.activate()
}

private struct CheckForUpdatesButton: View {
    @ObservedObject var updates: AppUpdates

    var body: some View {
        Button(L("检查 App 更新…"), action: updates.check).disabled(!updates.canCheck)
    }
}

private struct DesktopMenuLabel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Label("OpenList Mac", systemImage: model.available ? "externaldrive.fill.badge.checkmark" : "externaldrive")
    }
}

struct DesktopMenu: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Text(L(model.status.mode))
        Button(L("打开 OpenList Mac")) {
            presentDesktopWindow { openWindow(id: "main") }
        }
        Button(L("启动服务")) { Task { await model.command(.init(.start)) } }.disabled(model.available || model.acting)
        Button(L("停止服务")) { Task { await model.command(.init(.stop)) } }
            .disabled(model.status.mode != "后台运行中" || model.acting)
        if !model.preferences.profiles.isEmpty {
            Menu(L("Finder 挂载")) {
                ForEach(model.preferences.profiles) { profile in
                    Button(profile.name) { NSWorkspace.shared.open(profile.mountURL) }
                        .disabled(model.status.mounts[profile.id]?.mounted != true)
                }
            }
        }
        Divider()
        Button(L("设置…")) { presentDesktopWindow { openSettings() } }
        Button(L("退出 OpenList Mac")) { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

struct DesktopWindow: View {
    @ObservedObject var model: AppModel
    let registerReopen: (OpenWindowAction) -> Void
    @Environment(\.openWindow) private var openWindow
    @ViewState private var page: DesktopPage?
    @ViewState private var initialPageSet = false
    @ViewState private var mountDraft: MountDraft?

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(selection: $page) {
                    Section("OpenList") {
                        ForEach(DesktopPage.allCases) { tab in
                            Label(L(tab.rawValue), systemImage: tab.icon).tag(tab)
                        }
                    }
                    if !model.preferences.profiles.isEmpty {
                        Section("Finder 位置") {
                            ForEach(model.preferences.profiles) { profile in
                                Button {
                                    if model.status.mounts[profile.id]?.mounted == true {
                                        NSWorkspace.shared.open(profile.mountURL)
                                    } else { page = .mounts }
                                } label: {
                                    Label(profile.name, systemImage: "externaldrive.connected.to.line.below")
                                        .lineLimit(1)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                Divider()
                HStack(spacing: 8) {
                    Circle().fill(model.available ? .green : .secondary.opacity(0.45)).frame(width: 7, height: 7)
                    Text(L(model.status.mode)).font(.caption.weight(.medium)).lineLimit(1)
                    Spacer()
                    if let account = model.account {
                        Menu {
                            Button("退出登录", action: model.signOut)
                        } label: {
                            Image(systemName: "person.crop.circle").help(account.username)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .accessibilityLabel(account.username)
                    } else {
                        Button("登录") { model.showLogin = true }.buttonStyle(.borderless)
                            .disabled(!model.available)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            .navigationSplitViewColumnWidth(min: 175, ideal: 205, max: 230)
        } detail: {
            switch page ?? .files {
            case .files:
                FileBrowser(model: model) { path in
                    mountDraft = MountDraft(path: path)
                } service: { page = .overview } transfers: { page = .transfers }
            case .storages:
                StorageScreen(model: model, browse: { path in
                    model.go(path); page = .files
                }, mount: { mountDraft = MountDraft(path: $0) }, web: { route in
                    model.webRoute = route; page = .web
                })
            case .mounts:
                MountScreen(model: model) { mountDraft = MountDraft(path: model.path) }
            case .transfers:
                TransferScreen(model: model)
            case .overview:
                OverviewScreen(model: model) { page = .mounts }
            case .web:
                WebScreen(model: model)
            }
        }
        .frame(minWidth: 790, minHeight: 500)
        .onAppear { registerReopen(openWindow) }
        .task {
            guard !initialPageSet else { return }
            page = model.preferences.overviewFirst ? .overview : .files
            initialPageSet = true
        }
        .sheet(isPresented: $model.showLogin) { LoginSheet(model: model) }
        .sheet(item: $mountDraft) { draft in MountSheet(model: model, initialPath: draft.path) }
        .alert(model.blockedUnmount == nil ? "OpenList Mac" : L("挂载仍被占用"),
               isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.dismissCommandError() } })) {
            if let profile = model.blockedUnmount {
                Button("强制卸载", role: .destructive) {
                    model.dismissCommandError()
                    Task { await model.command(.init(.forceUnmount, profile: profile)) }
                }
                Button("取消", role: .cancel) { model.dismissCommandError() }
            } else {
                Button("好") { model.dismissCommandError() }
            }
        } message: {
            if model.blockedUnmount != nil {
                Text(L(model.error ?? "") + " " + L("如果强制卸载，正在读取的应用可能会收到文件访问错误。"))
            } else {
                Text(L(model.error ?? ""))
            }
        }
    }
}

struct MountDraft: Identifiable {
    let id = UUID()
    let path: String
}

struct PageHeading<Trailing: View>: View {
    let title: String
    var detail: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L(title)).font(.system(size: 26, weight: .semibold)).lineLimit(1)
                if let detail { Text(L(detail)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
            trailing()
        }
        .padding(.horizontal, 24).padding(.vertical, 18)
    }
}

struct Surface<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.08))
                    .allowsHitTesting(false)
            }
    }
}

struct LoginSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var username = ""
    @ViewState private var password = ""
    @ViewState private var otp = ""
    @ViewState private var remember = false
    @ViewState private var busy = false
    @ViewState private var error: String?
    @ViewState private var showOTP = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("登录 OpenList", systemImage: "person.crop.circle.badge.checkmark")
                .font(.title2.weight(.semibold))
            Text(model.baseURL?.absoluteString ?? "").font(.callout).foregroundStyle(.secondary)
            Form {
                TextField("用户名", text: $username)
                SecureField("密码", text: $password)
                if showOTP { TextField("双因素验证码", text: $otp) }
                Toggle("保存登录状态", isOn: $remember)
            }
            if let error { Text(L(error)).foregroundStyle(.red).font(.callout) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("登录") {
                    busy = true
                    error = nil
                    Task {
                        defer { busy = false }
                        do { try await model.login(username, password, otp, remember: remember) }
                        catch {
                            if (error as? APIError)?.code == 402 { showOTP = true }
                            self.error = error.localizedDescription
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || username.isEmpty || password.isEmpty)
            }
        }
        .padding(24).frame(width: 390)
        .onAppear { remember = model.rememberLogin }
    }
}

struct DesktopSettings: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updates: AppUpdates
    @ViewState private var draft = Preferences()
    @ViewState private var showCache = false
    @AppStorage(AppLanguage.preference) private var language = AppLanguage.chinese

    var body: some View {
        Form {
            Section("使用习惯") {
                Picker("语言", selection: $language) {
                    Text(verbatim: "简体中文").tag(AppLanguage.chinese)
                    Text(verbatim: "English").tag(AppLanguage.english)
                }
                Picker("打开时显示", selection: $draft.overviewFirst) {
                    Text("文件").tag(false)
                    Text("服务总览").tag(true)
                }
                Toggle("打开 App 时启动 OpenList", isOn: $draft.startOnOpen)
                Toggle("登录 macOS 时在后台启动 OpenList", isOn: $draft.startOnLogin)
            }
            Section("退出和登录") {
                Picker("退出 App 时", selection: Binding(get: { model.quitBehavior }, set: model.setQuitBehavior)) {
                    Text("卸载 Finder 挂载并停止 OpenList").tag(QuitBehavior.stopServices)
                    Text("保留 OpenList 和 Finder 挂载").tag(QuitBehavior.keepRunning)
                }
                Text("同步退出适用于由 App 管理的 OpenList 服务。")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("保存登录状态", isOn: Binding(get: { model.rememberLogin }, set: model.setRememberLogin))
                Text("使用原生登录一次，文件和高级管理会共用登录状态。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("本机缓存") {
                Button("管理缓存…") { showCache = true }
            }
            Section("App 更新") {
                LabeledContent("当前版本", value: updates.version)
                Toggle("自动更新", isOn: Binding(get: { updates.automatic }, set: updates.setAutomatic))
                    .disabled(updates.error != nil || updates.checking)
                Text("开启后从 GitHub 下载已签名的更新，并在退出时安装。")
                    .font(.caption).foregroundStyle(.secondary)
                CheckForUpdatesButton(updates: updates)
                if let error = updates.error {
                    Text(L(error)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Section("依赖管理") {
                ForEach(AppDependency.allCases, content: dependencyRow)
                if Homebrew.detected != nil {
                    Button("检查依赖更新") { Task { await model.refreshDependencies() } }
                        .disabled(model.acting || model.brewProgress != nil)
                } else {
                    Link("获取 Homebrew", destination: URL(string: "https://brew.sh/")!)
                }
                if let progress = model.brewProgress {
                    ProgressView(progress).controlSize(.small)
                }
                if let message = model.brewMessage {
                    Text(L(message)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Section("安装位置") {
                pathPicker("OpenList", value: $draft.openlist, detected: draft.openlistPath, directory: false)
                pathPicker("rclone", value: $draft.rclone, detected: draft.rclonePath, directory: false)
                pathPicker("数据目录", value: $draft.dataDirectory, detected: draft.dataURL.path, directory: true)
            }
            HStack {
                Spacer()
                Button("保存设置") { Task { await model.save(draft) } }
                    .keyboardShortcut(.defaultAction).disabled(draft == model.preferences || model.acting)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 560)
        .sheet(isPresented: $showCache) { CacheScreen(model: model) }
        .onAppear { draft = model.preferences }
        .onChange(of: model.preferences) { old, new in
            if draft == old { draft = new }
            else {
                if draft.appCachePolicy == old.appCachePolicy { draft.appCachePolicy = new.appCachePolicy }
                for dependency in AppDependency.allCases where draft[keyPath: dependency.preference] == old[keyPath: dependency.preference] {
                    draft[keyPath: dependency.preference] = new[keyPath: dependency.preference]
                }
            }
        }
        .task { await model.refreshDependencies() }
    }

    private func dependencyRow(_ dependency: AppDependency) -> some View {
        let installed = dependency.isAvailable(in: model.preferences)
        let path = dependency.executable(in: model.preferences)
        let managed = model.brewSnapshot?.manages(dependency, path: path) == true
        let formula = model.brewSnapshot?.formula(dependency)
        return LabeledContent(dependency.title) {
            HStack {
                if !installed {
                    Text("尚未安装").foregroundStyle(.secondary)
                    if Homebrew.detected != nil {
                        Button(L(formula?.installedVersion == nil ? "安装" : "使用 Homebrew 版本")) {
                            Task { await model.changeDependency(dependency, .install) }
                        }.disabled(model.acting || model.brewProgress != nil)
                    }
                } else if managed {
                    Text(formula?.installedVersion ?? L("已安装")).foregroundStyle(.secondary)
                    if formula?.pinned == true {
                        Text("已锁定").foregroundStyle(.secondary)
                    } else if formula?.outdated == true {
                        Button(String(format: L("更新至 %@"), formula?.versions.stable ?? L("新版"))) {
                            Task { await model.changeDependency(dependency, .upgrade) }
                        }.disabled(model.acting || model.brewProgress != nil)
                    }
                } else {
                    Text(L(model.brewSnapshot == nil ? "已安装" : "自定义安装")).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func pathPicker(_ title: String, value: Binding<String>, detected: String, directory: Bool) -> some View {
        HStack {
            TextField(L(title), text: value, prompt: Text(detected.isEmpty ? L("尚未找到") : detected))
            Button("选择…") {
                let panel = NSOpenPanel()
                panel.canChooseFiles = !directory
                panel.canChooseDirectories = directory
                panel.showsHiddenFiles = true
                if panel.runModal() == .OK, let url = panel.url { value.wrappedValue = url.path }
            }
        }
    }
}
