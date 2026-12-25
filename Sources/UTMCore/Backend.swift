import Foundation

/// What a measured workload was seen to run on. This is an observation about one process during one
/// measurement, never a property of the guest: a guest that offers the GPU can still run a workload on its CPU.
public struct ObservedBackend: Codable, Equatable {
    public static let cpu = "cpu", metal = "metal", metalShim = "metal-shim", vulkanVenus = "vulkan-venus", unverified = "unverified"
    /// cpu, metal (stock Metal, no shim), metal-shim, vulkan-venus, or unverified when the evidence does not settle it.
    public let observed: String
    /// The observations the answer rests on, or what was missing.
    public let basis: [String]
    public init(observed: String, basis: [String]) { self.observed = observed; self.basis = basis }
}

/// What was seen about the process behind a measured address.
public struct BackendEvidence: Equatable {
    public var guest: GuestKind
    /// Whether the measured address is served by the instance's own application. nil: it could not be found out.
    public var servedByApplication: Bool?
    /// macOS: whether the serving process has the Metal capability shim loaded. nil: it could not be found out.
    public var shimLoaded: Bool?
    /// The application's own log. It counts only when the application serves the measured address.
    public var log: [String]
    /// How busy the Mac's GPU was during the warm requests, in percent, if it could be read.
    public var gpuMean: Double?
    public init(guest: GuestKind, servedByApplication: Bool?, shimLoaded: Bool? = nil, log: [String], gpuMean: Double?) {
        self.guest = guest; self.servedByApplication = servedByApplication; self.shimLoaded = shimLoaded; self.log = log; self.gpuMean = gpuMean
    }
}

public extension ObservedBackend {
    /// A GPU path counts as used only when the Mac's GPU was seen working meanwhile.
    static let busyPercent = 30.0

    /// Names the backend from what was seen, and says "unverified" whenever one of the needed observations is
    /// missing or they do not agree. The log is read for what a server says about itself when it loads a model:
    /// how many layers it placed on a GPU device and which device that is. The last such statement counts,
    /// because a log holds earlier starts as well.
    static func classify(_ e: BackendEvidence) -> ObservedBackend {
        func unverified(_ why: String, _ seen: [String] = []) -> ObservedBackend { ObservedBackend(observed: ObservedBackend.unverified, basis: seen + ["not verified: \(why)"]) }
        guard let served = e.servedByApplication else { return unverified("it could not be found out which process serves the measured address") }
        guard served else { return unverified("the measured address is not served by the instance's application, so its log says nothing about this workload") }
        func last(_ pattern: String) -> (line: String, groups: [String])? {
            guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
            for line in e.log.reversed() {
                if let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) {
                    return (line.trimmingCharacters(in: .whitespaces), (1..<m.numberOfRanges).compactMap { Range(m.range(at: $0), in: line).map { String(line[$0]) } })
                }
            }
            return nil
        }
        guard let placed = last("offloaded ([0-9]+)/([0-9]+) layers"), placed.groups.count == 2, let onGPU = Int(placed.groups[0]) else {
            return unverified("the application's log does not say where the model's layers were placed")
        }
        var basis = [placed.line]
        if let weights = last("(CPU_REPACK|MTL0\\S*|Vulkan0) model buffer size = +[0-9]{2,}") { basis.append(weights.line) }
        if let g = e.gpuMean { basis.append("Mac GPU \(Int(g.rounded()))% busy on average during the warm requests") }
        // No layer on a GPU device: the workload ran on the CPU, whatever the guest offers.
        if onGPU == 0 { return ObservedBackend(observed: cpu, basis: basis) }
        guard let device = last("using device \\S+") else { return unverified("the log places layers on a GPU but names no device", basis) }
        basis.append(device.line)
        switch e.guest {
        case .ubuntu:
            guard device.line.contains("Virtio-GPU Venus") else { return unverified("the device is not the Mac's GPU through Venus", basis) }
            guard let g = e.gpuMean else { return unverified("the load of the Mac's GPU could not be read", basis) }
            guard g >= busyPercent else { return unverified("the Mac's GPU was only \(Int(g.rounded()))% busy", basis) }
            return ObservedBackend(observed: vulkanVenus, basis: basis)
        case .macos:
            guard device.line.contains("MTL") else { return unverified("the device is not a Metal device", basis) }
            guard let shim = e.shimLoaded else { return unverified("it could not be found out whether the serving process has the capability shim loaded", basis) }
            guard shim else { return ObservedBackend(observed: metal, basis: basis + ["the serving process does not have the capability shim loaded"]) }
            basis.append("the serving process has the capability shim loaded")
            guard let g = e.gpuMean else { return unverified("the load of the Mac's GPU could not be read", basis) }
            guard g >= busyPercent else { return unverified("the Mac's GPU was only \(Int(g.rounded()))% busy", basis) }
            return ObservedBackend(observed: metalShim, basis: basis)
        }
    }
}

extension CopyManager {
    /// Asks the guest which process serves a port and whether that is the instance's application; in macOS also
    /// whether that process was started with the capability shim. Nothing is started or changed.
    func servingProcess(_ r: CopyRecord, session: GuestSSH, port: Int) -> (application: Bool?, shim: Bool?) {
        let command: String
        switch r.kind {
        case .ubuntu:
            // The container that publishes the port, and the Compose project folder it belongs to.
            command = "d=$(docker ps --filter publish=\(port) --format '{{.Label \"com.docker.compose.project.working_dir\"}}' | head -1); case \"$d\" in */.local/share/utm-cli/application) echo application=yes;; *) echo application=no;; esac"
        case .macos:
            // The listener, whether the application's launchd job is among its ancestors, and whether it was
            // started with the shim library inserted.
            command = "l=$(lsof -nP -iTCP:\(port) -sTCP:LISTEN -t 2>/dev/null | head -1); j=$(launchctl print gui/$(id -u)/org.utm.base.app 2>/dev/null | sed -n 's/^[[:space:]]*pid = //p' | head -1); "
                + "a=no; p=$l; for i in 1 2 3 4 5 6; do [ -n \"$p\" ] || break; [ \"$p\" = \"$j\" ] && a=yes; p=$(ps -o ppid= -p \"$p\" 2>/dev/null | tr -d ' '); done; "
                + "[ -n \"$l\" ] || a=none; s=no; ps eww -o command= -p \"$l\" 2>/dev/null | grep -q 'DYLD_INSERT_LIBRARIES=[^ ]*LumeMetalCapabilities' && s=yes; echo application=$a shim=$s"
        }
        guard case .exited(0, let out, _) = session.run(command, timeout: 60) else { return (nil, nil) }
        let fields = out.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
        let application: Bool? = fields.contains("application=yes") ? true : (fields.contains("application=no") ? false : (fields.contains("application=none") ? false : nil))
        let shim: Bool? = r.kind == .macos && application != nil && !fields.contains("application=none") ? fields.contains("shim=yes") : nil
        return (application, shim)
    }
}
