# Packaging a release archive

The archive of a release holds the program and every license notice that goes with it:

| File | What it is |
| --- | --- |
| `utm-cli` | the program, built for Apple Silicon, with the guest helpers of the three builders compiled in |
| `LICENSE` | this project's Apache-2.0 license |
| `LICENSE-TOMLDecoder.md` | the complete MIT notice of [TOMLDecoder](https://github.com/dduan/TOMLDecoder), the one library linked into the program |

TOMLDecoder is pinned in `Package.swift` and `Package.resolved`. Its notice is taken from the very checkout the
program was built from, so it is always the notice of the pinned revision.

## Rules

- A release needs the repository owner's explicit approval of the tag, the commit and the archive's digest. Nothing
  is tagged or uploaded before it.
- A released tag is never moved and a published archive is never replaced: a correction is a new version.
- The program records its own identity. The version (`BuilderIdentity.version` in
  `Sources/UTMCore/GuestAssets.swift`), the exact commit and the clean state of the checkout are compiled in when
  it is built, shown by `utm-cli version` and written into the record of every base it builds. A release is
  therefore built from a clean clone, with the build folder outside it: a build folder inside the checkout counts
  as an uncommitted change. `--manifest-cache none` keeps SwiftPM from reusing an answer it computed for an
  earlier state of the checkout.
- The catalog the program reads by default is one exact commit: `Published.catalogCommit` in
  `Sources/UTMCLI/Published.swift`. Before a release it must name the merged commit of
  [utm-recipes](https://github.com/romancone/utm-recipes) that this version was tested with, in the layout this
  version reads. A program released with another commit there cannot list or use the catalog without
  `--catalog-commit`.
- The release commit changes three lines and nothing else: `BuilderIdentity.version`, `Published.catalogCommit`, and
  the version in the install commands of `README.md` (`V=`).

## Steps

Run them in a clean clone at the commit to be released, on an Apple Silicon Mac with the Swift toolchain. The
steps and the checks are one script: any command that fails stops it, and nothing after it runs.

```sh
set -euo pipefail
test -z "$(git status --porcelain)"                           # a clean clone
V=$(sed -n 's/^    public static let version = "\(.*\)"$/\1/p' Sources/UTMCore/GuestAssets.swift)
R=$(sed -n 's/.*"revision" : "\(.*\)".*/\1/p' Package.resolved)
C=$(sed -n 's/.*static let catalogCommit = "\(.*\)"$/\1/p' Sources/UTMCLI/Published.swift)
D=utm-cli-$V-macos-arm64
B=$(mktemp -d)                                                # the build folder, outside the clone
swift build -c release --scratch-path "$B" --manifest-cache none

# The dependency that was built is the pinned one.
test "$(git -C "$B/checkouts/TOMLDecoder" rev-parse HEAD)" = "$R"

mkdir "$B/$D"
cp "$B/release/utm-cli" LICENSE "$B/$D/"
cp "$B/checkouts/TOMLDecoder/LICENSE.md" "$B/$D/LICENSE-TOMLDecoder.md"
tar -czf "$B/$D.tar.gz" -C "$B" "$D"

# Checks, on what the archive itself holds: it is unpacked into a new folder and read from there.
X=$(mktemp -d)
tar -xzf "$B/$D.tar.gz" -C "$X"
test "$(cd "$X" && find . | sort | tr '\n' ' ')" = ". ./$D ./$D/LICENSE ./$D/LICENSE-TOMLDecoder.md ./$D/utm-cli "
cmp LICENSE "$X/$D/LICENSE"
curl -fsSL "https://raw.githubusercontent.com/dduan/TOMLDecoder/$R/LICENSE.md" -o "$X/upstream-notice"
cmp "$X/upstream-notice" "$X/$D/LICENSE-TOMLDecoder.md"       # the upstream file at the pinned revision, byte for byte
cmp "$B/release/utm-cli" "$X/$D/utm-cli"
# The program names this version and this exact commit, built without uncommitted changes.
test "$("$X/$D/utm-cli" version)" = "utm-cli $V, builder $(git rev-parse HEAD)"
# It reads its default catalog, outside the clone and with a data folder of its own.
(cd "$X" && UTM_DATA="$X/data" "$X/$D/utm-cli" catalog list | grep -Fx "catalog $C")
rm -rf "$X"

tar -tzf "$B/$D.tar.gz"
shasum -a 256 "$B/$D.tar.gz"
```

The last two lines print the archive's contents and its digest only when every check before them passed. The
archive is `$B/$D.tar.gz`.

A dependency added later gets its notice in the archive the same way, and a line in the table above.

## Building for evidence without a release

A base that is to be published, or kept as reference evidence, is built with a program made the same way: from a
clean commit, with `swift build -c release --scratch-path <folder outside the checkout> --manifest-cache none`.
`utm-cli version` must then print the commit without a remark about uncommitted changes. A Linux build writes
its public manifest only with such a program; see [the Linux image builder](linux-image-builder.md#output).
