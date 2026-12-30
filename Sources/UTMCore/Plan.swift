import Foundation

/// What an instance gets of the Mac, chosen apart from what its base was built with.
public struct Resources: Codable, Equatable {
    public var cpuCores: Int
    public var memoryMiB: Int
    public init(cpuCores: Int, memoryMiB: Int) { self.cpuCores = cpuCores; self.memoryMiB = memoryMiB }
}

/// The switches of an Ubuntu instance's first boot, each on its own and off unless asked for. They never change
/// which image variant the instance is.
public struct FirstBootOptions: Codable, Equatable {
    public var packageUpdate = false      // refresh the package index
    public var packageUpgrade = false     // install pending upgrades
    public init(packageUpdate: Bool = false, packageUpgrade: Bool = false) { self.packageUpdate = packageUpdate; self.packageUpgrade = packageUpgrade }
}

/// Everything that decides what an instance is, resolved to exact values. The same inputs give the same plan and
/// the same digest; an instance is created from its plan and from nothing else.
public struct LaunchPlan: Codable, Equatable {
    public let name: String
    public let guest: GuestKind
    public let base: BasePin
    public let baseTreeSHA256: String
    public let computeBackend: String               // the GPU path the guest offers, not what a workload turns out to use
    public let resources: Resources
    public let firstBoot: FirstBootOptions
    public let application: ApplicationRecipe?      // nil: a bare guest
    public var settings: [String: String]           // the application's overridden settings, and only those
    public var secrets: [String]? = nil             // names marked as secret: set by the user in the guest, never held here; nil: none
    public var autostart: Bool? = nil               // false: the guest does not start the application at boot; nil: it does

    /// SHA-256 of the plan written with sorted keys.
    public var digest: String {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Digest.sha256((try? e.encode(self)) ?? Data())
    }
    /// The plan without its settings: what the instance is, apart from how its application is set.
    public var identityDigest: String { var p = self; p.settings = [:]; p.secrets = nil; p.autostart = nil; return p.digest }
    /// The environment file the guest's workload gets, or nil for a bare guest: the effective settings without
    /// the interface metadata.
    public func environment() throws -> EnvFile? { try application?.workloadEnvironment(overrides: publicSettings, withheld: secrets ?? []) }
    public var startsAtBoot: Bool { autostart ?? true }
}

public enum Planner {
    public static let minimumMemoryMiB: [GuestKind: Int] = [.ubuntu: 1024, .debian: 1024, .macos: 4096]

