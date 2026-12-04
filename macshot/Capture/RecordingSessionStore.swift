import Foundation

/// Original takes live outside temporary storage. Saving, closing an editor,
/// launch cleanup, and a failed export must not delete the only recording.
struct RecordingSessionStore: Sendable {
    let directoryURL: URL
    let mediaURL: URL
    private let createdAt: Date

    #if VIDEO_EDITOR_PROBE
    /// The isolated UI probe points the recording library at its fixtures.
    nonisolated(unsafe) static var probeRoot: URL?
    #endif

    nonisolated static var rootURL: URL {
        #if VIDEO_EDITOR_PROBE
        if let probeRoot { return probeRoot }
        #endif
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("com.sw33tlie.macshot/Recordings", isDirectory: true)
    }

    nonisolated static func owns(_ url: URL, root: URL = Self.rootURL) -> Bool {
        url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(
            root.resolvingSymlinksInPath().standardizedFileURL.path + "/")
    }

    nonisolated init(filename: String, root: URL = Self.rootURL) throws {
        directoryURL = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        // Configuration can also come from an internal driver. Treat its name
        // as a display name, never as a relative path outside this session.
        let cleaned = FilenameSanitizer.sanitize(filename)
        let name = cleaned.isEmpty ? "Recording" : cleaned
        mediaURL = directoryURL.appendingPathComponent(name + ".mp4")
        createdAt = Date()
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        do { try update(status: "recording", error: nil) }
        catch {
            try? FileManager.default.removeItem(at: directoryURL)
            throw error
        }
    }

    /// The small, versioned property list remains readable even if a new
    /// version adds fields. Media never depends on successfully decoding it.
    nonisolated func update(status: String, error: Error?) throws {
        var metadata: [String: Any] = ["version": 1, "createdAt": createdAt,
            "filename": mediaURL.lastPathComponent, "status": status]
        if let error = error { metadata["error"] = error.localizedDescription }
        let data = try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
        try data.write(to: directoryURL.appendingPathComponent("session.plist"), options: .atomic)
    }

    /// Only startup cancellation before any media file exists may remove an
    /// empty session. Once bytes exist, retain them for recovery.
    nonisolated func removeIfEmpty() {
        guard !FileManager.default.fileExists(atPath: mediaURL.path) else { return }
        try? FileManager.default.removeItem(at: directoryURL)
    }

    static let supportedVideoExtensions: Set<String> = ["mp4", "mov", "webm"]

    /// Scans `root` for finished recording sessions (skipping any active recording
    /// still in progress) and returns them newest-first.
    nonisolated static func listCompletedRecordings(in root: URL = Self.rootURL) -> [RecordingHistoryItem] {
        let fm = FileManager.default
        guard let sessionDirs = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var items: [RecordingHistoryItem] = []
        for dir in sessionDirs {
            let id = dir.lastPathComponent
            guard UUID(uuidString: id) != nil else { continue }
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }

            var plistFilename: String?
            var plistCreatedAt: Date?
            let plistURL = dir.appendingPathComponent("session.plist")
            if let data = try? Data(contentsOf: plistURL),
               let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                if (dict["status"] as? String) == "recording" {
                    continue
                }
                if let name = dict["filename"] as? String, !name.isEmpty {
                    plistFilename = name
                }
                if let date = dict["createdAt"] as? Date,
                   date.timeIntervalSinceReferenceDate.isFinite,
                   date >= .distantPast, date <= .distantFuture {
                    plistCreatedAt = date
                }
            }

            let mediaURL: URL?
            if let name = plistFilename {
                let candidate = dir.appendingPathComponent(name)
                if fm.fileExists(atPath: candidate.path),
                   Self.supportedVideoExtensions.contains(candidate.pathExtension.lowercased()) {
                    mediaURL = candidate
                } else {
                    mediaURL = nil
                }
            } else {
                mediaURL = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))?
                    .first { Self.supportedVideoExtensions.contains($0.pathExtension.lowercased()) }
            }

            guard let resolvedURL = mediaURL else { continue }
            let values = try? resolvedURL.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
            guard (values?.fileSize ?? 0) > 0 else { continue }

            let timestamp = plistCreatedAt
                ?? values?.creationDate
                ?? values?.contentModificationDate
                ?? Date(timeIntervalSince1970: 0)

            items.append(RecordingHistoryItem(
                id: id,
                sessionDirectoryURL: dir,
                mediaURL: resolvedURL,
                fileExtension: resolvedURL.pathExtension.lowercased(),
                timestamp: timestamp
            ))
        }

        return items.sorted { $0.timestamp > $1.timestamp }
    }

    /// Deletes a recording session folder owned by `root`.
    @discardableResult
    nonisolated static func deleteRecording(sessionDirectoryURL: URL, root: URL = Self.rootURL) -> Bool {
        guard owns(sessionDirectoryURL, root: root),
              UUID(uuidString: sessionDirectoryURL.lastPathComponent) != nil else { return false }
        do {
            try FileManager.default.removeItem(at: sessionDirectoryURL)
            return true
        } catch {
            return false
        }
    }
}

struct RecordingHistoryItem: Sendable, Equatable {
    let id: String
    let sessionDirectoryURL: URL
    let mediaURL: URL
    let fileExtension: String
    let timestamp: Date
}
