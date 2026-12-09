# Stillpost for macOS

The native macOS client for Stillpost: end-to-end encrypted letters,
attachments, voice messages, groups and calls. It is written in Swift
(SwiftUI, AppKit where it matters) and speaks the Stillpost Protocol through
the Rust protocol core ([`stillpost/protocol`](https://github.com/stillpost/protocol))
and the media core ([`stillpost/client-core`](https://github.com/stillpost/client-core))
over a C ABI.

**Status: released.** The current version is 0.4.1. It reads and sends
everything the web client does, including Stillcode pairing with a camera
scanner and read state that follows you between devices. It was written
against the specification and its conformance vectors, not ported from the
web client.

## Install

1. Download `Stillpost-<version>.dmg` (or the `.zip`) from the
   [Releases](https://github.com/stillpost/client-macos/releases) page, and
   check it against the matching `.sha256` file.
2. Drag Stillpost into `/Applications`.
3. The build is not code-signed or notarised (CI has no Apple certificates), so
   clear the quarantine flag once:

   ```sh
   xattr -dr com.apple.quarantine /Applications/Stillpost.app
   ```

Requires macOS 14 or later.

## Build from source

Check out `protocol`, `client-core` and this repository side by side, then
run, from this directory:

```sh
./Scripts/build-app.sh [relay-host:port]
```

The script builds both Rust cores as static libraries, links the Swift app
against them, bundles `build/Stillpost.app`, and finishes with a smoke test
against a relay (default `127.0.0.1:8443`, so start a local relay first or pass
a reachable one). Set `SP_VERSION` to stamp a version into the bundle.

You need a Swift toolchain for macOS 14, stable Rust, `cmake` (Opus is built
from its bundled source), and `resvg` (it renders the app icon).

## Notes

- Account secrets are kept in the macOS Keychain.
- There is no web view: the interface is native.
- Releases are built by the `Release` workflow when a `v*` tag is pushed.

## Licence

Apache-2.0, like the protocol and the web client. See [LICENSE](LICENSE).
