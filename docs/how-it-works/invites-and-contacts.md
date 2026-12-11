# Invites & contacts

Contact establishment uses a **slim ephemeral-key invite**. The invite blob carries
only an ephemeral encryption pubkey, the inviter's principal CID, the inviting identity's name and
actor type, a crypto scheme id and the advisory mode — no long-term keys, no self-signatures. Identity material moves inside two encrypted
messages exchanged after the initial out-of-band transfer.

Source: [`a2a_messaging.mm`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/a2a_messaging.mm).
Sequence diagram: [Contact exchange](../workflows/contact-exchange.md).

## Invite shape

```
metadef invite_eph_t: (
    $d -> global_id,          -- invite id (correlates legs; single-use)
    $c -> global_id,          -- inviter principal CID
    $l -> str,                -- inviting identity name
    $t -> str,                -- inviting identity actor type
    $k -> publickey_encrypt,  -- inviter ephemeral pubkey
    $v -> int,                -- crypto scheme id
    $m -> invite_mode_t+      -- advisory mode ($one_time / $public)
).
```

Generate an invite with `generate_invite {$identity, $name?, $mode?}`; `$identity` must be an
exposed identity of this principal (see [Identity](./identity.md)). The returned blob is the value to share out-of-band
(QR code, deep link, etc.).

## Three-leg redeem flow

| Leg | Direction | Mechanism | What moves |
|-----|-----------|-----------|------------|
| OOB | inviter → responder | out-of-band | slim `invite_eph_t` blob |
| Leg 1 | responder → inviter | BARE send (box to invite's eph pub) | responder identity bundle |
| Leg 2 | inviter (receives leg 1) | verify bundle, consume invite, emit leg 3 | ← inviter now holds responder's verified AD |
| Leg 3 | inviter → responder | BARE send (box to responder's eph pub) | inviter identity bundle |

Both boxes carry the same identity bundle: the sender principal's signed address document plus the
acting identity's `$name` and `$type`. The responder checks that leg 3 names exactly the identity
and type the blob named. After leg 3, both sides hold the other's verified address document and
`encrypted_channel` resumes for all subsequent traffic.

Redeem an invite with `add_contact {$identity, $invite, $name?}` (leg 1). An invite minted by an
identity of the same principal is refused with `SAME_PRINCIPAL`. The inviter processes the responder's leg 1 via
`submit_invite_response` and replies with leg 3 (`complete_invite`).

## Contact rows and peer records

A contact is a **row** between one of my exposed identities and one remote identity:
`name_contacts`, keyed by `(local identity, peer principal CID, remote identity name)`, holds the
row's display name, the remote actor type and its origin (how it entered the book). The per-CID
`contacts` map is the **peer-principal record**; it carries the address document, version,
capabilities and E2E session for that peer, and it exists while at least one row references the peer.

- A second invite between the same two principals for another identity pair adds a row beside the
  existing one and reuses the peer record and E2E session.
- Display names are unique per local identity. A colliding name gets the lowest free ordinal suffix
  (`Bob 1`) and a `$contact_name_collision` notify; the same name under two identities is allowed.
- `list_contacts {$identity}`, `rename_contact {$identity, $contact, $name}` and
  `remove_contact {$identity, $contact}` act on the rows of one identity. `$contact` is a display
  name, `remote@<CID>`, or a bare CID with exactly one row in that identity; several matches fail
  with `AMBIGUOUS_DESTINATION`, none with `NO_SUCH_CONTACT`.
- Removing a row that is not the peer's last keeps the peer record and session. Removing the last
  row sends the removal notice and forgets the peer (including `e2e::forget_peer`).
  `remove_identity` drops the identity's rows the same way. Until the notice carries names, it is
  sent only on last-row removal, and the receiver drops every row for the sender.

## Single-use guarantee

An invite is consumed at the first valid leg-2 (inviter's receipt of leg 1). A second attempt for the same
`invite_id` aborts with `already-redeemed` and mutates no state. The ephemeral private key is
deleted atomically with the invite record (INV-4: secrets are never exported).

Test suite scenario T3 (`single-use`) asserts a second leg-1 for the same `invite_id` aborts
and leaves inviter state unchanged. Scenario T4 (`invalid-then-valid`) asserts that a failed
box-open does not consume the invite, so a subsequent valid redeem succeeds. See
[`tests/README.md`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/tests/README.md).

## Pending-invite transience

Responder-side pending redemption state (`pending_redemptions`) is not exported and does not
survive a daemon restart. An interrupted handshake does not leave half-registered state; the
responder must run `add_contact` again with a fresh invite. This is the fail-closed design: no
dangling partial contacts after a restart.

Scenario T1 (`happy-flat`) verifies the end-to-end invite + `send_message` round-trip in both
directions. Scenarios T5–T8 cover adversarial inputs (tampered box, cid-bind mismatch, stripped
PoP, unexpected inviter on leg 3). See
[`tests/README.md`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/tests/README.md).
