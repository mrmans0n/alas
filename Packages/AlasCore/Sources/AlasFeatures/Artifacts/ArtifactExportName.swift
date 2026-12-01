import Foundation

/// The file name an exported artifact is saved or opened under.
public enum ArtifactExportName {
    /// "status.html" for the working copy, "status-v3.html" for a Version; keeps a dotless name.
    public static func fileName(path: String, version: Int?) -> String {
        let name = (path as NSString).lastPathComponent
        guard let version else { return name }
        let pathExtension = (name as NSString).pathExtension
        guard !pathExtension.isEmpty else { return "\(name)-v\(version)" }
        return "\((name as NSString).deletingPathExtension)-v\(version).\(pathExtension)"
    }
}
