import CryptoKit
import Foundation
import IOKit
import SystemConfiguration

/// Who this Mac is, so each Mac's backups go in their own folder in Google Drive.
enum ThisMac {
    /// The name set in System Settings › General › Sharing, such as "Chase's MacBook Pro".
    static var name: String {
        let name = SCDynamicStoreCopyComputerName(nil, nil) as String?
        guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return "Mac" }
        return name
    }

    /// A stable ID for this Mac. It comes from the hardware UUID, so reinstalling FolderVault or
    /// renaming the Mac finds the same folder in Drive. It's hashed, so the hardware UUID itself
    /// is never sent anywhere.
    static let id: String = {
        let source = hardwareUUID ?? savedFallbackID
        let digest = SHA256.hash(data: Data("FolderVault computer \(source)".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }()

    private static var hardwareUUID: String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)
        return value?.takeRetainedValue() as? String
    }

    /// Used only if the hardware UUID can't be read.
    private static var savedFallbackID: String {
        let key = "computerID"
        if let saved = UserDefaults.standard.string(forKey: key) { return saved }
        let new = UUID().uuidString
        UserDefaults.standard.set(new, forKey: key)
        return new
    }
}
