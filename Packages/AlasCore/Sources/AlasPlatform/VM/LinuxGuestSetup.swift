import Foundation

/// The setup a Linux guest needs for the Alas helper and computer use, shared
/// by the golden image's first boot (cloud-init) and a live guest's Update
/// helper. Both run `commands(user:)` as root with the `alas` share mounted at
/// `LinuxCloudInit.shareMountPoint`; Update helper runs it as
/// `updateCommands(user:)`.
public enum LinuxGuestSetup {
    public static let helperSource = "/mnt/alas/helper/alas-vm-guest-linux"
    public static let helperPath = "/usr/local/bin/alas-vm-guest"
    public static let cuaDriverSource = "/mnt/alas/helper/cua-driver"
    public static let cuaDriverPath = "/usr/local/bin/cua-driver"
    /// Exits 1 when the installed helper or Cua Driver isn't the one this build shares, so the
    /// guest is out of date whatever the helper answers.
    public static let helperDiffersCommand =
        "cmp -s \(helperSource) \(helperPath) && cmp -s \(cuaDriverSource) \(cuaDriverPath)"

    static let helperDropInDirectory = "/etc/systemd/user/alas-vm-guest.service.d"
    static let xfconfDirectory = "/etc/xdg/xfce4/xfconf/xfce-perchannel-xml"

    /// System-wide Xfce defaults that keep the desktop usable by an agent. The
    /// lock screen swallows foreground (XTest) input, so `commands(user:)`
    /// removes the screensaver and its locker, and the power manager never
    /// locks on suspend. Xfce's power manager also takes the
    /// power key from logind and by default does nothing, so the host's Stop
    /// (an ACPI power button press) would end in a forced power-off; 4 is
    /// XFPM_DO_SHUTDOWN, which powers off through logind.
    public static let lockerOffFiles: [(path: String, content: String)] = [
        (
            "\(xfconfDirectory)/xfce4-power-manager.xml",
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <channel name="xfce4-power-manager" version="1.0">
              <property name="xfce4-power-manager" type="empty">
                <property name="power-button-action" type="uint" value="4"/>
                <property name="lock-screen-suspend-hibernate" type="bool" value="false"/>
              </property>
            </channel>

            """
        ),
    ]

    /// One `cat > path <<'EOF'` heredoc per `lockerOffFiles` entry. Each is a
    /// single multi-line shell command; the contents never contain a line
    /// that is exactly `EOF`.
    static func writeFilesCommands() -> [String] {
        lockerOffFiles.map { "cat > \($0.path) <<'EOF'\n\($0.content)EOF" }
    }

    /// The idempotent root shell lines that install both binaries from the
    /// share, install the packages computer use needs, write `lockerOffFiles`
    /// (it already includes `writeFilesCommands()`, so callers must not add
    /// them again) and finally restart `user`'s helper service.
    ///
    /// The restart never fails the script: on first boot the user's systemd
    /// manager may not be up yet, and linger starts the service later anyway.
    public static func commands(user: String) -> [String] {
        ["install -d -m 0755 \(xfconfDirectory)"]
            + writeFilesCommands()
            + [
                "install -m 0755 \(helperSource) \(helperPath)",
                "install -m 0755 \(cuaDriverSource) \(cuaDriverPath)",
                // apt-daily or unattended-upgrades often hold the dpkg lock on first boot.
                "dpkg -s mousepad >/dev/null 2>&1 || { apt-get -o DPkg::Lock::Timeout=300 update && DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y mousepad; }",
                // Xubuntu only recommends it, so removing it leaves the desktop installed.
                "! dpkg -s xfce4-screensaver >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 purge -y xfce4-screensaver",
                // A restart stops the helper alone: the apps agents opened through it stay open.
                "install -d -m 0755 \(helperDropInDirectory)",
                #"printf '[Service]\nKillMode=process\n' > \#(helperDropInDirectory)/keep-apps.conf"#,
                "\(userSystemctl(user: user)) daemon-reload || true",
                restartCommand(user: user),
            ]
    }

    /// `commands(user:)` for a guest that has been running. It first stops
    /// with exit status 3 when the share has no Cua Driver. Before the
    /// restart it ends a locker still running from before its package was
    /// removed. The locker's name is longer than the 15 characters `pkill -x`
    /// sees, so it matches the command line, anchored so it can't match this
    /// script's. The restart is only queued: the script runs inside the
    /// helper's service, whose stop would otherwise wait for it.
    public static func updateCommands(user: String) -> [String] {
        [#"test -x \#(cuaDriverSource) || { echo "no Cua Driver in the helper share" >&2; exit 3; }"#]
            + commands(user: user).dropLast()
            + [
                "pkill -f '^(/usr/bin/)?xfce4-screensaver' || true",
                restartCommand(user: user, noBlock: true),
            ]
    }

    private static func restartCommand(user: String, noBlock: Bool = false) -> String {
        "\(userSystemctl(user: user))\(noBlock ? " --no-block" : "") restart alas-vm-guest || true"
    }

    private static func userSystemctl(user: String) -> String {
        "runuser -u \(user) -- env XDG_RUNTIME_DIR=/run/user/$(id -u \(user)) systemctl --user"
    }
}
