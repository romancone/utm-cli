import Foundation

/// One interface an application offers to clients, as its `.env.example` declares it:
/// `UTM_VAR_<NAME>={PORT_VARIABLE}/path`, with an optional scheme in front, or `tcp://{PORT_VARIABLE}`.
/// The declaration is metadata: it is never a setting and never reaches the workload.
///
/// An HTTP or HTTPS interface may have one check beside it, `UTM_CHECK_<NAME>=/path`: a path under the
/// interface's address that answers 2xx only when the interface works. It is metadata too.
public struct InterfaceDeclaration: Codable, Equatable {
    public static let prefix = "UTM_VAR_"
    public static let checkPrefix = "UTM_CHECK_"
    public static let schemes = ["http", "https", "ws", "wss", "tcp"]
    public let name: String             // API for UTM_VAR_API
    public let scheme: String           // http when the declaration names none
    public let portVariable: String     // the setting that holds the guest port
    public let path: String             // "/v1", "/" or "" (always "" for tcp)
    public var check: String? = nil     // "/models" for UTM_CHECK_API=/models; nil when the recipe declares none

    public static func isMetadata(_ key: String) -> Bool { key.hasPrefix(prefix) || key.hasPrefix(checkPrefix) }

    /// Refuses a check that is not a path under the interface's own address. The request goes to the address the
    /// interface has and nowhere else: no scheme, no host, no port and no way out of the path.
    public static func validate(check path: String, key: String) throws {
        guard !path.isEmpty else { throw UTMError(.invalidInput, "\(key) is empty; a check is a path that starts with /, such as /models") }
        guard !path.contains("://") else { throw UTMError(.invalidInput, "\(key) is a whole address; a check is a path under the interface's own address and cannot name another") }
        guard path.hasPrefix("/"), !path.hasPrefix("//") else { throw UTMError(.invalidInput, "\(key) must be a path that starts with one /; it is added to the interface's own address") }
        guard !path.contains(where: { $0.isWhitespace || $0 == "\\" || $0 == "@" || $0 == "#" }), !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
            throw UTMError(.invalidInput, "\(key) holds a character a check path cannot have (a space, \\, @ or #)")
        }
        guard !path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0].split(separator: "/").contains("..") else {
            throw UTMError(.invalidInput, "\(key) leaves the interface's path with ..; a check is a path under the interface's address")
        }
    }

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
    ///
    /// `stored` reads the recipe an existing instance was made from. Such a recipe was accepted by the version that
    /// made the instance, which knew no checks and took a `UTM_CHECK_*` line as an ordinary default. A line there
    /// that is no valid check of a declared interface is therefore left out, not refused: the instance keeps
    /// starting, and its interface is asked at its own address. A recipe read for a new instance is held to the rule.
    public static func all(in defaults: EnvFile, stored: Bool = false) throws -> [InterfaceDeclaration] {
        var out: [InterfaceDeclaration] = []
        for e in defaults.entries where e.key.hasPrefix(prefix) {
            guard !out.contains(where: { $0.name == String(e.key.dropFirst(prefix.count)) }) else { throw UTMError(.invalidInput, "\(e.key) is declared twice") }
            out.append(try InterfaceDeclaration(key: e.key, value: e.value))
        }
        // The checks, wherever in the file they stand: each belongs to one declared HTTP or HTTPS interface.
        var seen: Set<String> = []
        for e in defaults.entries where e.key.hasPrefix(checkPrefix) {
            do {
                let name = String(e.key.dropFirst(checkPrefix.count))
                guard seen.insert(name).inserted else { throw UTMError(.invalidInput, "\(e.key) is declared twice") }
                guard let at = out.firstIndex(where: { $0.name == name }) else {
                    throw UTMError(.invalidInput, "\(e.key) is a check of the interface \(name), which the file does not declare with \(prefix)\(name)")
                }
                guard out[at].scheme == "http" || out[at].scheme == "https" else { throw UTMError(.invalidInput, "\(e.key): a check is an HTTP request; the interface \(name) is \(out[at].scheme)") }
                // The check is added to the interface's path as it is written. After a query or a fragment it would
                // be part of that and not a path: the request would never reach the check.
                guard !out[at].path.contains("?"), !out[at].path.contains("#") else {
                    throw UTMError(.invalidInput, "\(e.key): the address of the interface \(name) ends in a query or a fragment, and a check cannot be added to that; declare the interface with a plain path")
                }
                try validate(check: e.value, key: e.key)
                out[at].check = e.value
            } catch { if !stored { throw error } }
        }
        return out
    }
}

