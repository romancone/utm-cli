import Foundation


/// Switches Screen Sharing on in the guest's System Settings the way a person at the console does, so that
/// macOS itself records the screen and input permissions of Screen Sharing. Nothing in the guest is edited: the
/// driver opens the Sharing pane, clicks the switch and answers macOS's own authorization dialog with the
/// password the guest holds on its clipboard. It looks before every input and stops when what it sees is not
/// what it expects; a person can then finish the step by hand.
public struct ScreenSharingConsent {
    public enum Outcome: Equatable, Sendable {
        case alreadyGranted
        case granted
        /// Stopped before or after an input; `inputs` says how much reached the guest.
        case stopped(reason: String, inputs: Int)
    }
    /// Where things are in System Settings of the tested macOS build (points). The switch is measured from the
    /// window's top right corner, the dialog by its size.
    public struct Layout: Sendable {
        public var settings = "System Settings", bundle = "com.apple.systempreferences"
        public var minimumWindow = (width: 700, height: 400)
        public var switchFromRight = 78, switchFromTop = 225
        public var dialogWidth = 220...320, dialogHeight = 280...420
        /// A point inside the topmost notification banner, from the screen's top right corner, and how many
        /// banners are cleared at most.
        public var bannerFromRight = 120, bannerFromTop = 87, bannerLimit = 8
        public init() {}
    }

    public var guest: ConsentGuest, console: ConsoleInput, layout = Layout()
    public var log: (String) -> Void = { _ in }
    public var sleep: (Double) -> Void = { Thread.sleep(forTimeInterval: $0) }
    public var account = "vmuser"
    public init(guest: ConsentGuest, console: ConsoleInput) { self.guest = guest; self.console = console }

    func wait(_ seconds: Double, every step: Double = 1, _ condition: () -> Bool) -> Bool {
        var waited = 0.0
        while true { if condition() { return true }; if waited >= seconds { return false }; sleep(step); waited += step }
    }
    /// The one settings window, alone and in front, or the reason it is not.
    enum Found { case success(GuestWindow), failure(String) }
    func settingsWindow(_ screen: GuestScreen) -> Found {
        let w = screen.windows(of: layout.settings)
        guard w.count == 1 else { return .failure("\(w.count) System Settings windows are open, expected one") }
        guard w[0].width >= layout.minimumWindow.width, w[0].height >= layout.minimumWindow.height else { return .failure("the System Settings window is \(w[0].width)x\(w[0].height), smaller than expected") }
        return .success(w[0])
    }
    func dialog(_ screen: GuestScreen, over main: GuestWindow) -> GuestWindow? {
        screen.windows(of: layout.settings).first { $0 != main && layout.dialogWidth.contains($0.width) && layout.dialogHeight.contains($0.height) && main.contains($0.x + $0.width / 2, $0.y + $0.height / 2) }
    }

