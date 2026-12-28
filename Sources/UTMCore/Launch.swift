import Foundation

/// One interface an application offers to clients, as its `.env.example` declares it:
/// `UTM_VAR_<NAME>={PORT_VARIABLE}/path`, with an optional scheme in front, or `tcp://{PORT_VARIABLE}`.
/// The declaration is metadata: it is never a setting and never reaches the workload.
public struct InterfaceDeclaration: Codable, Equatable {
    public static let prefix = "UTM_VAR_"
    public static let schemes = ["http", "https", "ws", "wss", "tcp"]
    public let name: String             // API for UTM_VAR_API
    public let scheme: String           // http when the declaration names none
    public let portVariable: String     // the setting that holds the guest port
    public let path: String             // "/v1", "/" or "" (always "" for tcp)

    public static func isMetadata(_ key: String) -> Bool { key.hasPrefix(prefix) }

    /// Reads one declaration. Anything that is not exactly the documented form is refused with what was found.
    public init(key: String, value: String) throws {
        guard key.hasPrefix(InterfaceDeclaration.prefix), key.count > InterfaceDeclaration.prefix.count else {
            throw UTMError(.invalidInput, "\(key) is not an interface declaration: its name starts with \(InterfaceDeclaration.prefix)")
        }
        name = String(key.dropFirst(InterfaceDeclaration.prefix.count))
        var rest = value, scheme = "http"
        if let r = rest.range(of: "://") {
            scheme = String(rest[..<r.lowerBound])
            guard InterfaceDeclaration.schemes.contains(scheme) else {
                throw UTMError(.invalidInput, "\(key): the scheme \(scheme) is not supported; use \(InterfaceDeclaration.schemes.joined(separator: ", "))")
            }
            rest = String(rest[r.upperBound...])
        }
        guard rest.hasPrefix("{"), let close = rest.firstIndex(of: "}") else {
            throw UTMError(.invalidInput, "\(key)=\(value) names no port variable; write {PORT_VARIABLE}/path")
        }
        let variable = String(rest[rest.index(after: rest.startIndex)..<close])
        guard EnvFile.validKey(variable), !InterfaceDeclaration.isMetadata(variable) else { throw UTMError(.invalidInput, "\(key): {\(variable)} is not the name of a setting") }
        let path = String(rest[rest.index(after: close)...])
        guard path.isEmpty || path.hasPrefix("/"), !path.contains(where: { $0.isWhitespace }) else { throw UTMError(.invalidInput, "\(key): what follows the port must be a path that starts with /") }
        guard scheme != "tcp" || path.isEmpty else { throw UTMError(.invalidInput, "\(key): a tcp interface has no path; write tcp://{\(variable)}") }
        self.scheme = scheme; self.portVariable = variable; self.path = path
    }

    /// The declarations of an environment file, in its order. Comments are never read.
    public static func all(in defaults: EnvFile) throws -> [InterfaceDeclaration] {
        var out: [InterfaceDeclaration] = []
        for e in defaults.entries where isMetadata(e.key) {
            guard !out.contains(where: { $0.name == String(e.key.dropFirst(prefix.count)) }) else { throw UTMError(.invalidInput, "\(e.key) is declared twice") }
            out.append(try InterfaceDeclaration(key: e.key, value: e.value))
        }
        return out
    }
}

/// An interface with its guest port, known once the effective settings are.
public struct Interface: Codable, Equatable {
    public let name: String, scheme: String, path: String
    public let guestPort: Int
    /// The address a client uses, built from the port that is actually forwarded on the client.
    public func address(clientPort: Int) -> String { "\(scheme)://127.0.0.1:\(clientPort)\(path)" }
}

public extension ApplicationRecipe {
    /// The interfaces the recipe declares, or none.
    func interfaceDeclarations() throws -> [InterfaceDeclaration] { try defaultsFile.map(InterfaceDeclaration.all(in:)) ?? [] }