/// An interface with its guest port, known once the effective settings are.
public struct Interface: Codable, Equatable {
    public let name: String, scheme: String, path: String
    public let guestPort: Int
    public var check: String? = nil     // the recipe's check of this interface: a path under its address
    /// The address a client uses, built from the port that is actually forwarded on the client.
    public func address(clientPort: Int) -> String { "\(scheme)://127.0.0.1:\(clientPort)\(path)" }
}

public extension ApplicationRecipe {
    /// The interfaces the recipe declares, or none.
    func interfaceDeclarations(stored: Bool = false) throws -> [InterfaceDeclaration] { try defaultsFile.map { try InterfaceDeclaration.all(in: $0, stored: stored) } ?? [] }

    /// The declared interfaces with their guest ports under these overrides. A declaration whose port variable
    /// has no value, or a value that is not a port, is an error: an address is never guessed.
    func interfaces(overrides: [String: String], stored: Bool = false) throws -> [Interface] {
        let effective = try environment(overrides: overrides)
        return try interfaceDeclarations(stored: stored).map { d in
            guard let raw = effective.value(d.portVariable) else {
                throw UTMError(.invalidInput, "\(id): the interface \(d.name) refers to {\(d.portVariable)}, which .env.example does not set")
            }
            guard let port = Int(raw), (1...65535).contains(port), String(port) == raw else {
                // The value is not repeated.
                throw UTMError(.invalidInput, "\(id): the value of \(d.portVariable) is not a port (1 to 65535), so the interface \(d.name) has no address", code: 2)
            }
            return Interface(name: d.name, scheme: d.scheme, path: d.path, guestPort: port, check: d.check)
        }
    }
    /// The environment file the workload gets: the effective settings without the interface metadata, and
    /// without any assignment of a name in `withheld`. A name marked as secret is withheld whole: not even the
    /// recipe's default for it is handed to the guest, where the user sets it.
    func workloadEnvironment(overrides: [String: String], withheld: [String] = []) throws -> EnvFile {
        let lines = try environment(overrides: overrides).text.split(separator: "\n", omittingEmptySubsequences: false)
        return EnvFile(text: lines.filter { line in EnvFile.assignment(line).map { !InterfaceDeclaration.isMetadata($0.key) && !withheld.contains($0.key) } ?? true }.joined(separator: "\n"))
    }
    /// A setting that holds the port of an interface cannot be marked as secret: the port is shown in every
    /// address and is what the forward goes to.
    func refuseSecretPorts(_ secrets: [String]) throws {
        if let d = try interfaceDeclarations().first(where: { secrets.contains($0.portVariable) }) {
            throw UTMError(.invalidInput, "\(d.portVariable) holds the port of the interface \(d.name), which is shown in its address and forwarded: it cannot be marked as secret", code: 2)
        }
    }
}

/// The launch inputs of an application as the user gave them, put in order and checked before anything runs:
/// the recipe's defaults, then an environment file, then individual overrides. Only what differs from nothing
/// is kept: a key the user did not name keeps the recipe's default.
///
/// A secret is a name and a mark and nothing else. This program takes no value for it, keeps none and delivers
/// none: the user sets it inside the guest, with the application's own tools. A value given for a marked name is
/// refused here, before there is a plan.
public struct LaunchInputs: Equatable {
    public let settings: [String: String]       // the overrides in effect; never one of a marked name
    public let secrets: [String]                // the names the user marked as secret, sorted
    public let notes: [String]                  // what the user should know before anything is submitted

    /// What every caller is told about a marked name before anything is submitted.
    public static func secretNote(_ names: [String]) -> String {
        "secret \(names.joined(separator: ", ")): no value is taken, kept or delivered by this program, not even the recipe's default: the application's environment file in the VM has no line for \(names.count == 1 ? "it" : "them"). Set \(names.count == 1 ? "it" : "them") inside the VM over SSH with the application's own tools; the application guide says how. Whoever owns this Mac can read everything in the VM, and the VM or the application may keep a credential on its disk after you entered it"
    }
    /// Refuses a value for a marked name. The value is never repeated.
    public static func refuseSecretValues(settings: [String: String], secrets: [String], given how: String = "a value") throws {
        guard let k = secrets.sorted().first(where: { settings[$0] != nil }) else { return }
        throw UTMError(.invalidInput, "\(k) is marked as secret and \(how) was given for it. This program delivers no secret: nothing was planned and nothing was kept. Leave the value out and set \(k) inside the VM over SSH after it has started", code: 2)
    }

