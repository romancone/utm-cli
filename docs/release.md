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

Run them in a clean clone at the commit to be released, on an Apple Silicon Mac with the Swift toolchain. The
steps and the checks are one script: any command that fails stops it, and nothing after it runs.

```sh
set -euo pipefail
V=$(sed -n 's/^let version = "\(.*\)"$/\1/p' Sources/UTMCLI/main.swift)
R=$(sed -n 's/.*"revision" : "\(.*\)".*/\1/p' Package.resolved)
D=utm-cli-$V-macos-arm64
swift build -c release

# The dependency that was built is the pinned one.
test "$(git -C .build/checkouts/TOMLDecoder rev-parse HEAD)" = "$R"

mkdir "$D"
cp .build/release/utm-cli LICENSE "$D/"
cp .build/checkouts/TOMLDecoder/LICENSE.md "$D/LICENSE-TOMLDecoder.md"
tar -czf "$D.tar.gz" "$D"

# Checks, on what the archive itself holds: it is unpacked into a new folder and read from there.
X=$(mktemp -d)
tar -xzf "$D.tar.gz" -C "$X"
test "$(cd "$X" && find . | sort | tr '\n' ' ')" = ". ./$D ./$D/LICENSE ./$D/LICENSE-TOMLDecoder.md ./$D/utm-cli "
cmp LICENSE "$X/$D/LICENSE"
curl -fsSL "https://raw.githubusercontent.com/dduan/TOMLDecoder/$R/LICENSE.md" -o "$X/upstream-notice"
cmp "$X/upstream-notice" "$X/$D/LICENSE-TOMLDecoder.md"       # the upstream file at the pinned revision, byte for byte
cmp .build/release/utm-cli "$X/$D/utm-cli"
test "$("$X/$D/utm-cli" version)" = "utm-cli $V"
rm -rf "$X"

tar -tzf "$D.tar.gz"
shasum -a 256 "$D.tar.gz"
```

The last two lines print the archive's contents and its digest only when every check before them passed.

A dependency added later gets its notice in the archive the same way, and a line in the table above. A published
archive is never replaced: a correction is a new version.
