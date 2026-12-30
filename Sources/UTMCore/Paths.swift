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
        s.range(of: "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\z", options: .regularExpression) != nil
    }
    public static func revision(_ s: String) -> Bool { s.range(of: "^r[0-9]+\\z", options: .regularExpression) != nil }
    public static func sha256(_ s: String) -> Bool { s.range(of: "^[0-9a-f]{64}\\z", options: .regularExpression) != nil }
    public static func sha512(_ s: String) -> Bool { s.range(of: "^[0-9a-f]{128}\\z", options: .regularExpression) != nil }
    /// A lower-case UUID, the grammar the guest's seed reader applies to an instance identifier.
    public static func uuid(_ s: String) -> Bool { s.range(of: "^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}\\z", options: .regularExpression) != nil }
    public static func commit(_ s: String) -> Bool { s.range(of: "^[0-9a-f]{40}\\z", options: .regularExpression) != nil }
    /// A path that stays inside its folder: plain components, no ".", no "..", not absolute.
    public static func relativePath(_ s: String) -> Bool {
        s.range(of: "^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*\\z", options: .regularExpression) != nil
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
    /// before), and it and the output folder must be separate trees: neither holds the other.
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
        guard !isInside(work, output) else {
            throw UTMError("the workspace \(work.path) is inside the output folder \(output.path); the build writes its results there, so name a folder outside it", code: 2)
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
    /// The same, where a folder that is still there afterwards is an error.
    public func removeOrThrow() throws {
        Files.setWritable(url, true)
        do { try FileManager.default.removeItem(at: url) } catch {
            var info = stat()
            if lstat(url.path, &info) == 0 { throw UTMError("cannot remove \(url.path): \(error.localizedDescription)") }
        }
    }
}

/// The workspace of one build, held by this process alone. A folder that does not exist is created; one that
/// exists is adopted only while it is empty. Either way it is held through the claim, a file only one caller can
/// create, and the folder is looked at again once the claim is in it. A caller that created the folder and then
/// finds another's claim in it has lost: it leaves the folder alone.
public struct Workspace {
    public static let claim = ".utm-cli-workspace"
    public let directory: OwnedDirectory
    public let created: Bool
    public var url: URL { directory.url }

    public static func acquire(_ url: URL) throws -> Workspace {
        if mkdir(url.path, 0o700) == 0 { return try claimed(url, created: true) }
        guard errno == EEXIST else { throw UTMError("cannot create the workspace \(url.path): \(String(cString: strerror(errno)))") }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw UTMError("the workspace \(url.path) is not a folder", code: 2) }
        return try claimed(url, created: false)
    }
    /// Takes the claim of a folder that is there. Both ways into a workspace end here, so they compete for the
    /// one file; an existing claim is never replaced, and a failure removes nothing but this caller's own claim.
    static func claimed(_ url: URL, created: Bool) throws -> Workspace {
        let fd = open(url.appendingPathComponent(claim).path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else {
            if errno == EEXIST { throw UTMError("the workspace \(url.path) belongs to another build", code: 2) }
            throw UTMError("cannot claim the workspace \(url.path): \(String(cString: strerror(errno)))")
        }
        _ = "\(getpid())\n".withCString { write(fd, $0, strlen($0)) }
        close(fd)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? ["?"]
        guard entries == [claim] else {
            unlink(url.appendingPathComponent(claim).path)
            throw UTMError("the workspace \(url.path) exists and is not empty; it is removed after the build, so name a new folder", code: 2)
        }
        return Workspace(directory: OwnedDirectory(url: url), created: created)
    }
    /// Gives up a workspace nothing was written to: a folder this build created goes, an adopted one stays, empty.
    public func release() {
        if created { directory.remove() } else { unlink(url.appendingPathComponent(Workspace.claim).path) }
    }
}