    public func run() -> Outcome {
        var inputs = 0
        func stop(_ reason: String) -> Outcome { log("stopped: \(reason)"); return .stopped(reason: reason, inputs: inputs) }

        let before = guest.permission()
        log("permission before: \(before)")
        if before == "granted" { return .alreadyGranted }
        guard before.hasPrefix("missing") else { return stop("the guest does not report the permission (\(before))") }
        guard guest.consoleUser() == account else { return stop("\(account) is not the console user") }
        guard console.ready() else { return stop("the machine is not running with its UTM window open") }
        let servicesBefore = guest.sharingServices()

        // The pane is opened by its settings link over SSH; no input yet.
        var main: GuestWindow?, screen: GuestScreen?, why = ""
        func openPane() -> Bool {
            guard guest.openSharingSettings() else { why = "the Sharing pane could not be opened"; return false }
            why = "System Settings did not come to the front"
            return wait(30) {
                guard guest.frontApplication() == layout.bundle, let s = guest.screen() else { return false }
                switch settingsWindow(s) {
                case .success(let w): main = w; screen = s; return true
                case .failure(let r): why = r; return false
                }
            }
        }
        guard openPane(), let first = screen else { return stop(why) }

        // Notification banners stay on the screen of a session nobody uses, and they cover the switch. A click on
        // a banner dismisses it and leaves System Settings in front; a click on the bare desktop there brings the
        // Finder to the front instead, which is how the driver knows that none is left.
        let bx = first.points.width - layout.bannerFromRight, by = layout.bannerFromTop
        var cleared = false, banners = 0
        for _ in 0...layout.bannerLimit {
            guard let s = guest.screen(), s.top(at: bx, by) == nil else { return stop("a window lies where notification banners are cleared") }
            guard console.ready(), console.click(x: bx * (s.pixels.width / s.points.width), y: by * (s.pixels.height / s.points.height)) else { return stop("UTM refused a click") }
            inputs += 1; sleep(2)
            if guest.frontApplication() != layout.bundle { cleared = true; break }
            banners += 1
        }
        guard cleared else { return stop("notification banners keep covering the screen") }
        log("notification banners dismissed: \(banners)")
        guard openPane(), var main, var screen else { return stop(why) }
        // The window slides back into place after the desktop was shown and the pane's rows are laid out after it
        // appears: go on only when two readings a second apart show the same window in the same place.
        var settled: GuestScreen?
        for _ in 0..<15 {
            sleep(1)
            guard let s = guest.screen(), case .success(let w) = settingsWindow(s) else { continue }
            if w == main { settled = s; screen = s; break }
            main = w
        }
        guard let settled, guest.frontApplication() == layout.bundle else { return stop("the System Settings window did not come to rest") }
        sleep(1)
        let x = main.x + main.width - layout.switchFromRight, y = main.y + layout.switchFromTop
        guard x > 0, y > 0, x < screen.points.width, y < screen.points.height, settled.top(at: x, y) == main else { return stop("the switch is not visible: another window covers it or it is off the screen") }
        let sx = screen.pixels.width / screen.points.width, sy = screen.pixels.height / screen.points.height
        log("System Settings in front at \(main.x),\(main.y) \(main.width)x\(main.height); switch at \(x),\(y) points, scale \(sx)")

        // Input 1: the switch.
        guard console.ready(), guest.frontApplication() == layout.bundle else { return stop("focus changed before the click") }
        guard console.click(x: x * sx, y: y * sy) else { return stop("UTM refused the click") }
        inputs += 1
        var asked: GuestWindow?
        let reacted = wait(15) {
            if guest.permission() == "granted" { return true }
            guard let s = guest.screen() else { return false }
            asked = dialog(s, over: main); return asked != nil
        }
        guard reacted else { return stop("nothing recognisable followed the click: no authorization dialog and no permission") }

        if let asked {
            log("authorization dialog \(asked.width)x\(asked.height) at \(asked.x),\(asked.y)")
            // Inputs 2 and 3: paste the guest's clipboard into the focused password field, then Return.
            // Looked at again right before the password leaves the clipboard: the dialog is still there and in front.
            guard console.ready(), guest.frontApplication() == layout.bundle, let now = guest.screen(), dialog(now, over: main) != nil else { return stop("focus changed or the dialog went away before the password") }
            guard console.paste() else { return stop("UTM refused the paste") }
            inputs += 1; sleep(1)
            guard let s = guest.screen(), dialog(s, over: main) != nil, guest.frontApplication() == layout.bundle else { return stop("the dialog went away before Return") }
            guard console.pressReturn() else { return stop("UTM refused Return") }
            inputs += 1
            let closed = wait(20) { guest.screen().map { dialog($0, over: main) == nil } ?? false }
            if !closed {
                _ = console.pressEscape(); inputs += 1
                return stop("macOS did not accept the password: the dialog stayed open and was cancelled")
            }
        }
        guard wait(30, every: 2, { guest.permission() == "granted" }) else { return stop("the switch was answered but the guest reports no permission (\(guest.permission()))") }

        // Only Screen Sharing may have changed.
        let other = guest.sharingServices().symmetricDifference(servicesBefore).filter { !$0.contains("screensharing") }
        guard other.isEmpty else { return stop("another service changed: \(other.sorted().joined(separator: ", "))") }
        guest.closeSettings()
        log("permission after: granted, \(inputs) inputs")
        return .granted
    }
}

/// Input to the guest's console. Each call is one UI operation; the adapter to whatever runs the machine supplies it.
public protocol ConsoleInput {
    /// Whether the machine runs and has its display window: input reaches an Apple guest through that window only.
    func ready() -> Bool
    /// A left click at a point of the guest's screen, in the pixels of the guest's display.
    func click(x: Int, y: Int) -> Bool
    /// Command-V: the guest pastes its own clipboard.
    func paste() -> Bool
    func pressReturn() -> Bool
    func pressEscape() -> Bool
}

/// What the driver reads from the guest. Everything here is a read or a normal user command over SSH; none of it
/// is input to the guest's console.
public protocol ConsentGuest {
    /// `permission=` of the base's own helper: granted, missing(n/2), unreadable or unknown.
    func permission() -> String
    func screen() -> GuestScreen?
    /// Bundle identifier of the front application, or nil.
    func frontApplication() -> String?
    func consoleUser() -> String
    func openSharingSettings() -> Bool
    /// launchd's enabled and disabled marks for system services, to notice a switch other than the intended one.
    func sharingServices() -> Set<String>
    func closeSettings()
}

/// One window of the guest's session, in points from the top left of its screen.
public struct GuestWindow: Equatable, Sendable {
    public var layer, x, y, width, height: Int
    public var owner: String
    public init(layer: Int, x: Int, y: Int, width: Int, height: Int, owner: String) {
        self.layer = layer; self.x = x; self.y = y; self.width = width; self.height = height; self.owner = owner
    }
    public func contains(_ px: Int, _ py: Int) -> Bool { px >= x && px < x + width && py >= y && py < y + height }
}

