import ServiceManagement
import SwiftUI

@MainActor
final class Monitor {
    static let shared = Monitor()
    private var task: Task<Void, Never>?
    private let s = Settings.shared
    /// `--open <camera name>`: pop a camera up as soon as cameras are known (testing aid).
    var autoOpen: String?

    func start() {
        task?.cancel()
        guard !s.host.isEmpty, !s.apiKey.isEmpty else { s.status = "Set console host and API key in Settings"; return }
        task = Task { [s] in
            while !Task.isCancelled {
                do {
                    s.status = "Connecting..."
                    let client = try ProtectClient(host: s.host, key: s.apiKey)
                    try await refresh(client)
                    if let n = autoOpen, let cam = s.cameras.first(where: { $0.name == n }) {
                        autoOpen = nil
                        Popups.shared.show(cam, autoClose: s.autoCloseSeconds)
                    }
                    try await withThrowingTaskGroup(of: Void.self) { g in
                        g.addTask { @MainActor in
                            for try await (camId, det) in client.events() {
                                guard s.matches(camera: camId, detection: det),
                                      let cam = s.cameras.first(where: { $0.id == camId }) else { continue }
                                s.beep()
                                Popups.shared.show(cam, autoClose: s.autoCloseSeconds)
                            }
                        }
                        g.addTask { @MainActor in
                            let known: @Sendable () async -> [String: String] = {
                                await MainActor.run { Dictionary(uniqueKeysWithValues: s.cameras.map { ($0.id, $0.name) }) }
                            }
                            for try await _ in client.cameraChanges(known: known) { try await self.refresh(client) }
                        }
                        try await g.next()
                        g.cancelAll()
                    }
                } catch is CancellationError {
                    return
                } catch {
                    s.status = "Error: \(error.localizedDescription)"
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private func refresh(_ client: ProtectClient) async throws {
        s.cameras = try await client.cameras()
        s.status = "Connected: \(s.cameras.count) cameras"
    }
}

/// Menu bar glyph from Assets/menubar.png (copied into the bundle by build.sh); template so it follows the menu bar tint.
enum MenuIcon {
    static let image: NSImage = {
        guard let img = Bundle.main.image(forResource: "menubar") else {
            return NSImage(systemSymbolName: "video.fill", accessibilityDescription: "ProtectPop")!
        }
        img.size = NSSize(width: img.size.width / 2, height: img.size.height / 2)  // 2x asset
        img.isTemplate = true
        return img
    }()
}

struct SettingsView: View {
    @ObservedObject var s = Settings.shared

    var body: some View {
        Form {
            Section("Console") {
                TextField("Host (IP or name)", text: $s.host)
                SecureField("API key", text: $s.apiKey)
                HStack {
                    Button("Connect") { Monitor.shared.start() }
                    Text(s.status).foregroundStyle(.secondary)
                }
            }
            Section("General") {
                Toggle("Start at login", isOn: Binding(get: { s.launchAtLogin }, set: { s.setLaunchAtLogin($0) }))
                if !s.launchError.isEmpty { Text(s.launchError).foregroundStyle(.red) }
                if SMAppService.mainApp.status == .requiresApproval {
                    Text("Approve ProtectPop in System Settings > General > Login Items.").foregroundStyle(.secondary)
                }
            }
            Section("Popup") {
                Stepper("Auto-close after \(Int(s.autoCloseSeconds))s (0 = never)",
                        value: $s.autoCloseSeconds, in: 0...600, step: 5)
                Picker("Beep on event", selection: $s.beepSound) {
                    Text("None").tag("")
                    ForEach(Settings.systemSounds, id: \.self) { Text($0).tag($0) }
                }
                .onChange(of: s.beepSound) { _, _ in s.beep() }
                Toggle("Mute stream audio", isOn: $s.muted)
            }
            Section("Show popup on") {
                if s.cameras.isEmpty { Text("No cameras yet. Connect first.").foregroundStyle(.secondary) }
                ForEach(s.cameras) { cam in
                    VStack(alignment: .leading) {
                        Text(cam.name).font(.headline)
                        HStack {
                            ForEach(Detection.allCases) { d in
                                Toggle(d.rawValue, isOn: s.binding(cam, d)).toggleStyle(.checkbox)
                            }
                        }
                        if cam.stream == nil { Text("No stream available").foregroundStyle(.red) }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 700)
    }
}

@main
struct ProtectPopApp: App {
    @ObservedObject var s = Settings.shared
    @Environment(\.openWindow) private var openWindow

    init() {
        NSApplication.shared.setActivationPolicy(.accessory)
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--open"), a.count > i + 1 { Monitor.shared.autoOpen = a[i + 1] }
        Monitor.shared.start()
    }

    var body: some Scene {
        MenuBarExtra {
            Text(s.status)
            Divider()
            ForEach(s.cameras.filter { $0.stream != nil }) { cam in
                Button("Open \(cam.name)") { Popups.shared.show(cam, autoClose: s.autoCloseSeconds) }
            }
            Divider()
            Toggle("Mute audio", isOn: $s.muted)
            Button("Settings...") {
                openWindow(id: "settings")
                NSApp.activate(ignoringOtherApps: true)
            }
            Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
        } label: {
            // The label is built at launch: open Settings on first run (nothing configured) or with --settings.
            Image(nsImage: MenuIcon.image).task {
                if s.host.isEmpty || s.apiKey.isEmpty || CommandLine.arguments.contains("--settings") {
                    openWindow(id: "settings")
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
        }
        Window("ProtectPop Settings", id: "settings") { SettingsView() }
            .windowResizability(.contentSize)
    }
}
