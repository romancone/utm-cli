import Testing
@testable import UTMCore

/// A guest and a console that follow a script: what the screen shows after each input.
final class FakeConsole: ConsentGuest, ConsoleInput {
    var permissionValue = "missing(0/2)", front: String? = "com.apple.systempreferences", user = "vmuser"
    var windows = [GuestWindow(layer: 0, x: 223, y: 36, width: 740, height: 625, owner: "System Settings")]
    var services: Set<String> = ["\"com.apple.screensharing\"=>disabled", "\"com.apple.smbd\"=>disabled"]
    var isReady = true, opened = false, closed = false, banners = 2
    var inputs: [String] = []
    var onClick: (FakeConsole) -> Void = { $0.windows.insert(GuestWindow(layer: 0, x: 463, y: 174, width: 260, height: 348, owner: "System Settings"), at: 0) }
    var onReturn: (FakeConsole) -> Void = { $0.windows.removeFirst(); $0.permissionValue = "granted"; $0.services = ["\"com.apple.screensharing\"=>enabled", "\"com.apple.smbd\"=>disabled"] }

    func permission() -> String { permissionValue }
    func screen() -> GuestScreen? {
        GuestScreen((["screen 1186 741 2372 1482", "window 24 0 0 1186 30 Window Server"] + windows.map { "window \($0.layer) \($0.x) \($0.y) \($0.width) \($0.height) \($0.owner)" }).joined(separator: "\n"))
    }
    func frontApplication() -> String? { front }
    func consoleUser() -> String { user }
    func openSharingSettings() -> Bool { opened = true; if front != nil { front = "com.apple.systempreferences" }; return true }
    func sharingServices() -> Set<String> { services }
    func closeSettings() { closed = true }
    func ready() -> Bool { isReady }
    func click(x: Int, y: Int) -> Bool {
        inputs.append("click \(x),\(y)")
        if x == 2132, y == 174 { if banners > 0 { banners -= 1 } else { front = "com.apple.finder" }; return true }   // the banner spot
        if banners > 0 { return true }                                 // a banner swallows the click on the switch
        onClick(self); return true
    }
    func paste() -> Bool { inputs.append("paste"); return true }
    func pressReturn() -> Bool { inputs.append("return"); onReturn(self); return true }
    func pressEscape() -> Bool { inputs.append("escape"); return true }
}
func consent(_ f: FakeConsole) -> ScreenSharingConsent { var c = ScreenSharingConsent(guest: f, console: f); c.sleep = { _ in }; return c }

