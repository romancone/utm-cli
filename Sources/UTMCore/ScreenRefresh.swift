import Foundation

/// Keeps a macOS guest's picture moving while its Screen Sharing is switched on. Apple's Screen Sharing shows a
/// change of the screen only once a later change follows it, so the last thing drawn (a typed character) stays
/// unseen until the next key or click. A small agent in the guest's desktop session alternates one pixel in the
/// bottom-left corner between two almost equal colours ten times a second; every change is then followed by
/// another. It is installed in the guest's own account at each start and does nothing while Screen Sharing is off.
public enum ScreenRefresh {
    public static let label = "utm-cli.screen-refresh"
    static let folder = "Library/utm-cli"
    public static let script = """
    ObjC.import('Cocoa')
    $.NSApplication.sharedApplication
    $.NSApp.setActivationPolicy($.NSApplicationActivationPolicyAccessory)
    var w = $.NSWindow.alloc.initWithContentRectStyleMaskBackingDefer($.NSMakeRect(0, 0, 1, 1), $.NSWindowStyleMaskBorderless, $.NSBackingStoreBuffered, false)
    w.setLevel($.NSScreenSaverWindowLevel); w.setIgnoresMouseEvents(true); w.setOpaque(true); w.setHasShadow(false)
    w.setCollectionBehavior($.NSWindowCollectionBehaviorCanJoinAllSpaces | $.NSWindowCollectionBehaviorStationary | $.NSWindowCollectionBehaviorIgnoresCycle)
    var on = false, shown = false, tick = 0
    $.NSTimer.scheduledTimerWithTimeIntervalRepeatsBlock(0.1, true, function () {
        // The copy's Screen Sharing switch is looked at every two seconds.
        if (tick++ % 20 == 0) {
            var wanted = $.NSFileManager.defaultManager.fileExistsAtPath('/var/db/utm-base/screen-sharing')
            if (wanted && !shown) w.orderFrontRegardless
            if (!wanted && shown) w.orderOut(null)
            shown = wanted
        }
        if (shown) { on = !on; w.setBackgroundColor($.NSColor.colorWithWhiteAlpha(on ? 0.02 : 0.0, 1)) }
    })
    $.NSApp.run

    """
    public static func agent(login: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Label</key><string>\(label)</string>
        <key>ProgramArguments</key><array><string>/usr/bin/osascript</string><string>-l</string><string>JavaScript</string><string>/Users/\(login)/\(folder)/screen-refresh.js</string></array>
        <key>RunAtLoad</key><true/><key>KeepAlive</key><true/><key>LimitLoadToSessionType</key><string>Aqua</string>
        </dict></plist>

        """
    }
    /// The one command that brings the guest in line: the two files are written only when they differ, and the
    /// agent is loaded into the desktop session if there is one. Prints "current" or "installed", then "running"
    /// or "waits for a desktop session".
    public static func command(login: String) -> String {
        let files = [("\(folder)/screen-refresh.js", script), ("Library/LaunchAgents/\(label).plist", agent(login: login))]
        let digest = Digest.sha256(Data(files.map(\.1).joined().utf8))
        var c = "cd && mkdir -p \(folder) Library/LaunchAgents || exit 1; if [ \"$(cat \(files.map(\.0).joined(separator: " ")) 2>/dev/null | shasum -a 256 | cut -c1-64)\" = \(digest) ]; then echo current; else "
        // Both files or nothing: a write that fails ends the command with a failure and reports no installation.
        c += files.map { "echo \(Data($0.1.utf8).base64EncodedString()) | base64 -D > \($0.0)" }.joined(separator: " && ") + " || exit 1; "
        c += "launchctl bootout gui/$(id -u)/\(label) 2>/dev/null; echo installed; fi; "
        c += "launchctl print gui/$(id -u)/\(label) >/dev/null 2>&1 || launchctl bootstrap gui/$(id -u) Library/LaunchAgents/\(label).plist 2>/dev/null; "
        c += "launchctl print gui/$(id -u)/\(label) >/dev/null 2>&1 && echo running || echo 'waits for a desktop session'"
        return c
    }
    /// What the guest answered, as one line, or nil when it did not answer.
    public static func ensure(_ session: GuestSSH, login: String) -> String? {
        let r = session.run(command(login: login), timeout: 60)
        return r.succeeded ? r.stdout.replacingOccurrences(of: "\n", with: ", ") : nil
    }
}
