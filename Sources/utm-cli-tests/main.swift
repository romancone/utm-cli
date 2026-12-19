import Foundation
import CLICore
import Recipes
import StockUTM
import GuestAccess
import AccessControl
import Bench

// Offline tests: no VM, no UTM, no network beyond this machine's loopback. Run: swift run utm-cli-tests
var passed = 0, failed = 0
func check(_ name: String, _ ok: @autoclosure () throws -> Bool) {
    let r = (try? ok()) ?? false
    if r { passed += 1; print("ok   \(name)") } else { failed += 1; print("FAIL \(name)") }
}
func throwsError(_ body: () throws -> Void) -> Bool { do { try body(); return false } catch { return true } }
func section(_ s: String) { print("# \(s)") }
let fm = FileManager.default
let tmp = fm.temporaryDirectory.appendingPathComponent("utm-cli-tests-\(getpid())")
try? fm.removeItem(at: tmp); try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tmp) }
signal(SIGPIPE, SIG_IGN)

section("core")
do {
    let a = try Args(["x", "--key", "v", "--force", "y", "--key", "w"], flags: ["force"])
    check("arguments: positionals, options and flags", a.positional == ["x", "y"] && a.option("key") == "w" && a.all("key") == ["v", "w"] && a.flag("force"))
    check("arguments: an option without a value is an error", throwsError { _ = try Args(["--key"]) })
    let now = Clock.parse("2030-01-01T00:00:00Z")!
    check("expiry: 30m, 2h, 7d and ISO", Clock.expiry("30m", now: now) == now.addingTimeInterval(1800) && Clock.expiry("2h", now: now) == now.addingTimeInterval(7200) && Clock.expiry("7d", now: now) == now.addingTimeInterval(604800) && Clock.expiry("2030-02-01T00:00:00Z") != nil)
    check("expiry: anything else is refused", Clock.expiry("soon") == nil && Clock.expiry("-1h") == nil && Clock.expiry("5") == nil && Clock.expiry("0m") == nil)
    check("expiry: OpenSSH form is UTC, to the second", Clock.sshExpiry(now.addingTimeInterval(5)) == "20300101000005Z")
    check("expiry: the guest copy is rounded up to the minute, never down", Clock.sshExpiryMinute(now.addingTimeInterval(5)) == "203001010001Z" && Clock.sshExpiryMinute(now) == "203001010000Z")
    check("names: lower-case letters, digits, hyphens", Names.valid("vm-1") && !Names.valid("VM") && !Names.valid("a b") && !Names.valid("../x") && !Names.valid("") && !Names.valid(String(repeating: "a", count: 41)))
}

section("recipes")
let catRoot = tmp.appendingPathComponent("catalog")
try fm.createDirectory(at: catRoot, withIntermediateDirectories: true)
try """
{"schema_version":1,"recipes":[{"id":"llama.cpp","guests":[
 {"guest":"ubuntu-26.04","compute":"vulkan","recommended":"v1-r2","latest":"v1-r2","versions":[
   {"version":"v1-r1","status":"withdrawn","withdrawn_reason":"bad seal","path":"recipes/u/v1-r1","artifact":"a-r1.utm"},
   {"version":"v1-r2","status":"active","path":"recipes/u/v1-r2","artifact":"a-r2.utm"},
   {"version":"v1-r3","status":"unverified","path":"recipes/u/v1-r3","artifact":"a-r3.utm"}]},
 {"guest":"macos-27","compute":"metal","recommended":"v1-r2","latest":"v1-r2","versions":[
   {"version":"v1-r2","status":"active","path":"recipes/m/v1-r2","artifact":"m-r2.utm"}]}]}]}
""".write(to: catRoot.appendingPathComponent("catalog.json"), atomically: true, encoding: .utf8)
let cat = try Catalog(root: catRoot)
do {
    check("catalog: versions are read", cat.versions.count == 4)
    check("resolve: a recipe with several guests needs a guest", cat.resolve(id: "llama.cpp", guest: nil, version: nil) == .needGuest(["macos-27", "ubuntu-26.04"]))
    if case .ok(let v) = cat.resolve(id: "llama.cpp", guest: "ubuntu-26.04", version: nil) { check("resolve: the recommended version by default", v.version == "v1-r2") } else { check("resolve: the recommended version by default", false) }
    if case .withdrawn(let v) = cat.resolve(id: "llama.cpp", guest: "ubuntu-26.04", version: "v1-r1", allowUnverified: true) { check("resolve: a withdrawn version is never usable", v.withdrawnReason == "bad seal") } else { check("resolve: a withdrawn version is never usable", false) }
    if case .unverified = cat.resolve(id: "llama.cpp", guest: "ubuntu-26.04", version: "v1-r3") { check("resolve: an unverified version is refused by default", true) } else { check("resolve: an unverified version is refused by default", false) }
    if case .ok = cat.resolve(id: "llama.cpp", guest: "ubuntu-26.04", version: "v1-r3", allowUnverified: true) { check("resolve: an unverified version only by name and with the flag", true) } else { check("resolve: an unverified version only by name and with the flag", false) }
    if case .unknown = cat.resolve(id: "nope", guest: nil, version: nil) { check("resolve: unknown recipe", true) } else { check("resolve: unknown recipe", false) }
    check("catalog: a folder without catalog.json is refused", throwsError { _ = try Catalog(root: tmp) })
}

