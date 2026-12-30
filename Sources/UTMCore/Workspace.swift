import Foundation

/// The Web mode of an instance as this program last switched it. The guest holds the truth: its service is
/// enabled or not, and it keeps that over restarts. What is kept here is the forward on this Mac.
public struct WorkspaceState: Codable, Equatable {
    public var web: Bool
    public var forward: PortForward?
    public var lastPort: Int?
    public init(web: Bool, forward: PortForward? = nil, lastPort: Int? = nil) { self.web = web; self.forward = forward; self.lastPort = lastPort }
}

/// The workspace of an instance as the guest and this Mac report it right now. It never holds the token.
public struct WorkspaceStatus: Codable, Equatable {
    public let mode: String             // web or cli, as the guest reports it
    public let service: String          // the state of the guest's service
    public let jupyterlab: String
    public let files: String            // the common folder, in the guest: reached over SSH and shown in JupyterLab
    public let address: String?         // where a browser on this Mac reaches JupyterLab, without any credential
    public let access: String?          // what a request without the token got through the forward
}

/// The shared workspace: JupyterLab, installed in every base and off. `web` enables it in the guest and opens an
/// SSH forward to it on this Mac's loopback address; `cli` disables it and closes the forward. SSH and the
/// application are not touched by either. The token is made in the guest, stays there, and is printed only when
/// its owner asks for it.
public extension CopyManager {
    static let workspaceGuestPort = 8888
    static let workspaceHelper = "/usr/local/bin/utm-workspace"

    /// A command for the guest that succeeds only when the process of the workspace service itself listens on
    /// the workspace port. Another program that holds the port, whatever it answers, is not taken for JupyterLab.
    static func workspaceListens(_ guest: GuestKind) -> String {
        let port = CopyManager.workspaceGuestPort
        return guest.isLinux
            ? "p=$(systemctl show -p MainPID --value \"utm-workspace@$(id -un).service\"); [ \"${p:-0}\" -gt 0 ] && ss -H -ltnp \"sport = :\(port)\" | grep -q \"pid=$p,\""
            : "p=$(launchctl print gui/$(id -u)/org.utm.base.workspace 2>/dev/null | awk '$1 == \"pid\" {print $3; exit}'); [ -n \"$p\" ] && /usr/sbin/lsof -nP -a -p \"$p\" -iTCP:\(port) -sTCP:LISTEN >/dev/null 2>&1"
    }

    /// Whether JupyterLab itself answers on the guest port: its service is up, the process of that service is the
    /// one that listens, and a request without the token is refused the way JupyterLab refuses it. Asked at most
    /// `tries` times, two seconds apart. Every way to a forward goes through this.
    internal func workspaceAnswers(_ r: CopyRecord, session: GuestSSH, tries: Int) -> Bool {
        for attempt in 0..<tries {
            let service = CopyManager.fields(session.run("\(CopyManager.workspaceHelper) status").stdout)["service"]
            if service == "active", session.run(CopyManager.workspaceListens(r.kind)).succeeded,
               session.run("curl -s -o /dev/null -w '%{http_code}' --max-time 2 http://127.0.0.1:\(CopyManager.workspaceGuestPort)/api/status").stdout == "403" { return true }
            if attempt + 1 < tries { sleep(2) }
        }
        return false
    }
    /// The forward of an instance in the Web mode after a start: opened again only to JupyterLab itself. When
    /// something else holds the guest port, no forward stays that would show that program as the workspace.
    /// Returns why no forward is open, or nil.
    internal func restoreWorkspaceForward(_ r: inout CopyRecord, session: GuestSSH) throws -> String? {
        guard workspaceAnswers(r, session: session, tries: 30) else {
            try closeWorkspaceForward(&r); try save(r)
            return "JupyterLab does not listen and answer on the guest's loopback port \(CopyManager.workspaceGuestPort)"
        }
        try openWorkspaceForward(&r, session: session, port: nil)
        return nil
    }

