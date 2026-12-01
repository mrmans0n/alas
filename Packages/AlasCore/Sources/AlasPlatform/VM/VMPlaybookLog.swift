import Foundation

/// Reads a playbook run's log: the step it is on, and why a failed run failed.
public enum VMPlaybookLog {
    /// What the launcher puts before its own steps, which come before Ansible's.
    public static let launcherPrefix = "ALAS: "

    /// The last step the log names: an Ansible `TASK [...]` or a launcher step.
    public static func currentStep(in log: String) -> String? {
        for line in log.split(whereSeparator: \.isNewline).reversed() {
            if line.hasPrefix("TASK ["), let close = line.lastIndex(of: "]") {
                return String(line[line.index(line.startIndex, offsetBy: 6)..<close])
            }
            if line.hasPrefix(launcherPrefix) { return String(line.dropFirst(launcherPrefix.count)) }
        }
        return nil
    }

    /// Ansible's last `fatal:` or `FAILED!` lines, else the last lines of output (a `uv` or
    /// `ansible-galaxy` error). Lines are cut to 300 characters.
    public static func failureSummary(in log: String, maxLines: Int = 3) -> String? {
        let lines = log.split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let fatal = lines.filter { $0.hasPrefix("fatal:") || $0.contains("FAILED!") }
        let chosen = (fatal.isEmpty ? lines : fatal).suffix(maxLines)
            .map { $0.count > 300 ? String($0.prefix(300)) + "…" : $0 }
        return chosen.isEmpty ? nil : chosen.joined(separator: "\n")
    }
}
