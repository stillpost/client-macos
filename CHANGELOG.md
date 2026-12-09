# Changelog

## Unreleased

- App icon is a layered Icon Composer bundle (light, dark and tinted looks on macOS 26+), compiled by `build-app.sh`; the flat `.icns` remains the fallback.

- New app icon and brand mark (from `protocol/assets/logo`; `AppIcon.icns`
  regenerated, `build-app.sh` renders it with resvg and signs with the
  Apple Development identity so the Keychain vault survives rebuilds).
- Stillcode: addresses and pairing links are shown as a Stillcode by
  default with "Show QR instead"; the scanner reads both; identity
  postmarks are Stillcode chips.

- Capability 1 shows as `ACCOUNT_SYNC` (was `NOTE_TO_SELF_SYNC`): the relay
  slot holds the account's encrypted container, not just your own letters.

- §7 last-resort delivery: every device publishes one flagged prekey (24 h
  validity, rotated at half-life, rotated-out keys retained for the
  letters' window), never consumes it on open, and shows the receiver-side
  reduced-secrecy notice from its own prekey. Maintenance runs only against
  relays advertising capability 2.
- §13 DNS discovery (`Discovery.swift`) wired into onboarding; a
  reverse-only record without the identity domain's forward record is
  refused.
- Fix: the manifest is refreshed before the first fetch, so an account
  whose manifest lapsed recovers instead of staying locked (§6.3).

- SPT/1.1 §10 metadata padding rides in the core: letters and attachment
  last chunks land on the published bucket ladder on send; received
  chunks are stripped before reassembly. No user-visible change.
- §9 Primary relay (`SPECIFICATION-1.1.md`) — reading and honouring the
  contact's designated relay; spec drafted, implementation pending.

## 0.4.0 — 2026-12-09

SPT/1.1 §8 Note-to-Self sync.

- Note-to-Self sync: the account's container syncs to the relay's
  one-slot store (debounced, at most one write a minute); a fresh
  install recovers the whole account from the 24-word recovery phrase
  plus the relay address.
- Recovery phrase entry as 24 separate boxes (paste distributes the
  words one per box).
- Capability badges show client use as check/cross icon chips instead
  of prose.

## 0.3.0 — 2026-12-08

SPT/1.1 Slices 0–2.

- State-version ladder: a vault written by a newer minor is refused
  loudly; an older one migrates silently.
- SPT-012 backup: export as an encrypted `.spbc` container under a
  passphrase; restore with merge or replace; the 24-word recovery
  phrase is derived from the root seed on demand, shown once, and
  never stored. Replaces the PBKDF2 export format (audit #17).
- Device management: revoke with queue-drop disclosure, manifest
  refresh with cadence, last-resort disclosure.
- Protocol badges in registry terms in relay-add, the relay pane and
  About; the About pane cites client facts only, relay facts live in
  the relay panes.
- Public relay directory card in onboarding; every build warning
  silenced.

## 0.2.1 — 2026-12-03

First public release parity with the web client.

- Post-quantum end-to-end encrypted letters, attachments, voice notes
- One-to-one and group calls (mesh of up to 8), SFrame-encrypted media
- Device pairing and mirroring; safety-code verification
- Profiles, groups (sender keys), sticker packs

## 0.2.0

The complete macOS app.

- Live delivery over the WebSocket; SQLite-backed local store
- Letters, attachments, voice notes; calls with SFrame media
- Pairing, safety codes, profiles, groups, stickers

## 0.1.0

Milestone 1: the app speaks SPT/1 end to end — registration, letters,
and the relay protocol against the reference implementation.