    /// Refuses a marker that is not the bare name of a variable, before it is put into a plan, a record or any
    /// output. What was given is never repeated: `NAME=value` is the likely mistake, and anything in a malformed
    /// marker may be the credential itself. Only a well-formed name in front of an `=` is named, and only the name.
    public static func refuseMalformedSecrets(_ secrets: [String]) throws {
        for (index, marker) in secrets.enumerated() {
            guard !EnvFile.validKey(marker) else {
                guard !InterfaceDeclaration.isMetadata(marker) else { throw UTMError(.invalidInput, "\(marker) is reserved: \(InterfaceDeclaration.prefix)* and \(InterfaceDeclaration.checkPrefix)* describe the recipe's interfaces and are no secrets", code: 2) }
                continue
            }
            let which = secrets.count == 1 ? "the secret marker" : "secret marker \(index + 1) of \(secrets.count)"
            if let eq = marker.firstIndex(of: "="), EnvFile.validKey(String(marker[..<eq])) {
                let name = String(marker[..<eq])
                throw UTMError(.invalidInput, "\(which) names \(name) and carries a value after it. A marker is a name alone: this program takes no secret, and the value is not repeated here. Nothing was planned and nothing was kept. Mark it with the name only (--secret \(name)) and set the value inside the VM over SSH. If that value is a real credential, it is now in your shell history", code: 2)
            }
            throw UTMError(.invalidInput, "\(which) is not the name of a variable (letters, digits and underscores, not starting with a digit). It is not repeated here, because it may hold a credential. Nothing was planned and nothing was kept", code: 2)
        }
    }

    /// - Parameters:
    ///   - file: the assignments of `--env-file`, in the file's order.
    ///   - overrides: the `--env KEY=VALUE` pairs, in the order given; a later one wins.
    ///   - secrets: the names marked as secret. None of them may be given a value.
    public static func prepare(application: ApplicationRecipe, file: [(key: String, value: String)] = [], overrides: [(key: String, value: String)] = [], secrets: [String] = []) throws -> LaunchInputs {
        try refuseMalformedSecrets(secrets)
        let marked = Array(Set(secrets)).sorted()
        // Refused before the value is put anywhere, and by where it came from.
        try refuseSecretValues(settings: Dictionary(file.map { ($0.key, "") }, uniquingKeysWith: { a, _ in a }), secrets: marked, given: "a value in the environment file")
        try refuseSecretValues(settings: Dictionary(overrides.map { ($0.key, "") }, uniquingKeysWith: { a, _ in a }), secrets: marked, given: "a value as an individual override")
        var settings: [String: String] = [:]
        for e in file + overrides {
            guard EnvFile.validKey(e.key) else { throw UTMError(.invalidInput, "\(e.key) is not a variable name", code: 2) }
            guard !InterfaceDeclaration.isMetadata(e.key) else {
                throw UTMError(.invalidInput, e.key.hasPrefix(InterfaceDeclaration.checkPrefix)
                    ? "\(e.key) is reserved: \(InterfaceDeclaration.checkPrefix)* is the recipe's own check of an interface and cannot be set or overridden"
                    : "\(e.key) is reserved: \(InterfaceDeclaration.prefix)* describes the recipe's interfaces and cannot be overridden. Change the port setting it refers to instead", code: 2)
            }
            settings[e.key] = e.value
        }
        try application.refuseSecretPorts(marked)
        _ = try application.environment(overrides: settings)
        _ = try application.interfaces(overrides: settings)
        return LaunchInputs(settings: settings, secrets: marked, notes: marked.isEmpty ? [] : [secretNote(marked)])
    }
}

public extension LaunchPlan {
    /// The overrides in effect. A plan holds no value for a marked name; one read from a record of an earlier
    /// version that did is left out here, so it is neither shown nor handed to a guest nor carried further.
    /// The same holds for a name that became metadata after the instance was made: an earlier version took
    /// `UTM_CHECK_*` as a variable of the user's own. It is no setting now and never becomes a check.
    var publicSettings: [String: String] { settings.filter { !(secrets ?? []).contains($0.key) && !InterfaceDeclaration.isMetadata($0.key) } }
    /// The same overrides as command arguments, in a stable order.
    var publicArguments: [String] { publicSettings.sorted { $0.key < $1.key }.flatMap { ["--env", "\($0.key)=\($0.value)"] } }
    /// The interfaces of the plan's own recipe, as an instance made from it has them. A plan is made only from a
    /// recipe that was read by the rule (`Planner.plan`, `LaunchInputs.prepare`); one kept with an earlier instance
    /// is read as that instance's.
    func interfaces() throws -> [Interface] { try application?.interfaces(overrides: publicSettings, stored: true) ?? [] }
}

