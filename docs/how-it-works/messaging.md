# Messaging

All message and file traffic between contacts rides the `encrypted_channel`, established during
invite redemption and persisted across restarts by replaying stored peer address documents on
import. `a2a_messaging.mm` is the single path for all send/receive operations.

Source: [`a2a_messaging.mm`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/a2a_messaging.mm).
Module description: [`README.md`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/README.md)
— "Contact and messaging transactions (generate invite, add/remove contact, send message, send
file, inbound receive)."

Sequence diagram: [Send & receive messages](../workflows/messaging.md).

## Outbound

- **`send_message`** — sends text to a named or container-id-referenced contact. Accepts an
  optional `reply_to` pointer (`$wire_id`, `$sentence`) for threaded replies. Every message
  receives a stable `wire_id` (a stringified `_new_id`) that the peer can reference in its own
  replies.
- **`send_file`** — sends binary data with a `$filename` and optional `$mime`. Files and text
  messages share the same `wire_id` namespace; a reply pointer can reference either.

Both abort with `Contact has no address document.` if the contact has no registered address
document (see below).

## Agent IDs on the wire and the inbound check

Every app payload names both ends inside the encrypted body: `$from_agent` (the sending
agent ID) and `$to_agent` (the receiving agent ID). No name travels with a message. `send_message` and `send_file` take
`$identity` and resolve `$contact` among that identity's contact rows.

Before any app hook runs, the receiver checks that `$to_agent` is an exposed identity and that the
row `(to_agent, sender principal, from_agent)` exists. On failure the transaction still commits (an
e2e decode has already advanced the ratchet, so the state is saved and the next valid message
decrypts) and the sender gets a `rejected` receipt with `$code` `identity_not_found` or
`not_a_contact`. A payload without agent IDs is refused as an older dialect.

Receipts (`delivered`, `read`, `rejected`) carry both agent IDs. Redrive retention and the receive
dedup window are kept per peer but keyed by the named operation, so a receipt clears, and a
duplicate is recognised, only for the same (sender identity, receiver identity) pair.

## Inbound

| Transaction name | Source constant | Payload |
|-----------------|-----------------|---------|
| `::a2a_messaging::receive_e2e_message` | `receive_e2e_message_tx` | e2e envelope + signature; decrypts to `$text`, `$wire_id`, optional `$reply_to`, `$message_kind`, `$from_agent`, `$to_agent`, `$pv` (also carries the removal notice and the re-key ping) |
| `::a2a_messaging::receive_e2e_file` | `receive_e2e_file_tx` | e2e envelope + signature; decrypts to `$filename`, `$mime`, `$data`, `$wire_id`, optional `$reply_to`, `$from_agent`, `$to_agent`, `$pv` |

Application data rides only the e2e session, from the first message of a fresh pair. A peer
whose address document carries no e2e bundle gets a typed refusal (`$refused`, `$code`
`no_e2e_bundle`), never a plaintext box.

The core fires the app-injected `on_message_received` / `on_file_received` storage hooks.
Message storage is the consumer's responsibility; the core handles wire, validation, and contact
resolution.

## Receiver-side state

`contacts` (the peer-principal record, keyed by container id), `peer_ads` (keyed by container id)
and the contact rows in `name_contacts` are the persistent contact state (see
[Invites & contacts](./invites-and-contacts.md)). `encrypted_channel` resolves the peer's encryption key from `peer_ads` on every
send. `peer_ads` entries survive code upgrades because `import_core_state` replays each stored
address document through `process_address_document` — no re-handshake is needed.

## Contacts without an address document

There is no contact-restore handshake and no deferred message queue. If a contact has no address
document in `peer_ads`, `send_message` and
`send_file` abort with `Contact has no address document.` and send nothing. Re-establish the
contact with a fresh invite.

See [Identity](./identity.md) for the address document and key structure that
`encrypted_channel` depends on.