section("package identity")
func makePackage(_ name: String, recipe: String, backend: String = "QEMU", tamperRecord: Bool = false) throws -> URL {
    let p = tmp.appendingPathComponent("images/\(name).utm")
    try fm.createDirectory(at: p.appendingPathComponent("Data"), withIntermediateDirectories: true)
    let config: [String: Any] = ["ConfigurationVersion": 4, "Backend": backend, "Information": ["Name": name, "UUID": UUID().uuidString],
        "Drive": [["Identifier": UUID().uuidString, "ImageName": "disk.img"]], "Network": [["Mode": backend == "QEMU" ? "Emulated" : "Shared", "MacAddress": "00:11:22:33:44:55"]]]
    try NativeConfig.write(config, p)
    try Data("disk".utf8).write(to: p.appendingPathComponent("Data/disk.img"))
    try Data("x".utf8).write(to: p.appendingPathComponent(".DS_Store")); try Data("x".utf8).write(to: p.appendingPathComponent("screenshot.png"))
    let d = tamperRecord ? String(repeating: "0", count: 64) : try PackageDigest.digest(of: p)
    try JSONSerialization.data(withJSONObject: ["recipe": recipe, "built": "2030-01-01T00:00:00Z", "package_digest": ["sha256": d]]).write(to: BuildRecord.url(for: p))
    return p
}
let pkgU = try makePackage("a-r2", recipe: "llama.cpp/ubuntu-26.04/v1-r2")
do {
    let files = PackageDigest.files(in: pkgU)
    check("digest: Finder metadata and UTM's preview are not part of it", files == ["Data/disk.img", "config.plist"])
    let sh = Shell.run("/bin/sh", ["-c", "cd '\(pkgU.path)' && find . -type f ! -name .DS_Store ! -name screenshot.png | sed 's|^\\./||' | LC_ALL=C sort | while IFS= read -r f; do printf '%s  %s\\n' \"$(shasum -a 256 \"$f\" | cut -d' ' -f1)\" \"$f\"; done | shasum -a 256 | cut -d' ' -f1"]).out
    check("digest: equal to the recipe tree's shell computation", try PackageDigest.digest(of: pkgU) == sh && sh.count == 64)
    check("verify: a package that matches its build record", ImageRegistry.verify(package: pkgU).ok)
    let bad = try makePackage("bad", recipe: "llama.cpp/ubuntu-26.04/v1-r2", tamperRecord: true)
    check("verify: a digest that differs from the record is refused", !ImageRegistry.verify(package: bad).ok)
    check("verify: a registered digest that differs is refused", !ImageRegistry.verify(package: pkgU, expectDigest: String(repeating: "1", count: 64)).ok)
    try fm.removeItem(at: BuildRecord.url(for: bad)); check("verify: no build record, no pass", !ImageRegistry.verify(package: bad).ok)
}
let home = Home(tmp.appendingPathComponent("home"))
let reg = ImageRegistry(home)
do {
    let i = try reg.register(package: pkgU, catalog: cat, allowUnverified: false)
    check("register: an active version is remembered with its digest", reg.find("a-r2")?.digest == i.digest && i.guest == "ubuntu-26.04")
    let w = try makePackage("a-r1", recipe: "llama.cpp/ubuntu-26.04/v1-r1")
    check("register: a withdrawn version is refused, even with the flag", throwsError { _ = try reg.register(package: w, catalog: cat, allowUnverified: true) })
    let u = try makePackage("a-r3", recipe: "llama.cpp/ubuntu-26.04/v1-r3")
    check("register: an unverified version is refused without the flag", throwsError { _ = try reg.register(package: u, catalog: cat, allowUnverified: false) })
    check("register: an unverified version is accepted with the flag", !throwsError { _ = try reg.register(package: u, catalog: cat, allowUnverified: true) })
    try reg.forget("a-r3"); check("forget: the entry goes, the package stays", reg.find("a-r3") == nil && fm.fileExists(atPath: u.path))
}

