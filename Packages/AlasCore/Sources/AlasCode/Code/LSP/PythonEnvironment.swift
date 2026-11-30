import Foundation
import AlasModel

/// The virtual environment a user picked for Pyright in one project.
public struct PythonEnvironment: Equatable, Sendable {
    /// As entered: an absolute path, or one relative to `base`.
    public let folder: String
    /// Real path on the server's host that a relative `folder` resolves against.
    public let base: String

    /// `worktree` may be an Alas virtual path; the server needs the path on its own host.
    public init(folder: String, worktree: String) {
        self.folder = folder
        self.base = RemotePath.realPath(worktree)
    }

    public var interpreter: URL {
        URL(fileURLWithPath: folder, isDirectory: true, relativeTo: URL(fileURLWithPath: base, isDirectory: true))
            .appendingPathComponent("bin/python", isDirectory: false)
    }

    /// The reply to a `workspace/configuration` item for the `python` section.
    public var configuration: LSPJSONValue {
        .object(["pythonPath": .string(interpreter.standardizedFileURL.path)])
    }

    /// Pyright and basedpyright read `python.pythonPath`; ruff, pylsp and others ignore it.
    public static func isRead(language: String, command: String) -> Bool {
        language == "python"
            && ["pyright-langserver", "basedpyright-langserver"].contains(URL(fileURLWithPath: command).lastPathComponent)
    }
}
