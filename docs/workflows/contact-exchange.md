# Contact exchange (invite redeem)

Two strangers become mutual contacts through a **slim ephemeral-key invite** and a three-leg
redeem handshake. The invite blob itself carries no key material of the principal — only an ephemeral
pubkey, correlation data and the inviting agent's ID, names and type (see [Invites & contacts](../how-it-works/invites-and-contacts.md)
for the invite shape). Identity bundles move inside boxes on legs 1 and 3, both of which are
**bare sends**: the two sides are not each other's contacts yet, so the encrypted channel
cannot carry them.

Traced from [`a2a_messaging.mm`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/a2a_messaging.mm)
(`generate_invite` / `mint_eph_invite`, `add_contact`, `handle_submit_invite_response`,
`handle_complete_invite`).

```mermaid
sequenceDiagram
    autonumber
    participant IH as Inviter host
    participant I as Inviter packet
    participant R as Responder packet
    participant RH as Responder host

    IH->>I: generate_invite ($identity, $profile, $name)
    Note over I: require $identity exposed - mint_eph_invite - fresh ephemeral keypair.<br/>pending_invites[id] = owning agent ID + profile + pub half + assigned name.<br/>pending_invite_keys[id] = private half (hidden, never exported)
    I-->>IH: $invite blob, $invite_id

    Note over IH,RH: invite blob travels out-of-band (QR, link, chat)

    RH->>R: add_contact ($identity, $profile, $invite, $name)
    Note over R: LEG 1 - fresh redemption $attempt + responder ephemeral keypair.<br/>Box my AD + agent ID + names + type + bio to the invite's eph pubkey.<br/>pending_redemptions[attempt] = invite_id + ... ; pending_redemption_keys[attempt]
    R->>I: submit_invite_response ($invite_id, $attempt, $epk, $v, $data) - bare boxed send

    Note over I: LEG 2 gates, in order, no writes until all pass:<br/>pending lookup (single-use) - $attempt present - box-open -<br/>cid-bind + PoP self-sig
    Note over I: register contact + peer_ads, consume<br/>pending_invites + pending_invite_keys atomically
    I->>R: complete_invite ($invite_id, $attempt echo, $epk, $v, $data) - bare boxed send
    I-->>IH: notify $contact_accepted

    Note over R: LEG 3 gates: pending_redemptions[attempt] lookup -<br/>its invite_id matches - expected-inviter cid pin -<br/>box-open with kept eph key - cid-bind + PoP -<br/>agent ID, names and type match the blob
    Note over R: register contact + peer_ads, clear<br/>pending_redemptions[attempt] + pending_redemption_keys[attempt]
    R-->>RH: notify $contact_added ($attempt)

    Note over I,R: both sides registered - encrypted_channel carries all further traffic
```

## Key properties visible in the flow

- **Single-use**: the first valid leg 2 consumes `pending_invites[id]` *and*
  `pending_invite_keys[id]` together. A replayed leg 1 aborts with `already-redeemed` and
  mutates nothing; a leg 1 that fails a gate (missing `$attempt`, bad box, forged bundle)
  consumes nothing.
- **Per-attempt correlation**: the responder keys its redemption state by a fresh `$attempt`,
  not by the invite id, so two redemptions of the same reusable invite keep separate
  ephemeral keys. Leg 3 must echo the attempt and its invite id must match the stored record.
- **Disclosure order**: the responder discloses its identity first (leg 1); the inviter answers
  with its own bundle only after the responder's bundle verified (leg 3).
- **Why bare sends**: on leg 1 the inviter is not registered on the responder side (and vice
  versa on leg 3), so `send_encrypted_tx` could not resolve a source key. The box to the
  ephemeral key is the confidentiality; envelope signing plus the cid-bind and
  proof-of-possession checks are the authenticity.
- **Bundle verification**: each side checks the other's bundle with `verify_identity_bundle`
  (cid-bind plus proof-of-possession) before any registration write.
