import Foundation
import Testing
@testable import UTMCore

/// Instances as remote control sees them, with every call recorded.
final class FakeControl: InstanceControl {
    var machines = ["one": "ID-ONE", "two": "ID-TWO"]
    var powers = ["one": "stopped", "two": "stopped"]
    var calls: [String] = []
    var guestKeys: [String: String?] = [:]
    var target: (host: String, port: Int)?
    func machine(_ name: String) -> String? { machines[name] }
    var powerGate: DispatchSemaphore?          // when set, a power query waits here, like an adapter that does not answer
    var onStart: () -> Void = {}
    func power(_ name: String) -> String { if let g = powerGate { g.wait(); g.signal() }; return powers[name] ?? "absent" }
    func report(_ name: String) throws -> [String] { calls.append("status \(name)"); return ["power: \(power(name))", "guest: not checked", "application: not checked"] }
    func startInstance(_ name: String) throws -> String { calls.append("start \(name)"); powers[name] = "started"; onStart(); return "started" }
    func stopInstance(_ name: String) throws -> String { calls.append("stop \(name)"); powers[name] = "stopped"; return "shut down" }
    func restartInstance(_ name: String) throws -> String { calls.append("restart \(name)"); return "restarted" }
    func guestSSH(_ name: String) -> (host: String, port: Int)? { target }
    func setGuestKeys(_ name: String, grant: Grant?) -> String? { guard power(name) == "started" else { return nil }; guestKeys.updateValue(grant?.fingerprint, forKey: name); return "written" }
}

