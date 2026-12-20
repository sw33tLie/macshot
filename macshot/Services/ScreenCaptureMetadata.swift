import Foundation

/// Marks a saved image the way macOS's own screenshot tool does
/// (`kMDItemIsScreenCapture`), so Spotlight ("kind:screenshot"), Finder smart
/// folders and screenshot organizers recognize macshot captures.
///
/// The attribute is written to the staged file before the atomic publish
/// (`rename` keeps extended attributes), so a folder watcher never sees the
/// file without it. Marking is best-effort: a failure never fails the save.
enum ScreenCaptureMetadata {
    static let userDefaultsKey = "markSavedImagesAsScreenshots"
    nonisolated static let attributeName = "com.apple.metadata:kMDItemIsScreenCapture"

    /// On unless the user turned it off.
    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: userDefaultsKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: userDefaultsKey) }
    }

    /// Adds the screenshot attribute to the file at `url`. Returns whether it was written.
    @discardableResult
    nonisolated static func mark(_ url: URL) -> Bool {
        // Same encoding macOS uses: a binary plist holding `true`.
        guard let value = try? PropertyListSerialization.data(fromPropertyList: true, format: .binary, options: 0)
        else { return false }
        let status = value.withUnsafeBytes { bytes in
            url.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return setxattr(path, attributeName, bytes.baseAddress, bytes.count, 0, 0)
            }
        }
        return status == 0
    }

    /// Whether the file at `url` carries the screenshot attribute set to `true`.
    nonisolated static func isMarked(_ url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            let size = getxattr(path, attributeName, nil, 0, 0, 0)
            guard size > 0 else { return false }
            var buffer = [UInt8](repeating: 0, count: size)
            guard getxattr(path, attributeName, &buffer, size, 0, 0) == size else { return false }
            let value = try? PropertyListSerialization.propertyList(from: Data(buffer), options: [], format: nil)
            return (value as? Bool) == true
        }
    }
}
