import Foundation

/// Checks a Linux archive the way its user would use it: the archive's digest, manifest and entries before one
/// byte is extracted; one import as a template that never starts; clones made with the adapter's own Clone, one
/// at a time, each given a fresh hardware identity and fresh NoCloud data before its first start; and a clone
/// started with no first-boot data at all. Every observation is one line of the results, and one failed check
/// fails the verification. It tests identity, networking and the state of the base, not a GPU workload.
public final class LinuxVerifier {
    public struct Request {
        public var archive: URL
        public var manifest: URL                // the public manifest next to the archive
        public var pin: BasePin?                // the catalog's pins, when the caller has them
        public var sealed: URL?                 // the sealed bundle the archive was made from, with its build report
        public var clones = 2
        public var work: URL?
        public var probeURL = "https://deb.debian.org/"
        public var containerImage = "alpine:3.22"
        public init(archive: URL, manifest: URL) { self.archive = archive; self.manifest = manifest }
    }
    public struct Line: Equatable { public let outcome, subject, check, value: String }

    let runner: CommandRunner
    let vm: LinuxBuildAdapter
    let data: DataRoot
    let progress: StepLog
    public var sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    public private(set) var lines: [Line] = []
    public var failed: Bool { lines.contains { $0.outcome == "FAIL" } }
    public init(runner: CommandRunner, vm: LinuxBuildAdapter, data: DataRoot, progress: StepLog) {
        self.runner = runner; self.vm = vm; self.data = data; self.progress = progress
    }

    func add(_ outcome: String, _ subject: String, _ check: String, _ value: String) {
        lines.append(Line(outcome: outcome, subject: subject, check: check, value: value))
        progress.note("\(outcome)\t\(subject)\t\(check)\t\(value)")
    }
    func check(_ subject: String, _ what: String, _ observed: String, _ expected: String) {
        if observed == expected { add("ok", subject, what, observed) } else { add("FAIL", subject, what, "\(observed) (expected \(expected))") }
    }
    func require(_ subject: String, _ what: String, _ condition: Bool, _ observed: String) { add(condition ? "ok" : "FAIL", subject, what, observed) }
    func record(_ subject: String, _ what: String, _ value: String) { add("info", subject, what, value) }

    /// The hardware identity of a clone before its first start: one identifier of its own and one address for each
    /// adapter, none of them held by the template or an earlier clone. Returns "ok" or the reason to refuse.
    public static func identityGate(uuid: String, macs: [String], takenUUIDs: [String], takenMACs: [String]) -> String {
        func norm(_ s: String) -> String { s.lowercased().replacingOccurrences(of: "-", with: "") }
        guard !uuid.isEmpty else { return "refused: no VM UUID" }
        guard !macs.isEmpty else { return "refused: no MAC address" }
        if takenUUIDs.map(norm).contains(norm(uuid)) { return "refused: reused VM UUID" }
        let mine = macs.map(norm)
        if Set(mine).count != mine.count { return "refused: the same MAC on two adapters" }
        if !Set(mine).isDisjoint(with: takenMACs.map(norm)) { return "refused: reused MAC address" }
        return "ok"
    }