// One after another: the tests take stream ports from the same loopback range.
@Suite(.serialized) final class AccessTests {
    let keyA = AccessKey(line: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA a")!
    let keyB = AccessKey(line: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBERERERERERERERERERERERERERERERERERERERERER b")!
    let root: URL
    let store: AccessStore
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("utm-cli-access-\(UUID().uuidString)")
        try Files.makeDirectory(root)
        store = AccessStore(DataRoot(root))
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    func kind(_ body: () throws -> Void) -> FailureKind? { do { try body(); return nil } catch { return (error as? UTMError)?.kind } }
    @discardableResult func grant(_ key: AccessKey, _ fingerprint: String, _ instance: String, expires: Date? = nil) throws -> Grant {
        try store.grant(key: key, fingerprint: fingerprint, label: "who", instance: instance, instanceID: "ID-\(instance.uppercased())", expires: expires)
    }
    func controller(_ control: FakeControl) -> AccessController { AccessController(store: store, control: control, gate: "/usr/local/bin/utm-cli", data: root.path) }

    @Test func onlyOnePlainPublicKeyIsAccepted() {
        #expect(AccessKey(line: "command=\"id\" \(keyA.line)") == nil)
        #expect(AccessKey(line: "\(keyA.line)\n\(keyB.line)\n") == nil)
        #expect(AccessKey(line: "ssh-ed25519 not-base64!") == nil)
        #expect(AccessKey(line: "# mine\n\(keyA.line) comment with spaces\n")?.line == keyA.line)
        #expect(keyA.fingerprint(runner: SystemRunner())?.hasPrefix("SHA256:") == true)
        #expect(keyA.fingerprint(runner: SystemRunner()) != keyB.fingerprint(runner: SystemRunner()))
    }

    @Test func onlyFourWordsAndOneNameAreARequest() {
        #expect(ControlRequest.parse("start") == ControlRequest(action: "start", instance: nil))
        #expect(ControlRequest.parse("stop one") == ControlRequest(action: "stop", instance: "one"))
        #expect(ControlRequest.parse("")?.action == "status")
        for bad in ["status; id", "cat /etc/passwd", "start one two", "remove one", "start $(id)", "START", "start\none", String(repeating: "a", count: 90)] { #expect(ControlRequest.parse(bad) == nil, "\(bad)") }
    }

    @Test func oneKeyHasOneInstanceAndOneInstanceOneKey() throws {
        try grant(keyA, "SHA256:A", "one")
        #expect(kind { try grant(keyB, "SHA256:B", "one") } == .conflictingInputs)      // a second key for the instance
        #expect(kind { try grant(keyA, "SHA256:A", "two") } == .conflictingInputs)      // a second instance for the key
        let other = try grant(keyB, "SHA256:B", "two")                                                                              // another key, another instance
        #expect(store.active().count == 2)
        #expect(try store.end("one", reason: "revoked") != nil)
        #expect(try store.end("one", reason: "revoked") == nil)
        // Once revoked, the instance can go to someone else; the pair that stays is untouched.
        #expect(try store.end("SHA256:B", reason: "revoked") != nil)
        let moved = try grant(keyB, "SHA256:B", "one")
        #expect(moved.relayPort != other.relayPort)
        #expect(store.grants().count == 3)
    }

    @Test func theSamePairKeepsItsPortAndNoOtherGrantGetsIt() throws {
        let first = try grant(keyA, "SHA256:A", "one")
        _ = try store.end("one", reason: "revoked")
        let other = try grant(keyB, "SHA256:B", "one")
        #expect(other.relayPort != first.relayPort)
        _ = try store.end("one", reason: "revoked")
        #expect(try grant(keyA, "SHA256:A", "one").relayPort == first.relayPort)
    }

    @Test func expiryEndsAGrantWithoutAnyoneAsking() throws {
        let now = Date()
        try grant(keyA, "SHA256:A", "one", expires: now.addingTimeInterval(60))
        #expect(try store.expire(now).count == 0)
        #expect(try store.expire(now.addingTimeInterval(61)).map(\.reason) == ["expired"])
        #expect(store.active(now).isEmpty)
        #expect(Grant.expiry("30m") != nil); #expect(Grant.expiry("7d") != nil); #expect(Grant.expiry("soon") == nil); #expect(Grant.expiry("2020-01-01T00:00:00Z") == nil)
    }

    @Test func aRequestIsDeniedForAnotherInstanceAnEndedGrantOrAReplacedMachine() throws {
        let g = try grant(keyA, "SHA256:A", "one")
        let machines = ["one": "ID-ONE", "two": "ID-TWO"]
        #expect(AccessPolicy.denial(ControlRequest(action: "start", instance: nil), grant: g, machine: { machines[$0] }) == nil)
        #expect(AccessPolicy.denial(ControlRequest(action: "start", instance: "one"), grant: g, machine: { machines[$0] }) == nil)
        #expect(AccessPolicy.denial(ControlRequest(action: "status", instance: "two"), grant: g, machine: { machines[$0] }) != nil)
        #expect(AccessPolicy.denial(ControlRequest(action: "status", instance: nil), grant: nil, machine: { machines[$0] }) != nil)
        #expect(AccessPolicy.denial(ControlRequest(action: "status", instance: nil), grant: g, machine: { _ in "ANOTHER" }) != nil)
        var ended = g; ended.ended = Stamp.iso()
        #expect(AccessPolicy.denial(ControlRequest(action: "status", instance: nil), grant: ended, machine: { machines[$0] }) != nil)
    }

    @Test func anEndpointKeyLineAllowsTheGateAndOneForwardOnly() throws {
        let g = try grant(keyA, "SHA256:A", "one", expires: Date().addingTimeInterval(3600))
        try grant(keyB, "SHA256:B", "two", expires: Date().addingTimeInterval(1))
        let lines = AccessPolicy.endpointKeys(store.grants(), gate: "/bin/utm-cli", data: "/d", now: Date().addingTimeInterval(5)).split(separator: "\n")
        #expect(lines.count == 1)        // the expired grant has no line
        #expect(lines[0].hasPrefix("restrict,port-forwarding,permitopen=\"127.0.0.1:\(g.relayPort)\",command=\"/bin/utm-cli access gate SHA256:A --data /d\",expiry-time=\""))
        #expect(lines[0].hasSuffix(" \(keyA.line) one"))
        #expect(lines[0].components(separatedBy: "permitopen").count == 2)
        for refused in ["pty", "agent-forwarding", "X11"] { #expect(!(lines[0].contains(refused))) }
        let sshd = AccessPolicy.sshdConfig(AccessConfig(port: 7777, listen: "0.0.0.0", endpoint: "h:7777", user: "me"), store)
        for line in ["AllowUsers me", "PasswordAuthentication no", "AllowTcpForwarding local", "PermitTTY no", "Subsystem sftp /usr/bin/false", "AuthenticationMethods publickey"] { #expect(sshd.contains(line + "\n"), "\(line)") }
    }

    @Test func aProfileIsSettingsAndPublicKeysWithNothingToRun() throws {
        let g = try grant(keyA, "SHA256:A", "one")
        let files = AccessPolicy.profile(.init(grant: g, user: "me", route: ("203.0.113.7", 7777), endpointKey: "ssh-ed25519 ENDPOINT", guestKeys: ["ssh-ed25519 GUEST"], guestUser: "ubuntu", guest: .ubuntu))
        #expect(files.keys.sorted() == ["README.txt", "known_hosts", "ssh_config"])
        let config = files["ssh_config"]!
        for hook in ["ProxyCommand", "LocalCommand", "Match", "Include", "KnownHostsCommand", "RemoteCommand"] { #expect(!(config.contains(hook)), "\(hook)") }
        #expect(config.contains("HostName 203.0.113.7\n  Port 7777\n  User me\n"))
        #expect(config.contains("Port \(g.relayPort)\n  User ubuntu\n  HostKeyAlias utm-guest-one\n  ProxyJump one-control\n"))
        #expect(config.contains("StrictHostKeyChecking yes"))
        // The endpoint and the guest are pinned apart, each under its own name.
        #expect(files["known_hosts"] == "utm-endpoint-one ssh-ed25519 ENDPOINT\nutm-guest-one ssh-ed25519 GUEST\n")
        #expect(files["README.txt"]!.contains("Route: 203.0.113.7:7777"))
        // A bare guest has no application section and no forward.
        #expect(!config.contains("LocalForward") && !config.contains("one-app") && !files["README.txt"]!.contains("The application in the guest"))
        // An application's interfaces: one forward for each distinct guest port, addresses on the client, the guide, nothing to run.
        let api = Interface(name: "API", scheme: "http", path: "/v1", guestPort: 8080), ui = Interface(name: "WEB_UI", scheme: "http", path: "/", guestPort: 8080), raw = Interface(name: "RAW", scheme: "tcp", path: "", guestPort: 9000)
        let app = AccessPolicy.profile(.init(grant: g, user: "me", route: ("203.0.113.7", 7777), endpointKey: "ssh-ed25519 ENDPOINT", guestKeys: ["ssh-ed25519 GUEST"], guestUser: "ubuntu", guest: .ubuntu,
                                             interfaces: [api, ui, raw], guide: "https://example.invalid/guide"))
        let appConfig = app["ssh_config"]!, text = app["README.txt"]!
        for hook in ["ProxyCommand", "LocalCommand", "Match", "Include", "KnownHostsCommand", "RemoteCommand", "PermitLocalCommand"] { #expect(!(appConfig.contains(hook)), "\(hook)") }
        #expect(appConfig.components(separatedBy: "LocalForward").count == 3)
        #expect(appConfig.contains("Host one-app\n") && appConfig.contains("  LocalForward 127.0.0.1:8080 127.0.0.1:8080\n  LocalForward 127.0.0.1:9000 127.0.0.1:9000\n") && appConfig.contains("ExitOnForwardFailure yes"))
        #expect(appConfig.contains("Host one-control one one-app\n"))
        #expect(text.contains("http://127.0.0.1:8080/v1") && text.contains("http://127.0.0.1:8080/\n") && text.contains("tcp://127.0.0.1:9000") && text.contains("Guide: https://example.invalid/guide"))
        #expect(text.contains("ssh -F ssh_config one-control start") && text.contains("ssh -F ssh_config -N one-app") && text.contains("ssh -F ssh_config one-control stop") && text.contains("nc -z 127.0.0.1 8080"))
        #expect(AccessConfig.route("host.example:2222", defaultPort: 7777)?.port == 2222)
        #expect(AccessConfig.route("192.168.1.5", defaultPort: 7777)?.port == 7777)
        #expect(AccessConfig.route("bad host", defaultPort: 7777) == nil); #expect(AccessConfig.route("h:0", defaultPort: 7777) == nil)
    }

    /// Runs the production key list script on a file of this Mac, as a guest runs it for its own list.
    func keyList(_ file: URL, _ key: AccessKey?) -> ProcessResult {
        SystemRunner().run("/bin/sh", ["-s", "--"] + (key.map { [$0.type, $0.data] } ?? []), input: Data(GuestKeyList.script(file: file.path, rootOwned: false).utf8),
                           timeout: 30, environment: nil, directory: nil)
    }
    @Test(arguments: ["\n", "\r\n"], [true, false])
    func theKeyListScriptManagesOnlyItsOwnEntryWhateverTheLineEndings(ending: String, finalNewline: Bool) throws {
        let dir = root.appendingPathComponent("list-\(UUID().uuidString)"); try Files.makeDirectory(dir)
        let file = dir.appendingPathComponent("authorized_keys")
        // An owner entry, an administrator entry with options, a comment and an empty line.
        let lines = ["ssh-ed25519 OWNER me", "from=\"10.0.0.0/8\",command=\"/bin/date -u\",environment=\"A=b c\" ssh-rsa ADMIN admin@laptop", "# a note", "", "ssh-ed25519 OTHER utm-cli-access-not-ours"]
        let own = lines.joined(separator: ending) + (finalNewline ? ending : "")
        try Files.write(own, to: file, mode: 0o640)
        func text() -> String { Files.text(file)! }
        func mode() -> Int { ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.posixPermissions] as? Int) ?? 0 }

        // A list its owner made read-only is still managed, and stays read-only.
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        #expect(keyList(file, keyA).out == "written" && mode() == 0o400)
        #expect(keyList(file, nil).out == "written" && mode() == 0o400)
        try Files.write(own, to: file, mode: 0o640)
        // Nothing granted: the list is not touched at all.
        #expect(keyList(file, nil).out == "in place" && text() == own)
        // A grant: the entry is appended, every other byte stays, the file keeps its mode.
        #expect(keyList(file, keyA).out == "written")
        // A last line that had no ending gets a plain newline before the entry; one that had its ending keeps it.
        let kept = lines.joined(separator: ending) + (finalNewline ? ending : "\n")
        let granted = kept + "\(keyA.line) utm-cli-access\n"
        #expect(text() == granted && mode() == 0o640)
        // Synchronizing again changes nothing, not even the file itself.
        let before = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
        #expect(keyList(file, keyA).out == "in place" && text() == granted)
        let after = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
        #expect(after == before)
        // Another user's grant replaces the service's entry alone.
        #expect(keyList(file, keyB).out == "written" && text() == kept + "\(keyB.line) utm-cli-access\n")
        // Revocation and expiry remove it alone; what the administrator had is back, ended as the lines before it end.
        #expect(keyList(file, nil).out == "written")
        #expect(text() == kept)
        #expect(keyList(file, nil).out == "in place")
        // The service's entry written with the guest's own line ending, and twice, is still recognised and replaced by one.
        try Files.write(lines.joined(separator: ending) + ending + "\(keyA.line) utm-cli-access" + ending + "\(keyB.line) utm-cli-access" + (finalNewline ? ending : ""), to: file, mode: 0o640)
        #expect(keyList(file, keyA).out == "written" && text() == lines.joined(separator: ending) + ending + "\(keyA.line) utm-cli-access\n")
        // The same key kept by the administrator under another comment is the administrator's and stays.
        try Files.write("\(keyA.line) mine" + ending + "\(keyA.line) utm-cli-access" + (finalNewline ? ending : ""), to: file, mode: 0o640)
        #expect(keyList(file, nil).out == "written" && text() == "\(keyA.line) mine" + ending)
    }

    @Test func aKeyListThatCannotBeReadOrPreparedIsLeftAsItIsAndSaidSo() throws {
        let dir = root.appendingPathComponent("list-\(UUID().uuidString)"); try Files.makeDirectory(dir)
        let file = dir.appendingPathComponent("authorized_keys")
        let own = "ssh-ed25519 OWNER me\r\nfrom=\"10.0.0.0/8\" ssh-rsa ADMIN admin@laptop"
        try Files.write(own, to: file, mode: 0o600)
        let fm = FileManager.default
        // Reading fails.
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        for key in [keyA, nil] {
            let r = keyList(file, key)
            #expect(!r.ok && r.out.isEmpty && r.err.contains("could not be read"), "\(r)")
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(Files.text(file) == own)
        // The new list cannot be written beside the old one.
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        let r = keyList(file, keyA)
        #expect(!r.ok && r.err.contains("beside"), "\(r)")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let left = try fm.contentsOfDirectory(atPath: dir.path)
        #expect(Files.text(file) == own && left == ["authorized_keys"])
        // The list is not there: nothing is created, and nothing else in the folder the script runs in is removed.
        try fm.removeItem(at: file)
        try Files.write("mine", to: dir.appendingPathComponent(".s"))
        let gone = SystemRunner().run("/bin/sh", ["-s", "--", keyA.type, keyA.data], input: Data(GuestKeyList.script(file: file.path, rootOwned: false).utf8), timeout: 30, environment: nil, directory: dir.path)
        #expect(!gone.ok && !Files.exists(file) && Files.text(dir.appendingPathComponent(".s")) == "mine")
    }

    @Test func theGrantFixtureIsWhatTheStoreReads() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("fixtures/contracts/access-grants.json")
        let grants = try Files.readJSON([Grant].self, from: fixture)
        #expect(grants.first?.instance == "demo"); #expect(grants.first?.ended == nil)
        #expect(AccessKey(line: grants[0].key) != nil)
    }

    /// A listener that sends one greeting and then sends back every byte it gets, until the other side closes.
    func greeter() -> (port: Int, close: () -> Void) {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        let bound = Relay.with(Relay.address("127.0.0.1", 0)) { bind(s, $0, $1) }
        #expect(bound == 0); listen(s, 4)
        var a = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(s, $0, &len) } }
        Thread.detachNewThread { while true { let c = accept(s, nil, nil); if c < 0 { return }; _ = "hello\n".withCString { write(c, $0, 6) }; Thread.detachNewThread { var b: UInt8 = 0; while read(c, &b, 1) > 0 { _ = write(c, &b, 1) }; close(c) } } }
        return (Int(UInt16(bigEndian: a.sin_port)), { close(s) })
    }
    func connect(_ port: Int) -> Int32 {
        let c = socket(AF_INET, SOCK_STREAM, 0)
        return Relay.with(Relay.address("127.0.0.1", port)) { Darwin.connect(c, $0, $1) } == 0 ? c : -1
    }
    /// Whether a new connection to the port gets nothing: refused, or closed at once without a byte.
    func refused(_ port: Int) -> Bool { let c = connect(port); if c < 0 { return true }; defer { close(c) }; var b: UInt8 = 0; return read(c, &b, 1) <= 0 }
    func line(_ fd: Int32) -> String { var out = [UInt8](), b: UInt8 = 0; while read(fd, &b, 1) == 1, b != 10 { out.append(b) }; return String(decoding: out, as: UTF8.self) }

    @Test func endingAGrantCutsItsOpenConnectionsAndLeavesTheOtherPair() throws {
        let guest = greeter(); defer { guest.close() }
        let control = FakeControl(); control.target = ("127.0.0.1", guest.port); control.powers = ["one": "started", "two": "started"]
        let a = try grant(keyA, "SHA256:A", "one"), b = try grant(keyB, "SHA256:B", "two")
        let c = controller(control); defer { c.stop() }
        #expect(c.sync() == [])
        let first = connect(a.relayPort), second = connect(b.relayPort)
        #expect(line(first) == "hello"); #expect(line(second) == "hello")
        #expect(c.sessions()["SHA256:A"]?.count == 1)
        #expect(Files.text(store.authorizedKeys)?.split(separator: "\n").count == 2)

        _ = try store.end("one", reason: "revoked")
        let report = c.sync(guestsNow: true).filter { $0.contains("access of") }
        #expect(report.count == 1)
        #expect(report[0].contains("revoked") && report[0].contains("1 open connection(s) closed") && report[0].contains("power started (unchanged)"), "\(report[0])")
        var byte: UInt8 = 0
        let got = read(first, &byte, 1)
        #expect(got == 0)                       // the revoked user's connection is closed
        #expect(refused(a.relayPort))                                // and a new one gets nothing
        #expect(control.guestKeys.keys.contains("one") && control.guestKeys["one"]! == nil)            // the guest's list holds the owner's key only
        #expect(control.powers["one"] == "started")
        #expect(c.sessions()["SHA256:B"]?.count == 1)               // the other pair is untouched
        _ = "still\n".withCString { write(second, $0, 6) }
        #expect(line(second) == "still")                                 // and still carries data both ways, without reconnecting
        #expect(Files.text(store.authorizedKeys)?.split(separator: "\n").count == 1)
        #expect(c.sessions()["SHA256:A"] == nil)
        close(first); close(second)
    }

    @Test func theGateCarriesOutOnlyWhatTheGrantCovers() throws {
        let control = FakeControl(), c = controller(control); defer { c.stop() }
        try grant(keyA, "SHA256:A", "one")
        var said: [String] = []
        #expect(c.handle(fingerprint: "SHA256:A", command: "status", client: "c") { said.append($0) } == 0)
        #expect(said.last == "access: until revoked")
        #expect(c.handle(fingerprint: "SHA256:A", command: "start", client: "c") { _ in } == 0)
        #expect(control.guestKeys["one"] == "SHA256:A")             // the user's key reaches the guest once it is up
        #expect(c.handle(fingerprint: "SHA256:A", command: "stop one", client: "c") { _ in } == 0)
        #expect(c.handle(fingerprint: "SHA256:A", command: "start two", client: "c") { _ in } == 77)
        #expect(c.handle(fingerprint: "SHA256:A", command: "status; id", client: "c") { _ in } == 2)
        #expect(c.handle(fingerprint: "SHA256:Z", command: "start", client: "c") { _ in } == 77)
        // Revoked while the instance is off: the key leaves the guest's list when the guest next runs.
        _ = try store.end("one", reason: "revoked")
        _ = c.sync(guestsNow: true)
        #expect(control.guestKeys["one"]! == "SHA256:A")
        control.powers["one"] = "started"
        _ = c.sync(guestsNow: true)
        #expect(control.guestKeys["one"]! == nil)
        #expect(c.handle(fingerprint: "SHA256:A", command: "status", client: "c") { _ in } == 77)
        #expect(control.calls == ["status one", "start one", "stop one"])
    }

    @Test func theControlSocketCarriesARequestAndItsStatus() throws {
        let path = "/tmp/utm-cli-\(UUID().uuidString.prefix(8)).sock"      // a socket path has room for about 100 bytes
        defer { unlink(path) }
        try ControlSocket.serve(path: path) { request, reply in reply("got \(request["op"] ?? "")"); reply("two\nlines"); return 7 }
        var lines: [String] = []
        #expect(ControlSocket.call(path: path, ["op": "ping"]) { lines.append($0) } == 7)
        #expect(lines == ["got ping", "two", "lines"])
        #expect((try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int).map { $0 & 0o077 } == 0)
        #expect(ControlSocket.call(path: root.appendingPathComponent("none.sock").path, ["op": "ping"]) { _ in } == nil)
    }

    @Test func revokingEndsTheValidGrantNotAnExpiredEntry() throws {
        let now = Date()
        try grant(keyA, "SHA256:A", "one", expires: now.addingTimeInterval(-1) + 2)
        // Nobody marked the expiry yet (the service was not running); the instance goes to another key.
        let later = now.addingTimeInterval(10)
        let second = try store.grant(key: keyB, fingerprint: "SHA256:B", label: "who", instance: "one", instanceID: "ID-ONE", expires: nil, now: later)
        let ended = try store.end("one", reason: "revoked", now: later)
        #expect(ended?.fingerprint == second.fingerprint)
        #expect(store.active(later).isEmpty)
        #expect(store.grants().map(\.reason) == ["expired", "revoked"])
    }

    @Test func aHistoryThatCannotBeReadIsNeverReplaced() throws {
        try grant(keyA, "SHA256:A", "one")
        try Files.write("{ not the grants", to: store.grantsFile)
        #expect(kind { try grant(keyB, "SHA256:B", "two") } == .missingData)
        #expect(kind { _ = try store.end("one", reason: "revoked") } == .missingData)
        #expect(Files.text(store.grantsFile) == "{ not the grants")
    }

    @Test func aKeyThatMovesToAnotherInstanceGetsANewStreamAndLosesTheOldOne() throws {
        let guest = greeter(); defer { guest.close() }
        let control = FakeControl(); control.target = ("127.0.0.1", guest.port); control.powers = ["one": "started", "two": "started"]
        let now = Date()
        let first = try grant(keyA, "SHA256:A", "one", expires: now.addingTimeInterval(60))
        let c = controller(control); defer { c.stop() }
        c.sync(now: now)
        let held = connect(first.relayPort)
        #expect(line(held) == "hello")
        // The grant expires and the same key is assigned another instance before the service looks again.
        let later = now.addingTimeInterval(61)
        let second = try store.grant(key: keyA, fingerprint: "SHA256:A", label: "who", instance: "two", instanceID: "ID-TWO", expires: nil, now: later)
        c.sync(now: later)
        let report = c.sync(now: later, guestsNow: true).filter { $0.contains("access of") }
        #expect(report.count == 1 && report[0].contains("one: access of SHA256:A") && report[0].contains("expired"), "\(report)")
        var byte: UInt8 = 0
        let got = read(held, &byte, 1)
        #expect(got == 0)                                                // the stream to the first instance is cut
        #expect(refused(first.relayPort))
        let fresh = connect(second.relayPort)                            // and the new grant has its own
        #expect(line(fresh) == "hello")
        close(held); close(fresh)
    }

    @Test func anExpiryThatCannotBeReadBackIsNeverNoExpiry() throws {
        for refused in ["99999999d", "infd", "nanh", "1e30m", "9999-01-01T00:00:00Z"] { #expect(Grant.expiry(refused) == nil, "\(refused)") }
        #expect(Grant.expiry("3650d") != nil)
        var g = try grant(keyA, "SHA256:A", "one")
        #expect(g.active())
        g.expires = "2027-13-45 soon"                                // a stamp the reader does not take
        #expect(!g.active() && g.state() == "expired")
        g.expires = ""
        #expect(!g.active())
    }

    @Test func aSideThatOnlyStopsSendingStillGetsItsAnswer() throws {
        let guest = greeter(); defer { guest.close() }
        let control = FakeControl(); control.target = ("127.0.0.1", guest.port); control.powers = ["one": "started"]
        let g = try grant(keyA, "SHA256:A", "one")
        let c = controller(control); defer { c.stop() }
        c.sync()
        let client = connect(g.relayPort)
        #expect(line(client) == "hello")
        _ = "last\n".withCString { write(client, $0, 5) }
        shutdown(client, SHUT_WR)                                    // nothing more to send; the answer is still to come
        #expect(line(client) == "last")
        var byte: UInt8 = 0
        let end = read(client, &byte, 1)
        #expect(end == 0)                                            // then the guest's side closes too and the stream ends
        close(client)
    }

    @Test func theOwnerIsToldWhatBecameOfAGrantEvenWhenTheServicesOwnPassWasFirst() throws {
        let control = FakeControl(); control.powers = ["one": "started"]
        try grant(keyA, "SHA256:A", "one")
        let c = controller(control); defer { c.stop() }
        c.sync()
        _ = try store.end("one", reason: "revoked")
        c.sync()                                                     // the service's own pass ends the stream
        let told = c.sync(guestsNow: true)                           // the owner's request, a moment later
        #expect(told.filter { $0.contains("one: access of SHA256:A") && $0.contains("revoked") }.count == 1, "\(told)")
        #expect(control.guestKeys["one"]! == nil)                    // and the guest's list is cleared before the answer
        #expect(c.sync(guestsNow: true).filter { $0.contains("access of") }.isEmpty)       // told once
    }

    @Test func anAdapterThatDoesNotAnswerNeverKeepsAnotherGrantsStreamOpenPastItsExpiry() throws {
        let guest = greeter(); defer { guest.close() }
        let control = FakeControl(); control.target = ("127.0.0.1", guest.port); control.powers = ["one": "started", "two": "started"]
        let now = Date()
        try grant(keyA, "SHA256:A", "one")
        let b = try grant(keyB, "SHA256:B", "two", expires: now.addingTimeInterval(30))
        let c = controller(control); defer { c.stop() }
        c.sync(now: now)
        let held = connect(b.relayPort)
        #expect(line(held) == "hello")
        // The first grant ends while the adapter has stopped answering: finding out the machine's power would wait.
        let stuck = DispatchSemaphore(value: 0); control.powerGate = stuck
        _ = try store.end("one", reason: "revoked")
        let began = Date()
        c.sync(now: now.addingTimeInterval(1))
        // The second grant expires meanwhile; its stream is cut by the next pass all the same.
        c.sync(now: now.addingTimeInterval(31))
        var byte: UInt8 = 0
        let got = read(held, &byte, 1)
        #expect(got == 0 && Date().timeIntervalSince(began) < 5)
        stuck.signal(); close(held)
    }

    @Test func aStartNeverRemovesTheKeyOfAGrantThatReplacedItsOwn() throws {
        let control = FakeControl(), c = controller(control); defer { c.stop() }
        try grant(keyA, "SHA256:A", "one")
        // While the machine starts, the owner revokes and assigns the same key again: another entry of the history.
        let keyA = self.keyA
        control.onStart = { [store] in
            _ = try? store.end("one", reason: "revoked")
            _ = try? store.grant(key: keyA, fingerprint: "SHA256:A", label: "again", instance: "one", instanceID: "ID-ONE", expires: nil, now: Date().addingTimeInterval(2))
            control.guestKeys.updateValue("SHA256:A", forKey: "one")       // the pass after that change put the new grant's key in place
        }
        var said: [String] = []
        #expect(c.handle(fingerprint: "SHA256:A", command: "start", client: "c") { said.append($0) } == 0)
        #expect(control.guestKeys["one"]! == "SHA256:A")             // still there: the start wrote and removed nothing
        #expect(said.last?.contains("the assignment was changed") == true)
    }

    @Test func theScreenRefreshAgentIsWellFormedAndInstalledOnlyWhenItDiffers() throws {
        let dir = root.appendingPathComponent("refresh"); try Files.makeDirectory(dir)
        try Files.write(ScreenRefresh.agent(login: "vmuser"), to: dir.appendingPathComponent("a.plist"))
        try Files.write(ScreenRefresh.script, to: dir.appendingPathComponent("a.js"))
        let runner = SystemRunner()
        #expect(runner.run("/usr/bin/plutil", ["-lint", dir.appendingPathComponent("a.plist").path]).ok)
        #expect(runner.run("/usr/bin/osacompile", ["-l", "JavaScript", "-o", dir.appendingPathComponent("a.scpt").path, dir.appendingPathComponent("a.js").path]).ok)     // it parses
        #expect(ScreenRefresh.script.contains("/var/db/utm-base/screen-sharing"))          // idle while Screen Sharing is off
        // The command, run in a home folder of its own: the first run writes both files, the second finds them current.
        let home = dir.appendingPathComponent("home"); try Files.makeDirectory(home)
        func run() -> String { runner.run("/bin/sh", ["-c", ScreenRefresh.command(login: "vmuser").replacingOccurrences(of: "launchctl", with: "false")], input: nil, timeout: 30, environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"], directory: nil).out }
        #expect(run().hasPrefix("installed"))
        #expect(run().hasPrefix("current"))
        // A file that cannot be written is a failure, not an installation.
        try FileManager.default.removeItem(at: home.appendingPathComponent("Library/utm-cli/screen-refresh.js"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: home.appendingPathComponent("Library/utm-cli").path)
        let failed = runner.run("/bin/sh", ["-c", ScreenRefresh.command(login: "vmuser").replacingOccurrences(of: "launchctl", with: "false")], input: nil, timeout: 30, environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"], directory: nil)
        #expect(!failed.ok && !failed.out.contains("installed"))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.appendingPathComponent("Library/utm-cli").path)
        #expect(run().hasPrefix("installed"))
        #expect(Files.text(home.appendingPathComponent("Library/utm-cli/screen-refresh.js")) == ScreenRefresh.script)
        #expect(Files.text(home.appendingPathComponent("Library/LaunchAgents/utm-cli.screen-refresh.plist")) == ScreenRefresh.agent(login: "vmuser"))
    }
}
