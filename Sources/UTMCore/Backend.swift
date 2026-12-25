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
    /// A GPU path, with the shim, without it or through Venus, counts as used only when the Mac's GPU was seen
    /// working meanwhile. Measured on the tested Mac: about 1% to 12% during a CPU-only run, 26% to 27% on stock
    /// Metal, 84% and more on the two accelerated paths.
    static let busyPercent = 20.0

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
            basis.append(shim ? "the serving process has the capability shim loaded" : "the serving process does not have the capability shim loaded")
            guard let g = e.gpuMean else { return unverified("the load of the Mac's GPU could not be read", basis) }
            guard g >= busyPercent else { return unverified("the Mac's GPU was only \(Int(g.rounded()))% busy", basis) }
            return ObservedBackend(observed: shim ? metalShim : metal, basis: basis)
        }
    }
}

/// The process that answers on a measured address, as far as the guest could say.
struct ServingProcess {
    var application: Bool?      // whether it is the instance's application; nil: it could not be found out
    var shim: Bool?             // macOS: whether it was started with the capability shim
    var log: [String]?          // what that process itself wrote since it started; nil: not read
}

extension CopyManager {
    /// Whether an address is one inside the guest itself, and its port. Only such an address can be tied to a
    /// process of the guest; a workload behind any other host is not the guest's to describe.
    static func guestLocal(_ url: String) -> Int? {
        guard let c = URLComponents(string: url), let scheme = c.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = c.host?.lowercased(), ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) else { return nil }
        return c.port ?? (scheme == "https" ? 443 : 80)
    }

    /// The container that publishes a port on the guest's side, from lines "<id>|<ports>|<project folder>" as
    /// `docker ps` prints them. A binding reads "127.0.0.1:8080->8000/tcp": the port before the arrow is the
    /// guest's, the one after it the container's, and only the first is matched.
    static func publisher(of port: Int, in listing: String) -> (id: String, project: String)? {
        for line in listing.split(separator: "\n") {
            let f = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 3 else { continue }
            let bound = f[1].split(separator: ",").contains { binding in
                guard let arrow = binding.range(of: "->") else { return false }
                return binding[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces).hasSuffix(":\(port)")
            }
            if bound { return (f[0], f[2]) }
        }
        return nil
    }

    /// The part of a macOS guest's application log that the current start wrote. The log is one file across
    /// every start, and the base starts an application with `mise run start`, which announces each run with a
    /// line "[start] $ …": what follows the last such line is the current start. A log without that line does
    /// not show where the current start begins, so nothing of it is used.
    static func currentStart(_ log: [String]) -> [String]? {
        guard let at = log.lastIndex(where: { $0.hasPrefix("[start] $ ") }) else { return nil }
        return Array(log[(at + 1)...])
    }

    /// Asks the guest which process serves a port, whether that is the instance's application, and for what that
    /// one process wrote since it started; in macOS also whether it was started with the capability shim.
    /// Nothing is started or changed.
    func servingProcess(_ r: CopyRecord, session: GuestSSH, port: Int) -> ServingProcess {
        switch r.kind {
        case .ubuntu:
            // The one container that publishes the port: the Compose project folder it belongs to, and its own
            // log since its current start. Another service of the same project says nothing about this one.
            // Every container with its published ports: the one whose binding has this port on the guest's side
            // is looked for here. (Docker's own `publish=` filter also matches the port inside a container.)
            let found = session.run("docker ps --format '{{.ID}}|{{.Ports}}|{{.Label \"com.docker.compose.project.working_dir\"}}'", timeout: 60)
            guard case .exited(0, let out, _) = found else { return ServingProcess() }
            guard let container = CopyManager.publisher(of: port, in: out) else { return ServingProcess(application: false) }
            guard container.project.hasSuffix("/.local/share/utm-cli/application") else { return ServingProcess(application: false) }
            // A container's log is its standard output and its standard error. They are merged in the guest, in
            // the order they were written, so the last statement of the log is the server's latest.
            guard container.id.range(of: "^[0-9a-f]+\\z", options: .regularExpression) != nil,
                  case .exited(0, let log, _) = session.run("docker logs --since \"$(docker inspect -f '{{.State.StartedAt}}' \(container.id))\" \(container.id) 2>&1", timeout: 120) else { return ServingProcess(application: true) }
            return ServingProcess(application: true, log: log.split(separator: "\n").map(String.init))
        case .macos:
            // The listener, whether the application's launchd job is among its ancestors, and whether it was
            // started with the shim library inserted. The application's log is one process's log there.
            let command = "l=$(lsof -nP -iTCP:\(port) -sTCP:LISTEN -t 2>/dev/null | head -1); j=$(launchctl print gui/$(id -u)/org.utm.base.app 2>/dev/null | sed -n 's/^[[:space:]]*pid = //p' | head -1); "
                + "a=no; p=$l; for i in 1 2 3 4 5 6; do [ -n \"$p\" ] || break; [ \"$p\" = \"$j\" ] && a=yes; p=$(ps -o ppid= -p \"$p\" 2>/dev/null | tr -d ' '); done; "
                + "[ -n \"$l\" ] || a=none; s=no; ps eww -o command= -p \"$l\" 2>/dev/null | grep -q 'DYLD_INSERT_LIBRARIES=[^ ]*LumeMetalCapabilities' && s=yes; echo application=$a shim=$s"
            guard case .exited(0, let out, _) = session.run(command, timeout: 60) else { return ServingProcess() }
            let fields = out.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
            if fields.contains("application=yes") {
                let log = session.run("cat Library/Logs/utm-base-app.log", timeout: 120)
                var lines: [String]?
                if case .exited(0, let text, _) = log { lines = CopyManager.currentStart(text.split(separator: "\n").map(String.init)) }
                return ServingProcess(application: true, shim: fields.contains("shim=yes"), log: lines)
            }
            return fields.contains("application=no") || fields.contains("application=none") ? ServingProcess(application: false) : ServingProcess()
        }
    }
}