    /// Checks that the parts go together and fixes the plan. Nothing is ranked, defaulted from a catalog or
    /// replaced: what the caller named is what the plan holds.
    public static func plan(name: String, base: VerifiedBase, baseResources: Resources, application: ApplicationRecipe? = nil, settings: [String: String] = [:],
                            secrets: [String] = [], autostart: Bool = true, resources: Resources? = nil, firstBoot: FirstBootOptions = FirstBootOptions(), hostCores: Int = ProcessInfo.processInfo.processorCount,
                            hostMemoryMiB: Int = Int(ProcessInfo.processInfo.physicalMemory >> 20)) throws -> LaunchPlan {
        guard Names.valid(name) else { throw UTMError(.invalidInput, "use a host name of 1 to 63 lower-case letters, digits or hyphens: \(name)", code: 2) }
        // First of all, and for a caller of the library as for the command line: a marker is the bare name of a
        // variable. A malformed one never gets into a plan or into any message, the ones below included.
        try LaunchInputs.refuseMalformedSecrets(secrets)
        let guest = base.guest
        if let application {
            guard application.os == guest.platform else {
                throw UTMError(.incompatible, "\(application.id) is an application for \(application.os.rawValue); the base \(base.pin.id) is \(guest.rawValue)")
            }
            guard application.files.contains(where: { $0.name == guest.applicationFile }) else { throw UTMError(.incompatible, "\(application.id) has no \(guest.applicationFile)") }
            let c = Compatibility.evaluate(base: base, application: application)
            guard c.verdict != .incompatible else { throw UTMError(.incompatible, "\(c.reason). \(c.remedy.map { "Remedy: \($0)" } ?? "")") }
            // A caller of the library is held to the same rule as the command line: no value for a marked name.
            try LaunchInputs.refuseSecretValues(settings: settings, secrets: secrets)
            try application.refuseSecretPorts(secrets)
            _ = try application.environment(overrides: settings)
            _ = try application.interfaces(overrides: settings)
        } else if !settings.isEmpty || !secrets.isEmpty {
            throw UTMError(.invalidInput, "settings were given (\((settings.keys + secrets).sorted().joined(separator: ", "))) but no application: a bare guest has none", code: 2)
        }
        let r = resources ?? baseResources
        guard r.cpuCores >= 1, r.cpuCores <= hostCores else { throw UTMError(.invalidInput, "\(r.cpuCores) cores: this Mac has \(hostCores)", code: 2) }
        guard r.memoryMiB >= minimumMemoryMiB[guest]!, r.memoryMiB <= hostMemoryMiB else {
            throw UTMError(.invalidInput, "\(r.memoryMiB) MiB of memory: a \(guest.rawValue) guest needs at least \(minimumMemoryMiB[guest]!) and this Mac has \(hostMemoryMiB)", code: 2)
        }
        if !guest.isLinux, firstBoot != FirstBootOptions() { throw UTMError(.incompatible, "the package switches belong to a Linux guest's first boot; \(base.pin.id) has none") }
        if application == nil, !autostart { throw UTMError(.invalidInput, "a bare guest has no application to keep from starting", code: 2) }
        return LaunchPlan(name: name, guest: guest, base: base.pin, baseTreeSHA256: base.treeSHA256, computeBackend: guest.computeBackend, resources: r, firstBoot: firstBoot,
                          application: application, settings: settings, secrets: secrets.isEmpty ? nil : Array(Set(secrets)).sorted(), autostart: autostart ? nil : false)
    }
}

/// The first-boot document of an Ubuntu instance: one NoCloud seed that says which instance this is and who may
/// log in. It installs nothing and starts no application.
public struct NoCloudSeed: Equatable {
    public static let volumeName = "cidata"
    public let instanceID: String, hostname: String, publicKey: String
    public let options: FirstBootOptions
    public var login = GuestKind.login

    public init(hostname: String, publicKey: String, instanceID: String, options: FirstBootOptions = FirstBootOptions()) throws {
        guard Names.valid(hostname) else { throw UTMError(.invalidInput, "use a host name of 1 to 63 lower-case letters, digits or hyphens: \(hostname)", code: 2) }
        guard let key = Seed.plainKey(publicKey) else { throw UTMError(.invalidInput, "an instance needs one plain Ed25519 public key, without options", code: 2) }
        guard Names.uuid(instanceID) else { throw UTMError(.invalidInput, "an instance identifier is a lower-case UUID: \(instanceID)", code: 2) }
        self.instanceID = instanceID; self.hostname = hostname; self.publicKey = key; self.options = options
    }
    /// The owner is an administrator of the guest: sudo without a password, and the groups of Docker and the GPU.
    public var userData: String {
        """
        #cloud-config
        hostname: \(hostname)
        ssh_pwauth: false
        package_update: \(options.packageUpdate)
        package_upgrade: \(options.packageUpgrade)
        users:
          - name: \(login)
            groups: [adm, sudo, docker, render, video]
            sudo: "ALL=(ALL) NOPASSWD:ALL"
            shell: /bin/bash
            lock_passwd: true
            ssh_authorized_keys:
              - "\(publicKey)"

        """
    }
    public var metaData: String { "instance-id: \(instanceID)\nlocal-hostname: \(hostname)\n" }

    public func writeImage(to iso: URL, scratch: URL, runner: CommandRunner) throws {
        let folder = scratch.appendingPathComponent("seed-\(UUID().uuidString)")
        try Files.makeDirectory(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Files.write(userData, to: folder.appendingPathComponent("user-data"), mode: 0o644)
        try Files.write(metaData, to: folder.appendingPathComponent("meta-data"), mode: 0o644)
        try? FileManager.default.removeItem(at: iso)
        try runner.require("making the first-boot image", "/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", NoCloudSeed.volumeName, "-o", iso.path, folder.path])
    }
}