    /// The declared interfaces with their guest ports under these overrides. A declaration whose port variable
    /// has no value, or a value that is not a port, is an error: an address is never guessed.
    func interfaces(overrides: [String: String]) throws -> [Interface] {
        let effective = try environment(overrides: overrides)
        return try interfaceDeclarations().map { d in
            guard let raw = effective.value(d.portVariable) else {
                throw UTMError(.invalidInput, "\(id): the interface \(d.name) refers to {\(d.portVariable)}, which .env.example does not set")
            }
            guard let port = Int(raw), (1...65535).contains(port), String(port) == raw else {
                // The value is not repeated: the user may have marked this setting as secret.
                throw UTMError(.invalidInput, "\(id): the value of \(d.portVariable) is not a port (1 to 65535), so the interface \(d.name) has no address", code: 2)
            }
            return Interface(name: d.name, scheme: d.scheme, path: d.path, guestPort: port)
        }
    }
    /// The environment file the workload gets: the effective settings without the interface metadata.
    func workloadEnvironment(overrides: [String: String]) throws -> EnvFile {
        let lines = try environment(overrides: overrides).text.split(separator: "\n", omittingEmptySubsequences: false)
        return EnvFile(text: lines.filter { line in EnvFile.assignment(line).map { !InterfaceDeclaration.isMetadata($0.key) } ?? true }.joined(separator: "\n"))
    }
}

/// The launch inputs of an application as the user gave them, put in order and checked before anything runs:
/// the recipe's defaults, then an environment file, then individual overrides. Only what differs from nothing
/// is kept: a key the user did not name keeps the recipe's default.
public struct LaunchInputs: Equatable {
    public let settings: [String: String]       // the overrides in effect, secrets included
    public let secrets: [String]                // the keys the user marked as secret, sorted
    public let notes: [String]                  // what the user should know before anything is submitted

    /// - Parameters:
    ///   - file: the assignments of `--env-file`, in the file's order.
    ///   - overrides: the `--env KEY=VALUE` pairs, in the order given; a later one wins.
    ///   - secrets: the keys marked as secret. Each must be one of the keys given.
    public static func prepare(application: ApplicationRecipe, file: [(key: String, value: String)] = [], overrides: [(key: String, value: String)] = [], secrets: [String] = []) throws -> LaunchInputs {
        var settings: [String: String] = [:]
        for e in file + overrides {
            guard EnvFile.validKey(e.key) else { throw UTMError(.invalidInput, "\(e.key) is not a variable name", code: 2) }
            guard !InterfaceDeclaration.isMetadata(e.key) else {
                throw UTMError(.invalidInput, "\(e.key) is reserved: \(InterfaceDeclaration.prefix)* describes the recipe's interfaces and cannot be overridden. Change the port setting it refers to instead", code: 2)
            }
            settings[e.key] = e.value
        }
        _ = try application.environment(overrides: settings)
        _ = try application.interfaces(overrides: settings)
        for k in secrets where settings[k] == nil { throw UTMError(.invalidInput, "\(k) is marked as secret but no value was given for it; give it with --env or --env-file", code: 2) }
        var notes: [String] = []
        let marked = Array(Set(secrets)).sorted()
        if !marked.isEmpty {
            notes.append("secret \(marked.joined(separator: ", ")): the value is not shown, but it is kept in plain text in the instance's folder on this Mac and in the application's environment file in the guest, readable by this account, by the guest user and by anyone with the instance's disk. No other delivery is supported")
        }
        return LaunchInputs(settings: settings, secrets: marked, notes: notes)
    }
}

public extension LaunchPlan {
    /// The overrides that may be shown: every one except those marked as secret.
    var publicSettings: [String: String] { settings.filter { !(secrets ?? []).contains($0.key) } }
    /// The same overrides as command arguments, in a stable order.
    var publicArguments: [String] { publicSettings.sorted { $0.key < $1.key }.flatMap { ["--env", "\($0.key)=\($0.value)"] } }
    func interfaces() throws -> [Interface] { try application?.interfaces(overrides: settings) ?? [] }
}

/// Whether an application can run on a base, decided before anything is created, and what is known about the
/// exact pair. Evidence is the caller's: this code holds none and infers none.
public struct Compatibility: Equatable, Codable {
    public enum Verdict: String, Codable { case verified, untested, incompatible }
    /// One pair that was tested, as its evidence names it.
    public struct Tested: Equatable, Codable {
        public let base: String, application: String, evidence: String
        public init(base: String, application: String, evidence: String) { self.base = base; self.application = application; self.evidence = evidence }
    }
    public let verdict: Verdict
    public let reason: String
    public let remedy: String?
    public let tested: [Tested]             // the tested pairs of this application, for the user to choose from

