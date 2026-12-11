# Notifications

The notification path lets a **sender** wake a **recipient's** device without being able to
read anyone else's traffic. A recipient registers WebPush bindings with a notification
**service** and asks it to mint one **scoped token** per **contact row** — the pair (recipient
identity, sender identity on a sender principal), so two identities on one principal hold two
independent tokens; each row's remote identity receives only its own handout (`service cid + its
scoped token`). A sender posts with that token as a **bare signed
send** — the service is typically a packet it has never met — and the service validates the token,
checks the sender binding and the receive-mute flag, then hands the payload to its host, which
does the WebPush egress. There is **no reply leg**: an aborted post is invisible to the sender, so
a mute is unprobeable.

Traced from
[`a2a_notifications.mm`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/a2a_notifications.mm)
(`notify_register`, `notify_issue_tokens`, `export_notify_address`, `send_notification` →
`post_notification`, `notify_mark_read`, `notify_set_sender_muted`, `notify_rotate_token`,
`notify_revoke_contact_tokens`) and
[`a2a_notification_integration.mm`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/a2a_notification_integration.mm)
(`send_notify_address`, `delete_notify_address`, the post-send and row-removed middleware).

Every client operation names the recipient `$identity` and resolves `$contact` with the ordinary
contact rules (`name@<cid>` exact address, bare cid when unambiguous, else display name). The
token scope is the length-prefixed string `cid:len:sender_name:len:recipient_name`, so no name
content can make two rows share a scope. Removing a contact row deletes its stored handout and
revokes the row's tokens at every service the identity is registered with; the other rows on the
same principal are untouched.

## Register and issue per-contact tokens

The recipient registers over the encrypted channel (the service is a normal contact of the
recipient), then asks the service to mint a scoped token for each of its contact rows.

```mermaid
sequenceDiagram
    autonumber
    participant RH as Recipient host
    participant R as Recipient packet
    participant NS as Service packet
    participant NSH as Service host

    RH->>R: notify_register ($service, $bindings)
    R->>NS: register ($bindings) - encrypted channel
    Note over NS: store registration + WebPush bindings
    NS->>R: confirm_registration ($ok) - encrypted channel
    Note over R: registration confirmed (app state)

    RH->>R: notify_issue_tokens ($service, $identity, $contacts)
    R->>NS: issue_tokens ($senders = row scopes) - encrypted channel
    Note over NS: mint one scoped token per (recipient, row scope);<br/>idempotent, re-issue keeps the existing token
    NS->>R: confirm ($sender_tokens) - the per-contact map
    Note over R: my_notify_contact_tokens updated
```

## Hand a contact its notification address

The recipient exports the per-row handout and delivers it to that row's remote identity. The
integration's `send_notify_address ($service, $identity, $contact)` does this over the encrypted
contact channel, naming the row (`$from_name`, `$to_name`); the receiver stores it only under an
existing row of its own whose scope matches.

```mermaid
sequenceDiagram
    autonumber
    participant RH as Recipient host
    participant R as Recipient packet

    RH->>R: export_notify_address ($service, $identity, $contact)
    R-->>RH: $address (service cid + that row's scoped token)
    Note over RH: deliver $address to the contact out-of-band
```

## Send a notification

The sender holds the recipient's handout and posts a bare signed send naming the row. The
sender's packet refuses a handout not scoped to (`$identity`, `$to_name`); the service validates
and never replies.

```mermaid
sequenceDiagram
    autonumber
    participant SH as Sender host
    participant S as Sender packet
    participant NS as Service packet
    participant NSH as Service host
    participant Dev as Recipient device

    SH->>S: send_notification ($address, $payload, $identity, $to_name)
    S->>NS: post_notification ($token, $payload, $from_name, $to_name) - bare signed send
    Note over NS: validate in order - minted by THIS service, live index entry,<br/>row binding ($scope == row_scope($from, $from_name, $to_name)), byte-equality, not muted
    NS-->>NSH: $notify_agent (deliver payload to the recipient's bindings)
    NSH->>Dev: WebPush (aes128gcm + VAPID) to each stored binding
    Note over NS: no reply leg - an aborted post is invisible to the sender
```

## Read, mute, rotate, revoke

Runtime management from the recipient. Muting is a runtime flag only (the token is unchanged
across a mute/unmute cycle); rotation replaces one row's slot or all of them (a panic button);
revocation drops the index entry and the slot with no re-mint, so old handouts abort at the index
lookup.

```mermaid
sequenceDiagram
    autonumber
    participant RH as Recipient host
    participant R as Recipient packet
    participant NS as Service packet

    RH->>R: notify_mark_read ($service, $notif_ids)
    R->>NS: mark_read ($notif_ids)

    RH->>R: notify_set_sender_muted ($service, $identity, $contact, $muted)
    R->>NS: set_sender_muted ($sender = row scope, $muted)
    Note over NS: runtime-only; token unchanged

    RH->>R: notify_rotate_token ($service, $identity?, $contact?)
    R->>NS: rotate_token ($sender?) - one row's slot, or all (panic button)

    RH->>R: notify_revoke_contact_tokens ($service, $identity, $contacts)
    R->>NS: revoke_sender_tokens ($senders)
    Note over NS: delete index entry + slot, no re-mint;<br/>old handouts abort at the index lookup
```
