# Changelog

## Unreleased

- SPT/1.1 groundwork (the Boletus continuation):
  - State-version ladder: a vault written by a newer minor is refused
    loudly; an older one migrates silently.
  - SPT-012 backup: export as an encrypted `.spbc` container under a
    passphrase; restore with merge or replace; the 24-word recovery
    phrase is derived from the root seed on demand, shown once, and
    never stored. Replaces the PBKDF2 export format (audit #17).
  - About pane: relay-services citation line.
- Group-member control-character and bidi validation.

## 0.2.1

First public release parity with the web client.

- Post-quantum end-to-end encrypted letters, attachments, voice notes
- One-to-one and group calls (mesh of up to 8), SFrame-encrypted media
- Device pairing and mirroring; safety-code verification
- Profiles, groups (sender keys), sticker packs
