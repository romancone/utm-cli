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
    /// Why the serving process could not be found out, where a reason is known.
    public var servingUnknown: String?
    public init(guest: GuestKind, servedByApplication: Bool?, shimLoaded: Bool? = nil, log: [String], gpuMean: Double?, servingUnknown: String? = nil) {
        self.guest = guest; self.servedByApplication = servedByApplication; self.shimLoaded = shimLoaded; self.log = log; self.gpuMean = gpuMean
        self.servingUnknown = servingUnknown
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
        guard let served = e.servedByApplication else { return unverified(e.servingUnknown ?? "it could not be found out which process serves the measured address") }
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
        case .ubuntu, .debian:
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
    var unknown: String?        // why it could not be found out, where a reason is known
    var identity: String?       // which process it is and when it started: the same text for the same run of it
}

extension CopyManager {
    /// A TCP endpoint inside the guest: which loopback address a request is sent to, and the port.
    struct GuestEndpoint: Equatable {
        enum Loopback: Equatable { case v4, v6, either }     // 127.0.0.1, ::1, or a name that can mean both
        let address: Loopback
        let port: Int
    }
    /// Whether an address is one inside the guest itself, and which endpoint it is. Only such an address can be
    /// tied to a process of the guest; a workload behind any other host is not the guest's to describe.
    static func guestLocal(_ url: String) -> GuestEndpoint? {
        guard let c = URLComponents(string: url), let scheme = c.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = c.host?.lowercased() else { return nil }
        let address: GuestEndpoint.Loopback
        switch host {
        case "127.0.0.1": address = .v4
        case "::1", "[::1]": address = .v6
        case "localhost": address = .either
        default: return nil
        }
        return GuestEndpoint(address: address, port: c.port ?? (scheme == "https" ? 443 : 80))
    }

    /// Which container answers on an endpoint.
    enum Publisher: Equatable {
        case none                                   // no container publishes it
        case one(id: String, project: String)
        case ambiguous([String])                    // more than one container could: their identifiers
    }
    /// The container that answers a TCP request to an endpoint of the guest, from lines
    /// "<id>|<ports>|<project folder>" as `docker ps` prints them. A binding reads
    /// "127.0.0.1:8080->8000/tcp": an address and a port, or a range of ports, on the guest's side, then the
    /// container's side and the protocol. A binding counts when it is TCP, its guest-side port is the endpoint's
    /// and its address is one the endpoint's address reaches: the same loopback address, or every address of
    /// that family. The port inside the container, a UDP binding and a binding to another address never count.
    /// More than one container that counts is no answer.
    static func publisher(of endpoint: GuestEndpoint, in listing: String) -> Publisher {
        func reaches(_ bound: String) -> Bool {
            let a = bound.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            // Exactly the address asked, or every address of its family. Another loopback address, such as
            // 127.0.0.2, is another endpoint.
            let v4 = a == "0.0.0.0" || a == "127.0.0.1", v6 = a == "::" || a == "::1"
            switch endpoint.address {
            case .v4: return v4
            case .v6: return v6
            case .either: return v4 || v6
            }
        }
        var found: [(id: String, project: String)] = []
        for line in listing.split(separator: "\n") {
            let f = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 3 else { continue }
            let counts = f[1].split(separator: ",").contains { raw in
                let binding = raw.trimmingCharacters(in: .whitespaces)
                guard binding.hasSuffix("/tcp"), let arrow = binding.range(of: "->") else { return false }
                let guestSide = String(binding[..<arrow.lowerBound])
                guard let colon = guestSide.lastIndex(of: ":") else { return false }
                let ports = guestSide[guestSide.index(after: colon)...].split(separator: "-").compactMap { Int($0) }
                guard let low = ports.first, let high = ports.last, ports.count <= 2, (low...max(low, high)).contains(endpoint.port) else { return false }
                return reaches(String(guestSide[..<colon]))
            }
            if counts, !found.contains(where: { $0.id == f[0] }) { found.append((f[0], f[2])) }
        }
        switch found.count {
        case 0: return .none
        case 1: return .one(id: found[0].id, project: found[0].project)
        default: return .ambiguous(found.map(\.id))
        }
    }

