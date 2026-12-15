// Development-only. The optional remote endpoint is fixed at signing time.
// The LAN build and local-only build use different keychain items.
import AppKit
import CryptoKit
import Security

@main
@MainActor
struct LocalAccount {
    private static let remote = Bundle.main.bundleIdentifier == "org.scrctl.dev.lan-media"
    private static let host = Bundle.main.object(forInfoDictionaryKey: "TestHost") as? String ?? ""
    private static let alias = Bundle.main.object(forInfoDictionaryKey: "TestHostKeyAlias") as? String ?? ""
    private static let name = remote ? (Bundle.main.object(forInfoDictionaryKey: "TestUser") as? String ?? "") : NSUserName()
    private static let service = remote ? "org.scrctl.dev.lan-media.\(host).\(alias)" : "org.scrctl.dev.local-media"
    private static let title = remote ? "Scrctl 跨机媒体测试" : "Scrctl 本机媒体测试"
    private static var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: name]
    }

    private static func verifyBundle() -> Bool {
        guard let path = Bundle.main.executableURL else { return false }
        for (filename, expected) in HelperHashes.files {
            let url = path.deletingLastPathComponent().appendingPathComponent(filename)
            guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe),
                  SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == expected
            else { return false }
        }
        return true
    }

    private static func remember(_ secret: Data) -> OSStatus {
        let update = [kSecValueData as String: secret]
        let result = SecItemUpdate(item as CFDictionary, update as CFDictionary)
        if result != errSecItemNotFound { return result }
        var entry = item
        entry[kSecValueData as String] = secret
        entry[kSecAttrLabel as String] = "\(title) (\(name)@\(remote ? host : "127.0.0.1"))"
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(entry as CFDictionary, nil)
    }

    private enum Test: String {
        case check = "--account-check"
        case media = "--account-media"
        case playback = "--account-playback"
    }

    private static func savedLogin(_ test: Test) -> Bool {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        guard status == errSecSuccess, var password = value as? Data else {
            print("Local test Keychain item unavailable (\(status))")
            return false
        }
        value = nil
        defer { password.resetBytes(in: 0..<password.count) }
        return run(password, test: test)
    }

    private static func run(_ secret: Data, test: Test) -> Bool {
        let user = Data(name.utf8)
        guard (1...63).contains(user.count), (1...63).contains(secret.count),
              !secret.contains(0), let path = Bundle.main.executableURL else { return false }
        let pipe = Pipe()
        let child = Process()
        child.executableURL = path.deletingLastPathComponent().appendingPathComponent("media-probe")
        if remote {
            guard !name.isEmpty, !host.isEmpty, test != .media else { return false }
            let size = CommandLine.arguments.dropFirst(2).first ?? "720p"
            guard ["720p", "1080p", "4k"].contains(size) else { return false }
            child.arguments = ["\(name)@\(host)", test == .check ? "--ssh-account-check" : "--ssh-account-playback", size]
                + (alias.isEmpty ? [] : [alias])
        } else {
            child.arguments = ["127.0.0.1", test.rawValue]
        }
        child.environment = ["PATH": "/usr/bin:/bin"]
        child.standardInput = pipe
        child.standardOutput = FileHandle.nullDevice
        // A bounded record fits in the pipe before the child starts.
        var record = Data([UInt8(user.count)])
        record.append(user)
        record.append(UInt8(secret.count))
        record.append(secret)
        defer { record.resetBytes(in: 0..<record.count) }
        do {
            try pipe.fileHandleForWriting.write(contentsOf: record)
            try pipe.fileHandleForWriting.close()
            try child.run()
            child.waitUntilExit()
            return child.terminationReason == .exit && child.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func message(_ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private static func setup() {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = remote ? "通过 SSH 验证 \(name)@\(host) 的屏幕共享登录。这次不会切换屏幕。" : "用 \(name) 登录这台 Mac 的屏幕共享（127.0.0.1）。本次只验证账户，不切换屏幕。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 40, width: 360, height: 28))
        field.placeholderString = remote ? "目标 Mac 的账户密码" : "这台 Mac 的账户密码"
        field.setAccessibilityLabel("Mac 账户密码")
        let save = NSButton(checkboxWithTitle: "记在本机钥匙串，供后续 Scrctl 测试使用", target: nil, action: nil)
        save.frame = NSRect(x: 0, y: 5, width: 360, height: 24)
        save.state = .off
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 74))
        content.addSubview(field)
        content.addSubview(save)
        alert.accessoryView = content
        alert.addButton(withTitle: "验证登录")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var password = Data(field.stringValue.utf8)
        field.stringValue = ""
        defer { password.resetBytes(in: 0..<password.count) }
        guard run(password, test: .check) else {
            message("未能验证账户，未保存。请检查屏幕共享和账户权限。")
            return
        }
        guard save.state == .on else {
            message("登录成功。本次没有写入钥匙串。")
            return
        }
        let result = remember(password)
        guard result == errSecSuccess else {
            message("登录成功，但钥匙串未保存（\(result)）。")
            return
        }
        message("登录成功。已保存到本机钥匙串。")
    }

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--forget"] {
            let result = SecItemDelete(item as CFDictionary)
            exit(result == errSecSuccess || result == errSecItemNotFound ? 0 : 1)
        }
        guard verifyBundle() else { print("Rebuild the matching test bundle"); exit(2) }
        switch args {
        case []: setup()
        case ["--check"]: exit(savedLogin(.check) ? 0 : 1)
        case ["--media"]: exit(savedLogin(.media) ? 0 : 1)
        case ["--playback"], ["--playback", "720p"], ["--playback", "1080p"], ["--playback", "4k"]: exit(savedLogin(.playback) ? 0 : 1)
        case ["--verify-bundle"]: print("Verified bundled probe and two media helpers")
        default: exit(2)
        }
    }
}