    /// What a running clone says about itself, as key=value lines.
    static let facts = """
        echo "hostname=$(hostname)"
        echo "machine_id=$(cat /etc/machine-id)"
        echo "instance_id=$(cloud-init query instance-id 2>/dev/null || cat /var/lib/cloud/data/instance-id)"
        echo "cloud_init_status=$(cloud-init status | awk '/^status:/ {print $2}')"
        echo "cloud_init_instances=$(ls /var/lib/cloud/instances | wc -l | tr -d ' ')"
        echo "host_key=$(ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | awk '{print $2}')"
        echo "build_account=$(getent passwd builder >/dev/null && echo present || echo absent)"
        echo "login=$(id -un "$SUDO_USER")"
        echo "firmware_uuid=$(cat /sys/class/dmi/id/product_uuid | tr -d - | tr A-F a-f)"
        echo "mac_addresses=$(cat /sys/class/net/en*/address 2>/dev/null | tr '\\n' ' ' | sed 's/ $//')"
        echo "journal_folders=$(ls /var/log/journal 2>/dev/null | tr '\\n' ' ' | sed 's/ $//')"
        echo "root_ssh=$(sshd -T 2>/dev/null | awk '$1 == "permitrootlogin" {print $2}')"
        echo "password_ssh=$(sshd -T 2>/dev/null | awk '$1 == "passwordauthentication" {print $2}')"
        echo "vulkan_device=$(vulkaninfo --summary 2>/dev/null | awk -F'= ' '/deviceName/ {print $2; exit}')"
        echo "kernel=$(uname -r)"
        echo "firewall_active=$( (ufw status 2>/dev/null | grep -q '^Status: active' && echo ufw; systemctl is-active --quiet firewalld 2>/dev/null && echo firewalld; systemctl is-active --quiet nftables 2>/dev/null && echo nftables) | tr '\\n' ' ' | sed 's/ $//')"
        echo "firewall_tables=$(nft list tables 2>/dev/null | while read -r _ family name; do t=$(nft list table "$family" "$name" 2>/dev/null); printf '%s' "$t" | grep -q -E 'DOCKER|docker0|br-[0-9a-f]' && continue; printf '%s\\n' "$t" | grep -v -E '^[[:space:]]*(table|chain|type|policy|\\}|$)' | grep -q . && echo "$family/$name"; done | tr '\\n' ' ' | sed 's/ $//')"
        echo "workspace=$(/usr/local/bin/utm-workspace status 2>/dev/null | awk '{print $1, $2}')"
        echo "workspace_enabled=$(systemctl list-unit-files 'utm-workspace@*' --state=enabled --no-legend | wc -l | tr -d ' ')"
        echo "workspace_state=$(find /home /root -xdev \\( -path '*/.config/utm-workspace' -o -path '*/share/jupyter' -o -path '*/.jupyter' -o -name '*.ipynb' -o -name .ipynb_checkpoints \\) 2>/dev/null | wc -l | tr -d ' ')"
        """

    func parse(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(separator: "\n") { if let eq = line.firstIndex(of: "=") { out[String(line[..<eq])] = String(line[line.index(after: eq)...]) } }
        return out
    }

    /// Networking as a copy's owner meets it: names resolve, the guest and a container reach a public HTTPS
    /// address, a port published on the guest's loopback address answers there and nowhere else, and no firewall
    /// of the base's own is in the way.
    func network(_ subject: String, _ when: String, ssh: GuestSSH, request: Request) {
        let host = URL(string: request.probeURL)?.host ?? "deb.debian.org"
        require(subject, "\(when): DNS resolves \(host)", ssh.run("getent hosts \(ShellQuote.quote(host))", timeout: 60).succeeded, "getent hosts")
        check(subject, "\(when): the guest reaches a public HTTPS address", ssh.run("curl -sS -o /dev/null -w '%{http_code}' --max-time 30 \(ShellQuote.quote(request.probeURL))", timeout: 60).stdout, "200")
        let image = ShellQuote.quote(request.containerImage)
        check(subject, "\(when): a container reaches a public HTTPS address",
              ssh.run("docker run --rm \(image) sh -c \"wget -q -S -O /dev/null \(ShellQuote.quote(request.probeURL)) 2>&1 | awk '/HTTP\\\\// {s=\\$2} END {print s}'\"", timeout: 600).stdout, "200")
        let published = ssh.run("docker rm -f utm-verify-publish >/dev/null 2>&1; docker run -d --name utm-verify-publish -p 127.0.0.1:18080:80 \(image) sh -c 'while true; do printf \"HTTP/1.0 200 OK\\r\\n\\r\\npublished\\n\" | nc -l -p 80; done' >/dev/null && sleep 3 && curl -sS --max-time 10 http://127.0.0.1:18080/; echo; a=$(hostname -I | awk '{print $1}'); curl -s -o /dev/null --max-time 5 http://$a:18080/ && echo outside=answered || echo outside=refused; docker rm -f utm-verify-publish >/dev/null 2>&1", timeout: 300).stdout
        require(subject, "\(when): a port published on the guest's loopback address answers there", published.contains("published"), published.replacingOccurrences(of: "\n", with: " "))
        require(subject, "\(when): the published port does not answer on the guest's network address", published.contains("outside=refused"), published.contains("outside=answered") ? "answered" : "refused")
        let f = parse(ssh.run("sudo sh -c \(ShellQuote.quote(LinuxVerifier.facts))", timeout: 120).stdout)
        check(subject, "\(when): no firewall in effect", f["firewall_active"] ?? "?", "")
        check(subject, "\(when): no firewall table besides Docker's own", f["firewall_tables"] ?? "?", "")
    }

