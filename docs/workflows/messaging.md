# Send & receive messages

The message path is the protocol's chokepoint: every text and file between contacts flows
through `send_message` / `handle_receive_e2e_message` (and their file twins). Message **storage is app-side**: the core validates,
resolves the sender, and hands the record to the app-injected hooks (`on_message_sent`,
`on_message_received`, …) wired at `a2a_messaging::init`.

Traced from [`a2a_messaging.mm`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/a2a_messaging.mm)
(`send_message`, `handle_receive_e2e_message`, `send_file`, `handle_receive_e2e_file`).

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
    alt peer address document with e2e bundle
        S->>P: receive_e2e_message (e2e envelope: $text, $wire_id, $reply_to, $from_agent, $to_agent)
        Note over S: on_message_sent hook (app storage)
        S-->>SH: $sent_to, $wire_id
        Note over P: known contact - authenticated decode - wire-13 body<br/>inbound check - $to_agent exposed and row<br/>(to_agent, sender, from_agent) exists
        alt check passes
            Note over P: on_message_received hook ($identity, $from_agent, $from_type)
            P-->>PH: app-hook actions (store, notify)
            P->>S: receive_receipt (delivered, both agent IDs)
        else check fails
            Note over P: commit (ratchet saved), no hook
            P->>S: receive_receipt (rejected, $code, both agent IDs)
        end
    else no peer address document
        Note over S: abort "Contact has no address document." - nothing sent
    else address document without e2e bundle
        Note over S: typed refusal $code no_e2e_bundle - nothing sent
    end
```

The inbound name is `::a2a_messaging::receive_e2e_message` (`receive_e2e_message_tx`). The first
message of a fresh pair establishes the session (a pre-key message); there is no plaintext box
path and no `::actor::` shim.

## File transfer

`send_file` mirrors `send_message` exactly — same `wire_id` namespace (a reply can point across
messages and files), same hook pattern (`on_file_sent` / `on_file_received`), and the inbound
rides `::a2a_messaging::receive_e2e_file` (`receive_e2e_file_tx`) over the same e2e session.
One deliberate difference:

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
