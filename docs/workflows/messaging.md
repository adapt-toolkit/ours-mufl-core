# Send & receive messages

The message path is the protocol's chokepoint: every text and file between contacts flows
through `send_message` / `handle_receive_message` (and their file twins). Message **storage is app-side**: the core validates,
resolves the sender, and hands the record to the app-injected hooks (`on_message_sent`,
`on_message_received`, …) wired at `a2a_messaging::init`.

Traced from [`a2a_messaging.mm`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/a2a_messaging.mm)
(`send_message`, `handle_receive_message`, `send_file`, `handle_receive_file`).

## Text message

```mermaid
sequenceDiagram
    autonumber
    participant SH as Sender host
    participant S as Sender packet
    participant P as Peer packet
    participant PH as Peer host

    SH->>S: send_message ($identity, $contact, $text, $reply_to?)
    Note over S: resolve_contact ($identity, $contact) - mint fresh $wire_id
    alt peer address document present
        S->>P: receive_message ($text, $wire_id, $reply_to, $from_name, $to_name) - encrypted
        Note over S: on_message_sent hook (app storage)
        S-->>SH: $sent_to, $wire_id
        Note over P: inbound check - $to_name exposed and row<br/>(to_name, sender, from_name) exists
        alt check passes
            Note over P: on_message_received hook ($identity, $from_name, $from_type)
            P-->>PH: app-hook actions (store, notify)
            P->>S: receive_receipt (delivered, both names)
        else check fails
            Note over P: commit (ratchet saved), no hook
            P->>S: receive_receipt (rejected, $code, both names)
        end
    else no peer address document
        Note over S: abort "Contact has no address document." - nothing sent
    end
```

The inbound name is `::actor::receive_message` (`receive_message_tx`) — kept for compatibility
with pre-migration clients; consumers keep a one-line `::actor::` shim that delegates to this
library.

## File transfer

`send_file` mirrors `send_message` exactly — same `wire_id` namespace (a reply can point across
messages and files), same hook pattern (`on_file_sent` / `on_file_received`), and the inbound
rides `::a2a_messaging::receive_file` (`receive_file_tx`, a library-routed name — no legacy
shim). One deliberate difference:

- **Binary payload**: `send_file` carries `$filename`, optional `$mime` and `$data`. Like
  `send_message`, it aborts with `Contact has no address document.` when the peer has no
  address document; neither send queues.

## Reading, receipts, and reply threading

There is **no mark-read or read-receipt transaction in the core**. The inbox lifecycle (unread /
processed, receipts, retention) belongs to the consuming app, built on the storage hooks. What
the core does provide cross-side is:

- `$wire_id` — a stable id stamped on every message and file by the sender; the receiver's own
  message ids stay local to its inbox.
- `$reply_to` — an optional pointer (`$wire_id` + optional sentence index) that threads a reply
  to an earlier message on either side.
