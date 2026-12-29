# Invites & contacts

Contact establishment uses a **slim ephemeral-key invite**. The invite blob carries
only an ephemeral encryption pubkey, the inviter's principal CID, the inviting agent's ID, name,
principal name and actor type, a crypto scheme id and the advisory mode — no long-term keys, no self-signatures. Identity material moves inside two encrypted
messages exchanged after the initial out-of-band transfer.

Source: [`a2a_messaging.mm`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/a2a_messaging.mm).
Sequence diagram: [Contact exchange](../workflows/contact-exchange.md).

## Invite shape

```
metadef invite_eph_t: (
    $d -> global_id,          -- invite id (correlates legs; single-use)
    $c -> global_id,          -- inviter principal CID
    $a -> str,                -- inviting agent ID
    $l -> str,                -- inviting agent name
    $p -> str,                -- inviting principal name
    $t -> str,                -- inviting identity actor type
    $k -> publickey_encrypt,  -- inviter ephemeral pubkey
    $v -> int,                -- crypto scheme id
    $m -> invite_mode_t+      -- advisory mode ($one_time / $public)
).
```

Generate an invite with `generate_invite {$identity, $profile, $name?, $mode?}`; `$identity` must be the
agent ID of an exposed identity of this principal (see [Identity](./identity.md)) and `$profile` is its
current `$agent_name`, `$principal_name` and `$bio`. The profile is kept with the invite, so the
handshake sends what was true when the invite was made. The bio is not in the blob. The returned blob is the value to share out-of-band
(QR code, deep link, etc.).

## Three-leg redeem flow

| Leg | Direction | Mechanism | What moves |
|-----|-----------|-----------|------------|
| OOB | inviter → responder | out-of-band | slim `invite_eph_t` blob |
| Leg 1 | responder → inviter | BARE send (box to invite's eph pub) | responder identity bundle |
| Leg 2 | inviter (receives leg 1) | verify bundle, consume invite, emit leg 3 | ← inviter now holds responder's verified AD |
| Leg 3 | inviter → responder | BARE send (box to responder's eph pub) | inviter identity bundle |

Both boxes carry the same identity bundle: the sender principal's signed address document plus the
acting identity's agent ID, agent name, principal name, type and bio. The responder checks that
leg 3 repeats exactly the agent ID, both names and the type of the blob. After leg 3, both sides hold the other's verified address document and
`encrypted_channel` resumes for all subsequent traffic.

Redeem an invite with `add_contact {$identity, $profile, $invite, $name?}` (leg 1). An invite minted by an
identity of the same principal is refused with `SAME_PRINCIPAL`. The inviter processes the responder's leg 1 via
`submit_invite_response` and replies with leg 3 (`complete_invite`).

## Contact rows and peer records

A contact is a **row** between one of my exposed identities and one remote identity:
`name_contacts`, keyed by `(local agent ID, peer principal CID, remote agent ID)`, holds the
row's name, the name the peer introduced itself with (`$introduced_as`), its bio, its actor type and
its origin (how it entered the book). The per-CID
`contacts` map is the **peer-principal record**; it carries the peer's principal name, address document, version,
capabilities and E2E session for that peer, and it exists while at least one row references the peer.

- A second invite between the same two principals for another identity pair adds a row beside the
  existing one and reuses the peer record and E2E session.
- Names are not unique. Two contacts may share one; nothing is renamed or numbered. The caller
  tells them apart by address.
- Connecting again to an agent already in the book keeps the row and its name, refreshes the bio
  and reports `$existing -> TRUE`.
- `list_contacts {$identity}`, `rename_contact {$identity, $contact, $name}` and
  `remove_contact {$identity, $contact}` act on the rows of one identity. `$contact` is a record
  with exactly one of `$name` (compared with contact names only) and `$address` (a full address, or
  an agent ID alone). Text is never tried both ways. Several matches fail with
  `AMBIGUOUS_DESTINATION`, which lists their addresses; none fails with `NO_SUCH_CONTACT`.
- Removing a row sends a removal notice naming both identities; the peer drops only the matching
  row. A row that is not the peer's last keeps the peer record and session on both sides; removing
  the last row forgets the peer (including `e2e::forget_peer`). `remove_identity` drops the
  identity's rows the same way.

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