    /// Which process answers on an endpoint.
    enum Listener: Equatable {
        case none                       // no process the guest's owner can see listens there
        case one(Int)
        case ambiguous([Int])           // more than one process could: their identifiers
        case undecided([Int])           // only an IPv6 socket on every address is there for an IPv4 request
    }
    /// The process that answers a TCP request to an endpoint of a macOS guest, from the field output of
    /// `lsof -nP -iTCP:<port> -sTCP:LISTEN -F pnt`: a line "p<pid>" for each process, then for each of its
    /// listening sockets "t<IPv4 or IPv6>" and "n<address>:<port>". A socket counts when its port is the
    /// endpoint's and its address is one the endpoint's address reaches: the same loopback address, or every
    /// address of that family ("*"). A socket on another address, another loopback address included, and a
    /// socket of the other family never count. One case cannot be decided from this listing: an IPv6 socket
    /// on every address answers IPv4 requests too unless its process switched that off, which is not shown.
    /// If nothing else fits an IPv4 request and such a socket is there, the answer is `undecided`, not `none`.
    /// More than one process that counts is no answer, also when several processes share one socket.
    static func listener(of endpoint: GuestEndpoint, in listing: String) -> Listener {
        var pid: Int?, family = "", found: [Int] = [], everyV6: [Int] = []
        for line in listing.split(separator: "\n") {
            let value = String(line.dropFirst())
            switch line.first {
            case "p": pid = Int(value); family = ""
            case "t": family = value
            case "n":
                guard let pid, let colon = value.lastIndex(of: ":"), Int(value[value.index(after: colon)...]) == endpoint.port else { continue }
                let address = String(value[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                let v4 = family == "IPv4" && (address == "127.0.0.1" || address == "*")
                let v6 = family == "IPv6" && (address == "::1" || address == "*")
                let counts: Bool
                switch endpoint.address {
                case .v4: counts = v4
                case .v6: counts = v6
                case .either: counts = v4 || v6
                }
                if counts, !found.contains(pid) { found.append(pid) }
                if family == "IPv6", address == "*", !everyV6.contains(pid) { everyV6.append(pid) }
            default: continue
            }
        }
        switch found.count {
        case 0: return endpoint.address == .v4 && !everyV6.isEmpty ? .undecided(everyV6) : .none
        case 1: return .one(found[0])
        default: return .ambiguous(found)
        }
    }

    /// A serving process whose start time could not be read: it is not identified, and no log is used for it.
    static func unidentified(_ what: String) -> ServingProcess {
        ServingProcess(unknown: "the start time of \(what) could not be read, so this run of it cannot be identified and its log cannot be tied to the measured requests")
    }

    /// The part of a macOS guest's application log that the current start wrote. The log is one file across
    /// every start, and the base starts an application with `mise run start`, which announces each run with a
    /// line "[start] $ …": what follows the last such line is the current start. A log without that line does
    /// not show where the current start begins, so nothing of it is used. An application that the base starts
    /// through a start command instead writes no such line at all; the lookup does not read the log for it.
    static func currentStart(_ log: [String]) -> [String]? {
        guard let at = log.lastIndex(where: { $0.hasPrefix("[start] $ ") }) else { return nil }
        return Array(log[(at + 1)...])
    }

    /// Asks the guest which process serves a port, whether that is the instance's application, and for what that
    /// one process wrote since it started; in macOS also whether it was started with the capability shim.
    /// Nothing is started or changed.
    /// With `readLog` false only the process and its identity are looked up, which is what a comparison before
    /// and after a measurement needs.
    func servingProcess(_ r: CopyRecord, session: GuestSSH, endpoint: GuestEndpoint, readLog: Bool = true) -> ServingProcess {
        let port = endpoint.port
        switch r.kind {
        case .ubuntu, .debian:
            // The one container that publishes the port: the Compose project folder it belongs to, and its own
            // log since its current start. Another service of the same project says nothing about this one.
            // Every container with its published ports: the one whose TCP binding has this port and a reachable
            // address on the guest's side is looked for here. (Docker's own `publish=` filter also matches the
            // port inside a container and any protocol.)
            let found = session.run("docker ps --format '{{.ID}}|{{.Ports}}|{{.Label \"com.docker.compose.project.working_dir\"}}'", timeout: 60)
            guard case .exited(0, let out, _) = found else { return ServingProcess() }
            let container: (id: String, project: String)
            switch CopyManager.publisher(of: endpoint, in: out) {
            case .none: return ServingProcess(application: false)
            case .ambiguous(let ids):
                // Two containers could answer there: which one did is not known, so neither's log is used.
                return ServingProcess(unknown: "more than one container publishes TCP port \(port) on an address the measured one reaches (\(ids.joined(separator: ", "))), so the serving one cannot be told")
            case .one(let id, let project): container = (id, project)
            }
            guard container.project.hasSuffix("/.local/share/utm-cli/application") else { return ServingProcess(application: false) }
            // When this run of the container started: with its identifier, that names one run of one process.
            guard container.id.range(of: "^[0-9a-f]+\\z", options: .regularExpression) != nil,
                  case .exited(0, let since, _) = session.run("docker inspect -f '{{.State.StartedAt}}' \(container.id)", timeout: 60) else { return CopyManager.unidentified("container \(container.id)") }
            let started = since.trimmingCharacters(in: .whitespacesAndNewlines)
            guard started.range(of: "^[0-9][0-9T:.Z+-]+\\z", options: .regularExpression) != nil else { return CopyManager.unidentified("container \(container.id)") }
            let identity = "container \(container.id) started \(started)"
            guard readLog else { return ServingProcess(application: true, identity: identity) }
            // A container's log is its standard output and its standard error. They are merged in the guest, in
            // the order they were written, so the last statement of the log is the server's latest.
            guard case .exited(0, let log, _) = session.run("docker logs --since \(started) \(container.id) 2>&1", timeout: 120) else { return ServingProcess(application: true, log: nil, identity: identity) }
            return ServingProcess(application: true, log: log.split(separator: "\n").map(String.init), identity: identity)
        case .macos:
            // Every TCP listener on the port, with the address each listens on. lsof ends with status 1 and
            // says nothing when there is none; anything else that is not a clean answer is a failed question,
            // not an absent listener.
            let listing: String
            switch session.run("lsof -nP -iTCP:\(port) -sTCP:LISTEN -F pnt", timeout: 60) {
            case .exited(0, let out, _): listing = out
            case .exited(1, let out, let err) where out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty: listing = ""
            default: return ServingProcess()
            }
            let pid: Int
            switch CopyManager.listener(of: endpoint, in: listing) {
            case .none: return ServingProcess(application: false)
            case .undecided(let pids):
                return ServingProcess(unknown: "only an IPv6 socket on every address listens on TCP port \(port) (process \(pids.map(String.init).joined(separator: ", "))); whether it also answers IPv4 requests cannot be seen from outside the process")
            case .ambiguous(let pids):
                // Two processes could answer there: which one did is not known, so no log is used.
                return ServingProcess(unknown: "more than one process listens on TCP port \(port) on an address the measured one reaches (process \(pids.map(String.init).joined(separator: ", "))), so the serving one cannot be told")
            case .one(let found): pid = found
            }
            // That one process: whether the application's launchd job is among its ancestors, and whether it was
            // started with the shim library inserted. The application's log is one process's log there.
            let command = "l=\(pid); j=$(launchctl print gui/$(id -u)/org.utm.base.app 2>/dev/null | sed -n 's/^[[:space:]]*pid = //p' | head -1); "
                + "a=no; p=$l; for i in 1 2 3 4 5 6; do [ -n \"$p\" ] || break; [ \"$p\" = \"$j\" ] && a=yes; p=$(ps -o ppid= -p \"$p\" 2>/dev/null | tr -d ' '); done; "
                + "s=no; ps eww -o command= -p \"$l\" 2>/dev/null | grep -q 'DYLD_INSERT_LIBRARIES=[^ ]*LumeMetalCapabilities' && s=yes; "
                + "c=unknown; d=\"$HOME/.local/share/utm-base/current\"; if [ -d \"$d\" ] && [ -r \"$d\" ] && [ -x \"$d\" ]; then if [ -e \"$d/start-command\" ]; then c=yes; else c=no; fi; fi; "
                + "echo application=$a shim=$s startcommand=$c started=$(ps -o lstart= -p \"$l\" 2>/dev/null | tr -s ' ' '_')"
            guard case .exited(0, let out, _) = session.run(command, timeout: 60) else { return ServingProcess() }
            let fields = out.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
            let started = fields.first { $0.hasPrefix("started=") }.map { String($0.dropFirst("started=".count)) } ?? ""
            let identity = started.isEmpty ? nil : "process \(pid) started \(started)"
            if fields.contains("application=yes") {
                // Without its start time this run of the process cannot be told from another one under the
                // same identifier, so nothing is read for it.
                guard identity != nil else { return CopyManager.unidentified("process \(pid)") }
                guard readLog else { return ServingProcess(application: true, shim: fields.contains("shim=yes"), identity: identity) }
                // A selection with a start command is started without `mise run start`, so its start writes no
                // line of its own into the log: the lines after the last such line would be an earlier start's.
                guard fields.contains("startcommand=no") else {
                    // Only a selection that was seen to have no start command is read: its folder is there and
                    // can be listed and searched. One that has it, and one that could not be looked at, are both
                    // left unread.
                    let why = fields.contains("startcommand=yes")
                        ? "the application is started through a start command, which writes no start line into its log, so what the current start wrote cannot be told from an earlier start's"
                        : "the application's current selection could not be looked at, so it is not known whether its start writes a start line into its log"
                    return ServingProcess(unknown: why, identity: identity)
                }
                let log = session.run("cat Library/Logs/utm-base-app.log", timeout: 120)
                var lines: [String]?
                if case .exited(0, let text, _) = log { lines = CopyManager.currentStart(text.split(separator: "\n").map(String.init)) }
                return ServingProcess(application: true, shim: fields.contains("shim=yes"), log: lines, identity: identity)
            }
            return fields.contains("application=no") ? ServingProcess(application: false, identity: identity) : ServingProcess()
        }
    }
}