@Suite struct ConsentTests {
    @Test func grantsThroughTheDialog() {
        let f = FakeConsole()
        #expect(consent(f).run() == .granted)
        // two banners and the bare desktop at (1186-120, 87), then the switch at (223+740-78, 36+225), points at scale 2
        #expect(f.inputs == ["click 2132,174", "click 2132,174", "click 2132,174", "click 1770,522", "paste", "return"])
        #expect(f.opened && f.closed)
    }
    @Test func nothingToDoWhenGranted() {
        let f = FakeConsole(); f.permissionValue = "granted"
        #expect(consent(f).run() == .alreadyGranted)
        #expect(f.inputs.isEmpty && !f.opened)
    }
    @Test func noInputWithoutAReadablePermission() {
        for value in ["unknown", "unreadable"] {
            let f = FakeConsole(); f.permissionValue = value
            guard case .stopped(_, 0) = consent(f).run() else { Issue.record("expected a stop for \(value)"); continue }
            #expect(f.inputs.isEmpty && !f.opened)
        }
    }
    @Test func noInputWhenTheWindowIsNotOpen() {
        let f = FakeConsole(); f.isReady = false
        guard case .stopped(_, 0) = consent(f).run() else { Issue.record("expected a stop"); return }
        #expect(f.inputs.isEmpty)
    }
    @Test func noInputWhenSettingsCannotComeToTheFront() {
        let f = FakeConsole(); f.front = nil
        guard case .stopped(_, 0) = consent(f).run() else { Issue.record("expected a stop"); return }
        #expect(f.inputs.isEmpty)
    }
    @Test func noInputWhenTheConsoleBelongsToSomeoneElse() {
        let f = FakeConsole(); f.user = "root"
        guard case .stopped(_, 0) = consent(f).run() else { Issue.record("expected a stop"); return }
        #expect(f.inputs.isEmpty && !f.opened)
    }
    @Test func noClickWhenAnotherWindowCoversTheSwitch() {
        let f = FakeConsole(); f.windows.insert(GuestWindow(layer: 0, x: 800, y: 200, width: 300, height: 200, owner: "Finder"), at: 0)
        guard case .stopped(_, 3) = consent(f).run() else { Issue.record("expected a stop after the banner clicks"); return }
        #expect(!f.inputs.contains("click 1770,522"))
    }
    @Test func noClickWithTwoSettingsWindows() {
        let f = FakeConsole(); f.windows.append(GuestWindow(layer: 0, x: 10, y: 40, width: 740, height: 625, owner: "System Settings"))
        guard case .stopped(_, 0) = consent(f).run() else { Issue.record("expected a stop"); return }
        #expect(f.inputs.isEmpty)
    }
    @Test func stopsAfterTheClickWhenNoDialogAppears() {
        let f = FakeConsole(); f.onClick = { _ in }
        guard case .stopped(_, 4) = consent(f).run() else { Issue.record("expected a stop after the switch click"); return }
        #expect(f.inputs.last == "click 1770,522")
    }
    @Test func noPasswordIntoAnUnexpectedWindow() {
        let f = FakeConsole(); f.onClick = { $0.windows.insert(GuestWindow(layer: 0, x: 300, y: 100, width: 600, height: 500, owner: "System Settings"), at: 0) }
        guard case .stopped(_, 4) = consent(f).run() else { Issue.record("expected a stop after the switch click"); return }
        #expect(!f.inputs.contains("paste"))
    }
    @Test func cancelsWhenThePasswordIsRefused() {
        let f = FakeConsole(); f.onReturn = { _ in }
        guard case .stopped(let reason, 7) = consent(f).run() else { Issue.record("expected a stop after the cancelled dialog"); return }
        #expect(reason.contains("did not accept"))
        #expect(f.inputs.last == "escape")
    }
    @Test func reportsAnotherServiceThatChanged() {
        let f = FakeConsole(); f.onReturn = { $0.windows.removeFirst(); $0.permissionValue = "granted"; $0.services = ["\"com.apple.screensharing\"=>enabled", "\"com.apple.smbd\"=>enabled"] }
        guard case .stopped(let reason, 6) = consent(f).run() else { Issue.record("expected a stop"); return }
        #expect(reason.contains("smbd"))
    }
    @Test func grantedWithoutADialogCountsToo() {
        let f = FakeConsole(); f.onClick = { $0.permissionValue = "granted" }
        #expect(consent(f).run() == .granted)
        #expect(f.inputs.count == 4)
    }
    @Test func stopsWhenBannersNeverEnd() {
        let f = FakeConsole(); f.banners = 100
        guard case .stopped(let reason, 9) = consent(f).run() else { Issue.record("expected a stop after nine clicks"); return }
        #expect(reason.contains("banners"))
    }
    @Test func noBannerClickOntoAWindow() {
        let f = FakeConsole(); f.windows.append(GuestWindow(layer: 0, x: 1000, y: 40, width: 150, height: 150, owner: "Finder"))
        guard case .stopped(_, 0) = consent(f).run() else { Issue.record("expected a stop"); return }
        #expect(f.inputs.isEmpty)
    }
    @Test func screenParserRefusesIncompleteOutput() {
        #expect(GuestScreen("window 0 1 2 3 4 Finder") == nil)
        #expect(GuestScreen("screen 1186 741 2372 1482\nwindow 0 1 2 3 Finder") == nil)
        #expect(GuestScreen("screen 1186 741 2372 1482\nwindow 0 1 2 3 4 System Settings")?.windows.first?.owner == "System Settings")
    }
}