/// The guest's screen in points and pixels with its windows, front to back.
public struct GuestScreen: Equatable, Sendable {
    public var points: (width: Int, height: Int), pixels: (width: Int, height: Int)
    public var windows: [GuestWindow]
    public static func == (a: GuestScreen, b: GuestScreen) -> Bool { a.points == b.points && a.pixels == b.pixels && a.windows == b.windows }

    /// Parses the output of `GuestScreen.script`. Nil unless the screen line is complete and every window line is.
    public init?(_ text: String) {
        var points: (Int, Int)?, pixels: (Int, Int)?, windows: [GuestWindow] = []
        for line in text.split(separator: "\n") {
            let f = line.split(separator: " ", maxSplits: 6, omittingEmptySubsequences: false).map(String.init)
            if f.first == "screen", f.count == 5, let a = Int(f[1]), let b = Int(f[2]), let c = Int(f[3]), let d = Int(f[4]), a > 0, b > 0, c >= a, d >= b {
                points = (a, b); pixels = (c, d)
            } else if f.first == "window", f.count == 7, let l = Int(f[1]), let x = Int(f[2]), let y = Int(f[3]), let w = Int(f[4]), let h = Int(f[5]) {
                windows.append(GuestWindow(layer: l, x: x, y: y, width: w, height: h, owner: f[6]))
            } else { return nil }
        }
        guard let points, let pixels else { return nil }
        self.points = points; self.pixels = pixels; self.windows = windows
    }

    /// Normal application windows (layer 0) of one owner, front to back.
    public func windows(of owner: String) -> [GuestWindow] { windows.filter { $0.layer == 0 && $0.owner == owner } }
    /// The frontmost normal window under a point.
    public func top(at x: Int, _ y: Int) -> GuestWindow? { windows.first { $0.layer == 0 && $0.contains(x, y) } }

    /// Runs in the guest with `osascript -l JavaScript`: CoreGraphics only, so it sends no Apple event and needs
    /// no permission. Window titles are not read (they would need Screen Recording in the guest).
    public static let script = """
        ObjC.import('CoreGraphics');
        function run() {
          const d = $.CGMainDisplayID(), m = $.CGDisplayCopyDisplayMode(d);
          const out = ['screen ' + [$.CGDisplayPixelsWide(d), $.CGDisplayPixelsHigh(d), $.CGDisplayModeGetPixelWidth(m), $.CGDisplayModeGetPixelHeight(m)].join(' ')];
          const list = ObjC.castRefToObject($.CGWindowListCopyWindowInfo($.kCGWindowListOptionOnScreenOnly | $.kCGWindowListExcludeDesktopElements, 0));
          for (let i = 0; i < list.count; i++) {
            const w = list.objectAtIndex(i), b = w.objectForKey('kCGWindowBounds');
            out.push('window ' + [w.objectForKey('kCGWindowLayer').intValue, b.objectForKey('X').intValue, b.objectForKey('Y').intValue,
              b.objectForKey('Width').intValue, b.objectForKey('Height').intValue, ObjC.unwrap(w.objectForKey('kCGWindowOwnerName'))].join(' '));
          }
          return out.join('\\n');
        }
        """
}

/// The guest of a build over SSH with the build's key. `sudo` gets the build account's password on standard input.
public struct BuildConsentGuest: ConsentGuest {
    let ssh: GuestSSH, password: String
    public init(ssh: GuestSSH, password: String) { self.ssh = ssh; self.password = password }
    static let helper = "\(BaseBuilder.guestLib)/utm-base-desktop"

    public func permission() -> String {
        ssh.sudo([BuildConsentGuest.helper, "status"], password: password).stdout.split(whereSeparator: { $0 == " " || $0 == "\n" })
            .first { $0.hasPrefix("permission=") }.map { String($0.dropFirst("permission=".count)) } ?? "unknown"
    }
    public func screen() -> GuestScreen? {
        let r = ssh.run("/usr/bin/osascript -l JavaScript -", input: Data(GuestScreen.script.utf8))
        return r.succeeded ? GuestScreen(r.stdout) : nil
    }
    public func frontApplication() -> String? {
        let r = ssh.run("/usr/bin/lsappinfo info -only bundleid \"$(/usr/bin/lsappinfo front)\"")
        guard r.succeeded, let a = r.stdout.range(of: "bundleID=\"") else { return nil }
        let rest = r.stdout[a.upperBound...]
        return rest.firstIndex(of: "\"").map { String(rest[..<$0]) }
    }
    public func consoleUser() -> String { ssh.run("/usr/bin/stat -f %Su /dev/console").stdout }
    public func openSharingSettings() -> Bool { ssh.run("/usr/bin/open 'x-apple.systempreferences:com.apple.Sharing-Settings.extension'").succeeded }
    public func sharingServices() -> Set<String> {
        // launchd's own switches for every system service: a sharing switch in System Settings changes its line.
        Set(ssh.run("/bin/launchctl print-disabled system | /usr/bin/grep '=>' | /usr/bin/tr -d '\t '").stdout.split(separator: "\n").map(String.init))
    }
    public func closeSettings() { _ = ssh.run("/usr/bin/pkill -x 'System Settings'; true") }
}