    public func verify(_ request: Request) throws -> Bool {
        let fm = FileManager.default
        lines = []      // the results of this run alone
        let (m, _) = try ReleaseManifest.load(request.manifest)
        var pin = try request.pin ?? BasePin(id: m.tag)
        guard pin.id == m.tag else { throw UTMError(.incompatible, "the manifest is of \(m.tag), not \(pin.id)") }
        guard (1...9).contains(request.clones) else { throw UTMError("--clones is 1 to 9", code: 2) }
        let name = pin.id, bundleName = "\(name).utm"
        let work = PathSafety.resolved(request.work?.path ?? data.work.appendingPathComponent("verify-\(name)-\(Stamp.compact())").path)
        guard !Files.exists(work) else { throw UTMError("\(work.path) exists already; verification uses a new folder", code: 2) }
        try Files.makeDirectory(work, mode: 0o755)
        progress.logFile = work.appendingPathComponent("verify.log")
        var machines: [String] = []
        defer {
            for id in machines where (try? vm.exists(id)) == true {
                if (try? vm.status(id)) != "stopped" { try? vm.stop(id, by: .force); _ = vm.wait(id, status: "stopped", seconds: 30, sleep: sleep) }
                try? vm.delete(id)
            }
            // The machines are gone: what they were made from goes too. The results and the log stay.
            for entry in (try? fm.contentsOfDirectory(atPath: work.path)) ?? [] where entry != "results.tsv" && entry != "verify.log" {
                OwnedDirectory(url: work.appendingPathComponent(entry)).remove()
            }
            try? Files.write(lines.map { "\($0.outcome)\t\($0.subject)\t\($0.check)\t\($0.value)" }.joined(separator: "\n") + "\n", to: work.appendingPathComponent("results.tsv"), mode: 0o644)
        }
        record("run", "utm-cli", BuilderIdentity.current.summary)
        record("run", "UTM version", (try? vm.version()) ?? "unknown")
        guard try vm.list().allSatisfy({ $0.status == "stopped" }) else { throw UTMError(.state, "another virtual machine is running in UTM; stop it first (one machine at a time)") }

        // 1. Before extraction: digest, manifest, pins and entries. A failure here stops everything.
        progress.step("checking the archive's digest, manifest and entries")
        let checked = try ArtifactVerifier(runner: runner).verifyArchive(request.archive, manifest: request.manifest, pin: pin)
        add("ok", "archive", "digest, manifest and entries, before extraction", checked.archiveSHA256)
        for c in checked.compared { add("ok", "archive", "compared", c) }
        for c in checked.notCompared { record("archive", "not compared, no pin given", c) }
        pin.archiveSHA256 = checked.archiveSHA256
        var builtTree: String?, builtMemory: String?
        if let sealed = request.sealed {
            // A sealed bundle is named to be compared: without the report of its build there is nothing to compare with.
            guard let report = try? Files.readJSON(LinuxBuildReport.self, from: LinuxBuildReport.url(forBundle: sealed)) else {
                throw UTMError(.missingData, "--sealed names \(sealed.path), but the report of its build, \(LinuxBuildReport.url(forBundle: sealed).lastPathComponent), is not next to it or cannot be read")
            }
            builtTree = report.bundle.tree_sha256; builtMemory = String(report.hardware.memory_mib)
            check("archive", "the build report names this archive", report.archive.sha256, checked.archiveSHA256)
        }

        // 2. The template: one import, without first-boot data, never started.
        progress.step("template: extracting and importing; it is never started")
        let templateFolder = work.appendingPathComponent("template")
        try runner.require("extracting the archive", "/usr/bin/unzip", ["-q", request.archive.path, "-d", templateFolder.path], timeout: 1800)
        let extracted = templateFolder.appendingPathComponent(bundleName)
        check("template", "the extraction holds exactly the bundle", ((try? fm.contentsOfDirectory(atPath: templateFolder.path)) ?? []).joined(separator: " "), bundleName)
        let extractedTree = try Digest.tree(extracted)
        if let builtTree { check("template", "extracted bundle digest equals the built bundle", extractedTree.digest, builtTree) }
        let archiveUUID = try BundleConfig(bundle: extracted).uuid
        require("template", "first import: no machine in UTM has the archive's identifier", !(try vm.list().contains { $0.id.caseInsensitiveCompare(archiveUUID) == .orderedSame }), archiveUUID)
        let template = try vm.importBundle(extracted); machines.append(template)
        record("template", "UTM identifier", template)
        let templateConfig = try vm.describe(template)
        check("template", "drives (disk only: no first-boot data)", templateConfig["drives"] ?? "?", "1")
        check("template", "port forwards", templateConfig["port_forwards"] ?? "?", "0")
        let templateMACs = try vm.macs(template)
        guard !templateMACs.isEmpty else { throw UTMError(.adapter, "the template has no network adapter with an address; a Linux base has one") }
        record("template", "MAC addresses", templateMACs.joined(separator: " "))
        check("template", "status", try vm.status(template), "stopped")
        var takenUUIDs = [template], takenMACs = templateMACs

        func cloned(_ subject: String) throws -> String {
            let before = Set(try vm.list().map(\.id))
            try vm.duplicate(template)
            let added = try vm.list().map(\.id).filter { !before.contains($0) }
            guard added.count == 1 else { throw UTMError(.adapter, "\(subject): UTM's Clone did not add exactly one machine") }
            machines.append(added[0])
            check(subject, "status after the clone (never started)", try vm.status(added[0]), "stopped")
            check(subject, "template still listed and stopped", try vm.status(template), "stopped")
            return added[0]
        }
        func powerOff(_ id: String, ssh: GuestSSH?) {
            _ = ssh?.run("sudo systemctl poweroff", timeout: 30)
            if !vm.wait(id, status: "stopped", seconds: 120, sleep: sleep) { try? vm.stop(id, by: .force); _ = vm.wait(id, status: "stopped", seconds: 30, sleep: sleep) }
        }

        // 3. Clones, one at a time. The first is removed before the second is made; its results are kept.
        var seen: [[String: String]] = []
        for i in 1...request.clones {
            let subject = "clone\(i)", folder = work.appendingPathComponent(subject)
            try Files.makeDirectory(folder)
            progress.step("\(subject): cloning the template with UTM's Clone")
            let id = try cloned(subject)
            record(subject, "UTM identifier", id)
            let own = try vm.macs(id)
            guard !own.isEmpty else { throw UTMError(.adapter, "\(subject): UTM reports no network adapter for the clone") }
            record(subject, "MAC addresses UTM gave the clone", own.joined(separator: " "))
            record(subject, "UTM's own identity, before any change", LinuxVerifier.identityGate(uuid: id, macs: own, takenUUIDs: takenUUIDs, takenMACs: takenMACs))
            // A reused hardware address is refused: the template's, and for a later clone the earlier clone's.
            try vm.setMAC(id, adapter: 1, to: templateMACs[0])
            check(subject, "the gate refuses the template's MAC", LinuxVerifier.identityGate(uuid: id, macs: try vm.macs(id), takenUUIDs: takenUUIDs, takenMACs: takenMACs), "refused: reused MAC address")
            if let earlier = takenMACs.last, takenMACs.count > templateMACs.count {
                try vm.setMAC(id, adapter: 1, to: earlier)
                check(subject, "the gate refuses the earlier clone's MAC", LinuxVerifier.identityGate(uuid: id, macs: try vm.macs(id), takenUUIDs: takenUUIDs, takenMACs: takenMACs), "refused: reused MAC address")
            }
            check(subject, "the gate refuses the template's VM UUID", LinuxVerifier.identityGate(uuid: template, macs: own, takenUUIDs: takenUUIDs, takenMACs: []), "refused: reused VM UUID")
            check(subject, "still stopped after the refusals", try vm.status(id), "stopped")
            // Then the clone's own identity: a fresh address for every adapter, whatever UTM gave it.
            for k in 1...own.count { try vm.setMAC(id, adapter: k, to: BundleConfig.randomMAC()) }
            let macs = try vm.macs(id)
            let gate = LinuxVerifier.identityGate(uuid: id, macs: macs, takenUUIDs: takenUUIDs, takenMACs: takenMACs)
            check(subject, "hardware identity before the first start (fresh VM UUID, unique MAC per adapter)", gate, "ok")
            guard gate == "ok" else { throw UTMError(.identityConflict, "\(subject): hardware identity not verified (\(gate)); the clone was not started") }
            record(subject, "MAC addresses", macs.joined(separator: " "))
            takenUUIDs.append(id); takenMACs += macs

            // Fresh NoCloud data that only this clone has: a key, an instance identifier, a host name.
            let key = folder.appendingPathComponent("key")
            try runner.require("making the clone's key", "/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", subject, "-f", key.path])
            let hostname = "\(name.replacingOccurrences(of: ".", with: "-"))-\(subject)"
            let seed = try NoCloudSeed(hostname: hostname, publicKey: Files.text(key.appendingPathExtension("pub")) ?? "", instanceID: UUID().uuidString.lowercased())
            let iso = folder.appendingPathComponent("seed.iso")
            try seed.writeImage(to: iso, scratch: folder, runner: runner)
            guard let port = Network.freeLoopbackPort(in: LinuxBuilder.buildPorts) else { throw UTMError("no free loopback port for \(subject)") }
            try vm.personalize(id, name: hostname, mac: macs[0], sshPort: port, seed: iso)
            let config = try vm.describe(id)
            if let builtMemory { check(subject, "memory MiB", config["memory_mib"] ?? "?", builtMemory) }
            check(subject, "display", config["display"] ?? "?", "virtio-gpu-gl-pci")
            check(subject, "drives (disk and seed)", config["drives"] ?? "?", "2")

            progress.step("\(subject): starting")
            let began = Date()
            try vm.start(id)
            let ssh = GuestSSH(user: seed.login, host: "127.0.0.1", port: port, key: key, knownHosts: folder.appendingPathComponent("known_hosts"), runner: runner)
            guard ssh.waitUntilReachable(seconds: 600, sleep: sleep) else { throw UTMError(.guest, "\(subject) did not answer on SSH") }
            record(subject, "first SSH after seconds", String(Int(Date().timeIntervalSince(began))))
            _ = ssh.run("cloud-init status --wait >/dev/null 2>&1; true", timeout: 900)
            let f = parse(ssh.run("sudo sh -c \(ShellQuote.quote(LinuxVerifier.facts))", timeout: 300).stdout)
            check(subject, "cloud-init", f["cloud_init_status"] ?? "?", "done")
            check(subject, "cloud-init instances", f["cloud_init_instances"] ?? "?", "1")
            check(subject, "hostname from the new first-boot data", f["hostname"] ?? "?", hostname)
            check(subject, "instance id from the new first-boot data", f["instance_id"] ?? "?", seed.instanceID)
            check(subject, "build account", f["build_account"] ?? "?", "absent")
            check(subject, "the administrator account", f["login"] ?? "?", GuestKind.login)
            require(subject, "sudo without a password", ssh.run("sudo -n true").succeeded, "sudo -n true")
            check(subject, "SSH takes no password", f["password_ssh"] ?? "?", "no")
            require(subject, "root does not log in over SSH with a password", ["no", "without-password", "prohibit-password"].contains(f["root_ssh"] ?? "?"), f["root_ssh"] ?? "?")
            require(subject, "Vulkan device is the virtual GPU (Venus)", (f["vulkan_device"] ?? "").contains("Venus"), f["vulkan_device"] ?? "")
            record(subject, "kernel", f["kernel"] ?? "")
            record(subject, "machine id", f["machine_id"] ?? "")
            check(subject, "firmware UUID is the UTM identifier", f["firmware_uuid"] ?? "?", id.lowercased().replacingOccurrences(of: "-", with: ""))
            check(subject, "MAC addresses in the guest are the configured ones", (f["mac_addresses"] ?? "?").lowercased(), macs.joined(separator: " ").lowercased())
            check(subject, "journal holds only this clone's machine ID (nothing from the build)", f["journal_folders"] ?? "?", f["machine_id"] ?? "")
            record(subject, "SSH host key (ed25519)", f["host_key"] ?? "")
            // The workspace as a sealed copy has it before anyone enabled it.
            check(subject, "workspace before it was ever enabled", f["workspace"] ?? "?", "mode=cli service=inactive")
            check(subject, "workspace service enabled for no account", f["workspace_enabled"] ?? "?", "0")
            check(subject, "no token, session, notebook or checkpoint of an earlier session", f["workspace_state"] ?? "?", "0")
            network(subject, "first boot", ssh: ssh, request: request)

            // The clone's own disk: nothing of an earlier clone on it; then a marker and data.
            check(subject, "fresh disk: no marker of an earlier clone", ssh.run("cat /var/lib/clone-marker 2>/dev/null || echo none").stdout, "none")
            let written = ssh.run("echo \(subject) | sudo tee /var/lib/clone-marker >/dev/null && sudo dd if=/dev/urandom of=/var/tmp/write-test bs=1M count=64 status=none && sync && sha256sum /var/tmp/write-test | cut -c1-16", timeout: 300).stdout
            require(subject, "64 MiB written to the clone's disk, with a digest", written.range(of: "^[0-9a-f]{16}\\z", options: .regularExpression) != nil, written)

            progress.step("\(subject): restarting")
            powerOff(id, ssh: ssh)
            try vm.start(id)
            guard ssh.waitUntilReachable(seconds: 600, sleep: sleep) else { throw UTMError(.guest, "\(subject) did not answer on SSH after its restart") }
            let g = parse(ssh.run("sudo sh -c \(ShellQuote.quote(LinuxVerifier.facts))", timeout: 300).stdout)
            check(subject, "marker after the restart", ssh.run("cat /var/lib/clone-marker").stdout, subject)
            check(subject, "data written before the restart", ssh.run("sha256sum /var/tmp/write-test | cut -c1-16").stdout, written)
            for (k, what) in [("host_key", "SSH host key"), ("machine_id", "machine id"), ("instance_id", "instance id"), ("mac_addresses", "MAC addresses"), ("hostname", "hostname"), ("firmware_uuid", "firmware UUID")] {
                check(subject, "same \(what) after the restart", g[k] ?? "?", f[k] ?? "")
            }
            check(subject, "cloud-init instances after the restart (first boot is not replayed)", g["cloud_init_instances"] ?? "?", "1")
            require(subject, "sudo without a password after the restart", ssh.run("sudo -n true").succeeded, "sudo -n true")
            network(subject, "after restart", ssh: ssh, request: request)
            seen.append(f.merging(["uuid": id, "macs": macs.joined(separator: " ")]) { a, _ in a })

            progress.step("\(subject): shutting down and removing it")
            powerOff(id, ssh: ssh)
            try vm.delete(id)
            OwnedDirectory(url: folder).remove()
        }

