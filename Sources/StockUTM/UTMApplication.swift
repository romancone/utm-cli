import Foundation
import UTMCore

/// Stock UTM through its documented scripting interface: one Apple Event exchange per operation, sent with
/// osascript. No modified build and no private interface. Values travel as arguments of the script's run handler,
/// never spliced into its text. macOS asks once whether the calling program may control UTM.
public struct UTMApplication: BuildAdapter, LinuxBuildAdapter {
    public static let application = "/Applications/UTM.app"
    let runner: CommandRunner
    public init(runner: CommandRunner = SystemRunner()) { self.runner = runner }

    public static var installed: Bool { FileManager.default.fileExists(atPath: application) }

    /// Runs `body` inside `tell application "UTM"`, within `on run argv`. Lines in `before` come ahead of the tell
    /// block: file references are made there, so the script resolves them, not UTM.
    func tell(_ body: [String], before: [String] = [], _ arguments: [String] = [], timeout: TimeInterval = 180) throws -> String {
        var args: [String] = ["-e", "on run argv"]
        for l in before { args += ["-e", l] }
        args += ["-e", "tell application \"UTM\"", "-e", "with timeout of \(Int(timeout)) seconds"]
        for l in body { args += ["-e", l] }
        args += ["-e", "end timeout", "-e", "end tell", "-e", "end run"]
        let r = runner.run("/usr/bin/osascript", args + arguments, timeout: timeout + 30)
        guard r.ok else {
            if r.stderr.contains("-1743") || r.stderr.contains("Not authorized") {
                throw UTMError("UTM refused the request: this program may not control UTM. Allow it in System Settings, Privacy & Security, Automation, then try again", code: 77)
            }
            throw UTMError("UTM: \(r.err)")
        }
        return r.out
    }

    public func version() throws -> String { try tell(["return UTM version"]) }

    public func list() throws -> [VMInfo] {
        let out = try tell(["set o to \"\"", "repeat with v in virtual machines",
                            "set o to o & (id of v) & tab & (name of v) & tab & ((status of v) as text) & linefeed", "end repeat", "return o"])
        return UTMApplication.parseList(out)
    }
    public static func parseList(_ raw: String) -> [VMInfo] {
        raw.split(separator: "\n").compactMap { line in
            let f = line.components(separatedBy: "\t")
            return f.count == 3 ? VMInfo(id: f[0], name: f[1], status: f[2]) : nil
        }
    }
    public func start(_ id: String) throws { _ = try tell(["start virtual machine id (item 1 of argv)"], [id], timeout: 300) }
    public func stop(_ id: String, by method: StopMethod) throws {
        _ = try tell(["stop virtual machine id (item 1 of argv) by \(method.rawValue)"], [id], timeout: 120)
    }
    public func delete(_ id: String) throws { _ = try tell(["delete virtual machine id (item 1 of argv)"], [id], timeout: 300) }
    public func importBundle(_ bundle: URL) throws -> String {
        try tell(["set vm to import new virtual machine from f", "return id of vm"], before: ["set f to POSIX file (item 1 of argv)"], [bundle.path], timeout: 1800)
    }
    public func export(_ id: String, to bundle: URL) throws {
        _ = try tell(["export virtual machine id (item 1 of argv) to f"], before: ["set f to POSIX file (item 2 of argv)"], [id, bundle.path], timeout: 1800)
    }
    public func createMacOS(name: String, restoreImage: URL, memoryMiB: Int, cpuCores: Int, diskMiB: Int) throws -> String {
        try tell(["set vm to make new virtual machine with properties {backend:apple, configuration:{name:(item 1 of argv), os:macOS, macRecoveryIpsw:f, memory:((item 3 of argv) as integer), cpu cores:((item 4 of argv) as integer), drives:{{guest size:((item 5 of argv) as integer)}}}}",
                  "install vm", "return id of vm"],
                 before: ["set f to POSIX file (item 2 of argv)"], [name, restoreImage.path, String(memoryMiB), String(cpuCores), String(diskMiB)], timeout: 1800)
    }
    public func installProgress(_ id: String) throws -> (installing: Bool, fraction: Double) {
        let out = try tell(["set r to query install virtual machine id (item 1 of argv)", "return ((installing of r) as text) & tab & ((progress of r) as text)"], [id])
        let f = out.components(separatedBy: "\t")
        guard f.count == 2 else { throw UTMError("UTM: unexpected installation progress: \(out)") }
        return (f[0] == "true", Double(f[1].replacingOccurrences(of: ",", with: ".")) ?? 0)
    }
    public func startProvisioning(_ id: String, account: ProvisioningAccount) throws {
        // The password is read from its file by the script, so it is in no argument list.
        _ = try tell(["start virtual machine id (item 1 of argv) provisioning {username:(item 2 of argv), full name:(item 3 of argv), password:secret, automatic login:true, remote login:true}"],
                     before: ["set secret to read (POSIX file (item 4 of argv)) as «class utf8»"], [id, account.username, account.fullName, account.passwordFile.path], timeout: 600)
    }
    public func addresses(_ id: String) throws -> [String] {
        let out = try tell(["set AppleScript's text item delimiters to linefeed", "return (query ip virtual machine id (item 1 of argv)) as text"], [id], timeout: 30)
        return out.split(separator: "\n").map(String.init)
    }
    public func removeDrive(_ id: String, drive: String) throws -> [String] {
        // The drive is named by its identifier, never by its place: every other drive is handed back as it was.
        let out = try tell(["set vm to virtual machine id (item 1 of argv)", "set cfg to configuration of vm", "set kept to {}", "set found to 0",
                            "repeat with d in (drives of cfg)",
                            "if (id of d) is (item 2 of argv) then", "set found to found + 1", "else", "set end of kept to (contents of d)", "end if",
                            "end repeat",
                            "if found is not 1 then error \"the machine has \" & found & \" drives with that identifier\"",
                            "set drives of cfg to kept", "update configuration of vm with cfg",
                            // The configuration is read into a variable first: UTM does not answer for "drives of configuration of".
                            "set now to configuration of vm", "set o to \"\"", "repeat with d in (drives of now)", "set o to o & (id of d) & linefeed", "end repeat", "return o"], [id, drive])
        return out.split(separator: "\n").map(String.init)
    }
    public func registeredBundle(_ id: String) throws -> URL {
        let path = try tell(["return POSIX path of ((file of virtual machine id (item 1 of argv)) as alias)"], [id], timeout: 30)
        guard path.hasPrefix("/") else { throw UTMError("UTM: no bundle for machine \(id)") }
        return URL(fileURLWithPath: path)
    }
    // MARK: Linux builds and clones

