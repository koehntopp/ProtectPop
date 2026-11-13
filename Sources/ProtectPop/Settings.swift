import AppKit
import Foundation
import Security
import ServiceManagement
import SwiftUI

enum Detection: String, CaseIterable, Identifiable {
    case motion, person, vehicle, animal, package, ring
    var id: String { rawValue }
}

struct Camera: Identifiable, Hashable {
    let id: String
    let name: String
    let stream: URL?
}

func log(_ s: String) { FileHandle.standardError.write(Data("[ProtectPop] \(s)\n".utf8)) }

@MainActor
final class Settings: ObservableObject {
    static let shared = Settings()
    static let systemSounds: [String] =
        ((try? FileManager.default.contentsOfDirectory(atPath: "/System/Library/Sounds")) ?? [])
            .filter { $0.hasSuffix(".aiff") }.map { ($0 as NSString).deletingPathExtension }.sorted()

    private let d = UserDefaults.standard

    @Published var host: String { didSet { d.set(host, forKey: "host") } }
    @Published var apiKey: String { didSet { Keychain.set(apiKey) } }
    /// "camId:detection" entries that trigger a popup.
    @Published var rules: Set<String> { didSet { d.set(Array(rules), forKey: "rules") } }
    @Published var autoCloseSeconds: Double { didSet { d.set(autoCloseSeconds, forKey: "autoClose") } }
    /// System sound name, "" = no beep.
    @Published var beepSound: String { didSet { d.set(beepSound, forKey: "beep") } }
    @Published var muted: Bool { didSet { d.set(muted, forKey: "muted") } }
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var launchError = ""
    @Published var cameras: [Camera] = []
    @Published var status = "Not connected" { didSet { log(status) } }

    init() {
        host = d.string(forKey: "host") ?? ""
        // One-time migration from the earlier file-based setup.
        let legacy = (try? String(contentsOfFile: NSHomeDirectory() + "/.config/protectpop/apikey", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stored = Keychain.get()
        let key = stored ?? legacy ?? ""
        if stored == nil { Keychain.set(key) }
        apiKey = key
        rules = Set(d.stringArray(forKey: "rules") ?? [])
        let ac = d.object(forKey: "autoClose") as? Double
        autoCloseSeconds = ac ?? 30
        beepSound = d.string(forKey: "beep") ?? ""
        muted = d.bool(forKey: "muted")
    }

    func binding(_ cam: Camera, _ det: Detection) -> Binding<Bool> {
        let key = "\(cam.id):\(det.rawValue)"
        return Binding(
            get: { self.rules.contains(key) },
            set: { on in
                if on { self.rules.insert(key) } else { self.rules.remove(key) }
            })
    }

    func matches(camera: String, detection: Detection) -> Bool {
        rules.contains("\(camera):\(detection.rawValue)")
    }

    /// Login-item state lives in the system, not in UserDefaults.
    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            launchError = ""
        } catch {
            launchError = error.localizedDescription
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func beep() {
        guard !beepSound.isEmpty else { return }
        NSSound(named: NSSound.Name(beepSound))?.play()
    }
}

enum Keychain {
    private static let q: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "ProtectPop",
        kSecAttrAccount as String: "api-key",
    ]

    static func get() -> String? {
        var out: CFTypeRef?
        let r = SecItemCopyMatching(q.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &out)
        guard r == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String) {
        SecItemDelete(q as CFDictionary)
        guard !value.isEmpty else { return }
        SecItemAdd(q.merging([kSecValueData as String: Data(value.utf8)]) { $1 } as CFDictionary, nil)
    }
}
