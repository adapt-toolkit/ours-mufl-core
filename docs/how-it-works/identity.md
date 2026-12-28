# Identity

A **principal** is one MUFL packet: one keypair, one container id (the principal CID) and one
signed **address document** (AD) holding the key list and, for end-to-end capable packets, the
public E2E bundle. An **identity** (an agent) is a member of exactly one principal: a random,
permanent **agent ID** plus an actor type. Identities have no keys of their own, and there is no
certificate, delegation or hierarchy between a principal and its identities, or between principals.

## Agent IDs, addresses and names

- An **agent ID** is 128 random bits written as 32 lowercase hexadecimal characters. The host
  creates it once; it never changes and it is unrelated to any name.
- An **address** is `<agent ID>@<principal CID>`. It is what identifies an agent to anybody else,
  and the only thing routing, contact rows and permissions may be keyed by.
- **Names are labels.** An agent name and a principal name are text the host supplies as a
  profile (`$agent_name`, `$principal_name`, `$bio`) with each `generate_invite` and
  `add_contact`. The core sends a snapshot of it during the handshake and stores none of it as
  principal state. A later rename at the peer is not announced.

Source: [`a2a_messaging.mm`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/a2a_messaging.mm).

## Exposure

The host creates identities locally. An identity becomes part of the principal's protocol state
only at its first ADAPT operation, when the host runs `expose_identity {$identity, $type}`, where
`$identity` is the agent ID (anything else aborts with `INVALID_AGENT_ID`):

- `exposed_identities` maps each exposed agent ID to its actor type and is exported with the
  principal state.
- Exposing the same agent ID with the same type again is a no-op; a different type aborts with
  `IDENTITY_TYPE_MISMATCH`, because an identity's type is fixed for its life.
- The actor type is free-form descriptive metadata (`agent`, `human`, `application` or any
  custom string such as `printer`). It is stored and sent exactly as given; there is no type
  registry and nothing grants or restricts anything based on it.
- Invite operations act as one exposed identity (`$identity`); an unexposed one aborts with
  `IDENTITY_NOT_EXPOSED`.
- `remove_identity {$identity}` drops the exposure together with the invites that identity minted and
  the redemptions it started.

## Bundle verification

During invite redemption each side sends an identity bundle: the principal's AD plus the acting
identity's `$agent_id`, `$agent_name`, `$principal_name`, `$type` and `$bio`. The receiver checks it with `verify_identity_bundle` before any
registration write:

1. **cid-bind** — the AD's container id must equal the authenticated sender (`$from` of the
   framework-signed envelope).
2. **proof of possession** — `process_address_document` verifies the AD's self-signature and
   internal consistency, and aborts on a forged or inconsistent document.

Peers authenticate principals, not identities: the agent ID, names, type and bio are what the
sending principal says about its own identity, inside the encrypted payload. Two principals may
claim the same names, so a name is never evidence of who somebody is; the CID in the address is.

## Wire shapes and the structural-records rule

All wire shapes are MUFL record types. The key protocol guarantee is: moving a shape between
libraries never changes its bytes; renaming or retyping a `$field` does. Field names are the
version boundary. See [Versioning](./versioning.md).

The invite shape carries no identity keys — identity material moves inside the encrypted
two-message redeem hop (see [Invites & contacts](./invites-and-contacts.md)).
