import Foundation
import AlasFoundation

/// Why `artifact_publish` refused a file. `reply` is what the agent reads.
public enum ArtifactPublishError: Error, Equatable, Sendable {
    /// The Artifacts Folder's path.
    case outsideArtifactsFolder(String)
    case notFound(String)
    case symlink(String)
    case tooLarge(limit: Int, actual: Int)
    case unreadable(String)
    case storeFailed(String)

    public var code: String {
        switch self {
        case .outsideArtifactsFolder: "outside_artifacts_folder"
        case .notFound: "not_found"
        case .symlink: "symlink"
        case .tooLarge: "too_large"
        case .unreadable: "unreadable"
        case .storeFailed: "store_failed"
        }
    }

    public var message: String {
        switch self {
        case .outsideArtifactsFolder(let folder): "publish a file inside \(folder)"
        case .notFound(let detail): "no file to publish: \(detail)"
        case .symlink(let path): "\(path) is a symbolic link; publish the file itself"
        case .tooLarge(let limit, let actual): "the file is \(actual) bytes; the limit is \(limit)"
        case .unreadable(let detail): detail
        case .storeFailed(let detail): detail
        }
    }

    public var reply: String { "\(code): \(message)" }
}

/// Which files `artifact_publish` takes: plain, visible files inside the
/// owner's Artifacts Folder, named by the spelling on disk.
public enum ArtifactPathPolicy {
    public static func folder(ownerRoot: URL) -> URL {
        ownerRoot.appendingPathComponent(".alas", isDirectory: true)
            .appendingPathComponent("artifacts", isDirectory: true)
    }

    public struct Resolved: Equatable, Sendable {
        /// Relative to the Artifacts Folder, in the spelling on disk.
        public let relativePath: String
        public let file: URL

        public init(relativePath: String, file: URL) {
            self.relativePath = relativePath
            self.file = file
        }
    }

    /// `path` is absolute, or relative to `folder`. Surrounding whitespace is
    /// trimmed: it comes from what an agent or a user typed.
    public static func resolve(_ path: String, folder: URL, fileManager: FileManager = .default)
        -> Result<Resolved, ArtifactPublishError> {
        resolveUntrimmed(path.trimmingCharacters(in: .whitespacesAndNewlines), folder: folder, fileManager: fileManager)
    }

    /// A path the folder scan listed or the store recorded, relative to `folder`:
    /// not trimmed, and refused unless it resolves to that same spelling, so
    /// `" a.md"` never acts on `"a.md"` and a case-only rename is not followed.
    public static func resolveExact(_ path: String, folder: URL, fileManager: FileManager = .default)
        -> Result<Resolved, ArtifactPublishError> {
        resolveUntrimmed(path, folder: folder, fileManager: fileManager).flatMap { resolved in
            resolved.relativePath == path
                ? .success(resolved)
                : .failure(.notFound("\(path) is no longer in the folder under that name"))
        }
    }

    private static func resolveUntrimmed(_ trimmed: String, folder: URL, fileManager: FileManager)
        -> Result<Resolved, ArtifactPublishError> {
        guard !trimmed.isEmpty else { return .failure(.notFound("path is empty")) }
        let folderPath = folder.standardizedFileURL.path
        let candidate = (trimmed.hasPrefix("/")
            ? URL(fileURLWithPath: trimmed)
            : folder.appendingPathComponent(trimmed)).standardizedFileURL
        // The lexical check only classifies a path whose file does not exist. An existing
        // file may name the folder through another spelling of a parent, as `/private/tmp`
        // names `/tmp`, so it is judged by its real path.
        guard candidate.path.hasPrefix(folderPath + "/") || isInside(candidate.path, folder: folderPath) else {
            return .failure(.outsideArtifactsFolder(folderPath))
        }
        // `attributesOfItem` does not follow a symlink in the last component.
        guard let type = (try? fileManager.attributesOfItem(atPath: candidate.path))?[.type] as? FileAttributeType else {
            return .failure(.notFound(candidate.path))
        }
        if type == .typeSymbolicLink { return .failure(.symlink(candidate.path)) }
        guard type == .typeRegular else { return .failure(.unreadable("\(candidate.path) is not a regular file")) }
        // realpath resolves symlinked directories and returns the volume's spelling.
        guard let realFile = realPath(candidate.path), let realFolder = realPath(folderPath),
              realFile.hasPrefix(realFolder + "/")
        else { return .failure(.outsideArtifactsFolder(folderPath)) }
        let relative = String(realFile.dropFirst(realFolder.count + 1))
        guard !relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else {
            return .failure(.notFound("\(relative): names starting with '.' are ignored"))
        }
        return .success(Resolved(relativePath: relative, file: URL(fileURLWithPath: realFile)))
    }

    private static func isInside(_ path: String, folder: String) -> Bool {
        guard let realFile = realPath(path), let realFolder = realPath(folder) else { return false }
        return realFile.hasPrefix(realFolder + "/")
    }

    private static func realPath(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }
}

extension ArtifactKind {
    public static func of(path: String) -> ArtifactKind {
        switch ImageFileType.fileExtension(relativePath: path) {
        case "html", "htm": .html
        case "md", "markdown", "mdx": .markdown
        default: ImageFileType.isSupported(relativePath: path) ? .image : .other
        }
    }
}