    public func createLinux(name: String, memoryMiB: Int, cpuCores: Int, disk: URL, seed: URL, sshPort: Int) throws -> String {
        try tell(["set vm to make new virtual machine with properties {backend:qemu, configuration:{name:(item 1 of argv), architecture:\"aarch64\", memory:((item 2 of argv) as integer), cpu cores:((item 3 of argv) as integer), hypervisor:true, uefi:true, drives:{{interface:VirtIO, source:d}, {interface:VirtIO, source:s}}, network interfaces:{{mode:emulated, port forwards:{{protocol:TCP, host address:\"127.0.0.1\", host port:((item 6 of argv) as integer), guest port:22}}}}, displays:{{hardware:\"virtio-gpu-gl-pci\"}}}}",
                  "return id of vm"],
                 before: ["set d to POSIX file (item 4 of argv)", "set s to POSIX file (item 5 of argv)"],
                 [name, String(memoryMiB), String(cpuCores), disk.path, seed.path, String(sshPort)], timeout: 1800)
    }
    /// One program through the QEMU guest agent. UTM hands back a process to ask about; the script asks until it
    /// has exited or the given time is up, which is the caller's limit and not a choice made here.
    public func guestRun(_ id: String, _ executable: String, _ arguments: [String], timeout: Int) throws -> (status: Int32?, output: String) {
        let out = try tell(["set vm to virtual machine id (item 1 of argv)", "set limit to (item 2 of argv) as integer", "set args to {}",
                            "if (count of argv) > 3 then set args to items 4 thru -1 of argv",
                            "set p to execute of vm at (item 3 of argv) with arguments args with output capturing",
                            "set t0 to current date", "repeat", "set r to get result of p", "if exited of r then exit repeat",
                            "if ((current date) - t0) > limit then error \"the guest program did not finish within \" & limit & \" seconds\"", "delay 1", "end repeat",
                            "set code to \"none\"", "try", "set code to (exit code of r) as text", "end try",
                            "set outText to \"\"", "try", "set outText to output text of r", "end try",
                            "set errText to \"\"", "try", "set errText to error text of r", "end try",
                            "return \"exit=\" & code & linefeed & outText & errText"],
                           [id, String(timeout), executable] + arguments, timeout: TimeInterval(timeout + 60))
        let lines = out.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let status = lines.first.flatMap { $0.hasPrefix("exit=") ? Int32($0.dropFirst(5)) : nil }
        return (status, lines.count > 1 ? lines[1] : "")
    }
    public func finalize(_ id: String, name: String) throws {
        _ = try tell(["set vm to virtual machine id (item 1 of argv)", "set cfg to configuration of vm", "set name of cfg to (item 2 of argv)",
                      "set drives of cfg to {item 1 of (drives of cfg)}", "set nic to item 1 of (network interfaces of cfg)", "set port forwards of nic to {}",
                      "set network interfaces of cfg to {nic}", "update configuration of vm with cfg"], [id, name])
    }
    public func describe(_ id: String) throws -> [String: String] {
        let out = try tell(["set vm to virtual machine id (item 1 of argv)", "set cfg to configuration of vm", "set nic to item 1 of (network interfaces of cfg)",
                            // Read into variables first: UTM does not answer for a count of "drives of" or "port forwards of".
                            "set fwd to port forwards of nic", "set drv to drives of cfg",
                            "return \"name=\" & (name of cfg) & linefeed & \"architecture=\" & (architecture of cfg) & linefeed & \"memory_mib=\" & (memory of cfg) & linefeed & \"cpu_cores=\" & (cpu cores of cfg) & linefeed & \"uefi=\" & (uefi of cfg) & linefeed & \"hypervisor=\" & (hypervisor of cfg) & linefeed & \"display=\" & (hardware of item 1 of (displays of cfg)) & linefeed & \"network_mode=\" & ((mode of nic) as text) & linefeed & \"mac_address=\" & (address of nic) & linefeed & \"port_forwards=\" & (count of fwd) & linefeed & \"drives=\" & (count of drv)"], [id], timeout: 60)
        var d: [String: String] = [:]
        for line in out.split(separator: "\n") { if let eq = line.firstIndex(of: "=") { d[String(line[..<eq])] = String(line[line.index(after: eq)...]) } }
        return d
    }
    public func duplicate(_ id: String) throws { _ = try tell(["duplicate virtual machine id (item 1 of argv)"], [id], timeout: 1800) }
    public func macs(_ id: String) throws -> [String] {
        let out = try tell(["set cfg to configuration of virtual machine id (item 1 of argv)", "set o to \"\"", "repeat with n in (network interfaces of cfg)", "set o to o & (address of n) & linefeed", "end repeat", "return o"], [id], timeout: 60)
        return out.split(separator: "\n").map(String.init)
    }
    public func setMAC(_ id: String, adapter: Int, to address: String) throws {
        _ = try tell(["set vm to virtual machine id (item 1 of argv)", "set cfg to configuration of vm", "set nics to network interfaces of cfg", "set k to (item 2 of argv) as integer",
                      "set nic to item k of nics", "set address of nic to (item 3 of argv)", "set item k of nics to nic", "set network interfaces of cfg to nics", "update configuration of vm with cfg"],
                     [id, String(adapter), address])
    }
    public func personalize(_ id: String, name: String, mac: String, sshPort: Int, seed: URL) throws {
        _ = try tell(["set vm to virtual machine id (item 1 of argv)", "set cfg to configuration of vm", "set name of cfg to (item 2 of argv)", "set nic to item 1 of (network interfaces of cfg)",
                      "set address of nic to (item 3 of argv)", "set port forwards of nic to {{protocol:TCP, host address:\"127.0.0.1\", host port:((item 4 of argv) as integer), guest port:22}}",
                      "set network interfaces of cfg to {nic}", "set drives of cfg to {item 1 of (drives of cfg), {interface:VirtIO, source:s}}", "update configuration of vm with cfg"],
                     before: ["set s to POSIX file (item 5 of argv)"], [id, name, mac, String(sshPort), seed.path])
    }

