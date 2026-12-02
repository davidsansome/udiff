import Foundation

/// Sorts diff files grouped by path without extension, placing `.h` header files
/// before matching implementation files (`.cc`, `.cpp`, `.m`, `.mm`) that share
/// the same directory and base filename.
public enum DiffFileSorter {
    private static let implementationExtensions: Set<String> = ["cc", "cpp", "m", "mm"]

    struct SortKey: Comparable {
        let basePath: String
        let extensionRank: Int
        let fileExtension: String
        let fullPath: String
        let id: String

        static func < (lhs: SortKey, rhs: SortKey) -> Bool {
            if lhs.basePath != rhs.basePath { return lhs.basePath < rhs.basePath }
            if lhs.extensionRank != rhs.extensionRank { return lhs.extensionRank < rhs.extensionRank }
            if lhs.fileExtension != rhs.fileExtension { return lhs.fileExtension < rhs.fileExtension }
            if lhs.fullPath != rhs.fullPath { return lhs.fullPath < rhs.fullPath }
            return lhs.id < rhs.id
        }
    }

    public static func sort(_ files: [FileDiff]) -> [FileDiff] {
        guard files.count > 1 else { return files }
        return files
            .map { (file: $0, key: sortKey(for: $0)) }
            .sorted { $0.key < $1.key }
            .map(\.file)
    }

    static func sortKey(for file: FileDiff) -> SortKey {
        let path = file.commentFilePath
        let (basePath, ext) = splitBasePathAndExtension(path)
        let rank: Int
        if ext == "h" {
            rank = 0
        } else if implementationExtensions.contains(ext) {
            rank = 1
        } else {
            rank = 2
        }
        return SortKey(
            basePath: basePath,
            extensionRank: rank,
            fileExtension: ext,
            fullPath: path,
            id: file.id
        )
    }

    private static func splitBasePathAndExtension(_ path: String) -> (basePath: String, ext: String) {
        let filenameStart: String.Index
        if let lastSlash = path.lastIndex(of: "/") {
            filenameStart = path.index(after: lastSlash)
        } else {
            filenameStart = path.startIndex
        }

        let filename = path[filenameStart...]
        if let lastDot = filename.lastIndex(of: "."), lastDot > filename.startIndex {
            let basePath = String(path[..<lastDot])
            let ext = String(filename[filename.index(after: lastDot)...]).lowercased()
            return (basePath, ext)
        }

        return (path, "")
    }
}