        // 4. A clone with no first-boot data at all: it boots, and gives nobody an account.
        do {
            progress.step("bare clone: starting without first-boot data")
            let id = try cloned("bare")
            for k in 1...templateMACs.count { try vm.setMAC(id, adapter: k, to: BundleConfig.randomMAC()) }
            check("bare", "hardware identity before the first start", LinuxVerifier.identityGate(uuid: id, macs: try vm.macs(id), takenUUIDs: takenUUIDs, takenMACs: takenMACs), "ok")
            check("bare", "drives (no seed)", try vm.describe(id)["drives"] ?? "?", "1")
            try vm.start(id)
            var answer: (status: Int32?, output: String) = (nil, "")
            for _ in 0..<60 {
                sleep(5)
                if let r = try? vm.guestRun(id, "/bin/sh", ["-c", "cloud-init status --wait >/dev/null 2>&1; echo \"system=$(systemctl is-system-running)\"; echo \"accounts=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1}' /etc/passwd | tr '\\n' ' ' | sed 's/ $//')\"; echo \"passwords=$(awk -F: '$2 != \"\" && $2 !~ /^[!*]/ {print $1}' /etc/shadow | wc -l | tr -d ' ')\"; echo \"empty_passwords=$(awk -F: '$2 == \"\" {print $1}' /etc/shadow | wc -l | tr -d ' ')\"; echo \"keys=$(find / -xdev \\( -name authorized_keys -o -name authorized_keys2 \\) -exec cat {} + 2>/dev/null | grep -c -E '(ssh-|ecdsa-|sk-)[a-z0-9@.-]+ AAAA')\"; echo \"build_account=$(getent passwd builder >/dev/null && echo present || echo absent)\""], timeout: 600), r.status == 0 { answer = r; break }
            }
            let b = parse(answer.output)
            require("bare", "boots without first-boot data (the guest agent answers)", answer.status == 0, b["system"] ?? "no answer")
            // The distribution's own cloud-init may make its default account when it finds no first-boot data. What
            // counts is that nobody can log in: no password that opens an account, no authorized key, no build account.
            record("bare", "accounts the distribution made without first-boot data", b["accounts"] ?? "")
            check("bare", "no account has a password without first-boot data", "\(b["passwords"] ?? "?") \(b["empty_passwords"] ?? "?")", "0 0")
            check("bare", "no authorized key without first-boot data", b["keys"] ?? "?", "0")
            check("bare", "no build account", b["build_account"] ?? "?", "absent")
            try? vm.stop(id, by: .request)
            if !vm.wait(id, status: "stopped", seconds: 120, sleep: sleep) { try? vm.stop(id, by: .force); _ = vm.wait(id, status: "stopped", seconds: 30, sleep: sleep) }
            try vm.delete(id)
        }