    internal func workspaceSession(_ r: CopyRecord) throws -> GuestSSH {
        guard let (_, session) = reachableSession(r) else { throw UTMError(.state, "\(r.name) does not answer on SSH; start it first: utm-cli start \(r.name)") }
        guard session.run("test -x \(CopyManager.workspaceHelper)").succeeded else {
            throw UTMError(.incompatible, "the base of \(r.name) has no shared workspace: it was built before the workspace was part of a base. An instance of a base built with this version has it")
        }
        return session
    }
    internal static func fields(_ line: String) -> [String: String] {
        var out: [String: String] = [:]
        for f in line.split(separator: " ") { let p = f.split(separator: "=", maxSplits: 1).map(String.init); if p.count == 2 { out[p[0]] = p[1] } }
        return out
    }
    internal func workspaceReport(_ r: CopyRecord, session: GuestSSH) throws -> WorkspaceStatus {
        let f = CopyManager.fields(try session.require("reading the workspace", "\(CopyManager.workspaceHelper) status"))
        var address: String?, access: String?
        if let fw = r.workspace?.forward, fw.process.isAlive(runner: runner) {
            address = "http://127.0.0.1:\(fw.clientPort)/lab"
            let code = runner.run("/usr/bin/curl", ["-s", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "5", "http://127.0.0.1:\(fw.clientPort)/api/status"], timeout: 10).out
            access = code == "403" ? "asks for the token (HTTP 403 without it)" : code == "000" ? "no answer through the forward" : "HTTP \(code) without the token"
        }
        return WorkspaceStatus(mode: f["mode"] ?? "unknown", service: f["service"] ?? "unknown", jupyterlab: f["jupyterlab"] ?? "", files: f["files"] ?? "", address: address, access: access)
    }

    /// Switches the mode of a running instance. `port` fixes the port on this Mac for the Web mode.
    func workspace(_ name: String, web: Bool, port: Int? = nil) throws -> WorkspaceStatus {
        if let port, !(1...65535).contains(port) { throw UTMError(.invalidInput, "--port is a port number from 1 to 65535: \(port)", code: 2) }
        return try exclusively(name) {
            var r = try ready(name)
            let session = try workspaceSession(r)
            if web {
                try session.require("enabling the workspace", "\(CopyManager.workspaceHelper) on", timeout: 120)
                r.workspace = WorkspaceState(web: true, forward: r.workspace?.forward, lastPort: r.workspace?.lastPort); try save(r)
                // JupyterLab itself must answer: its service is up, and a request without the token is refused the
                // way JupyterLab refuses it. Another program on that port of the guest is not taken for it.
                guard workspaceAnswers(r, session: session, tries: 60) else { throw UTMError(.guest, "the workspace of \(name) was enabled, but JupyterLab does not listen and answer on the guest's loopback port \(CopyManager.workspaceGuestPort). If another program uses that port in the guest, give it another one; utm-cli workspace \(name) status shows the service") }
                try openWorkspaceForward(&r, session: session, port: port)
            } else {
                // The guest first: the record says CLI only once the guest has confirmed it.
                let off = try session.require("disabling the workspace", "\(CopyManager.workspaceHelper) off", timeout: 120)
                guard off.contains("mode=cli") else { throw UTMError(.guest, "the guest did not confirm the CLI mode: \(off)") }
                // The confirmed mode is kept at once; a forward that does not end stays recorded with it.
                r.workspace = WorkspaceState(web: false, forward: r.workspace?.forward, lastPort: r.workspace?.lastPort); try save(r)
                try closeWorkspaceForward(&r); try save(r)
            }
            return try workspaceReport(r, session: session)
        }
    }
    func workspaceStatus(_ name: String) throws -> WorkspaceStatus {
        let r = try ready(name)
        return try workspaceReport(r, session: try workspaceSession(r))
    }
    /// The instance's own token, read from the guest for its owner. It is returned to the caller and written nowhere.
    func workspaceToken(_ name: String) throws -> String {
        let r = try ready(name)
        return try workspaceSession(r).require("reading the workspace token", "\(CopyManager.workspaceHelper) token")
    }
    /// Registers a kernel that runs in an application's own environment: an interpreter in the guest, or a
    /// Compose service of a Linux instance's application.
    func workspaceKernel(_ name: String, kernel: String, python: String?, service: String?) throws -> String {
        let r = try ready(name)
        guard (python == nil) != (service == nil) else { throw UTMError(.invalidInput, "a kernel is of one interpreter (--python) or of one Compose service (--service)", code: 2) }
        if service != nil, !r.kind.isLinux { throw UTMError(.incompatible, "\(name) is a macOS guest: its applications run natively, so a kernel is of an interpreter (--python)") }
        let session = try workspaceSession(r)
        let target = python.map { "--python \(ShellQuote.quote($0))" } ?? "--service \(ShellQuote.quote(service!))"
        return try session.require("registering the kernel", "\(CopyManager.workspaceHelper) kernel \(ShellQuote.quote(kernel)) \(target)", timeout: 1800)
    }

