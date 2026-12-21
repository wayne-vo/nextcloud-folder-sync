import Foundation

/// Folders that were deleted on Nextcloud but survived on this Mac.
///
/// rclone never touches excluded files, so a folder that still holds a
/// ".DS_Store" cannot be removed: bisync reports "Removing directory" and
/// success, but the folder stays. The next run takes it for a new folder and
/// creates it on Nextcloud again. So after a successful run every folder bisync
/// wanted to delete here is checked, and moved to the Trash if nothing but
/// macOS housekeeping files is left in it.
enum LeftoverFolders {
    /// Housekeeping files macOS creates by itself. Office lock files are left
    /// out on purpose (a document may be open), and so are the user's own
    /// exclusions: folders holding those are never touched.
    static func isHousekeeping(_ name: String) -> Bool {
        name == ".DS_Store" || name == ".localized" || name == "Icon\r" || name.hasPrefix("._")
    }

    /// Local items bisync queued for deletion ("- Path1  Queue delete  - /local/path"),
    /// parents before their subfolders. Only paths below `root`.
    static func queuedDeletes(in log: String, root: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"- Path1\s+Queue delete\s+- (/.+)$"#) else { return [] }
        let base = root.hasSuffix("/") ? root : root + "/"
        var result = Set<String>()
        for line in log.split(separator: "\n") {
            let text = String(line)
            guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { continue }
            let path = String(text[range])
            if path.hasPrefix(base), path.count > base.count,
               !path.split(separator: "/").contains("..") { result.insert(path) }
        }
        return result.sorted { $0.count < $1.count }
    }

    /// True if `path` is a real folder (no symlink) without any content except
    /// housekeeping files, in all subfolders too.
    static func holdsOnlyHousekeeping(_ path: String) -> Bool {
        let fm = FileManager.default
        guard fileType(path) == .typeDirectory,
              let names = try? fm.contentsOfDirectory(atPath: path) else { return false }
        for name in names {
            let item = path + "/" + name
            if fileType(item) == .typeDirectory {
                guard holdsOnlyHousekeeping(item) else { return false }
            } else if !isHousekeeping(name) {
                return false
            }
        }
        return true
    }

    /// Returns a report for the log ("" = nothing to do).
    static func cleanUp(log: String, root: String, trash: (URL) throws -> Void) -> String {
        var report = ""
        for path in queuedDeletes(in: log, root: root) where holdsOnlyHousekeeping(path) {
            do {
                try trash(URL(fileURLWithPath: path, isDirectory: true))
                report += "moved to Trash: \(path)\n"
            } catch {
                report += "could not trash \(path): \(error.localizedDescription)\n"
            }
        }
        return report
    }

    private static func fileType(_ path: String) -> FileAttributeType? {
        // attributesOfItem does not follow symlinks.
        (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
    }
}
