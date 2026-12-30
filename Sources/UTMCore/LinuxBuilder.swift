import Foundation

/// Everything one Linux base build is asked to do. All of it is explicit: there is no catalog here.
public struct LinuxBuildRequest {
    public var source: LinuxSource
    /// The build-only cloud-init document. It is applied once, to the build machine.
    public var input: URL
    public var revision: String
    public var output: URL
    public var work: URL?
    public var keepWork = false
    public var keepFailedMachine = false
    public var diskGiB = 24, memoryMiB = 6144, cpuCores = 4
    public var publisherCheck = true
    /// The commit of the catalog the document comes from, when the caller knows it. Without it no public
    /// manifest is written.
    public var recipeCommit: String?
    public init(source: LinuxSource, input: URL, revision: String, output: URL) {
        self.source = source; self.input = input; self.revision = revision; self.output = output
    }
    public var name: String { "\(source.os.rawValue)-\(source.release)-arm64-\(revision)" }
}

/// The local record of one Linux build, written next to the bundle as `<tag>.build.json`. It stays on the Mac;
/// the public manifest holds ten of its values. It names no host path and no secret.
public struct LinuxBuildReport: Codable {
    public struct Source: Codable { public let url, build, digest_algorithm, digest: String; public let bytes: Int; public let checksum_check: String }
    public struct Inputs: Codable { public let file, sha256, builder_access_part_sha256: String; public let recipe_commit: String? }
    public struct Builder: Codable { public let version: String; public let commit: String?; public let clean: Bool?; public let guest_helpers_sha256: String; public let guest_helpers: [String: String] }
    public struct Hardware: Codable { public let architecture: String; public let cpu_cores, memory_mib, disk_gib: Int; public let display, network, backend: String; public let uefi, hypervisor: Bool }
    public struct Bundle: Codable { public let name, tree_sha256: String; public let bytes: Int; public let digest_method: String; public let files: [Digest.TreeEntry] }
    public struct Archive: Codable { public let file, sha256: String; public let bytes: Int; public let compression: String; public let entries: [String] }
    public struct Workspace: Codable { public let jupyterlab, python: String; public let disk_kib: Int; public let service: String; public let packages: [String: String] }
    public struct Resources: Codable { public let root_used_kib, memory_used_mib: Int }
    public let name, os, release, arch, revision, built_utc: String
    public let build_seconds: Int
    public let timings: [String: Int]
    public let source: Source
    public let inputs: Inputs
    public let builder: Builder
    public let tools: [String: String]
    public let hardware: Hardware
    public let bundle: Bundle
    public let archive: Archive
    public let public_manifest: String           // the file name, or why none was written
    public let utm_configuration: [String: String]
    public let guest: [String: String]
    public let seal: [String]
    public let workspace: Workspace
    public let resources: Resources
    public let packages: [String: String]

    public static func url(forBundle bundle: URL) -> URL { bundle.deletingPathExtension().appendingPathExtension("build.json") }
}

public struct LinuxBuildResult { public let bundle, archive, report: URL; public let manifest: URL?; public let treeDigest, archiveDigest: String }

/// Builds one sealed Linux base, Ubuntu or Debian, and packs it as a UTM archive: source, disk, build seed,
/// provisioning, restart, checks, seal, export, archive and records. Every decision, wait, retry and cleanup is
/// here; the guest helpers only act in the guest.
public final class LinuxBuilder {
    /// What the guest's seal confirms, one line each. The embedded seal script prints exactly these.
    public static let sealChecks = ["build-account", "build-sudo", "build-key", "authorized-keys", "build-seed", "cloud-init-enabled", "journal", "workspace"]
    static let boundary = "BUILDER-PART-BOUNDARY"
    static let stage = "/tmp/utm-build"
    static let buildPorts = 42300...42399

    let runner: CommandRunner
    let vm: LinuxBuildAdapter
    let data: DataRoot
    let progress: StepLog
    public var sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    public init(runner: CommandRunner, vm: LinuxBuildAdapter, data: DataRoot, progress: StepLog) {
        self.runner = runner; self.vm = vm; self.data = data; self.progress = progress
    }

    /// The part the builder adds to the build seed: a temporary account, removed again at the seal, and the guest
    /// agent through which the seal runs. Both parts are cloud-config; this one is appended to lists and never
    /// replaces a key of the caller's document.
    public static let accessPart = """
        #cloud-config
        # Part of the image builder: a temporary build account, removed again when the image is sealed, and the
        # QEMU guest agent, through which the builder seals the image and reads the result.
        merge_how:
          - name: list
            settings: [append]
          - name: dict
            settings: [no_replace, recurse_list]
        packages:
          - qemu-guest-agent
        users:
          - name: builder
            gecos: Temporary build account
            sudo: "ALL=(ALL) NOPASSWD:ALL"
            shell: /bin/bash
            lock_passwd: true
            ssh_authorized_keys:
              - "@BUILD_SSH_KEY@"

        """