/// Whether an application can run on a base, decided before anything is created, and what is known about the
/// exact combination. Evidence is the caller's: this code holds none and infers none. A name proves nothing:
/// a record counts only when the files of the application, the inputs of the base, the runtime and the GPU
/// path it names are the ones in hand.
public struct Compatibility: Equatable, Codable {
    public enum Verdict: String, Codable { case verified, untested, incompatible }
    /// One combination that was run, as its evidence records it.
    public struct Tested: Equatable, Codable {
        public let base: String                         // ubuntu-26.04-arm64-r1
        public let baseInputs: [String: String]         // what the tested base was made from, by the names of `BasePin.inputs`
        public let application: String                  // llama.cpp/b13499-r2
        public let applicationFiles: [String: String]   // SHA-256 of every file of the tested recipe, by name
        public let runtime: String                      // what ran the application in the guest
        public let backend: String                      // the GPU path it ran on, one of `GuestKind.testedBackends`
        public let evidence: String                     // where the result is
        public init(base: String, baseInputs: [String: String], application: String, applicationFiles: [String: String], runtime: String, backend: String, evidence: String) {
            self.base = base; self.baseInputs = baseInputs; self.application = application; self.applicationFiles = applicationFiles
            self.runtime = runtime; self.backend = backend; self.evidence = evidence
        }
        /// What in this record is not what is in hand, or nothing. An input the record names and the base in
        /// hand cannot show counts as different: what was not compared is not equal.
        public func differences(base: VerifiedBase, application: ApplicationRecipe) -> [String] {
            var out: [String] = []
            if application.id != self.application { out.append("the application is \(application.id)") }
            if Dictionary(uniqueKeysWithValues: application.files.map { ($0.name, $0.sha256) }) != applicationFiles { out.append("the files of \(application.id) are not the tested ones") }
            if base.pin.id != self.base { out.append("the base is \(base.pin.id)") }
            // The builder of a Linux base is in the record of its verification or build, not in its pin: the pin is
            // part of what identifies the instances made from the base, and stays as those were made with it.
            var mine = base.pin.inputs
            if mine["builder_commit"] == nil, let builder = base.builderCommit { mine["builder_commit"] = builder }
            // A record that leaves an input out has not shown that input to be the same: it is no exact match.
            for k in BasePin.requiredInputs(base.guest) where baseInputs[k] == nil { out.append("the record does not name the \(k) of the base it was run on") }
            // A published archive is one build of its inputs, and another build of them is another archive. A run
            // counts for it only when the record names that build: its archive and its builder.
            if base.origin == .downloadedArchive {
                for k in ["archive_sha256", "builder_commit"] where baseInputs[k] == nil { out.append("the record does not name the \(k) of the published build") }
            }
            for (k, v) in baseInputs.sorted(by: { $0.key < $1.key }) where mine[k] != v { out.append(mine[k] == nil ? "the base in hand does not show its \(k)" : "the \(k) of the base differs") }
            if base.guest.runtime != runtime { out.append("the runtime is \(base.guest.runtime)") }
            if !base.guest.testedBackends.contains(backend) { out.append("a \(base.guest.rawValue) guest has no GPU path \(backend)") }
            return out
        }
    }
    public let verdict: Verdict
    public let reason: String
    public let remedy: String?
    public let tested: [Tested]             // the records that name this application, for the user to compare

    public static func evaluate(base: VerifiedBase, application: ApplicationRecipe, hostArchitecture: String = Host.architecture, tested: [Tested] = []) -> Compatibility {
        let pin = base.pin, mine = tested.filter { $0.application == application.id }
        func no(_ reason: String, _ remedy: String) -> Compatibility { Compatibility(verdict: .incompatible, reason: reason, remedy: remedy, tested: mine) }
        guard application.os == base.guest.platform else {
            return no("\(application.id) is an application for \(application.os.rawValue); the base \(pin.id) is \(base.guest.rawValue)", "choose a \(application.os.rawValue) base, or the \(base.guest.rawValue) recipe of the application")
        }
        guard pin.arch == "arm64", hostArchitecture == "arm64" else {
            return no("\(pin.id) is an \(pin.arch) guest and this Mac is \(hostArchitecture); the recipes are for arm64 guests on Apple Silicon", "use an Apple Silicon Mac and an arm64 base")
        }
        guard application.files.contains(where: { $0.name == base.guest.applicationFile }) else {
            return no("\(application.id) has no \(base.guest.applicationFile), which is what a \(base.guest.rawValue) guest runs", "choose a recipe made for \(base.guest.runtime)")
        }
        if let hit = mine.first(where: { $0.differences(base: base, application: application).isEmpty }) {
            return Compatibility(verdict: .verified, reason: "these exact files of \(application.id) were tested on a \(pin.id) made from the same inputs, with \(hit.runtime) on \(hit.backend): \(hit.evidence)", remedy: nil, tested: mine)
        }
        // A record of the same name that does not match says why: the name alone is no evidence.
        let near = mine.first(where: { $0.base == pin.id }) ?? mine.first
        let why = near.map { "; a test of \($0.application) on \($0.base) is recorded, but \($0.differences(base: base, application: application).joined(separator: ", "))" } ?? ""
        return Compatibility(verdict: .untested, reason: "no test of exactly this \(application.id) on exactly this \(pin.id) is known\(why). It may work, and nothing says that it does", remedy: nil, tested: mine)
    }
}

