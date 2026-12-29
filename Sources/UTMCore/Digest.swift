import Foundation
import CryptoKit

public enum Digest {
    static func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 { d.map { String(format: "%02x", $0) }.joined() }
    static func stream(_ url: URL, _ update: (Data) -> Void) throws {
        guard let h = FileHandle(forReadingAtPath: url.path) else { throw UTMError("cannot read \(url.path)") }
        defer { try? h.close() }
        while true {
            let more: Bool = try autoreleasepool {
                guard let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty else { return false }
                update(chunk); return true
            }
            if !more { break }
        }
    }
    public static func sha256(_ url: URL) throws -> String {
        var h = SHA256(); try stream(url) { h.update(data: $0) }; return hex(h.finalize())
    }
    public static func sha1(_ url: URL) throws -> String {
        var h = Insecure.SHA1(); try stream(url) { h.update(data: $0) }; return hex(h.finalize())
    }
    public static func sha512(_ url: URL) throws -> String {
        var h = SHA512(); try stream(url) { h.update(data: $0) }; return hex(h.finalize())
    }
    public static func sha256(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    public struct TreeEntry: Codable, Equatable { public let path: String; public let sha256: String }
    /// One digest for a whole bundle: SHA-256 over the lines "<sha256>  ./<path>" of its files, sorted by path.
    /// (The same value as `shasum -a 256` over the sorted file list gives.)
    public static func tree(_ root: URL) throws -> (digest: String, files: [TreeEntry]) {
        let files = try Files.regularFiles(below: root).map { TreeEntry(path: $0, sha256: try sha256(root.appendingPathComponent($0))) }
        return (treeDigest(of: files), files)
    }
    public static func treeDigest(of files: [TreeEntry]) -> String {
        sha256(Data(files.map { "\($0.sha256)  ./\($0.path)\n" }.joined().utf8))
    }
}