    /// The build seed's user data: the caller's document, unchanged, and the builder's part.
    public static func userData(document: String, publicKey: String) -> String {
        "Content-Type: multipart/mixed; boundary=\"\(boundary)\"\nMIME-Version: 1.0\n\n"
            + "--\(boundary)\nContent-Type: text/cloud-config; charset=\"utf-8\"\nMIME-Version: 1.0\nContent-Disposition: attachment; filename=\"cloud-init.yaml\"\n\n"
            + document + "\n"
            + "--\(boundary)\nContent-Type: text/cloud-config; charset=\"utf-8\"\nMIME-Version: 1.0\nContent-Disposition: attachment; filename=\"builder-access.yaml\"\n\n"
            + accessPart.replacingOccurrences(of: "@BUILD_SSH_KEY@", with: publicKey.trimmingCharacters(in: .whitespacesAndNewlines))
            + "--\(boundary)--\n"
    }

    // MARK: Checks that need no machine

    /// Whether this version can build what the request asks, before anything is downloaded or started.
    public func validate(_ request: LinuxBuildRequest) throws -> (document: String, documentDigest: String, work: URL, output: URL) {
        guard Names.revision(request.revision) else { throw UTMError("--revision must look like r1", code: 2) }
        guard request.diskGiB >= 8, request.memoryMiB >= 2048, request.cpuCores >= 1 else { throw UTMError("a Linux build machine needs at least 8 GiB of disk, 2048 MiB of memory and 1 core", code: 2) }
        var isLink = false
        if let v = try? request.input.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]) { isLink = v.isSymbolicLink == true || v.isRegularFile != true }
        guard !isLink, let bytes = try? Data(contentsOf: request.input), let document = String(data: bytes, encoding: .utf8) else {
            throw UTMError("--input must be a regular file holding the build-only cloud-init document: \(request.input.path)", code: 2)
        }
        guard document.split(separator: "\n", omittingEmptySubsequences: false).first?.trimmingCharacters(in: .whitespaces) == "#cloud-config" else {
            throw UTMError("the build document must start with the line #cloud-config", code: 2)
        }
        guard !document.contains(LinuxBuilder.boundary) else { throw UTMError("the build document must not contain the text \(LinuxBuilder.boundary)", code: 2) }
        if let c = request.recipeCommit, !Names.commit(c) { throw UTMError("--recipe-commit is a full commit, 40 hexadecimal digits", code: 2) }
        let output = PathSafety.resolved(request.output.path)
        let work = PathSafety.resolved(request.work?.path ?? data.work.appendingPathComponent("\(request.name)-\(Stamp.compact())").path)
        try PathSafety.checkWorkspace(work: work, output: output)
        for existing in LinuxBuilder.outputs(request.name, in: output) where Files.exists(existing) {
            throw UTMError("\(existing.path) exists already; choose another --output. Nothing was changed", code: 2)
        }
        return (document, Digest.sha256(bytes), work, output)
    }
    static func outputs(_ name: String, in output: URL) -> [URL] {
        ["\(name).utm", "\(name)-utm.zip", "\(name).manifest.json", "\(name).build.json", "logs"].map { output.appendingPathComponent($0) }
    }

    /// The source image in the cache: downloaded once, then equal to the given digest and, unless told otherwise,
    /// to the publisher's own list next to it. Nothing boots before this returns.
    public func verifiedSource(_ source: LinuxSource, publisherCheck: Bool, publisherList: String? = nil) throws -> (file: URL, check: String) {
        try Files.makeDirectory(data.cache)
        let file = data.cache.appendingPathComponent(source.cacheName)
        let flag = "--\(source.os.sourceDigest)"
        if !Files.exists(file) {
            progress.step("downloading \(source.url)")
            let part = file.appendingPathExtension("part")
            try runner.require("downloading the source image (run again to resume)", "/usr/bin/curl", ["-fL", "--proto", "=https,file", "--retry", "3", "-C", "-", "-sS", "-o", part.path, source.url], timeout: 6 * 3600)
            try FileManager.default.moveItem(at: part, to: file)
        }
        progress.step("verifying the source image against \(flag)")
        let got = try source.digest(of: file)
        guard got == source.digest else { throw UTMError(.digestMismatch, "source image digest \(got) does not match \(flag) \(source.digest) (\(file.path)); nothing was booted") }
        guard publisherCheck else { return (file, "equal to \(flag); the publisher's list was not compared (--no-publisher-check)") }
        let sums: String
        if let publisherList { sums = publisherList } else {
            sums = try runner.require("fetching \(source.publisherList) (use --no-publisher-check for a mirror without it)", "/usr/bin/curl", ["-fsS", "--proto", "=https,file", source.publisherList], timeout: 120).stdout
        }
        guard let listed = source.listed(in: sums) else { throw UTMError("\(source.publisherList) does not list \(source.fileName)") }
        guard listed == source.digest else { throw UTMError(.digestMismatch, "the publisher's list has \(listed) for \(source.fileName), not \(flag) \(source.digest); nothing was booted") }
        return (file, "equal to \(flag) and to the publisher's list at \(source.publisherList), fetched at build time")
    }

    /// qemu-img resizes and compacts the disk. UTM's own copy is a library, not a program.
    public static func qemuImg(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> String {
        let folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        guard let found = folders.map({ "\($0)/qemu-img" }).first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw UTMError("qemu-img is needed to resize and compact the disk (for example: brew install qemu)")
        }
        return found
    }

    static func facts(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(separator: "\n") { if let eq = line.firstIndex(of: "=") { out[String(line[..<eq])] = String(line[line.index(after: eq)...]) } }
        return out
    }

    /// The seal's own output, accepted only when the guest confirmed every check and the completion.
    public static func confirmedSeal(status: Int32?, output: String) throws -> [String] {
        let lines = output.split(separator: "\n").map(String.init)
        let missing = sealChecks.filter { !lines.contains("sealed \($0)") }
        guard status == 0, missing.isEmpty, lines.contains("SEAL COMPLETE \(sealChecks.count)") else {
            let failed = lines.first { $0.hasPrefix("SEAL FAILED") }
            throw UTMError("sealing failed or was not confirmed (\(failed ?? (missing.isEmpty ? "no completion line" : "unconfirmed: " + missing.joined(separator: ", ")))); nothing was packaged")
        }
        return lines.filter { $0.hasPrefix("sealed ") || $0.hasPrefix("SEAL COMPLETE") }
    }

    // MARK: The build

    public func build(_ request: LinuxBuildRequest) throws -> LinuxBuildResult {
        let checked = try validate(request)
        let source = request.source, name = request.name, output = checked.output
        let fm = FileManager.default
        let qemuImg = try LinuxBuilder.qemuImg()
        let identity = BuilderIdentity.current
        try Files.makeDirectory(checked.work.deletingLastPathComponent())
        let workspace = try Workspace.acquire(checked.work)
        let work = workspace.directory
        var timings: [String: Int] = [:]
        var mark = Date()
        func lap(_ phase: String) { timings[phase] = Int(Date().timeIntervalSince(mark)); mark = Date() }
        let image: (file: URL, check: String)
        do { image = try verifiedSource(source, publisherCheck: request.publisherCheck) } catch { workspace.release(); throw error }
        lap("source")
        let logs = work.url.appendingPathComponent("logs"); try Files.makeDirectory(logs)
        progress.logFile = work.url.appendingPathComponent("build.log")
        progress.step("source image: \(image.check)")
        if identity.clean != true { progress.note("warning: \(identity.summary); the report records that and no public manifest is written") }
        progress.step("\(identity.summary), image \(name), workspace \(work.url.path)")
        func keep(_ text: String, _ file: String) { try? Files.write(text, to: logs.appendingPathComponent(file), mode: 0o644) }

        let disk = work.url.appendingPathComponent("disk.qcow2")
        let key = work.url.appendingPathComponent("build_key"), knownHosts = work.url.appendingPathComponent("known_hosts")
        let seedFolder = work.url.appendingPathComponent("seed"), seed = work.url.appendingPathComponent("seed.iso")
        let stamp = Stamp.compact()
        // Whatever fails from here on, the build key and seed go, a machine of this build is removed unless it is
        // to be kept, and the user is told where the workspace is.
        let machineName = "build-\(name)-\(stamp)"
        var machine: String?, finished = false
        defer {
            for secret in [key, key.appendingPathExtension("pub"), knownHosts, seed, seedFolder] { try? fm.removeItem(at: secret) }
            if !finished {
                if let id = machine, (try? vm.exists(id)) != false {
                    if request.keepFailedMachine { progress.note("build failed; the build machine \(machineName) is left in UTM for inspection") }
                    else {
                        try? vm.stop(id, by: .kill); _ = vm.wait(id, status: "stopped", seconds: 30, sleep: sleep)
                        do { try vm.delete(id); progress.note("build failed; the build machine \(machineName) was removed (keep it with --keep-failed)") }
                        catch { progress.note("build failed, and the build machine \(machineName) (\(id)) could not be removed from UTM: \(error). Remove it in UTM") }
                    }
                }
                progress.note("nothing was written to \(output.path); workspace kept: \(work.url.path)")
            }
        }
        // The disk: a copy of the source image, enlarged. cloud-init grows the root filesystem at first boot.
        progress.step("preparing a \(request.diskGiB) GiB disk")
        try fm.copyItem(at: image.file, to: disk)
        let info = try runner.require("reading the source image", qemuImg, ["info", "--output=json", disk.path], timeout: 120)
        guard ((try? JSONSerialization.jsonObject(with: Data(info.stdout.utf8))) as? [String: Any])?["format"] as? String == "qcow2" else { throw UTMError("the source image is not a qcow2 disk") }
        try runner.require("enlarging the disk", qemuImg, ["resize", "-q", disk.path, "\(request.diskGiB)G"], timeout: 120)

        // The build seed. Its user data holds the build key and is deleted as soon as the image exists.
        try runner.require("making the build key", "/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "build-\(stamp)", "-f", key.path])
        let publicKey = Files.text(key.appendingPathExtension("pub")) ?? ""
        try Files.makeDirectory(seedFolder)
        try Files.write(LinuxBuilder.userData(document: checked.document, publicKey: publicKey), to: seedFolder.appendingPathComponent("user-data"), mode: 0o600)
        try Files.write("instance-id: build-\(UUID().uuidString.lowercased())\nlocal-hostname: build\n", to: seedFolder.appendingPathComponent("meta-data"), mode: 0o644)
        try Files.write("version: 2\nethernets:\n  primary:\n    match:\n      name: \"en*\"\n    dhcp4: true\n", to: seedFolder.appendingPathComponent("network-config"), mode: 0o644)
        try runner.require("making the build seed", "/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", NoCloudSeed.volumeName, "-o", seed.path, seedFolder.path])
        try? fm.removeItem(at: seedFolder)
        let accessDigest = Digest.sha256(Data(LinuxBuilder.accessPart.utf8))
        progress.step("build seed: document sha256 \(checked.documentDigest), builder access part sha256 \(accessDigest) (before the key is filled in)")

        guard let port = Network.freeLoopbackPort(in: LinuxBuilder.buildPorts) else { throw UTMError("no free loopback port between \(LinuxBuilder.buildPorts.lowerBound) and \(LinuxBuilder.buildPorts.upperBound)") }
        progress.step("creating the build machine in UTM (\(request.cpuCores) cores, \(request.memoryMiB) MiB, virtio-gpu-gl-pci, emulated network)")
        let id = try vm.createLinux(name: machineName, memoryMiB: request.memoryMiB, cpuCores: request.cpuCores, disk: disk, seed: seed, sshPort: port)
        machine = id
        try? fm.removeItem(at: seed)      // UTM imported its own copy into the build machine
        try vm.start(id)
        let ssh = GuestSSH(user: "builder", host: "127.0.0.1", port: port, key: key, knownHosts: knownHosts, runner: runner)
        progress.step("waiting for SSH on 127.0.0.1:\(port)")
        guard ssh.waitUntilReachable(seconds: 600, sleep: sleep) else { throw UTMError("the build machine did not answer on SSH") }

        progress.step("provisioning with cloud-init")
        let status = ssh.run("sudo cloud-init status --wait >/dev/null 2>&1; sudo cloud-init status --long", timeout: 3600).output
        keep(status, "cloud-init-status.txt")
        let statusLines = status.split(separator: "\n")
        guard statusLines.contains(where: { $0.hasPrefix("status: done") }), !statusLines.contains(where: { $0.hasPrefix("extended_status: error") }) else {
            let tail = ssh.run("sudo tail -60 /var/log/cloud-init-output.log").output
            keep(tail, "cloud-init-output-tail.txt")
            throw UTMError("build provisioning did not finish cleanly:\n\(status)\n\(tail)")
        }
        let schema = ssh.run("sudo cloud-init schema --system", timeout: 300)
        keep(schema.output, "cloud-init-schema.txt")
        guard schema.succeeded else { throw UTMError("the provisioned cloud-init configuration does not validate: \(schema.output)") }
        lap("provisioning")

        // One restart, so that what is checked and sealed is the system a copy boots: its kernel included.
        progress.step("restarting the build machine")
        let boot = try ssh.require("reading the boot identifier", "cat /proc/sys/kernel/random/boot_id")
        _ = ssh.run("sudo systemctl reboot", timeout: 30)
        var restarted = false
        let end = Date().addingTimeInterval(600)
        while Date() < end {
            sleep(3)
            if case .exited(0, let o, _) = ssh.run("cat /proc/sys/kernel/random/boot_id", timeout: 15), !o.isEmpty, o.trimmingCharacters(in: .whitespacesAndNewlines) != boot { restarted = true; break }
        }
        guard restarted else { throw UTMError("the build machine did not come back after its restart") }
        lap("restart")

        // The helpers every copy carries, and the facts of the provisioned machine.
        progress.step("installing the guest helpers and checking the provisioned machine")
        let staged = work.url.appendingPathComponent("utm-build")
        try GuestAssets.stage(GuestAssets.linux, into: staged)
        try ssh.require("clearing the staging folder", "rm -rf \(LinuxBuilder.stage)")
        try ssh.copy(staged, to: LinuxBuilder.stage, recursive: true)
        try ssh.require("installing the workspace helper", "sudo install -o root -g root -m 0755 \(LinuxBuilder.stage)/utm-workspace /usr/local/bin/utm-workspace && sudo install -o root -g root -m 0644 '\(LinuxBuilder.stage)/utm-workspace@.service' '/etc/systemd/system/utm-workspace@.service' && sudo systemctl daemon-reload")
        let factsText = try ssh.require("reading the guest's facts", "sudo sh \(LinuxBuilder.stage)/facts.sh", timeout: 300)
        keep(factsText, "facts.txt")
        let facts = LinuxBuilder.facts(factsText)
        let packagesText = try ssh.require("listing the packages", "dpkg-query -W -f '${Package}\\t${Version}\\n'", timeout: 120)
        var packages: [String: String] = [:]
        for line in packagesText.split(separator: "\n") { let f = line.split(separator: "\t").map(String.init); if f.count == 2 { packages[f[0]] = f[1] } }
        var workspacePackages: [String: String] = [:]
        for line in ssh.run("/opt/jupyterlab/bin/python -m pip freeze --all 2>/dev/null", timeout: 120).stdout.split(separator: "\n") {
            let f = line.components(separatedBy: "=="); if f.count == 2 { workspacePackages[f[0]] = f[1] }
        }
        for note in try source.checkGuest(facts) { progress.step(note) }
        func need(_ key: String, _ what: String) throws { guard !(facts[key] ?? "").isEmpty else { throw UTMError(what) } }
        guard facts["architecture"] == "aarch64" else { throw UTMError("unexpected guest architecture \(facts["architecture"] ?? "?")") }
        try need("docker", "Docker Engine is missing; the build document must install it")
        try need("compose", "Docker Compose is missing; the build document must install it")
        try need("openssh_server", "the OpenSSH server is missing")
        try need("render_node", "no GPU render node in the guest")
        guard (facts["vulkan_device"] ?? "").contains("Venus") else { throw UTMError("Vulkan does not see the virtual GPU (Venus): '\(facts["vulkan_device"] ?? "")'") }
        guard facts["docker_images"] == "0" else { throw UTMError("container images are present after provisioning; the base must not carry any") }
        guard (facts["firewall_active"] ?? "?").isEmpty, (facts["firewall_tables"] ?? "?").isEmpty else {
            throw UTMError("a firewall is in effect in the build machine (\([facts["firewall_active"] ?? "", facts["firewall_tables"] ?? ""].joined(separator: " ").trimmingCharacters(in: .whitespaces))); a base adds none to its distribution's networking")
        }
        try need("jupyterlab", "JupyterLab is missing from /opt/jupyterlab; the build document must install it in its own environment")
        guard facts["workspace_service_enabled"] == "0", facts["workspace_service_active"] == "0" else { throw UTMError("the workspace service is enabled or running in the build machine; a base carries it off") }
        guard facts["workspace_helper"] == GuestAssets.named("utm-workspace", in: GuestAssets.linux).sha256 else { throw UTMError("the workspace helper in the guest is not the builder's") }
        progress.step("guest: \(facts["os"] ?? ""), kernel \(facts["kernel"] ?? ""), Docker \(facts["docker"] ?? ""), Compose \(facts["compose"] ?? ""), Vulkan device \(facts["vulkan_device"] ?? ""), JupyterLab \(facts["jupyterlab"] ?? "") (off)")
        let rootUsed = Int(ssh.run("df -k --output=used / | tail -1").stdout) ?? 0
        let memoryUsed = Int(ssh.run("free -m | awk '/^Mem:/ {print $3}'").stdout) ?? 0

        // Seal through the guest agent, read the result, then power off. Any failed step or missing confirmation
        // stops the build here: nothing is exported or packaged.
        progress.step("sealing")
        let agent = try vm.guestRun(id, "/bin/true", [], timeout: 30)
        guard agent.status == 0 else { throw UTMError("the QEMU guest agent does not answer in the build machine: \(agent.output)") }
        try ssh.require("installing the seal", "sudo install -m 0700 \(LinuxBuilder.stage)/seal.sh /root/image-seal.sh && rm -rf \(LinuxBuilder.stage)")
        let keyBody = publicKey.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        let sealed = try vm.guestRun(id, "/bin/sh", ["/root/image-seal.sh", keyBody], timeout: 900)
        keep(sealed.output.replacingOccurrences(of: keyBody, with: "<build key>"), "seal.txt")
        let sealLines = try LinuxBuilder.confirmedSeal(status: sealed.status, output: sealed.output)
        progress.step("seal confirmed: \(LinuxBuilder.sealChecks.count) checks")
        try vm.stop(id, by: .request)
        guard vm.wait(id, status: "stopped", seconds: 300, sleep: sleep) else { throw UTMError("the build machine did not power off after sealing") }
        for secret in [key, key.appendingPathExtension("pub"), knownHosts] { try? fm.removeItem(at: secret) }
        progress.step("powered off; the build key is deleted")
        lap("seal")

        // The bundle: UTM's own configuration without the seed drive and the forward, exported.
        progress.step("exporting the bundle from UTM")
        try vm.finalize(id, name: name)
        let configuration = try vm.describe(id)
        guard configuration["drives"] == "1", configuration["port_forwards"] == "0" else { throw UTMError("the build machine still has its seed drive or its port forward: \(configuration)") }
        let exported = work.url.appendingPathComponent("export.utm")
        try vm.export(id, to: exported)
        for _ in 0..<120 where !Files.exists(exported.appendingPathComponent("config.plist")) { sleep(1) }
        guard Files.exists(exported.appendingPathComponent("config.plist")) else { throw UTMError("UTM did not export the bundle") }
        try vm.delete(id); machine = nil

        // Compact the disk; nothing of the build or of a running machine may be in the bundle.
        try? fm.removeItem(at: exported.appendingPathComponent("screenshot.png"))
        progress.step("compacting the disk")
        let dataFolder = exported.appendingPathComponent("Data")
        let disks = ((try? fm.contentsOfDirectory(atPath: dataFolder.path)) ?? []).filter { $0.hasSuffix(".qcow2") }
        guard disks.count == 1 else { throw UTMError("expected exactly one disk in the exported bundle, found \(disks.count)") }
        let built = dataFolder.appendingPathComponent(disks[0]), compact = dataFolder.appendingPathComponent(disks[0] + ".compact")
        try runner.require("compacting the disk", qemuImg, ["convert", "-c", "-O", "qcow2", built.path, compact.path], timeout: 3600)
        try fm.removeItem(at: built); try fm.moveItem(at: compact, to: built)
        try runner.require("checking the disk", qemuImg, ["check", "-q", built.path], timeout: 600)
        let allowed: Set<String> = ["config.plist", "Data/\(disks[0])", "Data/efi_vars.fd"]
        let found = try Files.regularFiles(below: exported)
        if let extra = found.first(where: { !allowed.contains($0) }) { throw UTMError("unexpected file in the exported bundle: \(extra)") }
        if let e = fm.enumerator(at: exported, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            for case let u as URL in e where (try? u.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { throw UTMError("a symbolic link in the exported bundle: \(u.lastPathComponent)") }
        }

        // The outputs. Until the records are written and compared, a failure takes them away again, so what was in
        // the output folder before is all that is in it afterwards.
        runner.run("/usr/bin/xattr", ["-cr", exported.path])
        let createdOutput = !Files.exists(output)
        try Files.makeDirectory(output, mode: 0o755)
        let bundle = output.appendingPathComponent("\(name).utm"), zip = output.appendingPathComponent("\(name)-utm.zip")
        let manifestFile = output.appendingPathComponent("\(name).manifest.json"), reportFile = LinuxBuildReport.url(forBundle: bundle)
        // Only what this build put there is ever taken away again. Another build may have finished in the same
        // folder since the check: its outputs are then found here, and they stay.
        for existing in LinuxBuilder.outputs(name, in: output) where Files.exists(existing) {
            if createdOutput { _ = rmdir(output.path) }
            throw UTMError("\(existing.path) appeared while this build ran; another build wrote to the same --output. Nothing of it was changed")
        }
        do { try fm.moveItem(at: exported, to: bundle) }
        catch { if createdOutput { _ = rmdir(output.path) }; throw error }
        var recorded = false
        defer {
            if !recorded {
                OwnedDirectory(url: bundle).remove()
                for f in [zip, manifestFile, reportFile] { chmod(f.path, 0o644); try? fm.removeItem(at: f) }
                if createdOutput { _ = rmdir(output.path) }
            }
        }
        Files.setWritable(bundle, false)
        progress.step("computing the bundle digest")
        let tree = try Digest.tree(bundle)
        let bytes = try tree.files.reduce(0) { $0 + ((try fm.attributesOfItem(atPath: bundle.appendingPathComponent($1.path).path)[.size] as? Int) ?? 0) }
        lap("export")

        progress.step("writing \(zip.lastPathComponent)")
        let entries = try Archive(runner: runner).pack(bundle: bundle, to: zip, entryTime: source.entryTime, scratch: work.url)
        try ArtifactVerifier(runner: runner).checkEntries(zip, bundle: bundle.lastPathComponent)
        let zipDigest = try Digest.sha256(zip)
        let zipBytes = (try fm.attributesOfItem(atPath: zip.path)[.size] as? Int) ?? 0
        keep(runner.run("/usr/bin/zipinfo", ["-l", zip.path], timeout: 120).stdout, "zip-entries.txt")
        chmod(zip.path, 0o444)
        lap("archive")

        // The public manifest: only for a build whose recipe and builder are exact, recorded commits.
        let builtUTC = Stamp.iso()
        var publicNote = "none: "
        if let recipe = request.recipeCommit, let commit = identity.commit, identity.clean == true {
            let m = ReleaseManifest(os: source.os.rawValue, release: source.release, arch: "arm64", revision: request.revision, built_utc: builtUTC, sha256: zipDigest,
                                    recipe: .init(commit: recipe, sourceDigest: source.digest, algorithm: source.os.sourceDigest, cloud_init_sha256: checked.documentDigest), builder: .init(commit: commit))
            try Files.writeJSON(m, to: manifestFile, mode: 0o444)
            publicNote = manifestFile.lastPathComponent
        } else {
            publicNote += request.recipeCommit == nil ? "the build document comes from no recorded catalog commit" : identity.commit == nil ? "this utm-cli was built outside a Git checkout" : "this utm-cli was built from a checkout with uncommitted changes"
            progress.note("no public manifest: \(publicNote.dropFirst(6))")
        }
        let helpers = GuestAssets.digest(GuestAssets.linux)
        let qemuVersion = runner.run(qemuImg, ["--version"]).out.split(separator: "\n").first.map(String.init) ?? "unknown"
        let report = LinuxBuildReport(
            name: name, os: source.os.rawValue, release: source.release, arch: "arm64", revision: request.revision, built_utc: builtUTC,
            build_seconds: progress.seconds, timings: timings,
            source: .init(url: source.url, build: source.build, digest_algorithm: source.os.sourceDigest, digest: source.digest,
                          bytes: (try fm.attributesOfItem(atPath: image.file.path)[.size] as? Int) ?? 0, checksum_check: image.check),
            inputs: .init(file: request.input.lastPathComponent, sha256: checked.documentDigest, builder_access_part_sha256: accessDigest, recipe_commit: request.recipeCommit),
            builder: .init(version: identity.version, commit: identity.commit, clean: identity.clean, guest_helpers_sha256: helpers.digest, guest_helpers: helpers.files),
            tools: ["macos": "\(runner.run("/usr/bin/sw_vers", ["-productVersion"]).out) (\(runner.run("/usr/bin/sw_vers", ["-buildVersion"]).out))",
                    "utm": (try? vm.version()) ?? "unknown", "qemu_img": qemuVersion, "host_model": runner.run("/usr/sbin/sysctl", ["-n", "hw.model"]).out],
            hardware: .init(architecture: "aarch64", cpu_cores: request.cpuCores, memory_mib: request.memoryMiB, disk_gib: request.diskGiB,
                            display: "virtio-gpu-gl-pci", network: "emulated", backend: "QEMU", uefi: true, hypervisor: true),
            bundle: .init(name: bundle.lastPathComponent, tree_sha256: tree.digest, bytes: bytes,
                          digest_method: "SHA-256 over the lines \"<sha256>  ./<path>\" of every file in the bundle, sorted by path", files: tree.files),
            archive: .init(file: zip.lastPathComponent, sha256: zipDigest, bytes: zipBytes, compression: "stored", entries: entries),
            public_manifest: publicNote, utm_configuration: configuration, guest: facts, seal: sealLines,
            workspace: .init(jupyterlab: facts["jupyterlab"] ?? "", python: facts["workspace_python"] ?? "", disk_kib: Int(facts["workspace_disk_kib"] ?? "") ?? 0,
                             service: "utm-workspace@.service, installed and off", packages: workspacePackages),
            resources: .init(root_used_kib: rootUsed, memory_used_mib: memoryUsed), packages: packages)
        progress.step("writing the build report")
        try Files.writeJSON(report, to: reportFile, mode: 0o444)

        // The proof that what was written is what was built: the files are read again and compared with the records.
        progress.step("verifying the outputs against their records")
        guard try Digest.sha256(zip) == zipDigest, try Digest.tree(bundle).digest == tree.digest else { throw UTMError(.digestMismatch, "the written archive or bundle does not match its record") }
        if publicNote == manifestFile.lastPathComponent {
            let read = try ReleaseManifest.load(manifestFile).manifest
            guard read.sha256 == zipDigest, read.tag == name, read.recipe.sourceDigest == source.digest else { throw UTMError(.digestMismatch, "the public manifest does not describe this build") }
        }
        progress.step("done")
        lap("records")
        if let log = progress.logFile { try? fm.copyItem(at: log, to: logs.appendingPathComponent("build.log")) }
        try fm.copyItem(at: logs, to: output.appendingPathComponent("logs"))
        recorded = true; finished = true
        if !request.keepWork { work.remove() }
        return LinuxBuildResult(bundle: bundle, archive: zip, report: reportFile, manifest: publicNote == manifestFile.lastPathComponent ? manifestFile : nil, treeDigest: tree.digest, archiveDigest: zipDigest)
    }
}

