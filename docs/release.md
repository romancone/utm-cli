# Packaging a release archive

The archive of a release holds the program and every license notice that goes with it:

| File | What it is |
| --- | --- |
| `utm-cli` | the program, built for Apple Silicon |
| `LICENSE` | this project's Apache-2.0 license |
| `LICENSE-TOMLDecoder.md` | the complete MIT notice of [TOMLDecoder](https://github.com/dduan/TOMLDecoder), the one library linked into the program |

TOMLDecoder is pinned in `Package.swift` and `Package.resolved`. Its notice is taken from the very checkout the
program was built from, so it is always the notice of the pinned revision.

## Steps

Run them in a clean clone at the commit to be released, on an Apple Silicon Mac with the Swift toolchain.

```sh
V=$(sed -n 's/^let version = "\(.*\)"$/\1/p' Sources/UTMCLI/main.swift)
D=utm-cli-$V-macos-arm64
swift build -c release

# The dependency that was built is the pinned one.
test "$(git -C .build/checkouts/TOMLDecoder rev-parse HEAD)" = "$(sed -n 's/.*"revision" : "\(.*\)".*/\1/p' Package.resolved)"

mkdir "$D"
cp .build/release/utm-cli LICENSE "$D/"
cp .build/checkouts/TOMLDecoder/LICENSE.md "$D/LICENSE-TOMLDecoder.md"
tar -czf "$D.tar.gz" "$D"
tar -tzf "$D.tar.gz"
shasum -a 256 "$D.tar.gz"
```

## Checks before publishing

```sh
# The archive holds exactly the three files.
test "$(tar -tzf "$D.tar.gz" | sort | tr '\n' ' ')" = "$D/ $D/LICENSE $D/LICENSE-TOMLDecoder.md $D/utm-cli "

# The archived notice is the upstream file at the pinned revision, byte for byte.
R=$(sed -n 's/.*"revision" : "\(.*\)".*/\1/p' Package.resolved)
curl -fsSL "https://raw.githubusercontent.com/dduan/TOMLDecoder/$R/LICENSE.md" | cmp - "$D/LICENSE-TOMLDecoder.md"

# The archived program is the one that was built, and says the version.
cmp .build/release/utm-cli "$D/utm-cli" && "$D/utm-cli" version
```

A dependency added later gets its notice in the archive the same way, and a line in the table above. A published
archive is never replaced: a correction is a new version.