section("stock UTM adapter")
do {
    let l = UTMApp.parseList("\"A1\\tname one\\tstopped\\tqemu\\t/x/y.utm/\\nB2\\tn2\\tstarted\\tapple\\t/z.utm\\n\"")
    check("list: parsed from the scripting reply", l == [VMRef(id: "A1", name: "name one", status: "stopped", backend: "qemu", path: "/x/y.utm"), VMRef(id: "B2", name: "n2", status: "started", backend: "apple", path: "/z.utm")])
    check("list: a malformed line is dropped", UTMApp.parseList("only\\ttwo").isEmpty)
    var c = try NativeConfig.read(pkgU)
    let before = (c["Information"] as! [String: Any])["UUID"] as! String
    let id = NativeConfig.personalize(&c, name: "copy")
    let mac = ((c["Network"] as! [[String: Any]])[0]["MacAddress"] as! String)
    check("copy: new identifier, name and hardware address", id.id != before && (c["Information"] as! [String: Any])["Name"] as? String == "copy" && mac == id.mac && mac != "00:11:22:33:44:55")
    check("copy: the hardware address is locally administered and unicast", (UInt8(mac.prefix(2), radix: 16)! & 0x03) == 0x02)
    check("memory: the Mac keeps 10 GiB, or half on a small Mac", NativeConfig.hostReserveMiB(hostBytes: 16 << 30, environment: [:]) == 10240 && NativeConfig.hostReserveMiB(hostBytes: 8 << 30, environment: [:]) == 4096 && NativeConfig.hostReserveMiB(hostBytes: 16 << 30, environment: ["UTM_CLI_HOST_RESERVE_MIB": "4096"]) == 4096)
    check("memory: the default leaves the reserve", NativeConfig.defaultMemoryMiB(image: 8192, hostBytes: 16 << 30) == 6144 && NativeConfig.defaultMemoryMiB(image: 8192, hostBytes: 64 << 30) == 8192 && NativeConfig.defaultMemoryMiB(image: 4096, hostBytes: 16 << 30) == 4096 && NativeConfig.defaultMemoryMiB(image: 8192, hostBytes: 8 << 30) == 4096)
    check("memory: one 6 GiB guest fits on a 16 GiB Mac, a second one does not", NativeConfig.fits(wanted: 6144, running: 0, hostBytes: 16 << 30, environment: [:]).ok && !NativeConfig.fits(wanted: 6144, running: 6144, hostBytes: 16 << 30, environment: [:]).ok && !NativeConfig.fits(wanted: 8192, running: 0, hostBytes: 16 << 30, environment: [:]).ok)
    NativeConfig.setMemory(&c, miB: 6144); check("memory: written to the copy's configuration", NativeConfig.memoryMiB(c) == 6144)
    NativeConfig.attachSeed(&c); NativeConfig.attachSeed(&c)
    let seeds = (c["Drive"] as! [[String: Any]]).filter { $0["Identifier"] as? String == NativeConfig.seedIdentifier }
    check("seed: exactly one designated drive, read-only, VirtIO", seeds.count == 1 && seeds[0]["ReadOnly"] as? Bool == true && seeds[0]["Interface"] as? String == "VirtIO")
    NativeConfig.forwardSSH(&c, hostPort: 42222, isolated: true)
    let n = (c["Network"] as! [[String: Any]])[0], f = (n["PortForward"] as! [[String: Any]])[0]
    check("network: guest SSH on a loopback port only, guest isolated", f["HostAddress"] as? String == "127.0.0.1" && f["HostPort"] as? Int == 42222 && f["GuestPort"] as? Int == 22 && n["IsolateFromHost"] as? Bool == true)
}

section("guest access")
do {
    let leases = "{\n\tname=a\n\tip_address=198.51.100.7\n\thw_address=1,2:a:0:f:10:1\n}\n{\n\tip_address=198.51.100.9\n\thw_address=1,aa:bb:cc:dd:ee:ff\n}\n"
    check("lease: found with leading zeros dropped", NATLease.address(forMAC: "02:0A:00:0F:10:01", leases: leases) == "198.51.100.7")
    check("lease: unknown address gives nothing", NATLease.address(forMAC: "02:0A:00:0F:10:02", leases: leases) == nil)
    let eff = "passwordauthentication no\nkbdinteractiveauthentication no\n"
    check("password policy: keys only is disabled", SSHClient.judge(offered: ["publickey"], effective: eff).0 == .disabled)
    check("password policy: an offered password method is enabled", SSHClient.judge(offered: ["publickey", "password"], effective: eff).0 == .enabled)
    check("password policy: a configuration that allows passwords is enabled", SSHClient.judge(offered: ["publickey"], effective: "passwordauthentication yes\nkbdinteractiveauthentication no\n").0 == .enabled)
    check("password policy: no answer from the server is unknown, not a pass", SSHClient.judge(offered: nil, effective: eff).0 == .unknown)
    check("password policy: an unreadable configuration is unknown, not a pass", SSHClient.judge(offered: ["publickey"], effective: "").0 == .unknown)
    check("password policy: offered methods are read from the client's log", SSHClient.offeredMethods("debug1: Authentications that can continue: publickey,password\n") ?? [] == ["publickey", "password"] && SSHClient.offeredMethods("x@h: Permission denied (publickey).\n") ?? [] == ["publickey"] && SSHClient.offeredMethods("timeout") == nil)
    let w = WorkloadResult.parse("guest Ubuntu\nllama.cpp version: 1\nguest_ready yes\nhttp 200\nanswer The result is 42.\ntokens_per_second 117.5\ndevice Vulkan0 (Virtio-GPU Venus (Apple M4))\noffload offloaded 25/25 layers to GPU\n")
    let pu = GuestProfile.named("ubuntu-26.04")!
    check("workload: a full GPU offload passes", w.passed(pu) && w.tokensPerSecond == 117.5 && w.layers! == (25, 25))
    var cpu = w; cpu.offload = "offloaded 0/25 layers to GPU"; check("workload: a CPU fallback fails", !cpu.passed(pu))
    var part = w; part.offload = "offloaded 12/25 layers to GPU"; check("workload: a partial offload fails", !part.passed(pu))
    var dev = w; dev.device = "llvmpipe"; check("workload: a software device fails", !dev.passed(pu))
    var ans = w; ans.answer = "I cannot"; check("workload: a wrong answer fails", !ans.passed(pu))
    check("seed: one key block with the marker lines", AccessSeed.keyBlock(["ssh-ed25519 AAAA x"]) == "\n#UTMSEED-BEGIN v1\nssh-ed25519 AAAA x\n#UTMSEED-END\n")
    check("readiness: fields of the guest's status line", InstanceManager.fields("ready=yes boot_id=abc grants=2")["boot_id"] == "abc")
}

