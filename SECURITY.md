# Security

## Status

Stillpost and the SPT/1 protocol have **not** had an independent
cryptographic or security review. Treat this client as early software for
evaluation. All cryptographic decisions live in the Rust core
([stillpost/protocol](https://github.com/stillpost/protocol)); this
client links it and adds no cryptography of its own.

## Reporting a vulnerability

Please do not open a public issue. Use GitHub's **private vulnerability
reporting** on this repository (Security tab → Report a vulnerability).

Include a description, the version or commit, and steps to reproduce. You
will get an acknowledgement within 7 days. We ask for 90 days before
public disclosure and will credit you unless you prefer not to be named.

## What is in scope

- The vault: how keys and conversation history are stored and encrypted at
  rest in the macOS Keychain, and what survives a deleted or unreadable
  item.
- Pairing and device addition: scanning, prekey upload, roster changes.
- Notifications: delivery of content-free wake-ups and click handling.
- Anything that would let another app, a contact, or a relay learn
  content the protocol keeps end-to-end encrypted.

## Out of scope

- Compromised endpoints. If the device is theirs, no protocol helps.
- Side channels against specific hardware.
- The relay's own behaviour — see the
  [relay's security policy](https://github.com/stillpost/relay/blob/main/SECURITY.md).
- The protocol specification — see
  [stillpost/protocol](https://github.com/stillpost/protocol).