public extension BasePin {
    /// The inputs that together say what a base of that guest was made from. A test record must name them all.
    static func requiredInputs(_ guest: GuestKind) -> [String] {
        guest.isLinux ? ["source_\(guest.sourceDigest)", "cloud_init_sha256"] : ["restore_build", "restore_sha256", "build_config_sha256"]
    }
    /// What this base was made from, as far as its pin says, by name. These are the values a test record is
    /// compared with.
    var inputs: [String: String] {
        var out: [String: String] = [:]
        out["archive_sha256"] = archiveSHA256; out["source_sha256"] = sourceSHA256; out["source_sha512"] = sourceSHA512; out["cloud_init_sha256"] = cloudInitSHA256
        out["restore_build"] = restoreBuild; out["restore_sha256"] = restoreSHA256; out["builder_commit"] = builderCommit; out["build_config_sha256"] = buildConfigSHA256
        return out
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

/// An interface as a client reaches it right now. Reaching it and seeing it work are two things: a server
/// answers a wrong route too, and a port accepts a connection whatever is behind it.
public struct Connection: Codable, Equatable {
    public enum State: String, Codable {
        case unreachable    // no forward, nothing listening, or no response
        case failing        // it responded and the response is a failure: a server error, or the recipe's check did not pass
        case reachable      // it was reached; nothing shows that it works
        case verified       // a request that succeeds only on a working interface succeeded
    }
    public let name: String
    public let address: String?         // nil while no forward is open for its port
    public let guestPort: Int
    public let clientPort: Int?
    public let listening: Bool          // something in the guest accepts connections on the guest port
    public let state: State
    public let detail: String
    /// Verified, and nothing less.
    public var ready: Bool { state == .verified }
    /// Reached without a failure: verified, or reachable with nothing to verify it by.
    public var reached: Bool { state == .verified || state == .reachable }
}

/// What one request to an interface showed. This program knows no application: it asks the declared address, or
/// the path under it that the recipe declares as its check, and reads only the status.
public enum InterfaceProbe {
    /// The address a check asks: the interface's address and the path, joined by one separator. The address a
    /// client is given stays the interface's own.
    public static func checked(_ address: String, _ check: String?) -> String {
        guard let check else { return address }
        return (address.hasSuffix("/") ? String(address.dropLast()) : address) + check
    }
    /// The state an HTTP status stands for. `check` is the recipe's path, when the request went to it.
    public static func http(status: Int, path: String, check: String?) -> (state: Connection.State, detail: String) {
        let at = check.map { "the recipe's check \(path)\($0)" } ?? "\(path.isEmpty ? "/" : path)"
        switch status {
        case 200..<300: return (.verified, "answers (HTTP \(status) at \(at))")
        case 0: return (.unreachable, "listens, but gave no response within 8 s")
        case 500...: return (.failing, "responded with a failure (HTTP \(status) at \(at)); it may still be loading")
        default:
            if check != nil { return (.failing, "the check did not pass (HTTP \(status) at \(at))") }
            return (.reachable, "not verified: HTTP \(status) at \(at) is no working answer, and this program cannot tell a wrong route from an address that takes no plain request. Make the guide's first request")
        }
    }
    /// The state the answer to a WebSocket handshake stands for: only the switch of protocols is a working answer.
    public static func webSocket(status: Int) -> (state: Connection.State, detail: String) {
        switch status {
        case 101: return (.verified, "accepts a WebSocket (HTTP 101)")
        case 0: return (.unreachable, "listens, but gave no response within 8 s")
        case 500...: return (.failing, "responded with a failure (HTTP \(status))")
        default: return (.reachable, "not verified: it answered a WebSocket handshake with plain HTTP \(status)")
        }
    }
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