section("instances")
final class FakeHost: VMHost {
    var vms: [VMRef] = []; var deleted: [String] = []; var failOpen = false
    func list() throws -> [VMRef] { vms }
    func open(package: String) throws {
        if failOpen { throw CLIError("no") }
        let c = try NativeConfig.read(URL(fileURLWithPath: package)); let info = c["Information"] as! [String: Any]
        vms.append(VMRef(id: info["UUID"] as! String, name: info["Name"] as! String, status: "stopped", backend: "qemu", path: package))
    }
    func start(id: String) throws { vms = vms.map { $0.id == id ? VMRef(id: $0.id, name: $0.name, status: "started", backend: $0.backend, path: $0.path) : $0 } }
    func stop(id: String, by kind: String) throws { vms = vms.map { $0.id == id ? VMRef(id: $0.id, name: $0.name, status: "stopped", backend: $0.backend, path: $0.path) : $0 } }
    func delete(id: String) throws { deleted.append(id); vms.removeAll { $0.id == id } }
    var reloaded: [String] = []
    func reloadConfiguration(id: String) throws { reloaded.append(id) }
}
let host = FakeHost(), mgr = InstanceManager(home: home, host: host)
let srcU = ImageSource(name: "a-r2", package: pkgU, recipe: "llama.cpp/ubuntu-26.04/v1-r2", guest: "ubuntu-26.04", digest: try PackageDigest.digest(of: pkgU))
let verify: (URL) -> (ok: Bool, digest: String, detail: String) = { p in let v = ImageRegistry.verify(package: p); return (v.ok, v.digest, v.detail) }
do {
    let digestBefore = try PackageDigest.digest(of: pkgU)
    let i = try mgr.create(name: "one", from: srcU, desktop: false, network: "isolated", verifyImage: verify)
    let p = mgr.paths("one")
    check("create: registered under the identifier written into the copy", host.vms.count == 1 && host.vms[0].id == i.id && i.sshPort != nil)
    check("create: the image is unchanged", try PackageDigest.digest(of: pkgU) == digestBefore)
    check("create: own key, seed and designated drive", fm.fileExists(atPath: p.key.path) && fm.fileExists(atPath: p.package.appendingPathComponent("Data/access-seed.iso").path))
    func mode(_ u: URL) -> Int { ((try? fm.attributesOfItem(atPath: u.path))?[.posixPermissions] as? Int) ?? 0 }
    check("create: private key and record are mode 600", mode(p.key) == 0o600 && mode(p.record) == 0o600)
    check("create: a second instance of the same name is refused", throwsError { _ = try mgr.create(name: "one", from: srcU, desktop: false, network: "isolated", verifyImage: verify) })
    check("create: a bad name is refused", throwsError { _ = try mgr.create(name: "../x", from: srcU, desktop: false, network: "isolated", verifyImage: verify) })
    check("create: an image that fails verification is refused", throwsError { _ = try mgr.create(name: "two", from: srcU, desktop: false, network: "isolated") { _ in (false, "", "tampered") } })
    check("create: a changed image digest is refused", throwsError { _ = try mgr.create(name: "two", from: ImageSource(name: "a-r2", package: pkgU, recipe: srcU.recipe, guest: srcU.guest, digest: String(repeating: "2", count: 64)), desktop: false, network: "isolated", verifyImage: verify) })
    host.failOpen = true
    check("create: nothing is left behind when UTM refuses the copy", throwsError { _ = try mgr.create(name: "three", from: srcU, desktop: false, network: "isolated", verifyImage: verify) } && !fm.fileExists(atPath: mgr.paths("three").dir.path))
    host.failOpen = false
    let two = try mgr.create(name: "two", from: srcU, desktop: false, network: "outbound", verifyImage: verify)
    check("create: each instance gets its own port, key and address", two.sshPort != i.sshPort && two.mac != i.mac && (try? Data(contentsOf: mgr.paths("two").key)) != (try? Data(contentsOf: p.key)))
    try mgr.start(i); check("start: reported by UTM", mgr.status(i) == "started")
    _ = try mgr.stop(two)
    let data = tmp.appendingPathComponent("data.img"); try Data("payload".utf8).write(to: data)
    _ = try mgr.attachDisk(two, image: data, readOnly: false)
    let drives = (try NativeConfig.read(mgr.paths("two").package))["Drive"] as! [[String: Any]]
    check("attach: a data disk is a copy with its own identifier, never the seed's", host.reloaded == [two.id] && drives.filter { $0["Identifier"] as? String == NativeConfig.seedIdentifier }.count == 1 && drives.contains { $0["ImageName"] as? String == "data.img" && $0["ReadOnly"] as? Bool == false && $0["Identifier"] as? String != NativeConfig.seedIdentifier })
    check("attach: refused while the instance runs", throwsError { _ = try mgr.attachDisk(i, image: data, readOnly: false) })
    check("attach: a file named like the seed is refused", throwsError { _ = try mgr.attachDisk(two, image: mgr.paths("two").package.appendingPathComponent("Data/access-seed.iso"), readOnly: true) })
    check("remove: a name alone is not enough", throwsError { try mgr.remove(i, confirm: "one", protected: []) })
    check("remove: a running instance is refused", throwsError { try mgr.remove(i, confirm: i.id, protected: []) })
    _ = try mgr.stop(i)
    check("remove: a path that is a registered image is refused", throwsError { try mgr.remove(i, confirm: i.id, protected: [p.package.path]) })
    let foreign = VMRef(id: i.id, name: "x", status: "stopped", backend: "qemu", path: pkgU.path); let saved = host.vms; host.vms = [foreign]
    check("remove: a VM that is not at the instance's path is refused", throwsError { try mgr.remove(i, confirm: i.id, protected: []) } && host.deleted.isEmpty)
    host.vms = saved
    try mgr.remove(i, confirm: i.id, protected: [pkgU.path])
    check("remove: only that instance goes; the image and the other instance stay", host.deleted == [i.id] && !fm.fileExists(atPath: p.dir.path) && fm.fileExists(atPath: pkgU.path) && fm.fileExists(atPath: mgr.paths("two").package.path))
    let pkgM = try makePackage("m-r2", recipe: "llama.cpp/macos-27/v1-r2", backend: "Apple")
    let srcM = ImageSource(name: "m-r2", package: pkgM, recipe: "llama.cpp/macos-27/v1-r2", guest: "macos-27", digest: try PackageDigest.digest(of: pkgM))
    let m1 = try mgr.create(name: "mac", from: srcM, desktop: true, network: "isolated", verifyImage: verify)
    check("macOS: shared network, no port forward", m1.network == "shared" && m1.sshPort == nil)
    check("macOS: a second copy beside the first instance is refused", throwsError { _ = try mgr.create(name: "mac2", from: srcM, desktop: false, network: "isolated", verifyImage: verify) })
}

