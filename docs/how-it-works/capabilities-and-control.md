# Capabilities

Every ours node advertises a typed app manifest — a set of named capabilities, each with its own
schema and version. `a2a_capabilities.mm` owns the manifest, the capability-id constants, the
verb envelope and its dispatch.

Source:
[`a2a_capabilities.mm`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/a2a_capabilities.mm).

## The verb envelope

A capability request is a `control_envelope_t` record:

```mufl
metadef control_envelope_t: ($cap -> str, $verb -> str, $args -> any, $req_id -> str).
```

- `$cap` — the stable capability id. Dispatch keys only on this field; adding a capability never
  changes the wire shape.
- `$verb` — the operation within that capability.
- `$args` — native-typed arguments the handler interprets per verb.
- `$req_id` — correlation token for the `response_envelope_t`.

## Dispatch and the authz chokepoint

`dispatch` runs a single pre-route authorization check before any handler:
`control_auth_class($cap, $verb)` classifies the request. The core ships with **no** reachable
verbs — every pair classifies as `"deny"` — because the control-plane, cluster, monitoring,
configuration and introduction verbs were removed with the identity hierarchy. A new verb
becomes reachable only by being classified on purpose.

## Well-known capability ids

The `"core.*"` namespace is reserved; application capabilities use `"app.*"`. The protocol ids
in `a2a_capabilities.mm` advertise wire features and carry no control verbs:

| Constant | Value | Purpose |
|---|---|---|
| `cap_notifications` | `"core.notifications"` | Notification service surface. |
| `cap_receipts_emit` / `cap_receipts_receive` | `"core.receipts.emit"` / `"core.receipts.receive"` | Delivery and read receipts. |
| `cap_e2e`, `cap_e2e_migrate`, `cap_e2e_rekey` | `"core.e2e"`, `"core.e2e.migrate"`, `"core.e2e.rekey"` | End-to-end session support. |
| `cap_contact_removal` | `"core.contact.removal"` | Bilateral contact removal notice. |

Use `has_capability` to test a peer's or your own manifest for an id.
