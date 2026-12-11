# Versioning

`version.mm` is the single source of truth for the shared core's version. Every
library in the core loads it, so any packet that links the core carries exactly
one version stamp.

Source: [`version.mm`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/version.mm).

## The version type

```mufl
metadef version_t: (
    $MAJ -> int,
    $MIN -> int,
    $PATCH -> int
).
```

The current version is stored in the `hidden` `core_version` field and exposed
via `get_core_version`. The source comment states:

> This MUST be updated every time we update ANY code in the shared core.

Because every library loads `version`, a single edit to any `.mm` file in the
core requires a version bump before the change ships.

## Runtime observability

Each deployed packet exposes its compiled-in version through the read-only
`get_version` transaction described in the README. An integrator can query any
running node to confirm which core version it is running — no out-of-band
coordination needed.

## What changes mean for integrators

| Change | What to do |
|---|---|
| `$PATCH` bump | Wire format is unchanged. Re-compile against the updated submodule; re-run integration tests to confirm nothing regressed. |
| `$MIN` bump | New features added; no existing behaviour removed. Re-compile, re-run integration tests, and read the diff to find new transactions or capability verbs you may want to use. |
| `$MAJ` bump | Breaking changes. Re-compile, re-run all integration tests, and read the diff carefully — wire shapes, transaction names, or type contracts may have changed. |

The docs on this site track `main`; always check the current `core_version` in
`version.mm` to confirm which version the docs describe.

## The wire registry and the v12 floor (core 1.0.0)

Principal identities (core 1.0.0) is a clean protocol break. The new protocol talks only
to new packages, so
[`a2a_versions.mm`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/a2a_versions.mm)
registers exactly **one** shape per wire surface: the current one. These surfaces are:
- `sir`: the leg-1 identity bundle;
- `cin`: the leg-3 identity bundle;
- `msg`: the application message body;
- `fil`: the file body;
- `rmv`: the contact-removal notice (both names required; there is no nameless
  "remove every row" form);
- `rcp`: receipts (stamped and named, or ignored).

The re-key request, AD re-advertise and re-key ping control bodies apply the same floor:
an unstamped or older body is ignored (or, after an e2e decode, refused as a protocol error)
before any write.

```mufl
wire_version = 12.
min_wire_version = 12.

fn try_narrow_sir (raw: any) -> sir_narrowed_t   // ($ok, $payload, $err)
```

`try_narrow_*` reads the `$pv` discriminator off the raw value:
- **below the floor** (any older dialect, or an unstamped payload): returns the version error as data;
- **current dialect**: checks the required fields and their domains, then exact-casts;
- **newer `$pv`**: narrows as the current shape, and unknown fields strip safely.

### `$pv` — the wire dialect id

Every core-originated send stamps `$pv = 12` on its cleartext `$targ`, inside the boxed
identity bundles and inside encrypted application bodies. Wire 12 (principal identities)
means:
- named contact rows;
- `$from_name`/`$to_name` on every application payload;
- e2e from the first message.

Dialects 2–11 belong to the removed compatibility era and are refused.

Peers' dialects are still learned into `a2a_messaging::contact_pv`, and their advertised
capability ids into `contact_caps`. Because every contact speaks the floor dialect, a
learned `$pv` only means "known dialect". The receipt and removal gates follow a peer's
explicit caps opinion first, and otherwise treat a known dialect as able to parse those
surfaces. Neither ever authorizes anything.

### Errors as data — old peers get a clear refusal

A payload from below the floor, or one that does not match the registered shape, becomes a
first-class **error value**: `a2a_versions::version_error_t`
`($code, $surface, $message, $peer_version, $min_supported, $max_supported)`. It reaches the
local client as a `$protocol_error` notify event, and the transaction completes successfully
with **zero state writes**. The stable codes are `peer_version_unsupported` and
`payload_shape_unrecognized`.

A redeem from an older dialect therefore does not consume the invite: once the peer
updates, it can redeem the very same invite. Crypto/tamper and identity-verification
failures remain hard aborts.

When an e2e body is refused after a successful decode, the transaction still saves state.
The decode advanced the session, and the sender's later messages depend on it.

An invite blob minted by a pre-break package (single `$n` name and an `$iv` invite
version, no `$l`/`$t` identity name and type) is refused by `add_contact` before any state
write: `INVITE_UNSUPPORTED: this invite predates principal identities`. The invite's `$v`
is the crypto scheme, not a protocol version, so it is not read as a dialect.

### State format

`core_format_version` is **2**. Import accepts exactly that stamp. Older blobs (format 1 or
unstamped, i.e. pre-principal state) are refused rather than upgraded, because there is no
state migration across the principal break.

## Message receipts

Delivery and read confirmations. A recipient emits `receive_receipt` pings (`$kind
"delivered"` on arrival, `"read"` on its get/mark-read path) when it advertises
`core.receipts.emit` and the sender accepts receipts.

A sender accepts receipts when it advertises `core.receipts.receive`. If its caps say nothing
about receipts, a known dialect counts as accepting. Receipts name both identities, and a
`"rejected"` receipt reports an inbound-check refusal (`identity_not_found` / `not_a_contact`).