section("grants and policy")
let keyDir = tmp.appendingPathComponent("keys"); try fm.createDirectory(at: keyDir, withIntermediateDirectories: true)
func makeKey(_ n: String) -> PublicKey {
    _ = Shell.run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", n, "-f", keyDir.appendingPathComponent(n).path])
    return PublicKey(line: try! String(contentsOf: keyDir.appendingPathComponent("\(n).pub"), encoding: .utf8))!
}
let k1 = makeKey("friend"), k2 = makeKey("second")
let t0 = Clock.parse("2030-01-01T00:00:00Z")!
func grant(_ id: String, _ k: PublicKey, control: [String] = Grant.controlActions, guest: [String] = ["shell", "desktop", "api"], expires: String = "2030-01-01T02:00:00Z", revoked: String? = nil, port: Int = 42600) -> Grant {
    Grant(id: id, label: "L", instance: "vm", instanceID: "ID-1", keyType: k.type, keyData: k.data, fingerprint: "SHA256:x", control: control, guest: guest, created: "2030-01-01T00:00:00Z", expires: expires, revoked: revoked, relayPort: port)
}
do {
    check("key: one plain public key is accepted", k1.type == "ssh-ed25519" && k1.fingerprint.hasPrefix("SHA256:"))
    check("key: options, two keys, private keys and junk are refused", PublicKey(line: "command=\"x\" ssh-ed25519 \(k1.data)") == nil && PublicKey(line: "ssh-ed25519 \(k1.data)\nssh-ed25519 \(k2.data)") == nil && PublicKey(line: "-----BEGIN OPENSSH " + "PRIVATE KEY-----") == nil && PublicKey(line: "ssh-ed25519 not*base64") == nil && PublicKey(line: "") == nil)
    check("request: known words", ControlRequest.parse("status") == ControlRequest(action: "status", instance: nil) && ControlRequest.parse("start vm") == ControlRequest(action: "start", instance: "vm") && ControlRequest.parse("")?.action == "help")
    for bad in ["cat /etc/passwd", "status; id", "status && id", "status `id`", "status $(id)", "status vm extra", "STATUS", "status\nid", "delete vm", "grant", "status ../x", String(repeating: "a", count: 200)] {
        check("request: refused: \(bad.prefix(24).replacingOccurrences(of: "\n", with: "\\n"))", ControlRequest.parse(bad) == nil)
    }
    let g = grant("g1", k1, control: ["status", "start"])
    let exists: (String, String) -> Bool = { n, i in n == "vm" && i == "ID-1" }
    check("policy: an allowed action", Policy.authorize(ControlRequest(action: "status", instance: nil), grant: g, instanceExists: exists, now: t0) == .allow)
    check("policy: an action outside the grant is denied", Policy.authorize(ControlRequest(action: "stop", instance: nil), grant: g, instanceExists: exists, now: t0) != .allow)
    check("policy: another VM is denied", Policy.authorize(ControlRequest(action: "status", instance: "other"), grant: g, instanceExists: exists, now: t0) != .allow)
    check("policy: an unknown grant is denied", Policy.authorize(ControlRequest(action: "status", instance: nil), grant: nil, instanceExists: exists, now: t0) != .allow)
    check("policy: an expired grant is denied", Policy.authorize(ControlRequest(action: "status", instance: nil), grant: g, instanceExists: exists, now: t0.addingTimeInterval(7201)) != .allow)
    check("policy: a revoked grant is denied", Policy.authorize(ControlRequest(action: "status", instance: nil), grant: grant("g1", k1, revoked: "2030-01-01T00:10:00Z"), instanceExists: exists, now: t0) != .allow)
    check("policy: a grant whose VM was replaced under the same name is denied", Policy.authorize(ControlRequest(action: "status", instance: nil), grant: g, instanceExists: { _, _ in false }, now: t0) != .allow)
    check("policy: a grant with no control rights cannot even ask for status", Policy.authorize(ControlRequest(action: "status", instance: nil), grant: grant("g0", k1, control: []), instanceExists: exists, now: t0) != .allow)
    let line = Policy.controlLine(grant("g1", k1), gate: "/usr/local/bin/utm-cli", home: "/h/.utm-cli")
    check("control key line: restricted, forced command, one fixed forward, expiry", line.hasPrefix("restrict,port-forwarding,permitopen=\"127.0.0.1:42600\",command=\"/usr/local/bin/utm-cli gate g1 --home /h/.utm-cli\",expiry-time=\"20300101020000Z\" ssh-ed25519 "))
    check("control key line: no forward at all without guest rights", !Policy.controlLine(grant("g1", k1, guest: []), gate: "/u", home: "/h").contains("port-forwarding"))
    let all = [grant("a", k1), grant("b", k2, expires: "2029-12-31T00:00:00Z"), grant("c", k2, revoked: "2030-01-01T00:00:01Z")]
    let keys = Policy.controlKeys(all, gate: "/u", home: "/h", now: t0)
    check("restore: only valid grants become keys", keys.split(separator: "\n").count == 1 && keys.contains("gate a"))
    // The same pattern the guests' utm-access-grants helper enforces: a line the tool writes must always be accepted by it.
    let guestRule = "^restrict(,pty)?(,port-forwarding(,permitopen=\"127\\.0\\.0\\.1:[0-9]{1,5}\"){1,4})?(,command=\"(/usr)?/sbin/nologin\")?,expiry-time=\"[0-9]{12}Z\" (ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\\.com|sk-ecdsa-sha2-nistp256@openssh\\.com) [A-Za-z0-9+/]+=*( [A-Za-z0-9._@:+-]{1,80})?$"
    for rights in [["shell"], ["desktop"], ["api"], ["shell", "desktop", "api"], ["desktop", "api"]] {
        let l = Policy.guestLine(grant("g1", k1, guest: rights), desktopPort: 3389, apiPort: 8080, nologin: "/usr/sbin/nologin")!
        check("guest key line (\(rights.joined(separator: "+"))): accepted by the guest's rule", l.range(of: guestRule, options: .regularExpression) != nil)
        check("guest key line (\(rights.joined(separator: "+"))): terminal only with shell, forwards only as granted", l.contains(",pty") == rights.contains("shell") && l.contains(":3389") == rights.contains("desktop") && l.contains(":8080") == rights.contains("api") && l.contains("nologin") == !rights.contains("shell"))
    }
    check("guest keys: none without guest rights", Policy.guestLine(grant("g1", k1, guest: []), desktopPort: 1, apiPort: 2, nologin: "/x") == nil)
    check("guest keys: only this VM's valid grants", Policy.guestKeys(all + [Grant(id: "z", label: "L", instance: "o", instanceID: "ID-2", keyType: k2.type, keyData: k2.data, fingerprint: "", control: [], guest: ["shell"], created: "", expires: "2030-01-01T02:00:00Z", revoked: nil, relayPort: 1)], instanceID: "ID-1", desktopPort: 3389, apiPort: 8080, nologin: "/usr/sbin/nologin", now: t0).split(separator: "\n").count == 1)
}