        // 5. Independence of the clones.
        if seen.count >= 2 {
            for (k, what) in [("uuid", "VM UUIDs"), ("machine_id", "machine ids"), ("instance_id", "instance ids"), ("hostname", "hostnames"), ("host_key", "SSH host keys"), ("firmware_uuid", "firmware UUIDs")] {
                check("all", "distinct \(what) across clones", String(Set(seen.map { $0[k] ?? "" }).count), String(seen.count))
            }
            let all = seen.flatMap { ($0["macs"] ?? "").split(separator: " ").map { $0.lowercased() } }
            check("all", "distinct MAC addresses across clones", String(Set(all).count), String(all.count))
            require("all", "no clone has the template's VM UUID or a template MAC", !seen.contains { $0["uuid"]?.caseInsensitiveCompare(template) == .orderedSame } && Set(all).isDisjoint(with: templateMACs.map { $0.lowercased() }), "compared with the template")
        }

        // 6. The template was never started: its exported disk and firmware variables are the archived ones.
        progress.step("template: checking that it never booted")
        check("template", "status at the end", try vm.status(template), "stopped")
        let exported = templateFolder.appendingPathComponent("export.utm")
        try vm.export(template, to: exported)
        for _ in 0..<300 where !Files.exists(exported.appendingPathComponent("config.plist")) { sleep(1) }
        check("template", "exported disk and firmware variables equal the archived ones", try Digest.tree(exported.appendingPathComponent("Data")).digest, try Digest.tree(extracted.appendingPathComponent("Data")).digest)
        check("template", "no screenshot of a running display", Files.exists(exported.appendingPathComponent("screenshot.png")) ? "present" : "absent", "absent")
        try vm.delete(template)

        // 7. The tested bytes are unchanged.
        check("archive", "archive SHA-256 after the test", try Digest.sha256(request.archive), checked.archiveSHA256)
        if let sealed = request.sealed, let builtTree { check("sealed", "sealed bundle digest after the test", try Digest.tree(sealed).digest, builtTree) }
        progress.step("finished: \(lines.filter { $0.outcome == "ok" }.count) checks passed, \(lines.filter { $0.outcome == "FAIL" }.count) failed; results in \(work.appendingPathComponent("results.tsv").path)")
        return !failed
    }
}
