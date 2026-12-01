import Foundation

/// Names to leave out of a backup. A pattern without a slash matches any file or folder
/// name (`*.tmp`, `node_modules`); a pattern with a slash matches a path inside the backed-up
/// folder (`Projects/*/build`). Uses shell-style wildcards.
public struct ExclusionRules: Sendable, Equatable {
    public var patterns: [String]

    /// macOS housekeeping files that never belong in a backup.
    public static let systemPatterns = [
        ".DS_Store", "._*", ".Trashes", ".Spotlight-V100", ".fseventsd", ".TemporaryItems",
        ".DocumentRevisions-V100", ".localized", "Icon\r", "*.icloud",
    ]

    public init(patterns: [String]) {
        self.patterns = patterns.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    public static func withSystemPatterns(_ extra: [String]) -> ExclusionRules {
        ExclusionRules(patterns: systemPatterns + extra)
    }

    public func excludes(name: String, relativePath: String) -> Bool {
        patterns.contains { pattern in
            pattern.contains("/")
                ? fnmatch(pattern, relativePath, 0) == 0
                : fnmatch(pattern, name, 0) == 0
        }
    }
}

public struct LocalFileInfo: Sendable, Hashable {
    public var size: Int64
    public var modified: Date

    public init(size: Int64, modified: Date) {
        self.size = size
        self.modified = modified
    }
}

/// What's in a source folder right now, keyed by path relative to it.
public struct LocalSnapshot: Sendable, Equatable {
    /// Relative folder paths, including "" for the source folder itself.
    public var folders: Set<String>
    public var files: [String: LocalFileInfo]
    /// Items that couldn't be read (for example, no permission).
    public var warnings: [String]

    public init(folders: Set<String> = [""], files: [String: LocalFileInfo] = [:], warnings: [String] = []) {
        self.folders = folders
        self.files = files
        self.warnings = warnings
    }

    public var totalBytes: Int64 { files.values.reduce(0) { $0 + $1.size } }
}

public enum BackupPath {
    /// Paths are compared in Unicode composed form, because the Mac and Drive can
    /// store accented names differently.
    public static func normalize(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping
    }

    public static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    public static func name(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    public static func join(_ parent: String, _ name: String) -> String {
        parent.isEmpty ? name : "\(parent)/\(name)"
    }

    public static func depth(of path: String) -> Int {
        path.isEmpty ? 0 : path.split(separator: "/").count
    }

    /// True if `path` is inside `folder` (not equal to it).
    public static func isInside(_ path: String, folder: String) -> Bool {
        folder.isEmpty ? !path.isEmpty : path.hasPrefix(folder + "/")
    }
}

public enum LocalScanner {
    /// Walks `root`, skipping symbolic links and excluded names. Package bundles
    /// (like .app or .photoslibrary) are treated as folders, since Drive has no bundles.
    public static func scan(root: URL, rules: ExclusionRules) -> LocalSnapshot {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let rootComponents = resolvedRoot.pathComponents
        var snapshot = LocalSnapshot()
        var warnings: [String] = []

        let enumerator = FileManager.default.enumerator(at: resolvedRoot, includingPropertiesForKeys: keys, options: []) { url, error in
            warnings.append("Couldn't read “\(url.lastPathComponent)”: \(error.localizedDescription)")
            return true
        }

        while let url = enumerator?.nextObject() as? URL {
            let components = url.standardizedFileURL.pathComponents
            guard components.count > rootComponents.count else { continue }
            let relative = BackupPath.normalize(components[rootComponents.count...].joined(separator: "/"))
            let name = BackupPath.name(of: relative)
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }

            if rules.excludes(name: name, relativePath: relative) || values.isSymbolicLink == true {
                if values.isDirectory == true { enumerator?.skipDescendants() }
                continue
            }
            if values.isDirectory == true {
                snapshot.folders.insert(relative)
            } else if values.isRegularFile == true {
                snapshot.files[relative] = LocalFileInfo(
                    size: Int64(values.fileSize ?? 0),
                    modified: values.contentModificationDate ?? .distantPast
                )
            }
        }
        snapshot.warnings = warnings
        return snapshot
    }
}