section("control endpoint configuration and client profile")
do {
    let paths = AccessPaths(home)
    let conf = Render.sshdConfig(ControlConfig(port: 7777, listen: "0.0.0.0", endpointHost: "vm.example.org", endpointPort: 7777, user: "owner"), paths)
    for must in ["PasswordAuthentication no", "KbdInteractiveAuthentication no", "AuthenticationMethods publickey", "PermitTTY no", "AllowAgentForwarding no", "X11Forwarding no", "PermitTunnel no", "GatewayPorts no", "AllowStreamLocalForwarding no", "PermitUserRC no", "AllowUsers owner", "AllowTcpForwarding local", "StrictModes yes", "PermitRootLogin no"] {
        check("endpoint: \(must)", conf.contains(must + "\n"))
    }
    check("endpoint: no subsystem a client could use", conf.contains("Subsystem sftp /usr/bin/false") && !conf.contains("internal-sftp"))
    let t = Shell.run("/usr/sbin/sshd", ["-t", "-f", "/dev/stdin", "-h", keyDir.appendingPathComponent("friend").path], input: conf.replacingOccurrences(of: "HostKey \(paths.hostKey.path)\n", with: ""), timeout: 20)
    check("endpoint: the configuration is accepted by this system's sshd", t.ok)
    let g = grant("g1", k1)
    let files = Render.profile(.init(grant: g, config: ControlConfig(port: 7777, listen: "0.0.0.0", endpointHost: "vm.example.org", endpointPort: 7777, user: "owner"), controlHostKey: "ssh-ed25519 AAAAhost", guestHostKey: "ssh-ed25519 AAAAguest",
                                     guestUser: "llama", guestAlias: "utm-guest-vm", controlAlias: "utm-control-vm", desktopPort: 3389, apiPort: 8080, desktopKind: "rdp", controlFingerprint: "SHA256:c", guestFingerprint: "SHA256:g"))
    let sc = files["ssh_config"]!, everything = files.values.joined()
    check("profile: three text files", Set(files.keys) == ["ssh_config", "known_hosts", "README.txt"])
    for banned in ["ProxyCommand", "LocalCommand", "PermitLocalCommand", "Match exec", "Include", "KnownHostsCommand", "RemoteCommand", "StrictHostKeyChecking no", "StrictHostKeyChecking accept", "UserKnownHostsFile /dev/null", "PRIVATE " + "KEY", "password="] {
        check("profile: no \(banned)", !everything.contains(banned))
    }
    check("profile: host-key checking on, own key, pinned hosts only", sc.contains("StrictHostKeyChecking yes") && sc.contains("IdentitiesOnly yes") && sc.contains("GlobalKnownHostsFile /dev/null") && sc.contains("ProxyJump vm-control"))
    check("profile: both host keys pinned under their aliases", files["known_hosts"] == "utm-control-vm ssh-ed25519 AAAAhost\nutm-guest-vm ssh-ed25519 AAAAguest\n")
    check("profile: the README names both fingerprints and the expiry", files["README.txt"]!.contains("SHA256:c") && files["README.txt"]!.contains("SHA256:g") && files["README.txt"]!.contains(g.expires))
    let parsed = Shell.run("/usr/bin/ssh", ["-G", "-F", "/dev/stdin", "vm"], input: sc, timeout: 20)
    check("profile: OpenSSH reads it; the guest goes through the control endpoint to the grant's fixed port", parsed.ok && parsed.stdout.contains("proxyjump vm-control\n") && parsed.stdout.contains("port 42600\n") && parsed.stdout.contains("user llama\n") && parsed.stdout.contains("stricthostkeychecking true\n"))
    let noGuest = Render.profile(.init(grant: grant("g2", k1, guest: []), config: ControlConfig(port: 1, listen: "0.0.0.0", endpointHost: "h", endpointPort: 1, user: "o"), controlHostKey: "k", guestHostKey: "", guestUser: "llama", guestAlias: "ga", controlAlias: "ca", desktopPort: 1, apiPort: 2, desktopKind: "vnc", controlFingerprint: "c", guestFingerprint: ""))
    check("profile: the desktop tunnel uses a local port of its own per grant", files["README.txt"]!.contains("-L 127.0.0.1:13600:127.0.0.1:3389") && files["README.txt"]!.contains("127.0.0.1:13600"))
    check("profile: a control-only grant has no guest entry and no guest key", !noGuest["ssh_config"]!.contains("ProxyJump") && noGuest["known_hosts"] == "ca k\n")
}

