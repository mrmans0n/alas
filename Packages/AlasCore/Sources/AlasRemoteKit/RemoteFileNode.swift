import Foundation

/// Wire projection of `FileTreeNode`. `kind` is "dir" or "file";
/// `childrenState` carries `DirectoryChildrenState`'s raw value.
public struct RemoteFileNode: Codable, Equatable, Sendable {
    public let name: String
    public let path: String
    public let kind: String
    public let badge: String?
    public let childrenState: String
    public let isSubmodule: Bool
    /// "ignored" or "excluded" for a node git leaves out, which a host only
    /// lists when asked to include them; nil for every other node, and on
    /// older hosts.
    public let visibility: String?

    public init(name: String, path: String, kind: String, badge: String?, childrenState: String, isSubmodule: Bool,
                visibility: String? = nil) {
        self.name = name
        self.path = path
        self.kind = kind
        self.badge = badge
        self.childrenState = childrenState
        self.isSubmodule = isSubmodule
        self.visibility = visibility
    }
}