/// Packs one UTM bundle the way stock UTM's download import expects it: the explicit directory entry
/// `<name>.utm/` first, then `config.plist`, `Data/` and its files in sorted order. Entries are stored without
/// compression (the disk is compressed already), with owner-writable modes and one given time in UTC, without
/// extra fields. So the archive depends on the bundle's bytes and that time alone.
public struct Archive {
    let runner: CommandRunner
    public init(runner: CommandRunner) { self.runner = runner }

    @discardableResult
    public func pack(bundle: URL, to zip: URL, entryTime: String, scratch: URL) throws -> [String] {
        let fm = FileManager.default
        guard Files.exists(bundle.appendingPathComponent("config.plist")) else { throw UTMError("not a UTM bundle: \(bundle.path)") }
        guard entryTime.range(of: "^[0-9]{12}\\z", options: .regularExpression) != nil else { throw UTMError("an entry time is CCYYMMDDhhmm: \(entryTime)") }
        guard !Files.exists(zip) else { throw UTMError("\(zip.path) exists already") }
        let stage = try OwnedDirectory.create(scratch.appendingPathComponent("pack-\(UUID().uuidString)"))
        defer { stage.remove() }
        let name = bundle.lastPathComponent, copy = stage.url.appendingPathComponent(name)
        try fm.copyItem(at: bundle, to: copy)
        Files.setWritable(copy, true)
        let files = try Files.regularFiles(below: copy)
        var all = [copy]
        if let e = fm.enumerator(at: copy, includingPropertiesForKeys: nil) { for case let u as URL in e { all.append(u) } }
        for u in all { try fm.setAttributes([.posixPermissions: Files.isDirectory(u) ? 0o755 : 0o644], ofItemAtPath: u.path) }
        try runner.require("setting the entry time", "/usr/bin/touch", ["-h", "-t", entryTime] + all.map(\.path), environment: ["TZ": "UTC", "PATH": "/usr/bin:/bin"])
        let entries = ["\(name)/", "\(name)/config.plist", "\(name)/Data/"] + files.filter { $0.hasPrefix("Data/") }.map { "\(name)/\($0)" }
        try runner.require("writing the archive", "/usr/bin/zip", ["-X", "-0", "-q", "-@", zip.path], input: Data((entries.joined(separator: "\n") + "\n").utf8), timeout: 3600,
                           environment: ["TZ": "UTC", "PATH": "/usr/bin:/bin"], directory: stage.url.path)
        return entries
    }
}