section("relay and control socket")
do {
    // A stand-in for guest SSH: an echo server on loopback.
    let echoPort = InstanceManager.freePort(from: 47100)!, relayPort = InstanceManager.freePort(from: 47200)!
    let srv = socket(AF_INET, SOCK_STREAM, 0); var one: Int32 = 1; setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, 4)
    var a = sockaddr_in(); a.sin_len = 16; a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(echoPort).bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
    _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(srv, $0, 16) } }; listen(srv, 8)
    Thread.detachNewThread { while true { let c = accept(srv, nil, nil); if c < 0 { return }; Thread.detachNewThread { var b = [UInt8](repeating: 0, count: 1024); while true { let n = read(c, &b, 1024); if n <= 0 { break }; _ = write(c, b, n) }; close(c) } } }
    func dial(_ port: Int) -> Int32 {
        let s = socket(AF_INET, SOCK_STREAM, 0); var a = sockaddr_in(); a.sin_len = 16; a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(port).bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var tv = timeval(tv_sec: 3, tv_usec: 0); setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)); setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, 16) } } == 0 ? s : -1
    }
    func roundTrip(_ s: Int32, _ text: String) -> String { let d = Array(text.utf8); _ = write(s, d, d.count); var b = [UInt8](repeating: 0, count: 64); let n = read(s, &b, 64); return n > 0 ? String(decoding: b[0..<n], as: UTF8.self) : "" }
    var allowed = true
    let relay = Relay(grant: "g1", port: relayPort) { allowed ? ("127.0.0.1", echoPort) : nil }
    try relay.start()
    let c1 = dial(relayPort), c2 = dial(relayPort)
    check("relay: bytes go to the target and back", roundTrip(c1, "hello") == "hello" && roundTrip(c2, "two") == "two")
    usleep(200_000); check("relay: open streams are listed with byte counts", relay.connections.count == 2 && relay.connections[0].bytesIn == 5)
    check("relay: disconnect cuts every stream and keeps the listener", relay.disconnectAll() == 2 && roundTrip(c1, "x") == "" && roundTrip(c2, "x") == "")
    usleep(200_000); let c3 = dial(relayPort); check("relay: a valid grant can connect again after a disconnect", roundTrip(c3, "again") == "again")
    allowed = false; let c4 = dial(relayPort); check("relay: no stream when the target is refused", roundTrip(c4, "x") == "")
    allowed = true
    check("relay: stop cuts the stream", relay.stop() == 1 && roundTrip(c3, "x") == "")
    usleep(200_000); let c5 = dial(relayPort); check("relay: after stop the port is closed", c5 < 0 || roundTrip(c5, "x") == "")
    for c in [c1, c2, c3, c4, c5] where c >= 0 { close(c) }
    let sock = tmp.appendingPathComponent("c.sock").path
    try ControlSocket.serve(path: sock) { req, reply in reply("got \(req["command"] ?? "")"); reply("second line"); return req["command"] == "bad" ? 77 : 0 }
    var lines: [String] = []
    check("socket: request, reply lines and exit code", ControlSocket.call(path: sock, request: ["command": "status"]) { lines.append($0) } == 0 && lines == ["got status", "second line"])
    check("socket: the handler's refusal code is returned", ControlSocket.call(path: sock, request: ["command": "bad"]) { _ in } == 77)
    check("socket: only the owner can open it", (((try? fm.attributesOfItem(atPath: sock))?[.posixPermissions] as? Int) ?? 0) == 0o600)
    check("socket: no service, no answer", ControlSocket.call(path: tmp.appendingPathComponent("none.sock").path, request: ["a": "b"]) { _ in } == nil)
}

