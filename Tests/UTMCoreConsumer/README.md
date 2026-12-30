# UTMCore, used from outside

A Swift package of its own that depends on `romancone/utm-cli` at one exact revision and links only its `UTMCore` library product. It brings its own execution adapter, identity registry and command runner, and its tests drive the library the way a host service would:

- verify a local base against its manifest and pins, and reject a wrong digest;
- resolve a plan and prepare an instance; reject an identity collision before boot;
- retry an interrupted creation and get the same identity;
- run the lifecycle through the supplied adapter: start, start again, stop, stop again, restart, forced stop only with permission, removal;
- read structured results and failure kinds, never terminal output;
- read the guest helpers of the Linux and macOS builders from the library alone, and stage them under their guest names and modes.

```bash
cd Tests/UTMCoreConsumer
swift package show-dependencies
swift test
```

The tests need no UTM, no window session and no network beyond fetching the pinned packages. They use system tools that ship with macOS (`cp`, `hdiutil`, `ssh-keygen`, `zip`, `unzip`, `zipinfo`). A stand-in adapter cannot qualify a real virtual machine: that is done with stock UTM on a Mac, see [the walkthrough](../../docs/walkthrough.md).

To test a local clone instead of the published repository, name it in `UTM_CLI_URL`; its folder must be named `utm-cli`, and the pinned revision (`reviewedRevision` in `Package.swift`) must be a commit of that clone:

```bash
UTM_CLI_URL=<path to a clone named utm-cli> swift test
```

The package links neither `UTMCLI` nor `StockUTM`, and it reads no file of the `utm-cli` checkout except the fixtures: the guest helpers reach it compiled into `UTMCore`.
