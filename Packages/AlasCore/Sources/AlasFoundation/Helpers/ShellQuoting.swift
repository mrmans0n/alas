import Foundation

public enum ShellQuoting: Sendable {
    /// Returns `s` unchanged when it holds only shell-safe characters,
    /// otherwise wraps it in POSIX single quotes.
    public static func quote(_ s: String) -> String {
        if s.range(of: "[^A-Za-z0-9_/.@%+=,:-]", options: .regularExpression) == nil {
            return s
        }
        // POSIX single-quote escape: end the quoted string, insert an
        // escaped quote, restart the quoted string.
        let escaped = s.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }
}

/// The shell that runs repository hooks, run scripts and setup scripts:
/// zsh, which they're written for on macOS, else bash or sh on a host
/// without it (a stock Linux install).
public enum ScriptShell {
    public static let path = resolve(isExecutable: FileManager.default.isExecutableFile(atPath:))

    static func resolve(isExecutable: (String) -> Bool) -> String {
        ["/bin/zsh", "/bin/bash"].first(where: isExecutable) ?? "/bin/sh"
    }
}