section("memory use of hashing")
do {
    // 1 GiB of zeros, hashed in blocks: the process must not keep the blocks.
    let big = tmp.appendingPathComponent("big.img"); FileManager.default.createFile(atPath: big.path, contents: nil)
    let h = try FileHandle(forWritingTo: big); try h.truncate(atOffset: 1 << 30); try h.close()
    func resident() -> UInt64 { var info = mach_task_basic_info(); var n = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &n) } }; return info.resident_size }
    let before = resident(); _ = try PackageDigest.sha256(of: big); let grown = Int64(resident()) - Int64(before)
    check("hashing a 1 GiB file keeps under 128 MiB (grew by \(grown >> 20) MiB)", grown < 128 << 20)
}

section("benchmark")
do {
    let body = Data("{\"choices\":[],\"timings\":{\"prompt_n\":40,\"prompt_per_second\":1400.5,\"predicted_n\":128,\"predicted_per_second\":116.2}}".utf8)
    let r = RunTimings.parse(body, wall: 1.5)
    check("timings: read from the server's answer", r == RunTimings(promptTokens: 40, promptPerSecond: 1400.5, generatedTokens: 128, generatedPerSecond: 116.2, wallSeconds: 1.5))
    check("timings: an answer without timings or tokens is no result", RunTimings.parse(Data("{}".utf8), wall: 1) == nil && RunTimings.parse(Data("{\"timings\":{\"prompt_n\":1,\"prompt_per_second\":1,\"predicted_n\":0,\"predicted_per_second\":0}}".utf8), wall: 1) == nil)
    check("statistics: median of odd and even counts", Stats.median([3, 1, 2]) == 2 && Stats.median([1, 2, 3, 4]) == 2.5 && Stats.median([]) == nil)
    func report(_ runs: [RunTimings], layers: (Int, Int)) -> BenchReport {
        BenchReport(tool: "t", time: "2030-01-01T00:00:00Z", instance: "vm", hardware: .init(model: "Mac", chip: "M", macOS: "27", utm: "5", memoryGiB: 16), guest: .init(guest: "g", recipe: "r", imageDigest: "d", os: "o", llamaBuild: "b"),
            model: .init(file: "m.gguf", sha256: "s", bytes: 1), gpu: .init(device: "Vulkan0", layersOffloaded: layers.0, layersTotal: layers.1), request: ["seed": "42"], runs: runs,
            phases: .init(imageVerification: .value(2), modelVerification: .value(1), boot: .unavailable("not measured: run with --cold"), firstSSH: .unavailable("x"), firstUsefulResponse: .unavailable("x")),
            resources: .init(guestMemoryUsedMiB: .value(800), serverResidentMiB: .value(170), hostProcessResidentMiB: .unavailable("system service"), instanceDiskGiB: .value(3.4), networkReceivedKiB: .value(1), networkSentKiB: .value(1)))
    }
    let ok = report([r!, r!], layers: (25, 25))
    check("report: passes with runs and a full offload", ok.passed && ok.generatedPerSecond?.median == 116.2)
    check("report: fails on a partial offload and on no run", !report([r!], layers: (12, 25)).passed && !report([], layers: (25, 25)).passed)
    let j = ok.json(), back = try? JSONDecoder().decode(BenchReport.self, from: Data(j.utf8))
    check("report: JSON round trip", back == ok)
    check("report: a missing measurement is marked, never zero", j.contains("\"unavailable\" : \"system service\"") && ok.human().contains("unavailable (not measured: run with --cold)"))
}

print("\npassed: \(passed)   failed: \(failed)")
exit(failed == 0 ? 0 : 1)