    public static func evaluate(base: VerifiedBase, application: ApplicationRecipe, hostArchitecture: String = Host.architecture, tested: [Tested] = []) -> Compatibility {
        let pin = base.pin, mine = tested.filter { $0.application == application.id }
        func no(_ reason: String, _ remedy: String) -> Compatibility { Compatibility(verdict: .incompatible, reason: reason, remedy: remedy, tested: mine) }
        guard application.os == base.guest else {
            return no("\(application.id) is an application for \(application.os.rawValue); the base \(pin.id) is \(base.guest.rawValue)", "choose a \(application.os.rawValue) base, or the \(base.guest.rawValue) recipe of the application")
        }
        guard pin.arch == "arm64", hostArchitecture == "arm64" else {
            return no("\(pin.id) is an \(pin.arch) guest and this Mac is \(hostArchitecture); the recipes are for arm64 guests on Apple Silicon", "use an Apple Silicon Mac and an arm64 base")
        }
        guard application.files.contains(where: { $0.name == base.guest.applicationFile }) else {
            return no("\(application.id) has no \(base.guest.applicationFile), which is what a \(base.guest.rawValue) guest runs", "choose a recipe made for \(base.guest.runtime)")
        }
        if let hit = mine.first(where: { $0.base == pin.id }) {
            return Compatibility(verdict: .verified, reason: "\(application.id) on \(pin.id) was tested: \(hit.evidence)", remedy: nil, tested: mine)
        }
        return Compatibility(verdict: .untested, reason: "no test of \(application.id) on \(pin.id) is known to this program; it may work, and nothing says that it does", remedy: nil, tested: mine)
    }
}

public enum Host {
    public static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }
}

/// One forward of a loopback port on this Mac to a port on the guest's loopback, held by an ssh process this
/// program started and records.
public struct PortForward: Codable, Equatable {
    public let guestPort: Int
    public let clientPort: Int
    public let process: OwnedProcess
}

/// An interface as a client reaches it right now.
public struct Connection: Codable, Equatable {
    public let name: String
    public let address: String?         // nil while no forward is open for its port
    public let guestPort: Int
    public let clientPort: Int?
    public let listening: Bool          // something in the guest accepts connections on the guest port
    public let answers: Bool            // the address answered from this Mac (HTTP: any response; others: a connection)
    public let detail: String
    public var ready: Bool { listening && answers }
}

public enum Forwarding {
    /// Which client port each distinct guest port gets. A port the user fixed must be free, or the answer is an
    /// error that says what holds it and what to do. Without a fixed port the guest's own number is preferred
    /// and another free one is taken when it is in use.
    /// `preferred` names the client port a guest port had before, which is tried before the guest's own number.
    public static func assign(guestPorts: [Int], fixed: [Int: Int], preferred: [Int: Int] = [:], isFree: (Int) -> Bool, anyFree: (Set<Int>) -> Int?) throws -> [Int: Int] {
        var out: [Int: Int] = [:]
        for g in fixed.keys.sorted() where !guestPorts.contains(g) {
            throw UTMError(.invalidInput, "the guest port \(g) belongs to no interface of this application; its interfaces use \(guestPorts.map(String.init).joined(separator: ", "))", code: 2)
        }
        // The ports the user fixed are taken first, so no automatic choice can stand in their way.
        for g in guestPorts where out[g] == nil {
            guard let want = fixed[g] else { continue }
            guard (1024...65535).contains(want) else { throw UTMError(.invalidInput, "\(want) is not a port this account can listen on (1024 to 65535)", code: 2) }
            guard !out.values.contains(want) else { throw UTMError(.invalidInput, "the client port \(want) was given for two guest ports", code: 2) }
            guard isFree(want) else {
                throw UTMError(.state, "the client port \(want) on this Mac is in use, so the guest port \(g) cannot be forwarded to it. Free it (lsof -nP -iTCP:\(want) -sTCP:LISTEN shows what holds it) or give another with --port \(g)=<port>")
            }
            out[g] = want
        }
        for g in guestPorts where out[g] == nil {
            if let before = preferred[g], before >= 1024, !out.values.contains(before), isFree(before) { out[g] = before }
            else if g >= 1024, !out.values.contains(g), isFree(g) { out[g] = g }
            else {
                guard let other = anyFree(Set(out.values)), !out.values.contains(other) else { throw UTMError(.state, "no free port on this Mac for the guest port \(g)") }
                out[g] = other
            }
        }
        return out
    }
}
