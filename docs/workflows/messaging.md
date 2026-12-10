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

    SH->>S: send_message ($contact, $text, $reply_to?)
    Note over S: resolve_contact - mint fresh $wire_id
    alt peer address document present
        S->>P: receive_message ($text, $wire_id, $reply_to) - encrypted channel
        Note over S: on_message_sent hook (app storage)
        S-->>SH: $sent_to, $wire_id
        Note over P: check encrypted - sender from envelope $from -<br/>contact lookup gives $sender_name (NIL if unknown)
        Note over P: on_message_received hook - the app decides<br/>storage or rejection of an unknown sender
        P-->>PH: app-hook actions (store, notify)
    else degraded contact (no peer address document)
        Note over S: queue in deferred_msgs (cap 50 per contact)
        S->>P: request_contact_restore - see the contact-restore flow
        S-->>SH: $deferred TRUE, $queued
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

- **No queueing**: `send_file` to a degraded contact aborts fast with an explicit error instead
  of queueing bulk binary; a `send_message` to the same contact queues and drives the restore.

## Reading, receipts, and reply threading

There is **no mark-read or read-receipt transaction in the core**. The inbox lifecycle (unread /
processed, receipts, retention) belongs to the consuming app, built on the storage hooks. What
the core does provide cross-side is:

- `$wire_id` — a stable id stamped on every message and file by the sender; the receiver's own
  message ids stay local to its inbox.
- `$reply_to` — an optional pointer (`$wire_id` + optional sentence index) that threads a reply
  to an earlier message on either side.