    internal func openWorkspaceForward(_ r: inout CopyRecord, session: GuestSSH, port: Int?) throws {
        var state = r.workspace ?? WorkspaceState(web: true)
        let taken = Set((r.forwards ?? []).map(\.clientPort))
        func inUse(_ port: Int) -> UTMError { UTMError(.state, "the port \(port) on this Mac is in use; give another with --port, or none to have one chosen. The workspace of \(r.name) is enabled in the guest") }
        if let f = state.forward {
            if f.process.isAlive(runner: runner), port == nil || port == f.clientPort, Network.portOpen("127.0.0.1", f.clientPort, timeout: 1, runner: runner) { return }
            // Another port was asked for: it is looked at first, so a refusal leaves the working forward as it is.
            if let port, port != f.clientPort, taken.contains(port) || !Network.loopbackPortFree(port) { throw inUse(port) }
            try closeWorkspaceForward(&r); try save(r); state = r.workspace ?? state
        }
        // The port the user fixed, else the one it had, else JupyterLab's own, else any free one.
        let candidates = [port, state.lastPort, CopyManager.workspaceGuestPort].compactMap { $0 }
        var chosen = candidates.first { !taken.contains($0) && Network.loopbackPortFree($0) }
        if let port, chosen != port { throw inUse(port) }
        if chosen == nil { chosen = Network.freeLoopbackPort(in: 20000...29999, except: taken) }
        guard let client = chosen else { throw UTMError(.state, "no free loopback port for the workspace of \(r.name)") }
        var options = session.options
        if let i = options.firstIndex(of: "StrictHostKeyChecking=accept-new") { options[i] = "StrictHostKeyChecking=yes" }
        let pid = try spawnForward("/usr/bin/ssh", ["-N", "-o", "ExitOnForwardFailure=yes"] + options + ["-L", "127.0.0.1:\(client):127.0.0.1:\(CopyManager.workspaceGuestPort)", session.destination])
        var open = false
        for _ in 0..<20 { if Network.portOpen("127.0.0.1", client, timeout: 1, runner: runner) { open = true; break }; sleep(0.5) }
        guard open, let process = OwnedProcess.record(pid: pid, runner: runner) else {
            _ = kill(pid, SIGTERM)
            throw UTMError(.guest, "the forward of 127.0.0.1:\(client) to the workspace of \(r.name) did not come up; the instance runs and answers on SSH")
        }
        state.forward = PortForward(guestPort: CopyManager.workspaceGuestPort, clientPort: client, process: process); state.lastPort = client
        r.workspace = state
        do { try save(r) } catch { process.stop(runner: runner); throw error }
    }
    /// Ends the workspace forward. One whose process does not end stays recorded and is an error.
    internal func closeWorkspaceForward(_ r: inout CopyRecord) throws {
        guard var state = r.workspace, let f = state.forward else { return }
        if f.process.stop(runner: runner) { for _ in 0..<20 where f.process.isAlive(runner: runner) { sleep(0.25) } }
        guard !f.process.isAlive(runner: runner) else { throw UTMError(.state, "the workspace forward of \(r.name) on 127.0.0.1:\(f.clientPort) (process \(f.process.pid)) did not end; it is still recorded") }
        state.forward = nil; r.workspace = state
    }
}