    public func minimizeWindow(named name: String) throws -> Bool {
        try tell(["set miniaturized of window (item 1 of argv) to true", "return miniaturized of window (item 1 of argv)"], [name], timeout: 20) == "true"
    }
    /// Closes the window UTM keeps for a machine after it has stopped. Returns whether there was one. Only for a
    /// stopped machine: UTM asks before it closes the window of a running one.
    public func closeWindow(named name: String) throws -> Bool {
        try tell(["if exists window (item 1 of argv) then", "close window (item 1 of argv)", "return \"closed\"", "end if", "return \"none\""], [name], timeout: 20) == "closed"
    }
}

/// Input to an Apple guest through stock UTM's Input Automation suite. One script per operation; the machine is
/// addressed by its exact name. The calling program needs macOS's Automation permission for UTM and nothing else:
/// no Accessibility and no Screen Recording.
public struct UTMConsole: ConsoleInput {
    public let machine: String
    let runner: CommandRunner
    public init(machine: String, runner: CommandRunner = SystemRunner()) { self.machine = machine; self.runner = runner }

    func tell(_ lines: [String]) -> ProcessResult {
        var a: [String] = []
        for l in ["on run argv", "with timeout of 20 seconds", "tell application \"UTM\""] + lines + ["end tell", "end timeout", "end run"] { a += ["-e", l] }
        return runner.run("/usr/bin/osascript", a + [machine], timeout: 40)
    }
    public func ready() -> Bool {
        tell(["if (count of (virtual machines whose name is (item 1 of argv))) is not 1 then return \"no machine\"",
              "if (status of virtual machine named (item 1 of argv)) is not started then return \"not started\"",
              "if not (exists window (item 1 of argv)) then return \"no window\"",
              "return \"ready\""]).out == "ready"
    }
    public func click(x: Int, y: Int) -> Bool { tell(["input mouse click (virtual machine named (item 1 of argv)) at {\(x), \(y)}"]).ok }
    public func paste() -> Bool { tell(["input keystroke (virtual machine named (item 1 of argv)) text \"v\" with modifiers {command}"]).ok }
    public func pressReturn() -> Bool { tell(["input keystroke (virtual machine named (item 1 of argv)) text return"]).ok }
    public func pressEscape() -> Bool { tell(["input keystroke (virtual machine named (item 1 of argv)) text (ASCII character 27)"]).ok }
}
