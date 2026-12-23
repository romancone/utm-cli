import Foundation

/// The local data root: cache/, work/, instances/, staging/ and images/. UTM_DATA overrides ~/utm-data.
public struct DataRoot {
    public let root: URL
    public init(_ root: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let root { self.root = root }
        else if let e = environment["UTM_DATA"], !e.isEmpty { self.root = URL(fileURLWithPath: e) }
        else { self.root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("utm-data") }
    }
    public var cache: URL { root.appendingPathComponent("cache") }
    public var work: URL { root.appendingPathComponent("work") }
    public var instances: URL { root.appendingPathComponent("instances") }
    public var staging: URL { root.appendingPathComponent("staging") }
}

public enum Names {
    /// A host name: 1 to 63 lower-case letters, digits or hyphens, not starting or ending with a hyphen.
    public static func valid(_ s: String) -> Bool {
        s.range(of: "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", options: .regularExpression) != nil
    }
    public static func revision(_ s: String) -> Bool { s.range(of: "^r[0-9]+$", options: .regularExpression) != nil }
    public static func sha256(_ s: String) -> Bool { s.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil }
    public static func commit(_ s: String) -> Bool { s.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil }
    /// A path that stays inside its folder: plain components, no ".", no "..", not absolute.
    public static func relativePath(_ s: String) -> Bool {
        s.range(of: "^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$", options: .regularExpression) != nil
            && !s.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }
}

public enum PathSafety {
    /// The absolute path with the symlinks of its existing part resolved; the part that does not exist yet is appended.
    public static func resolved(_ path: String, relativeTo cwd: String = FileManager.default.currentDirectoryPath) -> URL {
        var url = URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: cwd, isDirectory: true)).standardizedFileURL
        var rest: [String] = []
        while !Files.isDirectory(url) && url.path != "/" { rest.insert(url.lastPathComponent, at: 0); url.deleteLastPathComponent() }
        var out = url.resolvingSymlinksInPath()
        for c in rest { out.appendPathComponent(c) }
        return out
    }
    public static func isInside(_ inner: URL, _ outer: URL) -> Bool {
        let i = inner.path.hasSuffix("/") ? inner.path : inner.path + "/", o = outer.path.hasSuffix("/") ? outer.path : outer.path + "/"
        return i.hasPrefix(o)
    }
    /// The workspace of a build is removed afterwards. So it must be a folder the build creates (absent or empty
    /// before) and must not contain the output folder; the output must not contain files of the same names.
    public static func checkWorkspace(work: URL, output: URL) throws {
        if Files.exists(work) {
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? ["?"]
            let isLink = (try? work.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
            guard Files.isDirectory(work), !isLink, entries.isEmpty else {
                throw UTMError("the workspace \(work.path) exists and is not empty; it is removed after the build, so name a new folder", code: 2)
            }
        }
        guard !isInside(output, work) else {
            throw UTMError("the output folder \(output.path) is inside the workspace \(work.path), which is removed after the build", code: 2)
        }
    }
}

/// A folder that only this process created, and therefore the only kind it removes. Creation is exclusive:
/// it fails when the folder exists, so two processes cannot both own one name.
public struct OwnedDirectory {
    public let url: URL
    public static func create(_ url: URL, mode: mode_t = 0o700) throws -> OwnedDirectory {
        guard mkdir(url.path, mode) == 0 else {
            if errno == EEXIST { throw UTMError("\(url.path) exists already") }
            throw UTMError("cannot create \(url.path): \(String(cString: strerror(errno)))")
        }
        return OwnedDirectory(url: url)
    }
    public func remove() {
        Files.setWritable(url, true)
        try? FileManager.default.removeItem(at: url)
    }
}
