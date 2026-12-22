# Contributing

Thank you for helping. Contributions are accepted under the [Apache-2.0 license](LICENSE).

## Before you open a pull request

- Run the offline tests: `Tests/builder/run`. They need only macOS tools.
- A change to `builder/` that affects the build machine, the seal or the archive also needs a real build and `builder/ubuntu/verify` on an Apple Silicon Mac with stock UTM. Say in the pull request which UTM and macOS versions you used and paste the `PASS` line and the archive SHA-256.
- Prefer established tools and formats (cloud-init, NoCloud, UTM's AppleScript interface, ZIP) over new ones. Explain any custom format or protocol in the pull request.

## Keep out of the repository

- VM bundles, archives, disk images, models and logs.
- Keys, tokens, passwords and real environment files.
- Host names, user names, home-folder paths and other details of your machine, in code, tests, docs and commit messages.

## Layout

| Path | Content |
| --- | --- |
| `builder/shared/` | Shared shell functions, UTM automation (`utm.applescript`), archive packing and the archive check. |
| `builder/ubuntu/` | The Ubuntu build and verify commands, the scripts run inside the build machine and the files the seal installs in the image. |
| `Tests/` | Tests that run without a virtual machine. |
| `docs/` | Guides. |
