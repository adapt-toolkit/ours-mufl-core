// Shared ours messaging library.
//
// The contact + message wire path common to every ours client: identity
// profile (name/bio), invite generation/redemption, contact registry, the
// encrypted send/receive pair, and the export/import helpers for the shared
// state. Message STORAGE stays app-side — each consumer injects storage hooks
// via init (the agent keeps its inbox lifecycle, the messenger its per-contact
// history); this library handles wire + validation + contact resolution only.
//
// Routing: this library's transactions are addressed ::a2a_messaging::<name>;
// there are no ::actor:: delegating shims. Application data rides only the
// e2e session (wire 12, principal identities).
//
// The contact/identity state is deliberately non-hidden: consumers read it
// directly (list views, tests).
library a2a_messaging loads libraries
    address_document,
    address_document_types,
    key_utils,
    key_storage,
    current_transaction_info,
    encrypted_channel,
    e2e,
    a2a_versions,
    a2a_protocol,
    a2a_capabilities,
    version
    uses transactions
{
    // Network-visible inbound transaction names (embedded in what peers send).
    // All are LIBRARY-routed (no ::actor:: shims).
    // core 3.0 ephemeral-invite redeem legs. NEW surfaces (no legacy clients), so
    // both are LIBRARY-routed. leg 1 (responder->inviter) is a BARE send carrying a box; leg 3
    // (inviter->responder) is ALSO a bare boxed send (NOT encrypted_channel — the
    // box to the responder's kept ephemeral key is the confidentiality/integrity).
    // See submit_invite_response / complete_invite below.
    submit_invite_response_tx = "::a2a_messaging::submit_invite_response".
    complete_invite_tx        = "::a2a_messaging::complete_invite".
    // core 0.7.0 receipts inbound (LIBRARY-routed, new surface, no legacy
    // listeners; reachable only behind positive core.receipts.* caps).
    receive_receipt_tx         = "::a2a_messaging::receive_receipt".
    // AD refresh control: carries a freshly produced address document (the
    // re-key convergence leg and post-restore recovery push).
    readvertise_ad_tx          = "::a2a_messaging::readvertise_ad".
    capability_advertise_tx    = "::a2a_capabilities::advertise".
    capability_advertise_ack_tx = "::a2a_capabilities::advertise_ack".
    // APP-E2E: every application payload (message, file, removal notice) rides these
    // named boxes ($targ = the e2e_signed_message) over the e2e session.
    receive_e2e_message_tx     = "::a2a_messaging::receive_e2e_message".
    receive_e2e_file_tx        = "::a2a_messaging::receive_e2e_file".
    // core 0.11 (session self-heal): authenticated re-key request. Sent by the side whose
    // e2e DECODE failed (no_session / session_mismatch / tampered from an accepted contact —
    // the TRUE-loss signature: since persist-primary a normal restart RESUMES its sessions,
    // so this fires only when the persisted state was lost/rejected and the account was
    // re-minted, making my old advertised bundle stale) so the peer refreshes my AD and
    // the elected initiator re-establishes a fresh born-DR session, then redrives unacked.
    e2e_rekey_request_tx       = "::a2a_messaging::e2e_rekey_request".

    // Version stamp of the portable export blob. 2: principal identities (core
    // 1.0) — contact rows, per-row state, no pre-principal fields. A blob with
    // any other stamp is refused at import; there is no migration from 1.
    core_format_version = 2.
    // core 0.11 (session self-heal): give up re-sending an e2e_rekey_request for the SAME
    // dead session after this many decode failures (strictly per (cid, failed session_id);
    // cleared on the first successful decode from that cid). Low on purpose: one request
    // usually heals; the cap only bounds a lost-request retry, never a per-message storm.
    rekey_max_attempts = 3.
    // Exact per-contact protocol window shared by BOTH sides of at-least-once E2E
    // delivery: the sender retains at most this many unacknowledged sends and the
    // receiver retains exactly the same number of delivered wire IDs. One constant
    // makes it impossible for the redrive and dedup guarantees to silently diverge.
    redrive_window_cap = 50.
    // Inbound IDs are compatibility strings (older peers/tests use short labels), not
    // global_id values. Bound their `_strlen` character count after authenticated
    // decrypt so a fixed entry count also gives a bounded packet-state footprint.
    wire_id_max_chars = 128.
    // Age before the periodic sweep re-sends a stuck unacked message (no delivered
    // receipt). Covers a PRE-fix peer that silently rejected our sends and cannot ask
    // us to re-key (it heals once our boot-readvertise refreshed its copy of our AD),
    // and a lost receipt. Repeats are harmless: the receiver's delivered_wire dedup
    // re-acks without re-depositing, and the re-ack clears our buffer.
    redrive_min_age_seconds = 120.
    // Review #12 + ship-review major-4: per-sweep budgets — one txn re-driving 50×N
    // contacts (or emitting one expiry notify per contact across thousands) could hit
    // fuel/action limits and lose the WHOLE sweep, cyclically. A contact's queue is
    // capped at redrive_window_cap (50) < the crypto budget, so every contact is individually
    // processable; overflow defers the remainder to the (exported) cursor.
    // The crypto budget is DELIBERATELY denominated in CRYPTO OPERATIONS (each entry =
    // one e2e::encrypt_to = 1 ratchet encryption + 1 signature GENERATION; this path
    // performs zero sig-verifies), NOT in fuel: the fuel model undercounts fixed
    // crypto costs (cross-fleet finding), so a fuel number would be a weaker guard.
    // The action budget bounds emitted SEND/RET actions INCLUDING the per-contact
    // expiry notifies of the purge phase.
    redrive_sweep_max_entries = 100.
    redrive_sweep_max_actions = 250.
    // Data-at-rest bounds for the retained plaintext (review: a peer withholding
    // receipts must not pin our plaintext forever): total per-contact byte budget
    // (oldest dropped first; an entry alone above the budget is never retained),
    // and a hard TTL — the periodic sweep purges expired entries.
    unacked_max_bytes = 8388608.
    unacked_ttl_seconds = 172800.
    // Per-ENTRY byte ceiling for retained FILES ("f") — a large file body would bloat
    // the exported blob (data-at-rest) and one entry could evict the whole message
    // window. An oversized file is simply not retained (not auto-redriven; surfaced
    // by the send notify as usual — the app owns re-sending it after a heal).
    unacked_file_entry_max_bytes = 2097152.
    // Responder-side re-key throttle: minimum seconds between session rotations
    // served to one cid (see handle_e2e_rekey_request — requester-side rate-limit
    // alone does not bound a misbehaving authenticated contact).
    rekey_min_interval_seconds = 30.
    // Review #9: the rekey_served attempts cap used to be PERMANENT (until restart) —
    // a peer that legitimately needed >5 rotations over a long uptime was stalled
    // forever. Entries older than this window are treated as expired: a fresh budget.
    rekey_served_reset_seconds = 3600.


    // ---- shared packet state ---------------------------------------------
    // The display name peers see for me (set via set_my_name).
    my_name is str = "".
    // My profile bio (free-text, self-asserted; carried in role invites).
    my_bio is str = "".
    // My LOCAL operating contract. Adopted as the bound agent's persona ONLY with
    // the user's explicit consent (never silently). NEVER carried in invites.
    my_persona is str = "".
    // EXPOSED identities of this principal: identity name -> actor type. An
    // identity is written here by expose_identity at its first ADAPT operation and
    // stays until remove_identity. Only exposed names can mint or redeem invites.
    // The actor type is free-form descriptive metadata stored exactly as given —
    // there is no type registry and nothing authorizes off it.
    exposed_identities is (str ->> str) = (,).
    // Known contacts, keyed by their container id.
    contacts is (global_id ->> a2a_protocol::contact_t) = (,).
    // core 0.5.0: passively learned peer wire dialects + capability ids
    // (SPEC §3/§4). Written on every inbound that carries version evidence
    // (last-seen wins); absent = nothing learned, 0 = pre-0.5 peer. $pv is
    // peer-asserted — these gate send-side feature selection and diagnostics,
    // NEVER authz (REG-6). Both maps are additive in the export blob and
    // guarded on import (pre-0.5 exports import unchanged).
    contact_pv is (global_id ->> int) = (,).
    contact_caps is (global_id ->> str[]) = (,).
    // Command catalogs, one per name (C5). JSON is validated and serialized by
    // the SDK; core stores and forwards it opaquely under the payload limits.
    // Own catalogs are keyed by local identity name; a peer's catalogs by
    // (peer principal, remote name). A peer only ever receives the catalogs of
    // my names it holds a contact row with.
    metadef contact_catalog_key_t: ($peer -> global_id, $remote -> str).
    self_command_catalog is (str ->> a2a_protocol::command_catalog_json_t) = (,).
    contact_command_catalog is (contact_catalog_key_t ->> a2a_protocol::command_catalog_json_t) = (,).
    // ACK-confirmed capability fingerprint per contact. A missing/stale entry
    // is retried by reconcile_advertise; v11 peers use the same ACK as positive
    // delivery proof for the additive command-catalog snapshot.
    contact_advertised_caps is (global_id ->> str) = (,).
    // core 3.0: invites I generated, keyed by invite id. Holds the NON-secret
    // per-invite material — the assigned contact name ("" = none), the ephemeral
    // encryption PUBLIC key shipped in the slim invite, and the crypto scheme id.
    // The matching ephemeral PRIVATE key lives in the hidden pending_invite_keys
    // store and is consumed together on first redeem. Public-invite pairs are the
    // sole exception to its transient/export boundary: export_core_state carries
    // them inside the authenticated identity-state blob so posted public invites
    // survive restart; one-time invite keys remain transient.
    // core 0.13: $mode makes the one-time-vs-public distinction EXPLICIT and
    // INVITER-SIDE-AUTHORITATIVE. It is nullable purely for import compatibility
    // (a pre-0.13 record has no such field) and a NIL reads as one-time — the
    // safe default, because treating every legacy invite as reusable would turn
    // it into a bearer credential that never expires. A present value is the
    // closed invite_mode_t enum. See invite_mode_one_time / invite_mode_public
    // in a2a_protocol.
    // NOTE the mode lives HERE, in the inviter's own state, not (only) in the
    // blob: the reuse decision at leg 2 is read from this record, never from
    // anything the redeemer sends, so a redeemer cannot promote a one-time
    // invite to reusable by editing the copy it holds.
    // $local: the exposed identity that minted the invite (it answers leg 1).
    metadef pending_invite_t: ($local -> str, $assigned -> str, $eph_pub -> publickey_encrypt, $scheme -> int, $mode -> a2a_protocol::invite_mode_t+, $created -> time+).
    pending_invites is (global_id ->> pending_invite_t) = (,).
    // CONTACT ROWS (v3 §9.2-9.4, delta D-3.1). One row per identity relation:
    // (my exposed identity, peer principal cid, remote identity name). `contacts`
    // above is the PEER-PRINCIPAL record (one per peer cid; its $name is a label
    // only) and lives exactly as long as at least one row references that peer.
    // Row display names are unique PER LOCAL IDENTITY. $type is the remote
    // identity's free-form actor type. $origin is HOW the row entered my book —
    // pure provenance for a later trust layer; nothing in this core reads it.
    // Exported; import requires every row's $local exposed and its peer present.
    metadef name_contact_key_t: ($local -> str, $peer -> global_id, $remote -> str).
    metadef name_contact_t: ($name -> str, $type -> str, $origin -> a2a_protocol::contact_origin_t).
    name_contacts is (name_contact_key_t ->> name_contact_t) = (,).
    // Read view of one row (list_contacts / list_contact_origins).
    metadef contact_row_t: ($identity -> str, $name -> str, $peer -> global_id, $remote -> str, $type -> str, $origin -> a2a_protocol::contact_origin_t).
    // core 3.0: responder-side pending redemptions, keyed by invite id — who I am
    // redeeming, so leg 3 (complete_invite) can name the contact and pin the
    // expected inviter cid. No secrets; transient (not exported — outstanding
    // invites do not survive a restart; see the 3.0 release note).
    // $mode (core 0.13, nullable for pre-0.13 in-flight records): the invite mode as
    // ADVERTISED by the blob I redeemed, carried here so leg 3 can record symmetric
    // provenance ("I got in through a publicly posted invite"). Advisory metadata
    // only — the responder cannot verify the inviter's claim, and nothing gates on it.
    // $local: my exposed identity that redeems. $inviter_name/$inviter_type: the
    // blob's $l/$t, which leg 3 must repeat exactly.
    // KEYED BY A PER-REDEMPTION ATTEMPT ID (fresh _new_id in add_contact), not by
    // the invite id: several local identities may redeem the SAME reusable public
    // invite concurrently, and each attempt must keep its own identity, eph key and
    // completion. Leg 1 carries $attempt; the inviter echoes it in leg 3's envelope.
    metadef pending_redemption_t: ($invite_id -> global_id, $local -> str, $inviter_cid -> global_id, $inviter_name -> str, $inviter_type -> str, $custom_name -> str, $mode -> a2a_protocol::invite_mode_t+).
    pending_redemptions is (global_id ->> pending_redemption_t) = (,).
    // ---- core 0.11: e2e session self-heal (restart desync recovery) --------
    // Re-key request rate-limit ledger, keyed by cid. Strictly per (cid, failed
    // session_id): a broker backlog of N messages on one dead session produces at
    // most rekey_max_attempts requests, and a NEW dead session gets a fresh budget.
    // Cleared on the first successful decode from the cid (the pair healed).
    // NOT exported: worst case after a restart is one duplicate request (idempotent).
    metadef rekey_state_t: ($session_id -> bin, $attempts -> int, $updated -> time).
    rekey_pending is (global_id ->> rekey_state_t) = (,).
    // Unacknowledged e2e app sends (no delivered/read receipt yet), keyed by cid —
    // the redrive source that turns "session healed" into "the message still reached
    // the receiver's inbox". Holds the serialized INNER app body ($text/$wire_id/...):
    // the SAME plaintext class the exported inbox already persists at rest, never key
    // material (INV-4 untouched — no session pickle here). Bounded (redrive_window_cap,
    // oldest-first drop); entries clear on delivered/read receipt; EXPORTED so a
    // sender-side restart (offline-pair case) does not lose undelivered messages.
    // $kind: "m" (message, redriven as receive_e2e_message_tx) | "f" (file,
    // redriven as receive_e2e_file_tx) — files silently lost on restart are the
    // owner's primary case too, so BOTH app payload kinds retain (review fix).
    // $k: names_key of the named operation (sending identity, receiving identity);
    // only a receipt naming that same operation clears the entry.
    metadef unacked_entry_t: ($kind -> str, $wire_id -> str, $inner -> bin, $date -> time, $k -> str+).
    unacked_e2e is (global_id ->> unacked_entry_t[]) = (,).
    // Responder-side re-key ledger, keyed STRICTLY by cid (review: never key the
    // budget by attacker-controlled fields like the claimed session id). $attempts
    // caps total served rotations between successful decodes from that cid (the
    // ledger clears when the pair provably healed); $updated drives the cooldown.
    // Transient, not exported — worst case after restart is one extra rotation.
    metadef rekey_served_t: ($attempts -> int, $updated -> time).
    rekey_served is (global_id ->> rekey_served_t) = (,).
    rekey_served_max = 5.
    // Review #9: responder-side AD-response cooldown — its OWN ledger. The old check
    // read rekey_served, which only maybe_init_rekey writes, so the NON-initiator
    // responder had no cooldown: every authenticated rekey_request minted a fresh
    // signed AD + save. Transient (not exported): worst case after restart is one
    // extra readvertise.
    ad_response_last is (global_id ->> time) = (,).
    // Review #12 + ship-review major-4: resume point for the budgeted sweep, covering
    // BOTH phases (TTL purge and redrive). EXPORTED: a deployment that only ever runs
    // boot sweeps (short-lived daemons) would otherwise re-scan the same prefix every
    // boot and starve the tail forever. A sweep-txn failure rolls the cursor back with
    // everything else, so a retried sweep resumes from the last COMMITTED position.
    redrive_sweep_cursor is global_id+ = NIL.
    // Recently DELIVERED inbound wire_ids per contact — the receive-side dedup for the
    // at-least-once redrive: a re-delivered wire_id re-acks (delivered receipt, so the
    // sender's buffer clears) but never re-deposits into the inbox. EXPORTED (tiny):
    // the inbox it guards is persisted too, so the guard must survive the same restarts.
    // Retention is bounded by BOTH the sender's redrive TTL and the shared redrive
    // window. The newest 50 accepted IDs are the intentional protocol guarantee:
    // every send the peer can still retain for redrive remains deduplicated here.
    // IDs older than that count window are outside the redrivable/deduplicated promise.
    // $k: names_key of the delivered operation; a duplicate is recognised only for
    // the same named operation.
    metadef delivered_entry_t: ($w -> str, $d -> time, $k -> str+).
    delivered_wire is (global_id ->> delivered_entry_t[]) = (,).
    // Peer address documents, captured when a contact is established. Self-
    // signed, code-independent, and seed-stable: import_core_state replays
    // them through address_document::process_address_document so encrypted
    // channels survive a code upgrade with no re-handshake. Only peer PUBLIC
    // keys travel here, never secrets.
    peer_ads is (global_id ->> address_document_types::t_address_document) = (,).

    hidden
    {
        // core 0.11 persist hardening (finding C redo): the $e2e_sessions blob from the
        // boot import is PARKED here UNVALIDATED and UNASSIGNED — validation happens in
        // the dedicated commit_e2e_restore transaction, where a corrupt pickle's hard
        // BAD_PICKLE error fails that txn alone (atomic rollback, nothing assigned) and
        // the host observes an identity-scoped failure. Transient boot state: NOT
        // exported (the source blob is still on disk; a crash between import and commit
        // simply re-stages on the next boot).
        e2e_restore_staged is ( $v -> int, $account -> bin+, $sessions -> (global_id ->> bin)+ )+ = NIL.

        // core 0.12 (2b auto-advertise): the wire_version + a fingerprint of my self cap-id
        // set captured at the LAST reconcile_advertise. Persisted so a post-upgrade boot
        // NOTICES a version/cap change and re-advertises to peers exactly once — the
        // core owns the trigger.
        // 0/"" = never reconciled (⇒ the first reconcile after any boot advertises).
        advertised_pv is int = 0.
        advertised_caps is str = "".

        // core 3.0: per-outstanding-invite ephemeral PRIVATE keys, keyed by invite id.
        // hidden ⇒ only this library mutates it and management/listing surfaces cannot
        // expose it. One-time entries are never exported. The public-only projection is
        // carried by export_core_state under the same authenticated identity-state
        // boundary as other local key/session material, and restored as an exact pair.
        // Consumed (deleted) together with pending_invites[id] on one-time redemption.
        pending_invite_keys is (global_id ->> secretkey_encrypt) = (,).

        // core 3.0: RESPONDER-side per-redemption ephemeral PRIVATE keys, keyed by
        // invite id. The responder keeps its leg-1 ephemeral private key here so it
        // can OPEN the inviter's leg-3 reply (which is a bare send boxed to the
        // responder's ephemeral PUBLIC key — leg 3 cannot ride encrypted_channel
        // because the responder has not registered the inviter yet, and the stdlib
        // never exposes a raw long-term encryption privkey to box against instead).
        // Same INV-4 treatment as pending_invite_keys: hidden AND never exported;
        // consumed with pending_redemptions[attempt] on the leg-3 completion. Keyed
        // by the per-redemption ATTEMPT id, like pending_redemptions.
        pending_redemption_keys is (global_id ->> secretkey_encrypt) = (,).


        _read_or_abort is (bin->any) = fn (_: bin) { abort "_read_or_abort is unset in a2a_messaging (call a2a_messaging::init)." when TRUE. }

        // App-injected storage hooks. Each receives one record and returns the
        // transaction actions to append (storage writes + notify/save actions).
        //
        // on_message_received ($sender_id, $sender_name, $text, $date,
        //   $wire_id, $reply_to):
        //   $sender_name is NIL when the sender is NOT a known contact — the
        //   app decides what an unknown sender means (the agent checks its
        //   pending-introduction queue; a plain client aborts). $wire_id is the
        //   message's stable cross-side id ("" from pre-1.4 senders) and
        //   $reply_to is its optional reply pointer (NIL when not a reply).
        on_message_received is (any -> transaction::action::type[]) = fn (_: any) -> transaction::action::type[] { abort "on_message_received hook is unset in a2a_messaging (call a2a_messaging::init)." when TRUE. return []. }
        // on_message_sent ($target_id, $text, $date, $wire_id, $reply_to):
        //   fired after the wire send is queued (agent: no-op; messenger:
        //   append "out" history, keyed by $wire_id so a peer's reply pointer
        //   resolves back to it). $reply_to is NIL unless this send is a reply.
        on_message_sent is (any -> transaction::action::type[]) = fn (_: any) -> transaction::action::type[] { abort "on_message_sent hook is unset in a2a_messaging (call a2a_messaging::init)." when TRUE. return []. }
        // on_contact_removed ($container_id): fired after a contact is dropped
        //   (agent: no-op; messenger: delete that contact's history).
        on_contact_removed is (any -> transaction::action::type[]) = fn (_: any) -> transaction::action::type[] { abort "on_contact_removed hook is unset in a2a_messaging (call a2a_messaging::init)." when TRUE. return []. }
        // on_file_received ($sender_id, $sender_name, $filename, $mime, $data,
        //   $date, $wire_id, $reply_to): the file analogue of on_message_received.
        //   $sender_name is NIL for an unknown sender; $mime is "" when omitted;
        //   $wire_id shares the message namespace; $reply_to is NIL unless a reply.
        on_file_received is (any -> transaction::action::type[]) = fn (_: any) -> transaction::action::type[] { abort "on_file_received hook is unset in a2a_messaging (call a2a_messaging::init)." when TRUE. return []. }
        // on_file_sent ($target_id, $filename, $mime, $data, $date, $wire_id,
        //   $reply_to): fired after the wire send is queued (agent: no-op;
        //   messenger: append an outgoing file history entry keyed by $wire_id).
        on_file_sent is (any -> transaction::action::type[]) = fn (_: any) -> transaction::action::type[] { abort "on_file_sent hook is unset in a2a_messaging (call a2a_messaging::init)." when TRUE. return []. }
        // on_receipt_received ($sender_id, $kind "delivered"|"read", $wire_ids
        //   str[], $date time+): a peer confirmed delivery/read of messages we
        //   sent (core 0.7.0 receipts). DEFAULT NO-OP — receipts are best-effort
        //   UX, never load-bearing; an app that doesn't wire the hook silently
        //   drops them. Hook contract (normative): application is MONOTONIC per
        //   (peer, wire_id) on unknown < sent < delivered < read — duplicates
        //   and out-of-order arrivals collapse to no-ops.
        on_receipt_received is (any -> transaction::action::type[]) = fn (_: any) -> transaction::action::type[] { return []. }
    }

    init = fn (_:(
        $_read_or_abort -> read: (bin->any),
        $on_message_received -> received_cb: (any -> transaction::action::type[]),
        $on_message_sent -> sent_cb: (any -> transaction::action::type[]),
        $on_contact_removed -> removed_cb: (any -> transaction::action::type[]),
        $on_file_received -> file_received_cb: (any -> transaction::action::type[]),
        $on_file_sent -> file_sent_cb: (any -> transaction::action::type[]),
        // core 0.7.0, OPTIONAL (absent from pre-0.7 callers): receipt consumer.
        $on_receipt_received -> receipt_cb: (any -> transaction::action::type[])+
    ))
    {
        _read_or_abort -> read.
        on_message_received -> received_cb.
        on_message_sent -> sent_cb.
        on_contact_removed -> removed_cb.
        on_file_received -> file_received_cb.
        on_file_sent -> file_sent_cb.
        if receipt_cb != NIL { on_receipt_received -> receipt_cb?. }
    }

    // ---- shared action builders -------------------------------------------
    // Signal the host to persist the packet. Only emitted at the end of a
    // complete procedure — intermediate states (e.g. channel handshake) are
    // never saved, so a crash mid-handshake restores to the last stable point.
    fn _save_state (_) = (transaction::action::return_data ($kind -> $save_state)).
    fn _return_data (payload: any) = (transaction::action::return_data ($kind -> $data, $payload -> payload)).
    fn _notify_agent (payload: any) = (transaction::action::return_data ($kind -> $notify_agent, $payload -> payload)).

    // ---- contact rows: naming, registration, resolution -----------------------
    fn row_key_eq (a: name_contact_key_t, b: name_contact_key_t) -> bool
    {
        return (a $local) == (b $local) && (a $peer) == (b $peer) && (a $remote) == (b $remote).
    }

    // The exact address of a row: "remote@<peer cid>".
    fn row_address (k: name_contact_key_t) -> str { return (k $remote) + "@" + (_str (k $peer)). }

    fn row_listing (keys: name_contact_key_t[]) -> str
    {
        listing is str = "".
        sc keys -- ( -> k)
        {
            if listing != "" { listing -> listing + ", ". }
            listing -> listing + (row_address k).
        }
        return listing.
    }

    // The row of `local` (other than `self_key`) whose display name is `want`, if any.
    fn row_name_holder (local: str, want: str, self_key: name_contact_key_t+) -> name_contact_key_t+
    {
        holder is name_contact_key_t+ = NIL.
        sc name_contacts -- (k -> r) ?? holder == NIL && (k $local) == local && (r $name) == want
        {
            is_self is bool = FALSE.
            if self_key != NIL { is_self -> row_key_eq k (self_key?). }
            if is_self != TRUE { holder -> k. }
        }
        return holder.
    }

    // Display names are unique PER LOCAL IDENTITY. `want` when no other row of
    // `local` holds it, else the lowest free ordinal suffix ("want 1", "want 2",
    // … — an existing literal "want 1" is skipped, never clobbered). $taken_by is
    // the row that forced the suffix. The scan is bounded by the row count
    // (pigeonhole), with a defensive fallback past the last candidate.
    fn allocate_row_name (local: str, want: str) -> ($name -> str, $taken_by -> name_contact_key_t+)
    {
        taken_by = row_name_holder local want NIL.
        if taken_by == NIL { return ($name -> want, $taken_by -> NIL). }
        assigned is str = "".
        n is int = 1.
        sc name_contacts -- ( -> ) ?? assigned == ""
        {
            cand = want + " " + (_str n).
            if (row_name_holder local cand NIL) == NIL { assigned -> cand. }
            n -> n + 1.
        }
        if assigned == "" { assigned -> want + " " + (_str n). }
        return ($name -> assigned, $taken_by -> taken_by).
    }

    // The collision warning every registration that took a suffix emits: both
    // rows' addresses and the repair tool (the clean name stays with the first
    // arrival).
    fn collision_actions (key: name_contact_key_t, want: str, assigned: str, taken_by: name_contact_key_t) -> transaction::action::type[]
    {
        return [
            _notify_agent (
                $event -> $contact_name_collision,
                $identity -> (key $local),
                $desired -> want,
                $assigned -> assigned,
                $existing_container_id -> (taken_by $peer),
                $existing_remote_name -> (taken_by $remote),
                $container_id -> (key $peer),
                $remote_name -> (key $remote),
                $message -> "Contact name \"" + want + "\" of identity \"" + (key $local) + "\" is already held by contact " + (row_address taken_by) + "; the new contact " + (row_address key) + " was registered as \"" + assigned + "\". Rename either with rename_contact."
            )
        ].
    }

    // THE one gate every contact registration goes through: every write site
    // routes here. Idempotent on an existing row (re-registration NEVER renames,
    // never duplicates, never rewrites provenance; the stored name is returned).
    // A new row gets `desired` (falling back to the remote name, then the peer
    // cid) or, on a collision within `local`, the lowest free ordinal suffix —
    // NEVER a refusal: by the time a collision is visible the remote invite is
    // already consumed. Creates the peer-principal record (labelled with this
    // row's name) when it is the peer's first row. The CALLER emits _save_state.
    fn register_row (local: str, peer: global_id, remote: str, remote_type: str, desired: str, origin: a2a_protocol::contact_origin_t) -> ($name -> str, $actions -> transaction::action::type[])
    {
        none is transaction::action::type[] = [].
        key is name_contact_key_t = ($local -> local, $peer -> peer, $remote -> remote).
        existing = name_contacts key.
        if existing != NIL { return ($name -> (existing? $name), $actions -> none). }
        want is str = desired.
        if want == "" { want -> remote. }
        if want == "" { want -> _str peer. }
        alloc = allocate_row_name local want.
        name_contacts key -> ($name -> (alloc $name), $type -> remote_type, $origin -> origin).
        if (contacts peer) == NIL { contacts peer -> ($name -> (alloc $name), $container_id -> peer). }
        if (alloc $taken_by) == NIL { return ($name -> (alloc $name), $actions -> none). }
        return ($name -> (alloc $name), $actions -> collision_actions key want (alloc $name) ((alloc $taken_by)?)).
    }

    // Container ids compare case-insensitively (a 64-hex CID may be typed in any case).
    fn cid_text_eq (cid: global_id, text: str) -> bool
    {
        return (_str_to_lower (_str cid)) == (_str_to_lower text).
    }

    // Exactly 64 hex digits (any case) — the CID syntax.
    hex_digits = "0123456789abcdef".
    hex64_positions = [0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49,50,51,52,53,54,55,56,57,58,59,60,61,62,63].
    fn is_hex64 (text: str) -> bool
    {
        if (_strlen text) != 64 { return FALSE. }
        lower = _str_to_lower text.
        ok is bool = TRUE.
        sc hex64_positions -- ( -> k) ?? ok
        {
            if (_str_find hex_digits (_str_left (_str_right lower (64 - k)) 1) 0) < 0 { ok -> FALSE. }
        }
        return ok.
    }

    // Split an explicit address "name@<64-hex CID>" (parsed on the LAST '@': a valid
    // CID part holds no '@', so it is exactly the last 64 characters after a final
    // '@'). NIL unless the name part is non-empty and the CID part is valid hex.
    fn split_address (ref: str) -> ($remote -> str, $cid -> str)+
    {
        n = _strlen ref.
        if n < 66 { return NIL. }
        if (_str_left (_str_right ref 65) 1) != "@" { return NIL. }
        cid_part = _str_right ref 64.
        if (is_hex64 cid_part) != TRUE { return NIL. }
        return ($remote -> (_str_left ref (n - 65)), $cid -> cid_part).
    }

    // Resolve a contact reference among the rows of ONE local identity (v3 §7.1).
    // The SYNTAX decides the form, and a recognised form is never reinterpreted:
    //   1. a valid explicit "remote@<64-hex CID>" selects that address exactly
    //      (CID any case), else NO_SUCH_CONTACT;
    //   2. a valid bare 64-hex CID must match exactly one row of that identity,
    //      else AMBIGUOUS_DESTINATION (several) or NO_SUCH_CONTACT (none);
    //   3. anything else is a display name (unique per identity).
    // A display alias therefore can never capture an address or a CID.
    fn resolve_contact (identity: str, ref: str) -> name_contact_key_t
    {
        addr = split_address ref.
        if addr != NIL
        {
            exact is name_contact_key_t+ = NIL.
            sc name_contacts -- (k -> ) ?? exact == NIL && (k $local) == identity && (k $remote) == ((addr?) $remote) && (cid_text_eq (k $peer) ((addr?) $cid))
            {
                exact -> k.
            }
            abort "NO_SUCH_CONTACT: identity \"" + identity + "\" has no contact " + ref + "." when exact == NIL.
            return exact?.
        }
        if is_hex64 ref
        {
            cid_hits is name_contact_key_t[] = [].
            sc name_contacts -- (k -> ) ?? (k $local) == identity && (cid_text_eq (k $peer) ref) { cid_hits (_count cid_hits|) -> k. }
            abort "NO_SUCH_CONTACT: identity \"" + identity + "\" has no contact on " + ref + "." when (_count cid_hits|) == 0.
            abort "AMBIGUOUS_DESTINATION: \"" + ref + "\" matches " + (_str (_count cid_hits|)) + " contacts of identity \"" + identity + "\": " + (row_listing cid_hits) + ". Address one as name@<CID>." when (_count cid_hits|) > 1.
            return (cid_hits 0)?.
        }
        hits is name_contact_key_t[] = [].
        sc name_contacts -- (k -> r) ?? (k $local) == identity && (r $name) == ref { hits (_count hits|) -> k. }
        n = _count hits|.
        abort "NO_SUCH_CONTACT: identity \"" + identity + "\" has no contact \"" + ref + "\"." when n == 0.
        abort "AMBIGUOUS_DESTINATION: \"" + ref + "\" matches " + (_str n) + " contacts of identity \"" + identity + "\": " + (row_listing hits) + ". Address one as name@<CID>." when n > 1.
        return (hits 0)?.
    }

    // INTERIM peer-level resolution (until C4 gives the send paths an $identity),
    // same syntax-decided forms as resolve_contact but across all identities: a
    // valid "remote@<CID>" naming a row, else NO_SUCH_CONTACT; a valid bare CID with
    // a peer record (any case), else NO_SUCH_CONTACT; otherwise a display name whose
    // rows all reference ONE peer (rows that differ only by local identity share the
    // peer and its session, so they are not ambiguous).
    fn resolve_peer (ref: str) -> global_id
    {
        addr = split_address ref.
        if addr != NIL
        {
            apeer is global_id+ = NIL.
            sc name_contacts -- (k -> ) ?? apeer == NIL && (k $remote) == ((addr?) $remote) && (cid_text_eq (k $peer) ((addr?) $cid)) { apeer -> (k $peer). }
            abort "NO_SUCH_CONTACT: no contact " + ref + "." when apeer == NIL.
            return apeer?.
        }
        if is_hex64 ref
        {
            cid_match is global_id+ = NIL.
            sc contacts -- (cid -> ) ?? cid_match == NIL && (cid_text_eq cid ref) { cid_match -> cid. }
            abort "NO_SUCH_CONTACT: no contact on " + ref + "." when cid_match == NIL.
            return cid_match?.
        }
        hits is name_contact_key_t[] = [].
        peers is global_id[] = [].
        sc name_contacts -- (k -> r) ?? (r $name) == ref
        {
            hits (_count hits|) -> k.
            seen is bool = FALSE.
            sc peers -- ( -> pc) ?? pc == (k $peer) { seen -> TRUE. }
            if seen != TRUE { peers (_count peers|) -> (k $peer). }
        }
        abort "NO_SUCH_CONTACT: no contact \"" + ref + "\"." when (_count hits|) == 0.
        abort "AMBIGUOUS_DESTINATION: \"" + ref + "\" matches contacts on " + (_str (_count peers|)) + " different peers: " + (row_listing hits) + ". Address one as name@<CID>." when (_count peers|) > 1.
        return (peers 0)?.
    }

    // ---- user transactions --------------------------------------------------

    trn set_my_name _:($name -> name: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        my_name -> name.
        return transaction::success [
            _return_data ($name -> name),
            _save_state NIL
        ].
    }

    trn set_my_bio _:($bio -> bio: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        my_bio -> bio.
        return transaction::success [
            _return_data ($bio -> bio),
            _save_state NIL
        ].
    }

    trn set_my_persona _:($persona -> persona: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        my_persona -> persona.
        return transaction::success [
            _return_data ($persona -> persona),
            _save_state NIL
        ].
    }

    // ---- shared identity-bundle helpers (invite legs + re-key) ----
    // My identity bundle payload fields: my current AD (always carries the e2e
    // bundle). The caller appends its own correlation id and _write's the record.
    fn my_identity_bundle_fields (_) -> ($ad -> address_document_types::t_address_document)
    {
        return ($ad -> address_document::get_my_address_document()).
    }

    // Does the peer's cached AD carry an AD v2 $e2e_bundle (adapt owns the type
    // and populates it via process_address_document)? Read via `as any` so this
    // compiles against a pre-v2 address_document type and lights up once adapt's
    // AD v2 lands. NIL/absent -> FALSE (no bundle -> cannot establish a session).
    fn peer_has_e2e_bundle (cid: global_id) -> bool
    {
        ad = peer_ads cid.
        if ad == NIL { return FALSE. }
        return (((ad?) as any) $identity $e2e_bundle) != NIL.
    }

    // Send-side APP-DATA routing (v12, spec §5.6). Every application payload rides
    // the e2e session; there is no legacy box path and no migration. The only
    // non-e2e verdict is a typed refusal for a peer whose verified address document
    // carries no e2e bundle (a v12 peer cannot produce one; kept fail-closed).
    //   "e2e"           -> app data rides the e2e session (lazily established)
    //   "no_e2e_bundle" -> typed refusal, never a silent box
    fn e2e_route (cid: global_id) -> str
    {
        if peer_has_e2e_bundle cid { return "e2e". }
        return "no_e2e_bundle".
    }

    // ---- re-key election helpers ---------------------------------------------
    // Deterministic total order on the hex container ids. MUFL '<' is lexicographic
    // on strings (pinned in tests/mufl_semantics), which is a total order — both
    // sides compute the same answer from the pinned cids (§5.9-2: any deterministic
    // shared order works). Used ONLY to elect exactly one proposer; never authz.
    fn str_lt (a: str, b: str) -> bool { return a < b. }

    // Re-key needs exactly one session minter: the LOWER cid initiates.
    // Stable across restarts/imports — both sides derive it from the pinned ids,
    // so no tie-breaking state is ever needed.
    fn rekey_initiator (peer: global_id) -> bool
    { return str_lt (_str (_get_container_id())) (_str peer). }

    // My freshly produced address document (current e2e bundle), for re-key signals.
    fn my_identity_bundle_fields_fresh (_) -> ($ad -> address_document_types::t_address_document)
    {
        return ($ad -> address_document::produce_my_address_document()).
    }

    // core 0.11 self-heal TRIGGER (receive side of a failed decode). A decode failure with
    // one of the desync codes from an ACCEPTED e2e contact means the pair's session views
    // diverged. Since persist-primary a clean restart RESUMES the live sessions, so this is
    // the TRUE-loss path (state lost/rejected → account re-minted, sessions gone): the peer
    // sends olm_type=1 on a session I no longer hold, or its fresh pre-key carries an ik my
    // stored peer_ads predates. The message itself is undecryptable forever — recovery =
    // tell the peer, authenticated, to re-key AND to refresh my AD (my re-minted account
    // makes my previously advertised e2e_bundle stale). Rate-limited per (cid, session_id).
    fn rekey_desync_code (code: str) -> bool
    {
        return code == "no_session" || code == "session_mismatch" || code == "tampered".
    }
    // Unambiguous key of a named operation (sending identity, receiving identity):
    // decimal length prefixes, so no name content can make two pairs collide.
    fn names_key (from_name: str, to_name: str) -> str
    {
        return (_str (_strlen from_name)) + ":" + from_name + ":" + (_str (_strlen to_name)) + ":" + to_name.
    }
    // A wire string field, or "" when absent or not a string.
    fn opt_name (v: any) -> str
    {
        if v != NIL && (_typeof v) == "STRING" { return v safe str. }
        return "".
    }

    // Retain an outbound e2e app send until its delivered/read receipt (redrive source).
    // Bounded three ways, never an abort: entry count (redrive_window_cap, oldest first),
    // per-contact bytes (unacked_max_bytes — an entry alone above the budget is not
    // retained at all), and age (unacked_ttl_seconds, purged by the periodic sweep).
    // Typed retention result (review #7): the caller must SURFACE what the redrive
    // guarantee actually covers. $retained FALSE = this send exceeded its byte budget
    // and will NOT auto-resend on a lost session; $evicted = wire_ids of OLDER sends
    // shed to admit this one (their at-least-once guarantee just ended) — never a
    // silent drop.
    fn unacked_note (cid: global_id, kind: str, wire_id: str, inner: bin, date: time, key: str)
        -> ( $retained -> bool, $evicted -> str[] )
    {
        new_len = _binlen inner.
        entry_cap is int = unacked_max_bytes.
        if kind == "f" { entry_cap -> unacked_file_entry_max_bytes. }
        if new_len > entry_cap { return ( $retained -> FALSE, $evicted -> [] ). }
        evicted is str[] = [].
        q0 = unacked_e2e cid.
        kept is unacked_entry_t[] = [].
        if q0 != NIL
        {
            // Totals INCLUDING the new entry, then shed oldest-first until both
            // budgets (count, bytes) hold; copy the surviving suffix in order.
            total is int = new_len.
            cnt is int = 1.
            sc q0? -- ( -> ent) { total -> total + (_binlen (ent $inner)).  cnt -> cnt + 1. }
            drop is int = 0.
            sc q0? -- ( -> ent)
            {
                if cnt > redrive_window_cap || total > unacked_max_bytes
                {
                    total -> total - (_binlen (ent $inner)).
                    cnt -> cnt - 1.
                    drop -> drop + 1.
                    evicted (_count evicted|) -> (ent $wire_id).
                }
            }
            i is int = 0.
            sc q0? -- ( -> ent) { if i >= drop { kept (_count kept|) -> ent. }  i -> i + 1. }
        }
        kept (_count kept|) -> ($kind -> kind, $wire_id -> wire_id, $inner -> inner, $date -> date, $k -> key).
        unacked_e2e cid -> kept.
        return ( $retained -> TRUE, $evicted -> evicted ).
    }
    // Deterministic normalization shared by runtime mutation and import. First remove
    // entries outside the sender's redrive TTL, preserving order, then retain only the
    // newest `cap` entries. Runtime passes cap-1 before appending; import passes cap.
    fn delivered_normalize (q0: delivered_entry_t[], now: time, cap: int) -> delivered_entry_t[]
    {
        aged is delivered_entry_t[] = [].
        sc q0 -- ( -> e)
        { if (_substract_seconds now (e $d)) <= unacked_ttl_seconds { aged (_count aged|) -> e. } }
        skip is int = (_count aged|) - cap.
        if skip < 0 { skip -> 0. }
        q is delivered_entry_t[] = [].
        i is int = 0.
        sc aged -- ( -> e) { if i >= skip { q (_count q|) -> e. }  i -> i + 1. }
        return q.
    }
    // Every authenticated ingress normalizes BEFORE membership: expired IDs are no
    // longer duplicates, and even a duplicate re-ack shrinks legacy oversized state.
    fn wire_seen (cid: global_id, wire_id: str, key: str) -> bool
    {
        q0 = delivered_wire cid.
        if q0 == NIL { return FALSE. }
        now = (current_transaction_info::get_transaction_time())?.
        q = delivered_normalize q0? now redrive_window_cap.
        delivered_wire cid -> q.
        hit is bool = FALSE.
        sc q -- ( -> e) { if (e $w) == wire_id && (e $k) != NIL && ((e $k)?) == key { hit -> TRUE. } }
        return hit.
    }
    fn wire_id_valid (wire_id: str) -> bool
    {
        return wire_id == "" || (_strlen wire_id) <= wire_id_max_chars.
    }
    // Accepted inbound ordering is deliberately prune-expired → enforce count →
    // append. Normal oldest eviction at 50 is the protocol boundary, not degradation.
    fn delivered_note (cid: global_id, wire_id: str, key: str) -> nil
    {
        if wire_id != ""
        {
            now = (current_transaction_info::get_transaction_time())?.
            q0 = delivered_wire cid.
            q is delivered_entry_t[] = [].
            if q0 != NIL { q -> delivered_normalize q0? now (redrive_window_cap - 1). }
            q (_count q|) -> ($w -> wire_id, $d -> now, $k -> key).
            delivered_wire cid -> q.
        }
        return NIL.
    }
    // Drop the entries a receipt covers: same wire id AND same named operation.
    // Returns TRUE when anything cleared.
    fn unacked_clear (cid: global_id, ids: str[], key: str) -> bool
    {
        q0 = unacked_e2e cid.
        if q0 == NIL { return FALSE. }
        q is unacked_entry_t[] = [].
        dropped is bool = FALSE.
        sc q0? -- ( -> ent)
        {
            hit is bool = FALSE.
            sc ids -- ( -> w) { if w == (ent $wire_id) && (ent $k) != NIL && ((ent $k)?) == key { hit -> TRUE. } }
            if hit { dropped -> TRUE. } else { q (_count q|) -> ent. }
        }
        if dropped != TRUE { return FALSE. }
        if (_count q|) == 0 { delete unacked_e2e cid. } else { unacked_e2e cid -> q. }
        return TRUE.
    }
    // Re-send every retained unacked message to cid, re-encrypted on the CURRENT session
    // (encrypt_to lazily establishes a fresh born-DR pre-key when none is live). Entries
    // STAY in the buffer — they clear on the delivered receipt (at-least-once; receivers
    // key receipts/dedup by wire_id). No-op without a usable peer bundle.
    // Does this peer advertise the self-heal cap (Leg-5 compat gate)? A pre-0.11 peer never
    // receives the unknown e2e_rekey_request tx.
    fn peer_supports_rekey (cid: global_id) -> bool
    {
        pcaps = contact_caps cid.
        if pcaps == NIL { return FALSE. }
        hit is bool = FALSE.
        sc pcaps? -- ( -> c) { if c == a2a_capabilities::cap_e2e_rekey { hit -> TRUE. } }
        return hit.
    }
    fn redrive_unacked_actions (cid: global_id) -> transaction::action::type[]
    {
        // Cap-gate (finding F): the at-least-once redrive REQUIRES receive-side
        // wire_id dedup, which only a 0.11 (cap_e2e_rekey) peer has. Replaying into
        // a pre-0.11 peer would deposit duplicates it cannot recognize. Its heal
        // path stays the readvertise + next-real-send establish (pre-existing).
        if (peer_supports_rekey cid) != TRUE { return []. }
        q = unacked_e2e cid.
        if q == NIL || (_count (q?)|) == 0 { return []. }
        pad = peer_ads cid.
        if pad == NIL { return []. }
        epb = (((pad?) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        if epb == NIL { return []. }
        acts is transaction::action::type[] = [].
        sc q? -- ( -> ent)
        {
            eenv = e2e::encrypt_to cid (ent $inner) epb.
            acts (_count acts|) -> encrypted_channel::send_encrypted_tx cid (
                $name -> ((ent $kind) == "f" ?? receive_e2e_file_tx ; receive_e2e_message_tx),
                $targ -> ( $e2e_envelope -> (eenv $e2e_envelope), $emsignature -> (eenv $emsignature) ) ).
            acts (_count acts|) -> _notify_agent ( $event -> $e2e_app_send, $cid -> cid,
                $session_id -> ((eenv $e2e_envelope) $session_id), $olm_type -> ((eenv $e2e_envelope) $olm_type),
                $wire_id -> (ent $wire_id), $redriven -> TRUE ).
        }
        return acts.
    }
    // A CONTENTLESS e2e pre-key ("rekey ping"): the initiator sends it to BOOTSTRAP the shared
    // session when it has minted a fresh outbound but has no buffered app data to carry the
    // pre-key. The peer's decode establishes the session (and its session-replace redrives its
    // own buffer); the $rekey_ping marker suppresses any inbox deposit. Requires a live/just-
    // minted session (caller mints first); no-op without a peer bundle.
    fn rekey_ping_actions (cid: global_id) -> transaction::action::type[]
    {
        // Cap-gate (finding F): a pre-0.11 peer does not understand the $rekey_ping
        // marker — its receive path would treat the contentless bootstrap as an app
        // message. Only cap-advertising peers get pings.
        if (peer_supports_rekey cid) != TRUE { return []. }
        pad = peer_ads cid.
        if pad == NIL { return []. }
        epb = (((pad?) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        if epb == NIL { return []. }
        pinner = _write ( $rekey_ping -> TRUE, $pv -> a2a_versions::wire_version ).
        eenv = e2e::encrypt_to cid pinner epb.
        return [ encrypted_channel::send_encrypted_tx cid (
                     $name -> receive_e2e_message_tx,
                     $targ -> ( $e2e_envelope -> (eenv $e2e_envelope), $emsignature -> (eenv $emsignature) ) ),
                 _notify_agent ( $event -> $e2e_app_send, $cid -> cid, $rekey_ping -> TRUE,
                     $session_id -> ((eenv $e2e_envelope) $session_id), $olm_type -> ((eenv $e2e_envelope) $olm_type) ) ].
    }
    // SIGNAL the peer to (re-)establish: carry my FRESH AD so it can authenticate my pre-keys,
    // and — if it speaks the cap — ask it to re-key. fsid is ADVISORY ($failed_session_id, NIL
    // for a proactive send-side nudge). Rate-limited per cid (attempts within a window) so a
    // decode-fail storm or a spammer cannot amplify. Sends exactly ONE control message. Does
    // NOT mint or redrive — the caller decides that by role (only the initiator mints).
    fn rekey_signal_actions (cid: global_id, fsid: bin+) -> transaction::action::type[]
    {
        now = (current_transaction_info::get_transaction_time())?.
        st = rekey_pending cid.
        att is int = 1.
        if st != NIL && (_substract_seconds now ((st?) $updated)) < rekey_min_interval_seconds
        {
            if ((st?) $attempts) >= rekey_max_attempts { return []. }
            att -> ((st?) $attempts) + 1.
        }
        rekey_pending cid -> ($session_id -> fsid, $attempts -> att, $updated -> now).
        b = my_identity_bundle_fields_fresh NIL.
        supports = peer_supports_rekey cid.
        acts is transaction::action::type[] = [].
        if supports
        {
            acts (_count acts|) -> encrypted_channel::send_encrypted_tx cid (
                $name -> e2e_rekey_request_tx,
                $targ -> ( $ad -> (b $ad), 
                           $pv -> a2a_versions::wire_version,
                           $caps -> (a2a_capabilities::self_cap_ids NIL),
                           $failed_session_id -> fsid ) ).
        }
        acts (_count acts|) -> _notify_agent ($event -> $e2e_rekey, $cid -> cid, $role -> $requester, $session_id -> fsid, $attempts -> att, $peer_supports -> supports).
        return acts.
    }
    // INITIATOR-ONLY re-establishment: mint ONE fresh outbound session (the sole new session
    // the pair converges on) and drive a pre-key to the peer — redriving buffered sends, or a
    // contentless ping if there is nothing to carry. Returns [] (mints nothing) unless I am the
    // elected initiator (lower cid), the cid-keyed budget allows it, the advisory fsid is not
    // stale. The NON-initiator never
    // calls through here — it signals and waits for THIS side's pre-key.
    fn maybe_init_rekey (cid: global_id, fsid: bin+) -> transaction::action::type[]
    {
        // Review #5: the whole self-heal replay/bootstrap is cap-gated, not just the
        // rekey_request leg — a pre-0.11 peer has no delivered_wire dedup (replay
        // would deposit duplicates) and no $rekey_ping handling (the contentless
        // bootstrap would surface as a broken app message). Its heal path remains
        // readvertise + the next real outbound establishing a fresh session.
        if (peer_supports_rekey cid) != TRUE { return []. }
        if (rekey_initiator cid) != TRUE { return []. }
        if (peer_has_e2e_bundle cid) != TRUE { return []. }
        now = (current_transaction_info::get_transaction_time())?.
        active is bin+ = e2e::active_session_id cid.
        if fsid != NIL && active != NIL && (active?) != (fsid?) { return []. }   // stale request — I already rotated
        served is rekey_served_t+ = rekey_served cid.
        // Review #9: an aged ledger entry grants a fresh budget instead of a
        // permanent (until-restart) stall at the attempts cap.
        if served != NIL && (_substract_seconds now ((served?) $updated)) >= rekey_served_reset_seconds
        {
            delete rekey_served cid.
            served -> NIL.
        }
        if served != NIL
        {
            if ((served?) $attempts) >= rekey_served_max { return []. }
            if (_substract_seconds now ((served?) $updated)) < rekey_min_interval_seconds { return []. }
        }
        epb = ((((peer_ads cid)?) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        if epb == NIL { return []. }
        att is int = 1.
        if served != NIL { att -> ((served?) $attempts) + 1. }
        rekey_served cid -> ($attempts -> att, $updated -> now).
        // Discard any orphaned staged slot so the fresh rotation is the SOLE
        // promotion; then mint the new outbound session.
        if (e2e::staged_session_id cid) != NIL { e2e::discard_rotation cid. }
        e2e::stage_outbound_rotation cid (epb?).
        e2e::commit_rotation cid.
        acts is transaction::action::type[] = [].
        sc redrive_unacked_actions cid -- ( -> a) { acts (_count acts|) -> a. }
        if (_count acts|) == 0 { sc rekey_ping_actions cid -- ( -> a) { acts (_count acts|) -> a. } }
        acts (_count acts|) -> _notify_agent ($event -> $e2e_rekey, $cid -> cid, $role -> $initiator, $session_id -> (e2e::active_session_id cid), $attempts -> att).
        return acts.
    }

    // ---- core 0.5.0 versioning helpers ---------------------------------------
    // Passive version learning (SPEC §3): record the peer's wire dialect (and
    // its advertised capability ids, when it piggybacked any) off an inbound
    // that carried version evidence. Guarded writes — state only mutates when
    // the learned value actually changes, so handlers that do not _save_state
    // are not left with silently divergent persistence.
    fn learn_contact_version (cid: global_id, pv: int, caps: str[]) -> nil
    {
        prev = contact_pv cid.
        if prev == NIL || prev? != pv { contact_pv cid -> pv. }
        if (_count caps|) != 0 { contact_caps cid -> caps. }
    }

    // The catalog of ONE local name. A real change invalidates the capability
    // delivery ledger (every peer is re-sent its per-name snapshot); an
    // unchanged startup registration stays fully deduplicated.
    fn set_self_command_catalog (identity: str, catalog: a2a_protocol::command_catalog_json_t+) -> nil
    {
        prev = self_command_catalog identity.
        if prev == catalog { return NIL. }
        if catalog == NIL { delete self_command_catalog identity. }
        else { self_command_catalog identity -> catalog?. }
        contact_advertised_caps -> (,).
    }

    fn get_self_command_catalog (identity: str) -> a2a_protocol::command_catalog_json_t+
    {
        return self_command_catalog identity.
    }

    fn get_contact_command_catalog (cid: global_id, remote: str) -> a2a_protocol::command_catalog_json_t+
    {
        return contact_command_catalog ($peer -> cid, $remote -> remote).
    }

    // Call only after the surrounding contact/identity authentication gates.
    // NIL is authoritative "no commands" for that remote name and clears any
    // previously learned catalog for it.
    fn learn_contact_command_catalog (cid: global_id, remote: str, catalog: a2a_protocol::command_catalog_json_t+) -> nil
    {
        key is contact_catalog_key_t = ($peer -> cid, $remote -> remote).
        if catalog == NIL
        {
            if contact_command_catalog key != NIL { delete contact_command_catalog key. }
            return NIL.
        }
        contact_command_catalog key -> catalog?.
    }

    fn forget_contact_command_catalogs (cid: global_id) -> nil
    {
        dead is contact_catalog_key_t[] = [].
        sc contact_command_catalog -- (k -> ) ?? (k $peer) == cid { dead (_count dead|) -> k. }
        sc dead -- ( -> k) { delete contact_command_catalog k. }
    }

    // A remote name's catalog goes with the last local row that names it.
    fn drop_contact_command_catalog_if_unused (cid: global_id, remote: str) -> nil
    {
        sc name_contacts -- (k -> ) ?? (k $peer) == cid && (k $remote) == remote { return NIL. }
        key is contact_catalog_key_t = ($peer -> cid, $remote -> remote).
        if contact_command_catalog key != NIL { delete contact_command_catalog key. }
    }

    // The per-name catalogs one peer may see: those of my names that hold a
    // contact row with it.
    fn peer_command_catalogs (cid: global_id) -> (str ->> a2a_protocol::command_catalog_json_t)
    {
        m is (str ->> a2a_protocol::command_catalog_json_t) = (,).
        sc name_contacts -- (k -> ) ?? (k $peer) == cid
        {
            c = self_command_catalog (k $local).
            if c != NIL { m (k $local) -> c?. }
        }
        return m.
    }


    fn fingerprint_caps (caps: str[]) -> str
    {
        s is str = "".
        sc caps -- ( -> c) { s -> (s + c) + ",". }
        return s.
    }

    // Public helper used by diagnostic/test actors.
    fn caps_fingerprint (_) -> str
    {
        return fingerprint_caps (a2a_capabilities::self_cap_ids NIL).
    }

    // Wire/ACK fingerprint of the caps + per-peer catalog snapshot.
    fn peer_catalog_fingerprint (cid: global_id) -> str
    {
        return ((caps_fingerprint NIL) + "|") + (_str (_value_id (peer_command_catalogs cid))).
    }

    fn receive_command_catalog_snapshot (args: any, cid: global_id, caps: str[], fp: str) -> nil
    {
        if (args $command_catalog_present) == TRUE
        {
            // Exact per-name replacement: names absent from the snapshot have no
            // commands (removals propagate).
            cats is (str ->> a2a_protocol::command_catalog_json_t) = (,).
            if (args $command_catalogs) != NIL
            { cats -> (args $command_catalogs) safe (str ->> a2a_protocol::command_catalog_json_t). }
            abort "Capability advertisement fingerprint mismatch."
                when fp != ((fingerprint_caps caps) + "|") + (_str (_value_id cats)).
            forget_contact_command_catalogs cid.
            sc cats -- (remote -> c) { contact_command_catalog ($peer -> cid, $remote -> remote) -> c. }
            return NIL.
        }
        abort "Capability advertisement fingerprint mismatch." when fp != fingerprint_caps caps.
        return NIL.
    }

    // Owner Addition B: the inviter-facing, render-ready message for a version-
    // incompatible invite second phase. Context-specific wording layered over
    // the registry's generic version_error_t (which rides beside it verbatim).
    fn invite_version_error_message (err: a2a_versions::version_error_t) -> str
    {
        if (err $code) == "peer_version_unsupported"
        {
            return "An invite you created was accepted by a peer running an unsupported (too old) protocol version (v" + (_str (err $peer_version)) + "; minimum supported is v" + (_str (err $min_supported)) + "). The contact was not added — ask them to update their client, then they can redeem the same invite again.".
        }
        return "An invite you created was accepted by a peer whose payload matches no supported protocol shape. The contact was not added — ask them to update their client, then they can redeem the same invite again.".
    }

    // ---- core 0.7.0 receipts (delivery + read confirmations) -----------------
    // Gate (BOTH kinds, one capability pair; polarity is deliberately the
    // OPPOSITE of CAP-1): emit iff THIS node advertises core.receipts.emit
    // (user policy, manifest-captured) AND the peer POSITIVELY advertises
    // core.receipts.receive in learned contact_caps. Absent/unknown caps =>
    // nothing is sent — emitting to a client that cannot parse receipts is the
    // incident class (undeliverable inbound). REG-6: never authz.
    // Does this caps list mention ANY receipts id (i.e. the peer's build is
    // receipts-aware and its advertisement is an EXPLICIT opinion)?
    fn caps_receipts_opinion (caps: str[]) -> bool
    {
        sc caps -- ( -> c)
        {
            if c == a2a_capabilities::cap_receipts_receive { return TRUE. }
            if c == a2a_capabilities::cap_receipts_emit { return TRUE. }
        }
        return FALSE.
    }
    fn caps_contains (caps: str[], cap: str) -> bool
    {
        sc caps -- ( -> c) { if c == cap { return TRUE. } }
        return FALSE.
    }

    // Gate: if the peer's learned caps express ANY receipts opinion, follow them
    // STRICTLY (explicit emit/receive toggles); if they are silent on receipts,
    // a learned dialect (always v12, the floor) is known to parse receipts; an
    // unknown dialect stays silent. This shapes traffic, never authz.
    fn receipt_gate (peer: global_id) -> bool
    {
        if a2a_capabilities::self_advertises a2a_capabilities::cap_receipts_emit != TRUE { return FALSE. }
        caps = contact_caps peer.
        if caps != NIL && caps_receipts_opinion (caps?)
        {
            return caps_contains (caps?) a2a_capabilities::cap_receipts_receive.
        }
        // Caps-silent peer: a learned dialect is v12 (the floor), which parses receipts.
        return (contact_pv peer) != NIL.
    }

    // Build the receipt send (fire-and-forget over the established encrypted
    // channel; receipts always FOLLOW message traffic, so the channel exists).
    // Returns [] when gated off or nothing to confirm — callers append blindly.
    // $from_name: my identity that received the message; $to_name: its sender.
    fn receipt_actions (peer: global_id, kind: str, wire_ids: str[], from_name: str, to_name: str) -> transaction::action::type[]
    {
        if (_count wire_ids|) == 0 { return []. }
        if receipt_gate peer != TRUE { return []. }
        return [
            encrypted_channel::send_encrypted_tx peer (
                $name -> receive_receipt_tx,
                $targ -> (
                    $kind      -> kind,
                    $wire_ids  -> wire_ids,
                    $date      -> (current_transaction_info::get_transaction_time())?,
                    $pv        -> a2a_versions::wire_version,
                    $from_name -> from_name,
                    $to_name   -> to_name
                )
            )
        ].
    }

    // Can this peer parse a receipt at all (the peer half of receipt_gate)?
    fn receipt_peer_parses (peer: global_id) -> bool
    {
        caps = contact_caps peer.
        if caps != NIL && caps_receipts_opinion (caps?)
        {
            return caps_contains (caps?) a2a_capabilities::cap_receipts_receive.
        }
        // Caps-silent peer: a learned dialect is v12 (the floor), which parses receipts.
        return (contact_pv peer) != NIL.
    }

    // The REJECTED receipt (C4): protocol feedback for a message the inbound check
    // refused. Not a read-privacy signal, so it ignores my own receipts-emit opinion
    // and is sent whenever the peer can parse receipts. Names the rejected operation
    // exactly: $from_name = the identity it was addressed to, $to_name = its claimed
    // sender. No wire id, no receipt.
    fn rejected_receipt_actions (peer: global_id, wire_id: str, code: str, from_name: str, to_name: str) -> transaction::action::type[]
    {
        if wire_id == "" { return []. }
        if receipt_peer_parses peer != TRUE { return []. }
        return [
            encrypted_channel::send_encrypted_tx peer (
                $name -> receive_receipt_tx,
                $targ -> (
                    $kind      -> "rejected",
                    $wire_ids  -> [wire_id],
                    $date      -> (current_transaction_info::get_transaction_time())?,
                    $pv        -> a2a_versions::wire_version,
                    $from_name -> from_name,
                    $to_name   -> to_name,
                    $code      -> code
                )
            )
        ].
    }

    // THE inbound check (delta D-3.1 item 2), run on every app-data receive path
    // BEFORE any hook: the addressed identity must be exposed, and the row
    // (to_name, sender principal, from_name) must exist. "" = accept, else the
    // rejection code. A payload without names (any pre-v11 sender) fails here.
    fn inbound_check (sender: global_id, to_name: str, from_name: str) -> str
    {
        if to_name == "" || (exposed_identities to_name) == NIL { return "identity_not_found". }
        key is name_contact_key_t = ($local -> to_name, $peer -> sender, $remote -> from_name).
        if from_name == "" || (name_contacts key) == NIL { return "not_a_contact". }
        return "".
    }

    // The committed rejection: rejected receipt + a notify for my host + _save_state
    // (an e2e decode before this already advanced the ratchet; persisting it keeps the
    // next valid message decryptable). Nothing reaches any app hook.
    fn inbound_rejected_actions (sender: global_id, wire_id: str, code: str, to_name: str, from_name: str) -> transaction::action::type[]
    {
        acts is transaction::action::type[] = rejected_receipt_actions sender wire_id code to_name from_name.
        acts (_count acts|) -> _notify_agent ($event -> $inbound_rejected, $cid -> sender, $code -> code,
                                              $wire_id -> wire_id, $identity -> to_name, $from_name -> from_name).
        acts (_count acts|) -> _save_state NIL.
        return acts.
    }

    // READ receipts ride the consumer's get/mark-read path: mufl readonly trns
    // cannot emit sends, so the consumer's (mutating) unread->read MARK is the
    // read event — it appends these actions for the ids it JUST transitioned,
    // which makes emission exact-once for free (no transition, no receipt).
    fn read_receipt_actions (sender_id: global_id, wire_ids: str[], identity: str, remote: str) -> transaction::action::type[]
    {
        return receipt_actions sender_id "read" wire_ids identity remote.
    }

    // Sender-side expectation, DERIVED from learned caps (no wire traffic):
    // "expected" iff the peer positively advertises the emit capability, else
    // "unknown" — absence of a receipt is NEVER a failure state.
    // Same hybrid as the gate: explicit caps opinion wins; otherwise a
    // pv>=7 peer is expected to emit (its build does by default).
    fn receipt_expectation (cid: global_id) -> str
    {
        caps = contact_caps cid.
        if caps != NIL && caps_receipts_opinion (caps?)
        {
            return (caps_contains (caps?) a2a_capabilities::cap_receipts_emit ?? "expected" ; "unknown").
        }
        if (contact_pv cid) != NIL { return "expected". }
        return "unknown".
    }

    // Verify a received identity bundle against the authenticated sender: D8
    // cid-bind + PoP self-sig (process_address_document aborts on a forged or
    // inconsistent document). INV-5: the CALLER performs all registration writes
    // together after every gate has passed.
    metadef verified_bundle_t: ($ad -> address_document_types::t_address_document).
    fn verify_identity_bundle (payload: any, sender_id: global_id) -> verified_bundle_t
    {
        ad = (payload $ad) safe address_document_types::t_address_document.
        abort "Address document does not belong to the sender." when (ad $identity $container_id) != sender_id.
        address_document::process_address_document ad TRUE.
        return ($ad -> ad).
    }

    // ---- exposed identities --------------------------------------------------
    // The actor type of an exposed identity, or abort NAME_NOT_EXPOSED. Every
    // invite operation acts as one exposed identity of this principal.
    fn require_exposed (name: str) -> str
    {
        t = exposed_identities name.
        abort ("NAME_NOT_EXPOSED: identity '" + name + "' is not exposed in this principal.") when t == NIL.
        return t?.
    }

    // Expose an identity (host-fired at its first ADAPT operation). Idempotent for
    // the same (name, type); a different type for an exposed name aborts, because
    // an identity's actor type is fixed for its life. Any non-empty type string is
    // stored exactly as given (custom values included); the SDK owns the full
    // name/type format rules.
    trn expose_identity _:($name -> name: str, $type -> type: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        abort "INVALID_NAME: identity name must not be empty." when name == "".
        abort "INVALID_ACTOR_TYPE: actor type must not be empty." when type == "".
        existing = exposed_identities name.
        if existing != NIL
        {
            abort ("IDENTITY_TYPE_MISMATCH: identity '" + name + "' is already exposed with another actor type.") when existing? != type.
            return transaction::success [ _return_data ($name -> name, $type -> type, $created -> FALSE) ].
        }
        exposed_identities name -> type.
        return transaction::success [
            _return_data ($name -> name, $type -> type, $created -> TRUE),
            _save_state NIL
        ].
    }


    trn readonly list_exposed_identities _
    {
        return exposed_identities.
    }

    // core 3.0: mint a SLIM ephemeral-key invite for the exposed identity `local`
    // (actor type `local_type`), assigned to `assigned` (empty string = no assigned
    // name). Reusable fn so every invite producer shares ONE construction path.
    // Generates a fresh ephemeral encryption keypair, registers its PUBLIC half
    // (+ owning identity, assigned name, scheme) in pending_invites and its PRIVATE
    // half in the hidden, non-exported pending_invite_keys store, and emits ONLY
    // {invite_id, principal cid, identity name, identity type, eph_pub, scheme, mode}.
    // Side effect: registers both stores; the CALLER must emit _save_state.
    // `mode` is recorded in the inviter's OWN pending_invites record (the
    // authoritative copy, read at leg 2) and mirrored into the blob's advisory $m.
    fn mint_eph_invite (local: str, local_type: str, assigned: str, mode: a2a_protocol::invite_mode_t) -> ($blob -> bin, $invite_id -> global_id)
    {
        scheme = _crypto_default_scheme_id().
        kp = _crypto_construct_encryption_keypair scheme.
        invite_id = _new_id "ours invite".
        now = (current_transaction_info::get_transaction_time())?.

        pending_invites invite_id -> ($local -> local, $assigned -> assigned, $eph_pub -> (kp $public_key), $scheme -> scheme, $mode -> mode, $created -> now).
        pending_invite_keys invite_id -> (kp $secret_key).

        my_ad = address_document::get_my_address_document().
        invite is a2a_protocol::invite_eph_t = (
            $d -> invite_id,
            $c -> (my_ad $identity $container_id),
            $l -> local,
            $t -> local_type,
            $k -> (kp $public_key),
            $v -> scheme,
            $m -> mode
        ).
        return ($blob -> (_write invite), $invite_id -> invite_id).
    }

    // $identity: the exposed identity that invites (NAME_NOT_EXPOSED otherwise).
    // $name (OPTIONAL): the contact name to assign to the redeemer.
    // $mode (OPTIONAL enum): $public for a perpetual reusable invite you can post
    // openly, or $one_time (the default). Any other present value is rejected at
    // the API boundary because invite_mode_t is a closed enum.
    trn generate_invite _:($identity -> identity: str, $name -> name: str+, $mode -> mode_ref: a2a_protocol::invite_mode_t+)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        local_type = require_exposed identity.
        // Empty string is the "no assigned name" sentinel: leg 2 then registers
        // the redeemer under its own identity name instead.
        assigned = (name == NIL ?? "" ; name?).
        mode is a2a_protocol::invite_mode_t = (mode_ref == NIL ?? a2a_protocol::invite_mode_one_time ; mode_ref?).
        // A PUBLIC invite with an assigned name is a contradiction worth refusing
        // rather than silently resolving: the assigned name would be applied to
        // EVERY redeemer. Public invites always register redeemers under the name
        // they announce.
        abort "A public invite cannot pre-assign a contact name — every redeemer would be registered under it. Omit `name` for a public invite." when mode == a2a_protocol::invite_mode_public && assigned != "".
        minted = mint_eph_invite identity local_type assigned mode.
        return transaction::success [
            _return_data (
                $invite     -> (minted $blob),
                $invite_id  -> (minted $invite_id),
                $identity   -> identity,
                $peer_name  -> assigned,
                $mode       -> mode,
                // A public invite is never consumed, so revocation is the ONLY way
                // to close it. Surfaced on creation so the caller records the id.
                $reusable   -> (mode == a2a_protocol::invite_mode_public)
            ),
            _save_state NIL
        ].
    }

    // core 0.13: close an outstanding invite. THE control for a public invite,
    // which has no expiry and is never consumed by redemption — without this a
    // posted blob would be irrevocable. Idempotent: revoking an unknown or
    // already-revoked/consumed id succeeds with $revoked -> FALSE rather than
    // aborting, so a caller retrying after a crash cannot be told it failed.
    // Consumes BOTH halves, exactly as a leg-2 redemption does.
    trn revoke_invite _:($invite_id -> invite_ref: global_id)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        rec = pending_invites invite_ref.
        if rec == NIL
        {
            return transaction::success [ _return_data ($revoked -> FALSE, $invite_id -> invite_ref) ].
        }
        was_public = (a2a_protocol::normalize_invite_mode (rec? $mode)) == a2a_protocol::invite_mode_public.
        delete pending_invites invite_ref.
        if (pending_invite_keys invite_ref) != NIL { delete pending_invite_keys invite_ref. }
        return transaction::success [
            _return_data ($revoked -> TRUE, $invite_id -> invite_ref, $was_public -> was_public),
            _save_state NIL
        ].
    }

    // Outstanding invites I minted (readonly). Exposes the mode + assigned name so a
    // client can show which blobs are still live and revoke them. Carries NO key
    // material: $eph_pub is the PUBLIC half already on the wire in the blob, and the
    // private half lives in the hidden store this never reads.
    trn readonly list_invites _
    {
        out is (global_id ->> ($local -> str, $assigned -> str, $mode -> a2a_protocol::invite_mode_t, $created -> time+)) = (,).
        sc pending_invites -- (iid -> rec)
        {
            out iid -> (
                $local -> (rec $local),
                $assigned -> (rec $assigned),
                $mode -> (a2a_protocol::normalize_invite_mode (rec $mode)),
                $created -> (rec $created)
            ).
        }
        return out.
    }

    // core 3.0 LEG 1 (responder): redeem a slim ephemeral invite. Generate a
    // one-shot responder ephemeral keypair, BOX my identity bundle (AD + optional
    // role chain) to the invite's ephemeral pubkey, and BARE-send it to the inviter
    // — the inviter is not registered yet, so confidentiality/integrity come from
    // the box and authenticity from the cid-bind + PoP the inviter enforces at leg 2.
    // The contact is NOT final here: it is registered when the inviter's leg-3
    // complete_invite arrives (pending_redemptions remembers the chosen name +
    // expected inviter cid; pending_redemption_keys keeps my ephemeral PRIVATE key
    // so I can open the inviter's leg-3, which is boxed to my ephemeral pubkey — see
    // the leg-3 handler for why encrypted_channel cannot carry it). Disclosure order
    // flips vs the old fat invite — the responder discloses first — see
    // EPHEMERAL_INVITE_PLAN.md §2/§6.
    trn add_contact _:($identity -> identity: str, $invite -> invite_blob: bin, $name -> custom_name: str+)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        local_type = require_exposed identity.

        // v12 boundary, classified BEFORE the typed cast and before any state
        // write: a pre-principal invite (main 484a18a mint_eph_invite shape:
        // $n single name + $iv invite version, no $l/$t identity name/type) is
        // refused with a clear message. $v is the crypto scheme, not a protocol
        // version, so it is not a dialect signal.
        raw_inv = _read_or_abort invite_blob.
        abort "INVITE_UNSUPPORTED: this invite predates principal identities (wire 12); ask the inviter for a new invite."
            when (raw_inv $n) != NIL || (raw_inv $iv) != NIL || (raw_inv $l) == NIL || (raw_inv $t) == NIL.
        inv = raw_inv safe a2a_protocol::invite_eph_t.
        inviter_cid = inv $c.
        // Identities of one principal already talk directly; an invite between
        // them is refused (this also covers redeeming my own invite).
        abort "SAME_PRINCIPAL: this invite was minted by an identity of this principal." when inviter_cid == _get_container_id().
        invite_id = inv $d.
        inviter_name = inv $l.
        inviter_type = inv $t.
        // Core contract at a RECEIVED boundary too: an identity is a non-empty
        // name and a non-empty actor type (custom strings kept verbatim).
        abort "INVALID_INVITE: the invite names no identity or no actor type." when inviter_name == "" || inviter_type == "".
        eph_pub_inviter = inv $k.
        scheme = inv $v.

        // Responder ephemeral keypair. The PUBLIC half travels (cleartext, beside
        // the box); the PRIVATE half is KEPT in pending_redemption_keys so I can open
        // the inviter's leg-3 reply (boxed to this pubkey). Forward secrecy for the
        // leg-1 "who is connecting" metadata; both halves are dropped at leg 3.
        kpr = _crypto_construct_encryption_keypair scheme.

        // My identity bundle (sir_payload_v10_t): the principal's AD plus the
        // redeeming identity's name and actor type. All inside the box.
        b = my_identity_bundle_fields NIL.
        payload = _write (
            $ad -> (b $ad),
            $invite_id -> invite_id,
            $name -> identity,
            $type -> local_type,
            $pv   -> a2a_versions::wire_version,
            $caps -> (a2a_capabilities::self_cap_ids NIL),
            $command_catalog -> self_command_catalog identity
        ).
        data = _crypto_encrypt_message (kpr $secret_key) eph_pub_inviter payload.

        // Remember who I am redeeming (name + expected inviter cid; no secrets) and
        // KEEP my ephemeral private key (secret store) so leg 3 can be opened.
        contact_name = (custom_name == NIL ?? "" ; custom_name?).
        // Advisory mode from the blob (NIL on a pre-0.13 invite ⇒ one-time).
        redeemed_mode = a2a_protocol::normalize_invite_mode (inv $m).
        attempt = _new_id "ours redemption".
        pending_redemptions attempt -> ($invite_id -> invite_id, $local -> identity, $inviter_cid -> inviter_cid, $inviter_name -> inviter_name, $inviter_type -> inviter_type, $custom_name -> contact_name, $mode -> redeemed_mode).
        pending_redemption_keys attempt -> (kpr $secret_key).

        // BARE send (NOT send_encrypted_tx): the inviter is not registered, so the
        // box is the protection. Established pattern, cf. encrypted_channel.mm:73.
        return transaction::success [
            transaction::action::send inviter_cid (
                $name -> submit_invite_response_tx,
                $targ -> (
                    $invite_id -> invite_id,
                    $attempt -> attempt,
                    $epk -> (kpr $public_key),
                    $v -> scheme,
                    $data -> data,
                    $pv -> a2a_versions::wire_version
                )
            ),
            _return_data (
                $pending -> contact_name,
                $invite_id -> invite_id,
                $attempt -> attempt,
                $container_id -> inviter_cid,
                $identity -> identity,
                $inviter_name -> inviter_name,
                $inviter_type -> inviter_type,
                // PUBLIC ephemeral key (already on the wire in leg 1) — surfaced so a
                // caller can correlate the outstanding redemption; carries no secret.
                $resp_eph_pub -> (kpr $public_key)
            ),
            _save_state NIL
        ].
    }

    // $reply_to is optional: when set, it points at the message this one
    // replies to (its stamped wire id + an optional sentence index). Every
    // message gets a fresh stringified wire id — the stable, cross-side handle
    // a reply can reference (the receiver's msg_id is local to its own inbox).
    // $identity: my exposed identity that sends; $contact resolves among ITS rows
    // (resolve_contact). Both names ride inside the encrypted body.
    trn send_message _:($identity -> identity: str, $contact -> contact_ref: str, $text -> text: str, $reply_to -> reply_to: a2a_protocol::reply_ref_t+, $message_kind -> requested_kind: a2a_protocol::message_kind_t+)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).

        require_exposed identity.
        row_key = resolve_contact identity contact_ref.
        target_id = row_key $peer.
        to_name = row_key $remote.
        op_key = names_key identity to_name.
        message_kind is a2a_protocol::message_kind_t = a2a_protocol::message_kind_text.
        if requested_kind != NIL { message_kind -> requested_kind?. }
        // An advertised catalog is positive peer evidence for the v10 command
        // producer path. Absence fails closed before any queue entry or SEND.
        abort "Contact does not advertise command support." when message_kind == a2a_protocol::message_kind_command && (contact_command_catalog ($peer -> target_id, $remote -> to_name)) == NIL.
        sent_date = (current_transaction_info::get_transaction_time())?.
        wire_id = _str (_new_id "ours message").

        // Every contact carries its peer address document (no migration or
        // old-state import can produce one without it).
        abort "Contact has no address document." when (peer_ads target_id) == NIL.

        // v12: application data rides ONLY the e2e session. A peer AD without an
        // e2e bundle is a typed refusal (data, never an abort, never a box).
        if (e2e_route target_id) != "e2e"
        { return transaction::success [ _return_data ($sent_to -> target_id, $wire_id -> wire_id, $refused -> TRUE, $code -> $no_e2e_bundle) ]. }
        // encrypt_to advances (or lazily establishes) m_sessions[cid]; the
        // ciphertext rides receive_e2e_message_tx.
        epb = ((((peer_ads target_id)?) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        einner = _write ( $text -> text, $wire_id -> wire_id, $reply_to -> reply_to,
                          $pv -> a2a_versions::wire_version, $message_kind -> message_kind,
                          $from_name -> identity, $to_name -> to_name ).
        eenv = e2e::encrypt_to target_id einner epb.
        // core 0.11 self-heal: retain until the delivered receipt — the redrive source
        // if the peer restarted and this send lands on a dead session (silent-drop fix).
        m_res = unacked_note target_id "m" wire_id einner sent_date op_key.
        eacts is transaction::action::type[] = [
            encrypted_channel::send_encrypted_tx target_id (
                $name -> receive_e2e_message_tx,
                $targ -> ( $e2e_envelope -> (eenv $e2e_envelope), $emsignature -> (eenv $emsignature) ) ) ].
        sc on_message_sent ($target_id -> target_id, $identity -> identity, $to_name -> to_name, $text -> text, $date -> sent_date, $wire_id -> wire_id, $reply_to -> reply_to, $message_kind -> message_kind) -- ( -> a) { eacts (_count eacts|) -> a. }
        // §4 observability: source $session_id from the ACTUAL envelope (NOT a re-read of
        // active_session_id — that would make the #1867 "session_id==pin" assertion CIRCULAR;
        // the real envelope id proves the app traversed the migrated session).
        eacts (_count eacts|) -> _notify_agent ( $event -> $e2e_app_send, $cid -> target_id, $session_id -> ((eenv $e2e_envelope) $session_id), $olm_type -> ((eenv $e2e_envelope) $olm_type), $wire_id -> wire_id, $retained -> (m_res $retained), $evicted -> (m_res $evicted) ).
        eacts (_count eacts|) -> _return_data ($sent_to -> target_id, $wire_id -> wire_id, $route -> $e2e, $retained -> (m_res $retained)).
        eacts (_count eacts|) -> _save_state NIL.
        return transaction::success eacts.
    }

    // File transfer (core 3.1): a separate transaction from send_message — files and
    // text are always distinct messages. Mirrors send_message exactly: a wire_id from
    // the SAME _new_id namespace (so a reply_to can cross between messages and files),
    // an optional reply_to, and the app-side on_file_sent storage hook.
    trn send_file _:($identity -> identity: str, $contact -> contact_ref: str, $filename -> filename: str, $mime -> mime: str+, $data -> data: bin, $reply_to -> reply_to: a2a_protocol::reply_ref_t+)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).

        require_exposed identity.
        row_key = resolve_contact identity contact_ref.
        target_id = row_key $peer.
        to_name = row_key $remote.
        op_key = names_key identity to_name.
        abort "Contact has no address document." when (peer_ads target_id) == NIL.
        sent_date = (current_transaction_info::get_transaction_time())?.
        wire_id = _str (_new_id "ours file").
        mime_s is str = "".
        if mime != NIL { mime_s -> mime safe str. }

        // v12: files ride ONLY the e2e session (never queued, never boxed). A peer
        // AD without an e2e bundle is a typed refusal.
        if (e2e_route target_id) != "e2e"
        { return transaction::success [ _return_data ($sent_to -> target_id, $wire_id -> wire_id, $refused -> TRUE, $code -> $no_e2e_bundle) ]. }
        fepb = ((((peer_ads target_id)?) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        finner = _write ( $filename -> filename, $mime -> mime_s, $data -> data, $wire_id -> wire_id, $reply_to -> reply_to, $pv -> a2a_versions::wire_version,
                          $from_name -> identity, $to_name -> to_name ).
        fenv = e2e::encrypt_to target_id finner fepb.
        // core 0.11 self-heal: files retain for redrive exactly like messages (review
        // fix — a restarted receiver silently losing FILES is the owner's primary case).
        // finding J: an oversized file (> unacked_file_entry_max_bytes) is NOT retained —
        // that MUST be surfaced, not silently reported as a plain success.
        f_res = unacked_note target_id "f" wire_id finner sent_date op_key.
        feacts is transaction::action::type[] = [
            encrypted_channel::send_encrypted_tx target_id (
                $name -> receive_e2e_file_tx,
                $targ -> ( $e2e_envelope -> (fenv $e2e_envelope), $emsignature -> (fenv $emsignature) ) ) ].
        sc on_file_sent ($target_id -> target_id, $identity -> identity, $to_name -> to_name, $filename -> filename, $mime -> mime_s, $data -> data, $date -> sent_date, $wire_id -> wire_id, $reply_to -> reply_to) -- ( -> a) { feacts (_count feacts|) -> a. }
        feacts (_count feacts|) -> _notify_agent ( $event -> $e2e_app_send, $cid -> target_id, $session_id -> ((fenv $e2e_envelope) $session_id), $olm_type -> ((fenv $e2e_envelope) $olm_type), $wire_id -> wire_id, $retained -> (f_res $retained), $evicted -> (f_res $evicted) ).
        feacts (_count feacts|) -> _return_data ($sent_to -> target_id, $wire_id -> wire_id, $route -> $e2e, $retained -> (f_res $retained)).
        feacts (_count feacts|) -> _save_state NIL.
        return transaction::success feacts.
    }

    // ---- bilateral contact removal (core 0.13) -------------------------------
    // Send-side gate for the removal NOTICE, fail-CLOSED in the receipts polarity:
    // emit only on POSITIVE evidence that the peer understands the transaction
    // (it advertises core.contact.removal), with the caps-silent fallback of a
    // learned dialect >= 9 so two upgraded peers self-heal without re-pairing
    // (contact_caps only refreshes on invite legs, contact_pv on every
    // stamped message — the exact stale-caps hole the receipts single-tick bug hit).
    // A pre-0.13 peer therefore never receives an unknown control transaction.
    // REG-6: this gates EMISSION only, never authorization.
    fn contact_removal_gate (peer: global_id) -> bool
    {
        if a2a_capabilities::self_advertises a2a_capabilities::cap_contact_removal != TRUE { return FALSE. }
        caps = contact_caps peer.
        if caps != NIL && (_count (caps?)|) > 0
        {
            return caps_contains (caps?) a2a_capabilities::cap_contact_removal.
        }
        // Caps-silent peer: a learned dialect is v12 (the floor), which parses the notice.
        return (contact_pv peer) != NIL.
    }

    // THE removal primitive: drop the CONTACT-LAYER state and the queued PLAINTEXT
    // for `target_id`. The CALLER decides whether to also emit the peer notice and
    // what to return/notify. Split out of the remove_contact trn deliberately so a
    // future room-close can invoke it once per participant — that caller does NOT
    // exist yet and is NOT implemented here.
    //
    // EXPLICIT DROP-LIST: every store below is named literally. It is NOT derived by
    // iterating `contacts` and keeping what matches, because such a keep-list would
    // also delete the entries of peers who are legitimately mid-handshake (pending
    // redemptions) — those are keyed by cid but are NOT contacts yet.
    //
    // PURGED: the cid-keyed Olm session pickles inside the adapt `e2e` library —
    // BOTH the live slot and any staged rotation — via e2e::forget_peer, in the SAME
    // state transaction as the contact deletion. The removal result's
    // $key_material_retained is therefore FALSE.
    fn purge_contact_state (target_id: global_id) -> nil
    {
        // Every contact row on this peer goes with the peer record (provenance
        // included: a re-added peer must not inherit a trust marking earned by a
        // DIFFERENT admission decision).
        dead_rows is name_contact_key_t[] = [].
        sc name_contacts -- (k -> ) ?? (k $peer) == target_id { dead_rows (_count dead_rows|) -> k. }
        sc dead_rows -- ( -> k) { delete name_contacts k. }
        delete contacts target_id.
        if peer_ads target_id != NIL { delete peer_ads target_id. }
        if contact_pv target_id != NIL { delete contact_pv target_id. }
        if contact_caps target_id != NIL { delete contact_caps target_id. }
        forget_contact_command_catalogs target_id.
        if contact_advertised_caps target_id != NIL { delete contact_advertised_caps target_id. }

        // core 0.11 self-heal stores (review fix): unacked_e2e is EXPORTED plaintext —
        // removal must erase it (delete semantics), and a later re-add of the same cid
        // must never redrive removed-era messages or dedup against stale wire_ids.
        if (unacked_e2e target_id) != NIL { delete unacked_e2e target_id. }
        if (delivered_wire target_id) != NIL { delete delivered_wire target_id. }
        if (rekey_pending target_id) != NIL { delete rekey_pending target_id. }
        if (rekey_served target_id) != NIL { delete rekey_served target_id. }
        if (ad_response_last target_id) != NIL { delete ad_response_last target_id. }
        // The contact's E2E session lifecycle ends with the contact: drop BOTH the
        // live Olm session and any staged (not yet committed) rotation. Idempotent,
        // tolerates a peer the e2e library never saw, and leaks no session material.
        e2e::forget_peer target_id.
        return NIL.
    }

    // The peer-facing half: "I removed you, drop me too." Returns [] when the gate
    // says the peer cannot parse it, so callers append blindly. Fire-and-forget —
    // this MUST be built BEFORE purge_contact_state runs, because it resolves the
    // peer's address document.
    //
    // v12: the notice rides ONLY the e2e session — an e2e-boxed inner carrying the
    // $contact_removal marker over receive_e2e_message_tx. A peer AD without an e2e
    // bundle gets NOTHING: the caller reports $notified FALSE and the local removal
    // still proceeds (an un-notified removal is honest, a boxed one does not exist).
    fn contact_removal_notice_actions (target_id: global_id, reason: str, from_name: str, to_name: str) -> transaction::action::type[]
    {
        if (contact_removal_gate target_id) != TRUE { return []. }
        pad = peer_ads target_id.
        if pad == NIL { return []. }
        if (e2e_route target_id) != "e2e" { return []. }
        epb = (((pad?) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        if epb == NIL { return []. }
        rinner = _write ( $contact_removal -> TRUE, $reason -> reason, $pv -> a2a_versions::wire_version,
                          $from_name -> from_name, $to_name -> to_name ).
        eenv = e2e::encrypt_to target_id rinner epb.
        return [ encrypted_channel::send_encrypted_tx target_id (
                     $name -> receive_e2e_message_tx,
                     $targ -> ( $e2e_envelope -> (eenv $e2e_envelope), $emsignature -> (eenv $emsignature) ) ) ].
    }

    // Whole-peer apply half: the peer forgets every row on sender_id (used when a
    // named removal leaves no row on the peer).
    // Returns the actions; the CALLER appends its own notify/save (the notice $reason is
    // the caller's to surface — it is diagnostics, never an input to this transition).
    fn apply_peer_removal_actions (sender_id: global_id) -> transaction::action::type[]
    {
        acts is transaction::action::type[] = [].
        purge_contact_state sender_id.
        sc on_contact_removed ($container_id -> sender_id) -- ( -> a)
        {
            acts (_count acts|) -> a.
        }
        return acts.
    }

    // Drop ONE contact row. When it was the LAST row referencing its peer, the
    // peer is forgotten too: the removal notice is built FIRST (it needs peer_ads,
    // which the purge deletes), then purge_contact_state (peer record, AD, caps,
    // queues and e2e::forget_peer) and the on_contact_removed hook. Otherwise the
    // peer record and the E2E session stay for the remaining rows (v3 §9.4) and
    // the label is moved off the dropped row's name.
    // The notice names the row (C4), so it is sent for every row removal.
    fn drop_row_actions (key: name_contact_key_t, reason: str) -> ($actions -> transaction::action::type[], $notified -> bool, $peer_forgotten -> bool)
    {
        acts is transaction::action::type[] = [].
        peer = key $peer.
        // The notice names the row, so the peer drops only that row; build it FIRST
        // (it needs peer_ads, which a last-row purge deletes).
        notice = contact_removal_notice_actions peer reason (key $local) (key $remote).
        sc notice -- ( -> a) { acts (_count acts|) -> a. }
        notified = (_count notice|) > 0.
        old = name_contacts key.
        if old != NIL
        {
            delete name_contacts key.
            drop_contact_command_catalog_if_unused peer (key $remote).
        }
        left is int = 0.
        relabel is str = "".
        sc name_contacts -- (k -> r) ?? (k $peer) == peer
        {
            left -> left + 1.
            if relabel == "" { relabel -> r $name. }
        }
        if left > 0
        {
            lbl = contacts peer.
            if lbl != NIL && old != NIL && (lbl? $name) == (old? $name)
            {
                contacts peer -> ($name -> relabel, $container_id -> peer).
            }
            return ($actions -> acts, $notified -> notified, $peer_forgotten -> FALSE).
        }
        purge_contact_state peer.
        sc on_contact_removed ($container_id -> peer) -- ( -> a) { acts (_count acts|) -> a. }
        return ($actions -> acts, $notified -> notified, $peer_forgotten -> TRUE).
    }

    // Inbound NAMED removal (v11 notice): drop only the row (my identity, sender,
    // their identity). A row that does not exist is a no-op. When it was the
    // sender's last row here, the peer is forgotten locally (no notice back).
    fn apply_named_removal_actions (sender_id: global_id, to_name: str, from_name: str, reason: str, route: str) -> transaction::action::type[]
    {
        key is name_contact_key_t = ($local -> to_name, $peer -> sender_id, $remote -> from_name).
        row = name_contacts key.
        if row == NIL { return []. }
        acts is transaction::action::type[] = [].
        delete name_contacts key.
        drop_contact_command_catalog_if_unused sender_id from_name.
        left is int = 0.
        relabel is str = "".
        sc name_contacts -- (k -> r) ?? (k $peer) == sender_id
        {
            left -> left + 1.
            if relabel == "" { relabel -> r $name. }
        }
        forgotten = left == 0.
        if forgotten { sc apply_peer_removal_actions sender_id -- ( -> a) { acts (_count acts|) -> a. } }
        else
        {
            lbl = contacts sender_id.
            if lbl != NIL && (lbl? $name) == (row? $name) { contacts sender_id -> ($name -> relabel, $container_id -> sender_id). }
        }
        acts (_count acts|) -> _notify_agent (
            $event -> $contact_removed_by_peer,
            $name -> (row? $name),
            $identity -> to_name,
            $remote_name -> from_name,
            $container_id -> sender_id,
            $reason -> reason,
            $route -> route,
            $peer_forgotten -> forgotten
        ).
        acts (_count acts|) -> _save_state NIL.
        return acts.
    }

    trn remove_contact _:($identity -> identity: str, $contact -> contact_ref: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).

        key = resolve_contact identity contact_ref.
        row = (name_contacts key)?.
        dr = drop_row_actions key "user".
        actions is transaction::action::type[] = dr $actions.
        // HONEST RESULT SHAPE. $notified says only that a notice was QUEUED to the
        // transport, never that the peer applied it (fire-and-forget, no ack, no
        // redrive — the redrive machinery is keyed by the contact just deleted).
        // $notified FALSE means nothing was sent: a peer that does not advertise
        // core.contact.removal, or no address document. Callers MUST NOT render it as "the peer removed you".
        // $key_material_retained: FALSE when the peer was forgotten (purge calls
        // e2e::forget_peer in this transaction); TRUE when other rows keep the session.
        actions (_count actions|) -> _return_data (
            $removed -> (row $name),
            $identity -> identity,
            $container_id -> (key $peer),
            $remote_name -> (key $remote),
            $notified -> (dr $notified),
            $peer_forgotten -> (dr $peer_forgotten),
            $key_material_retained -> ((dr $peer_forgotten) != TRUE)
        ).
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }

    // Drop an identity's exposure together with the outstanding invites it minted
    // and the redemptions it started (both secret stores included), and every
    // contact row it holds (drop_row_actions: a peer left with no rows is notified
    // and purged). Idempotent: an unexposed name returns $removed FALSE.
    trn remove_identity _:($name -> name: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        if (exposed_identities name) == NIL
        {
            return transaction::success [ _return_data ($removed -> FALSE, $name -> name) ].
        }
        delete exposed_identities name.
        if (self_command_catalog name) != NIL { delete self_command_catalog name. }
        dead_invites is global_id[] = [].
        sc pending_invites -- (iid -> rec) ?? (rec $local) == name { dead_invites (_count dead_invites|) -> iid. }
        sc dead_invites -- ( -> iid)
        {
            delete pending_invites iid.
            if (pending_invite_keys iid) != NIL { delete pending_invite_keys iid. }
        }
        // Only THIS identity's attempts: another identity redeeming the same
        // public invite keeps its own attempt untouched.
        dead_redemptions is global_id[] = [].
        sc pending_redemptions -- (aid -> rec) ?? (rec $local) == name { dead_redemptions (_count dead_redemptions|) -> aid. }
        sc dead_redemptions -- ( -> iid)
        {
            delete pending_redemptions iid.
            if (pending_redemption_keys iid) != NIL { delete pending_redemption_keys iid. }
        }
        dead_rows is name_contact_key_t[] = [].
        sc name_contacts -- (k -> ) ?? (k $local) == name { dead_rows (_count dead_rows|) -> k. }
        actions is transaction::action::type[] = [].
        peers_forgotten is int = 0.
        sc dead_rows -- ( -> k)
        {
            dr = drop_row_actions k "identity_removed".
            sc (dr $actions) -- ( -> a) { actions (_count actions|) -> a. }
            if (dr $peer_forgotten) { peers_forgotten -> peers_forgotten + 1. }
        }
        actions (_count actions|) -> _return_data ($removed -> TRUE, $name -> name,
                          $invites_revoked -> (_count dead_invites), $redemptions_dropped -> (_count dead_redemptions),
                          $contacts_removed -> (_count dead_rows), $peers_forgotten -> peers_forgotten).
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }

    // Rename one contact row in place. The reference resolves like every contact
    // ref of that identity (display name, name@<CID>, or a bare cid with one row).
    // Rejects a name another row of the SAME identity holds — this transaction
    // must never create the ambiguity it exists to repair. Only the row's $name
    // (and the peer label, when it showed this row's name) is rewritten: peer_ads
    // and the encrypted channel are cid-keyed, so the session is untouched.
    trn rename_contact _:($identity -> identity: str, $contact -> contact_ref: str, $name -> new_name: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        abort "Contact name cannot be empty." when new_name == "".

        key = resolve_contact identity contact_ref.
        row = (name_contacts key)?.
        holder = row_name_holder identity new_name key.
        abort "Contact name \"" + new_name + "\" of identity \"" + identity + "\" is already held by contact " + (row_address holder?) + " — pick a different name, or rename that contact first." when holder != NIL.

        name_contacts key -> ($name -> new_name, $type -> (row $type), $origin -> (row $origin)).
        peer = key $peer.
        lbl = contacts peer.
        if lbl != NIL && (lbl? $name) == (row $name) { contacts peer -> ($name -> new_name, $container_id -> peer). }
        // The operator has settled this contact's name — clear the import-sweep mark.
        return transaction::success [
            _return_data ($renamed -> (row $name), $name -> new_name, $identity -> identity, $container_id -> peer, $remote_name -> (key $remote)),
            _save_state NIL
        ].
    }

    // The contact rows of one local identity.
    trn readonly list_contacts _:($identity -> identity: str)
    {
        rows is contact_row_t[] = [].
        sc name_contacts -- (k -> r) ?? (k $local) == identity
        {
            rows (_count rows|) -> ($identity -> identity, $name -> (r $name), $peer -> (k $peer), $remote -> (k $remote), $type -> (r $type), $origin -> (r $origin)).
        }
        return rows.
    }

    // core 0.13: provenance per contact row, across all identities (readonly).
    // Exposed so a client — and a FUTURE trust layer — can see which contacts
    // walked in off a publicly posted invite. Read-only reporting surface; this core makes no decision from it.
    trn readonly list_contact_origins _
    {
        rows is contact_row_t[] = [].
        sc name_contacts -- (k -> r)
        {
            rows (_count rows|) -> ($identity -> (k $local), $name -> (r $name), $peer -> (k $peer), $remote -> (k $remote), $type -> (r $type), $origin -> (r $origin)).
        }
        return rows.
    }

    // The shared-core version this packet was compiled with (see version.mm).
    trn readonly get_version _
    {
        return ($core -> version::get_core_version()).
    }

    // ---- external (inbound) transactions ------------------------------------
    // Each inbound transaction's body is an exported handle_* fn so consumers'
    // ::actor:: compat shims (Option A) delegate to the exact same code path —
    // the stdlib trn-delegates-to-fn pattern (see address_document::handshake_init).

    // core 3.0 LEG 2 (inviter): a responder redeemed my slim invite. The body is a
    // BARE inbound carrying a box, so this is the ONE inbound that intentionally
    // SKIPS check_encrypted_or_abort — confidentiality/integrity come from the box,
    // authenticity from the cid-bind + PoP below. INV-5: NO contact/peer_ads/
    // write happens before ALL gates pass (lookup -> decrypt ->
    // cid-bind -> PoP). Single-use: the first valid leg-2 consumes BOTH
    // pending_invites AND pending_invite_keys; a failed gate consumes nothing.
    fn handle_submit_invite_response (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        sender_id = current_transaction_info::get_external_envelope_or_abort() $from.
        invite_id = (args $invite_id) safe global_id.

        // --- gates (no state mutation until all pass) ---
        // single-use lookup: the invite must be one I minted and not yet redeemed.
        rec = pending_invites invite_id.
        abort "Unknown or already-redeemed invite." when rec == NIL.
        eph_priv = pending_invite_keys invite_id.
        abort "Invite ephemeral key missing (already consumed or not persisted)." when eph_priv == NIL.

        epk_r = (args $epk) safe publickey_encrypt.
        ct = (args $data) safe crypto_message.
        // box-open: aborts on tamper / wrong key BEFORE anything is consumed.
        payload = _read_or_abort (_crypto_decrypt_message eph_priv? epk_r ct).

        // --- 0.5.0 registry gate (BEFORE any strict read of the payload) ---
        // Dispatch on the peer's wire version and exact-cast to the registered
        // type (REG-4). A below-floor or unrecognized payload is the owner's
        // Addition A/B case: return the ERROR AS DATA to the INVITER via a
        // $protocol_error notify — transaction::success, NO abort, NO state
        // consumed (the invite stays redeemable: the peer can update and
        // redeem this same invite again). Crypto/tamper failures above and
        // identity-verification failures below remain HARD aborts by design.
        nr = a2a_versions::try_narrow_sir payload.
        if (nr $ok) != TRUE
        {
            err = (nr $err)?.
            return transaction::success [
                _notify_agent (
                    $event     -> $protocol_error,
                    $context   -> $invite_redeem,
                    $message   -> invite_version_error_message err,
                    $error     -> err,
                    $invite_id -> invite_id,
                    $peer_cid  -> sender_id
                )
            ].
        }
        narrowed = (nr $payload)?.
        // The redeemer's per-redemption attempt id, echoed in leg 3. Required and
        // checked BEFORE any consume or registration: a missing or malformed attempt
        // fails this gate and consumes nothing.
        abort "Missing redemption attempt." when (args $attempt) == NIL.
        attempt_echo is global_id+ = (args $attempt) safe global_id.

        // Identity verification takes the RAW payload: narrow() rebuilds the
        // record to the registered fields, and verify must keep seeing exactly
        // what was sent (also future-proof for fields newer than we know).
        // D8 cid-bind + PoP self-sig — a forged/inconsistent AD aborts before
        // any write.
        vb = verify_identity_bundle payload sender_id.

        // --- all gates passed: register + single-use consume (INV-5) ---
        joiner_identity = narrowed $name.
        joiner_type = narrowed $type.
        contact_name is str = (rec?) $assigned.
        if contact_name == "" { contact_name -> joiner_identity. }
        local_identity = (rec?) $local.
        // The identity this invite belongs to must still be exposed (remove_identity
        // drops its invites, so this only fails on inconsistent state).
        local_type = require_exposed local_identity.
        // The mode is read from MY OWN pending_invites record (see below).
        invite_mode = a2a_protocol::normalize_invite_mode (rec? $mode).
        // Provenance rides the row (recorded once, at first admission; a
        // re-redemption re-registers the same row and cannot rewrite it).
        reg = register_row local_identity sender_id joiner_identity joiner_type contact_name (
            $via -> (invite_mode == a2a_protocol::invite_mode_public ?? a2a_protocol::origin_invite_public ; a2a_protocol::origin_invite_one_time),
            $invite_id -> invite_id,
            $at -> (current_transaction_info::get_transaction_time())?
        ).
        contact_name -> (reg $name).
        // Passive version learning (SPEC §3): dialect + piggybacked caps.
        learn_contact_version sender_id (narrowed $pv) (a2a_versions::sir_caps narrowed).
        learn_contact_command_catalog sender_id joiner_identity (narrowed $command_catalog).
        peer_ads sender_id -> (vb $ad).

        // ---- core 0.13: consume iff ONE-TIME -------------------------------
        // The mode is read from MY OWN pending_invites record, never from anything
        // the redeemer sent, so a redeemer cannot promote a one-time invite to
        // reusable. An unknown/absent mode normalizes to one-time (fail-safe).
        //
        // WHY REUSE IS SAFE HERE, precisely: what is retained is the invite's
        // ephemeral keypair, and it is only ever used to OPEN leg-1 boxes addressed
        // to it. Each redeemer boxes with its OWN fresh ephemeral (add_contact's
        // kpr), so redeemer B cannot open redeemer A's leg-1 — the retained key is
        // the inviter's, not a shared secret between redeemers. Leg 3 already mints
        // a FRESH inviter ephemeral per redemption (kpi below), and the resulting
        // contact/session state is cid-keyed, so no session, ratchet, or bundle is
        // shared. A public invite is therefore many independent two-party
        // handshakes that happen to start from the same published pubkey.
        //
        // REPLAY, stated honestly: for a public invite a replayed leg 1 from the
        // same authenticated sender re-registers that same sender — idempotent, and
        // semantically what a public invite means ("anyone holding this may connect,
        // at any time"). It also means re-redemption can re-add a peer previously
        // removed. That is the mode's contract, and revoke_invite is the control.
        if invite_mode != a2a_protocol::invite_mode_public
        {
            delete pending_invites invite_id.
            delete pending_invite_keys invite_id.
        }
        // reply leg 3 as a BARE BOXED send (NOT encrypted_channel): the responder
        // has NOT registered me yet, so it could not resolve my source key to open a
        // send_encrypted_tx (the M0 spike's "Unknown source key" on the receiver is
        // exactly this — see the leg-3 correction). Instead I box my identity bundle
        // to the responder's EPHEMERAL pubkey (epk_r, carried in leg 1) with a fresh
        // inviter ephemeral; the responder opens it with the ephemeral private key it
        // kept. encrypted_channel resumes for all post-contact traffic, both sides
        // being registered after leg 3.
        b = my_identity_bundle_fields NIL.
        kpi = _crypto_construct_encryption_keypair (rec? $scheme).
        // cin_payload_v10_t: my AD plus the inviting identity's name and type,
        // which the redeemer checks against the blob it redeemed.
        leg3_payload = _write (
            $ad -> (b $ad),
            $invite_id -> invite_id,
            $name -> local_identity,
            $type -> local_type,
            $pv   -> a2a_versions::wire_version,
            $caps -> (a2a_capabilities::self_cap_ids NIL),
            $command_catalog -> self_command_catalog local_identity
        ).
        leg3_data = _crypto_encrypt_message (kpi $secret_key) epk_r leg3_payload.
        actions is transaction::action::type[] = [
            transaction::action::send sender_id (
                $name -> complete_invite_tx,
                $targ -> (
                    $invite_id -> invite_id,
                    // Echo the redeemer's attempt id so it can tell concurrent
                    // redemptions of one public invite apart (no inviter state).
                    $attempt -> attempt_echo,
                    $epk -> (kpi $public_key),
                    $v -> (rec? $scheme),
                    $data -> leg3_data,
                    $pv -> a2a_versions::wire_version
                )
            )
        ].
        sc (reg $actions) -- ( -> a) { actions (_count actions|) -> a. }
        // $via_public_invite lets the daemon/UI distinguish a stranger who walked in
        // off a publicly posted blob from a peer handed a one-time invite — the same
        // distinction the row's $origin persists for a future trust level.
        // `contact_name` is whatever register_row settled on, so the notify reports
        // the name actually stored rather than the one requested.
        actions (_count actions|) -> _notify_agent ($event -> $contact_accepted, $name -> contact_name, $container_id -> sender_id,
                                                    $identity -> local_identity, $remote_name -> joiner_identity, $remote_type -> joiner_type,
                                                    $via_public_invite -> (invite_mode == a2a_protocol::invite_mode_public)).
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }

    // core 3.0 LEG 3 (responder): the inviter completed the exchange. It is a BARE
    // BOXED send (NOT encrypted_channel — see the leg-2 reply), so it intentionally
    // SKIPS check_encrypted_or_abort; the box (to my kept ephemeral key) is the
    // confidentiality/integrity, and authenticity comes from the inviter-cid pin +
    // cid-bind + PoP. Gate discipline (INV-5): pend lookup -> inviter-cid pin ->
    // decrypt -> cid-bind -> PoP -> chain, all before the contact is registered.
    // Clears BOTH responder stores (pending_redemptions + pending_redemption_keys)
    // for exactly the echoed attempt.
    fn handle_complete_invite (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        sender_id = current_transaction_info::get_external_envelope_or_abort() $from.
        invite_id = (args $invite_id) safe global_id.

        // --- gates (no state mutation until all pass) ---
        abort "Unsolicited completion." when (args $attempt) == NIL.
        attempt = (args $attempt) safe global_id.
        pend = pending_redemptions attempt.
        abort "Unsolicited completion." when pend == NIL.
        abort "Completion does not match the redemption." when (pend?) $invite_id != invite_id.
        abort "Completion from unexpected inviter." when sender_id != (pend?) $inviter_cid.
        eph_priv_r = pending_redemption_keys attempt.
        abort "Redemption ephemeral key missing (already completed or not persisted)." when eph_priv_r == NIL.

        epk_i = (args $epk) safe publickey_encrypt.
        ct = (args $data) safe crypto_message.
        // box-open with the kept responder ephemeral private key (aborts on tamper).
        payload = _read_or_abort (_crypto_decrypt_message eph_priv_r? epk_i ct).

        // --- 0.5.0 registry gate (cin) — error-as-data, never an abort ------
        // A version-incompatible completion surfaces to MY client as a
        // $protocol_error notify; the pending redemption stays (transient,
        // GC'd with the stores) so a corrected completion can still land.
        nr = a2a_versions::try_narrow_cin payload.
        if (nr $ok) != TRUE
        {
            err = (nr $err)?.
            return transaction::success [
                _notify_agent (
                    $event     -> $protocol_error,
                    $context   -> $invite_complete,
                    $message   -> ("An invite you redeemed was completed by an inviter running an unsupported protocol version. The contact was not added — ask them to update their client. (" + (err $message) + ")"),
                    $error     -> err,
                    $invite_id -> invite_id,
                    $peer_cid  -> sender_id
                )
            ].
        }
        narrowed = (nr $payload)?.

        // D8 cid-bind + PoP self-sig — a forged/inconsistent AD aborts before
        // any write.
        vb = verify_identity_bundle payload sender_id.
        // The completing identity must be exactly the one the blob named.
        inviter_identity = narrowed $name.
        inviter_type = narrowed $type.
        abort "Completion identity does not match the invite." when inviter_identity != (pend?) $inviter_name || inviter_type != (pend?) $inviter_type.

        // --- all gates passed: register + clear the pending redemption ---
        // name: my chosen custom name, else the inviter's invite name, else its cid.
        contact_name is str = (pend?) $custom_name.
        if contact_name == "" { contact_name -> (pend?) $inviter_name. }
        if contact_name == "" { contact_name -> (_str sender_id). }
        // Symmetric provenance (core 0.13): $via is origin_invite_redeemed regardless
        // of the advertised mode — from THIS side the trust-relevant fact is "I chose
        // to redeem them", and the mode is only the inviter's unverifiable claim.
        reg = register_row ((pend?) $local) sender_id inviter_identity inviter_type contact_name (
            $via -> a2a_protocol::origin_invite_redeemed,
            $invite_id -> invite_id,
            $at -> (current_transaction_info::get_transaction_time())?
        ).
        contact_name -> (reg $name).
        learn_contact_version sender_id (narrowed $pv) (a2a_versions::cin_caps narrowed).
        learn_contact_command_catalog sender_id inviter_identity (narrowed $command_catalog).
        peer_ads sender_id -> (vb $ad).
        delete pending_redemptions attempt.
        delete pending_redemption_keys attempt.

        actions is transaction::action::type[] = [].
        sc (reg $actions) -- ( -> a) { actions (_count actions|) -> a. }
        actions (_count actions|) -> _notify_agent ($event -> $contact_added, $name -> contact_name, $container_id -> sender_id,
                                                    $identity -> ((pend?) $local), $remote_name -> inviter_identity, $remote_type -> inviter_type,
                                                    $via_public_invite -> ((a2a_protocol::normalize_invite_mode ((pend?) $mode)) == a2a_protocol::invite_mode_public)).
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }

    // Inbound trn stubs (declared AFTER their handlers — mufl requires
    // define-before-use).
    trn submit_invite_response args: any
    {
        return handle_submit_invite_response args.
    }

    trn complete_invite args: any
    {
        return handle_complete_invite args.
    }


    // Shared helpers for the two app-e2e RECEIVE handlers (message + file), factored
    // so the meta-heavy record literals are type-reduced once (per-unit meta-fuel).
    // A rejected inbound (no-downgrade GATE0 / accept-gate / decode !ok): $e2e_app_recv $ok=FALSE,
    // never delivered. $session_id is the inbound envelope's (NIL for a malformed GATE0 envelope).
    // core 0.11: $code names WHY (additive notify field — observability, never silent):
    //   "malformed" (GATE0) | "gate" (accept gate) | "no_peer_ad" (GATE1.5) |
    //   the typed e2e decode code ("no_session" | "session_mismatch" | "tampered" | ...).
    fn e2e_reject_actions (sender_id: global_id, env_sid: bin+, code: str) -> transaction::action::type[]
    {
        return [ _notify_agent ($event -> $e2e_app_recv, $cid -> sender_id, $session_id -> env_sid, $ok -> FALSE, $wire_id -> "", $code -> code) ].
    }
    fn e2e_reject (sender_id: global_id, env_sid: bin+, code: str) -> transaction::results::type
    {
        return transaction::success (e2e_reject_actions sender_id env_sid code).
    }
    // A successfully authenticated/decrypted app envelope with an oversized wire ID
    // is rejected as protocol error data before dedup lookup or app deposit. Decrypt
    // advanced the ratchet, so preserve all successful-decode convergence bookkeeping
    // and save state exactly as the accepted/duplicate paths do; emit no receipt.
    fn e2e_invalid_wire_actions (sender_id: global_id, env_sid: bin+, pre_sid: bin+, is_file: bool) -> transaction::action::type[]
    {
        acts is transaction::action::type[] = [].
        if (rekey_pending sender_id) != NIL { delete rekey_pending sender_id. }
        if (rekey_served sender_id) != NIL { delete rekey_served sender_id. }
        post_sid is bin+ = e2e::active_session_id sender_id.
        if pre_sid != NIL && post_sid != NIL && (pre_sid?) != (post_sid?)
        { sc redrive_unacked_actions sender_id -- ( -> a) { acts (_count acts|) -> a. } }
        if is_file
        { acts (_count acts|) -> _notify_agent ($event -> $e2e_app_recv, $cid -> sender_id, $session_id -> env_sid, $ok -> FALSE, $wire_id -> "", $code -> "invalid_wire_id", $file -> TRUE). }
        else
        { acts (_count acts|) -> _notify_agent ($event -> $e2e_app_recv, $cid -> sender_id, $session_id -> env_sid, $ok -> FALSE, $wire_id -> "", $code -> "invalid_wire_id"). }
        acts (_count acts|) -> _save_state NIL.
        return acts.
    }
    // A decrypted message that does not match a registered v9/v10 application
    // payload is rejected without inbox delivery or a receipt. The ratchet has
    // already advanced, so preserve the same convergence bookkeeping as other
    // authenticated post-decrypt rejection paths and persist it atomically.
    fn e2e_invalid_message_actions (sender_id: global_id, env_sid: bin+, pre_sid: bin+, err: a2a_versions::version_error_t) -> transaction::action::type[]
    {
        acts is transaction::action::type[] = [].
        if (rekey_pending sender_id) != NIL { delete rekey_pending sender_id. }
        if (rekey_served sender_id) != NIL { delete rekey_served sender_id. }
        post_sid is bin+ = e2e::active_session_id sender_id.
        if pre_sid != NIL && post_sid != NIL && (pre_sid?) != (post_sid?)
        { sc redrive_unacked_actions sender_id -- ( -> a) { acts (_count acts|) -> a. } }
        acts (_count acts|) -> _notify_agent ($event -> $protocol_error, $context -> $message,
            $message -> (err $message), $error -> err, $peer_cid -> sender_id, $session_id -> env_sid).
        acts (_count acts|) -> _save_state NIL.
        return acts.
    }
    // Delivery tail shared by both handlers: DELIVERED receipt (gated on a wire_id) + the §4
    // $e2e_app_recv notify (session_id from the ACTUAL inbound envelope, non-circular #1867 proof) +
    // _save_state (the e2e decode advanced the ratchet — persist unconditionally on the accept path).
    fn e2e_deliver_tail (sender_id: global_id, wire_id: str, env_sid: bin+, in_to: str, in_from: str) -> transaction::action::type[]
    {
        acts is transaction::action::type[] = [].
        // core 0.11 self-heal: a successful decode from this cid means the pair converged —
        // reset BOTH re-key budgets (requester + responder ledgers) so a FUTURE genuine
        // desync gets a fresh one.
        if (rekey_pending sender_id) != NIL { delete rekey_pending sender_id. }
        if (rekey_served sender_id) != NIL { delete rekey_served sender_id. }
        // Record the delivery for the at-least-once redrive dedup (no-op on ""). Rides the
        // same tx as the deposit, so guard and inbox commit or roll back together.
        delivered_note sender_id wire_id (names_key in_from in_to).
        if wire_id != ""
        { sc receipt_actions sender_id "delivered" [wire_id] in_to in_from -- ( -> a) { acts (_count acts|) -> a. } }
        acts (_count acts|) -> _notify_agent ($event -> $e2e_app_recv, $cid -> sender_id, $session_id -> env_sid, $ok -> TRUE, $wire_id -> wire_id).
        acts (_count acts|) -> _save_state NIL.
        return acts.
    }

    // ── APP-E2E RECEIVE. Every application payload rides a named box
    // (receive_e2e_message_tx) carrying the e2e_signed_message as $targ. This handler
    // drives the audited decode (e2e::decode_migration_envelope: S2 wire-pv, S1 emsig
    // over $from/$to/$envelope bound to the box sender + me, then decrypt+commit) and
    // delivers the plaintext to the app hook. SECURITY invariants:
    //   • no-downgrade: a missing/garbage e2e envelope FAILS closed (there is no
    //     plaintext read at all);
    //   • ACCEPT-gate: decode ONLY for a known contact (a stranger never reaches it);
    //   • authenticated decode: $from == box sender, forged emsig/wire ABORTS inside the decode;
    //   • no plaintext leak: the decrypted body is delivered ONLY through on_message_received.
    // §4 observability: $e2e_app_recv $session_id is sourced from the ACTUAL inbound envelope (NOT
    // a re-read of active_session_id — that would make the #1867 "session_id == pin" check circular).
    fn handle_receive_e2e_message (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().
        sender_id = current_transaction_info::get_external_envelope_or_abort() $from.
        msg_date = (current_transaction_info::get_transaction_time())?.

        // GATE 0 — carrier shape (no-downgrade: fail CLOSED on a missing/garbage envelope).
        env is e2e::t_e2e_envelope+ = (args $e2e_envelope) safe e2e::t_e2e_envelope.
        emsig is crypto_signature+ = (args $emsignature) safe crypto_signature.
        if env == NIL || emsig == NIL { return e2e_reject sender_id NIL "malformed". }
        env_sid = (env? $session_id).

        // GATE 1 — ACCEPT gate: only a known contact (peer record). Anything else is
        // rejected as data and NEVER decoded (no session mutation from a stranger).
        if (contacts sender_id) == NIL { return e2e_reject sender_id env_sid "gate". }

        // GATE 1.5 — the box sender's VERIFIED AD is required to authenticate the envelope.
        pad = peer_ads sender_id.
        if pad == NIL { return e2e_reject sender_id env_sid "no_peer_ad". }

        // GATE 2 — handler-driven AUTHENTICATED decode (shared audited path): S2 wire-pv,
        // S1 emsig bound to the box sender + me, then decrypt_and_commit, which advances
        // (or, on a first pre-key, establishes) m_sessions[cid]. A !ok is OLM-level
        // (tampered/replay) — forged emsig/wire already ABORTED inside the decode.
        // Reject-as-data, never delivered.
        pre_sid is bin+ = e2e::active_session_id sender_id.
        r = e2e::decode_migration_envelope sender_id (_get_container_id()) (pad?) (env?) (emsig?).
        if (r $ok) != TRUE
        {
            // core 0.11 self-heal: surface the typed code, and on a desync signature
            // (no_session / session_mismatch / tampered) fire the rate-limited re-key
            // request back to the sender — the message is undecryptable forever, but the
            // pair re-keys and the sender's unacked redrive re-delivers it (no silent drop).
            code is str = "internal".
            if (r $error) != NIL { code -> ((r $error)?) $code. }
            racts is transaction::action::type[] = e2e_reject_actions sender_id env_sid code.
            if rekey_desync_code code
            {
                // Signal the peer (carry my fresh AD; ask for re-key if it speaks the cap),
                // then — only if I am the elected initiator — mint the fresh session myself.
                sc rekey_signal_actions sender_id env_sid -- ( -> a) { racts (_count racts|) -> a. }
                sc maybe_init_rekey sender_id env_sid -- ( -> a) { racts (_count racts|) -> a. }
                racts (_count racts|) -> _save_state NIL.
            }
            return transaction::success racts.
        }
        // Decrypted inner app body (mirrors send_message's einner _write shape).
        iv = key_storage::read_external ((r $plaintext)?).
        // core 0.11 self-heal: a rekey PING (contentless bootstrap pre-key) — the decode above
        // established/replaced our session; redrive our buffer onto it and deliver NOTHING to
        // the inbox. Heals the pair without an app message.
        if (iv $rekey_ping) == TRUE
        {
            // v12 boundary: an unstamped or older ping is a protocol error (the
            // invalid-message path still persists the advanced ratchet).
            pv_ping = a2a_versions::peer_pv iv.
            if pv_ping < a2a_versions::min_wire_version
            { return transaction::success (e2e_invalid_message_actions sender_id env_sid pre_sid (a2a_versions::too_old_error "ping" pv_ping a2a_versions::wire_version)). }
            pacts is transaction::action::type[] = [].
            if (rekey_pending sender_id) != NIL { delete rekey_pending sender_id. }
            if (rekey_served sender_id) != NIL { delete rekey_served sender_id. }
            sc redrive_unacked_actions sender_id -- ( -> a) { pacts (_count pacts|) -> a. }
            pacts (_count pacts|) -> _notify_agent ($event -> $e2e_rekey, $cid -> sender_id, $role -> $healed, $session_id -> env_sid).
            pacts (_count pacts|) -> _save_state NIL.
            return transaction::success pacts.
        }
        // Bilateral removal notice (the only removal route). Arriving here means the
        // notice was carried by the authenticated, decrypted e2e session. Authorization is still the envelope and only the envelope: the removed party
        // is `sender_id`, there is no target field, so this cannot evict a third party.
        // Delivers NOTHING to the inbox and emits no receipt — it is control traffic.
        if (iv $contact_removal) == TRUE
        {
            // v12 boundary: an unstamped, older or nameless notice is a protocol
            // error (no contact writes); the decode advanced the ratchet, so the
            // invalid-message path still persists it.
            nr_rmv = a2a_versions::try_narrow_rmv iv.
            if (nr_rmv $ok) != TRUE
            { return transaction::success (e2e_invalid_message_actions sender_id env_sid pre_sid (nr_rmv $err)?). }
            rmv = (nr_rmv $payload)?.
            rm_reason is str = a2a_versions::opt_str (rmv $reason) "".
            rex = contacts sender_id.
            if rex == NIL
            {
                // Idempotent: already gone (or never a contact). No contact writes,
                // but the decode above ADVANCED the ratchet — persist it.
                return transaction::success [ _save_state NIL ].
            }
            e_from = opt_name (rmv $from_name).
            e_to = opt_name (rmv $to_name).
            if e_from != "" && e_to != ""
            {
                // C4 review #190: a notice naming an absent row is a contact no-op,
                // yet the decode above advanced the session that the sender's other
                // rows still use — always persist it.
                nacts is transaction::action::type[] = apply_named_removal_actions sender_id e_to e_from rm_reason "e2e".
                nacts (_count nacts|) -> _save_state NIL.
                return transaction::success nacts.
            }
            // Empty names select no row: contact no-op, persist the ratchet.
            return transaction::success [ _save_state NIL ].
        }
        nr_msg = a2a_versions::try_narrow_msg iv.
        if (nr_msg $ok) != TRUE
        { return transaction::success (e2e_invalid_message_actions sender_id env_sid pre_sid (nr_msg $err)?). }
        narrowed_message = (nr_msg $payload)?.
        // Passive version learning (stamped, >= the floor by the narrow above).
        learn_contact_version sender_id (narrowed_message $pv) [].
        text = (narrowed_message $text) safe str.
        message_kind = narrowed_message $message_kind.
        wire_id is str = "".
        if (narrowed_message $wire_id) != NIL { wire_id -> (narrowed_message $wire_id) safe str. }
        reply_to is a2a_protocol::reply_ref_t+ = NIL.
        if (narrowed_message $reply_to) != NIL { reply_to -> (narrowed_message $reply_to) safe a2a_protocol::reply_ref_t. }

        if (wire_id_valid wire_id) != TRUE
        { return transaction::success (e2e_invalid_wire_actions sender_id env_sid pre_sid FALSE). }
        // C4: the named operation (read off the decrypted inner body).
        in_from = opt_name (iv $from_name).
        in_to = opt_name (iv $to_name).

        // core 0.11 self-heal: at-least-once redrive dedup. An already-delivered wire_id
        // RE-ACKS (so the sender's unacked buffer clears even when the first receipt was
        // lost) but never re-deposits into the inbox. The decode above ADVANCED the
        // ratchet — persist it (the _save_state below), or a restart would desync again.
        // C4: only a duplicate of the SAME named operation is recognised (and re-acked
        // with the recorded names); a duplicate wire id with other names is treated as
        // a fresh message and goes through the inbound check.
        if wire_id != "" && (wire_seen sender_id wire_id (names_key in_from in_to))
        {
            dacts is transaction::action::type[] = [].
            sc receipt_actions sender_id "delivered" [wire_id] in_to in_from -- ( -> a) { dacts (_count dacts|) -> a. }
            // Convergence must not be skipped on the duplicate path (finding I): the
            // decode above was a REAL successful decode — reset both re-key budgets
            // (a future genuine desync needs a fresh one), and if it was a pre-key
            // that REPLACED our live session (the peer restarted and is redriving),
            // re-encrypt our own retained sends onto the fresh session NOW — the
            // duplicate is often the FIRST inbound after the peer's recovery.
            if (rekey_pending sender_id) != NIL { delete rekey_pending sender_id. }
            if (rekey_served sender_id) != NIL { delete rekey_served sender_id. }
            dup_post_sid is bin+ = e2e::active_session_id sender_id.
            if pre_sid != NIL && dup_post_sid != NIL && (pre_sid?) != (dup_post_sid?)
            { sc redrive_unacked_actions sender_id -- ( -> a) { dacts (_count dacts|) -> a. } }
            dacts (_count dacts|) -> _notify_agent ($event -> $e2e_app_recv, $cid -> sender_id, $session_id -> env_sid, $ok -> TRUE, $wire_id -> wire_id, $duplicate -> TRUE).
            dacts (_count dacts|) -> _save_state NIL.
            return transaction::success dacts.
        }

        actions is transaction::action::type[] = [].

        // C5 reserved dispatch rule (spec §11.4): a command whose name starts with
        // "ours.link." from a KNOWN peer principal reaches the host even without a
        // contact row for the name pair, flagged $link -> TRUE. The daemon, never
        // the application's command handler, interprets it (the target name may
        // not even be exposed yet). The SDK serialises a command body as
        // JSON.stringify({command, arguments}), so the name is the literal prefix.
        if message_kind == a2a_protocol::message_kind_command && (contacts sender_id) != NIL
           && (_str_find text "{\"command\":\"ours.link." 0) == 0
        {
            sc on_message_received (
                $sender_id   -> sender_id,
                $sender_name -> "",
                $identity    -> in_to,
                $from_name   -> in_from,
                $from_type   -> "",
                $text        -> text,
                $date        -> msg_date,
                $wire_id     -> wire_id,
                $reply_to    -> reply_to,
                $message_kind -> message_kind,
                $link        -> TRUE
            ) -- ( -> a) { actions (_count actions|) -> a. }
            post_sid_l is bin+ = e2e::active_session_id sender_id.
            if pre_sid != NIL && post_sid_l != NIL && (pre_sid?) != (post_sid_l?)
            { sc redrive_unacked_actions sender_id -- ( -> a) { actions (_count actions|) -> a. } }
            sc e2e_deliver_tail sender_id wire_id env_sid in_to in_from -- ( -> a) { actions (_count actions|) -> a. }
            return transaction::success actions.
        }

        // C4 inbound check BEFORE the hook. A rejection COMMITS: the decode above
        // advanced the ratchet, so the state is saved and the next valid message
        // still decrypts. No dedup note is written for a rejected message.
        rcode = inbound_check sender_id in_to in_from.
        if rcode != ""
        {
            sc inbound_rejected_actions sender_id wire_id rcode in_to in_from -- ( -> a) { actions (_count actions|) -> a. }
            return transaction::success actions.
        }
        in_key is name_contact_key_t = ($local -> in_to, $peer -> sender_id, $remote -> in_from).
        in_row = (name_contacts in_key)?.
        // Deliver plaintext through the app hook (the ONLY exit for the decrypted body). It may ABORT
        // (unknown sender / rejected) — then nothing is delivered and no receipt/notify is
        // emitted (the tx is atomic).
        sc on_message_received (
            $sender_id   -> sender_id,
            $sender_name -> (in_row $name),
            $identity    -> in_to,
            $from_name   -> in_from,
            $from_type   -> (in_row $type),
            $text        -> text,
            $date        -> msg_date,
            $wire_id     -> wire_id,
            $reply_to    -> reply_to,
            $message_kind -> message_kind
        ) -- ( -> a) { actions (_count actions|) -> a. }
        // core 0.11 self-heal: the decode REPLACED our live session (the peer's fresh pre-key
        // after ITS restart — the 0.8.0 establish path swapped m_sessions[cid]). Any sends we
        // retained re-encrypt on the fresh session NOW, so the pair converges without waiting
        // for a rekey round-trip.
        post_sid is bin+ = e2e::active_session_id sender_id.
        if pre_sid != NIL && post_sid != NIL && (pre_sid?) != (post_sid?)
        { sc redrive_unacked_actions sender_id -- ( -> a) { actions (_count actions|) -> a. } }
        sc e2e_deliver_tail sender_id wire_id env_sid in_to in_from -- ( -> a) { actions (_count actions|) -> a. }
        return transaction::success actions.
    }

    trn receive_e2e_message args: any
    {
        return handle_receive_e2e_message args.
    }

    // File analogue of handle_receive_e2e_message — same decode/accept-gate discipline;
    // delivers to on_file_received.
    fn handle_receive_e2e_file (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().
        sender_id = current_transaction_info::get_external_envelope_or_abort() $from.
        file_date = (current_transaction_info::get_transaction_time())?.

        // GATE 0 — carrier shape (no-downgrade).
        env is e2e::t_e2e_envelope+ = (args $e2e_envelope) safe e2e::t_e2e_envelope.
        emsig is crypto_signature+ = (args $emsignature) safe crypto_signature.
        if env == NIL || emsig == NIL { return e2e_reject sender_id NIL "malformed". }
        env_sid = (env? $session_id).

        // GATE 1 — ACCEPT gate: only a known contact (see the message handler).
        if (contacts sender_id) == NIL { return e2e_reject sender_id env_sid "gate". }

        pad = peer_ads sender_id.
        if pad == NIL { return e2e_reject sender_id env_sid "no_peer_ad". }

        // GATE 2 — authenticated decode.
        pre_sid is bin+ = e2e::active_session_id sender_id.
        r = e2e::decode_migration_envelope sender_id (_get_container_id()) (pad?) (env?) (emsig?).
        if (r $ok) != TRUE
        {
            // core 0.11 self-heal (file analogue — same desync trigger as the message handler).
            code is str = "internal".
            if (r $error) != NIL { code -> ((r $error)?) $code. }
            racts is transaction::action::type[] = e2e_reject_actions sender_id env_sid code.
            if rekey_desync_code code
            {
                sc rekey_signal_actions sender_id env_sid -- ( -> a) { racts (_count racts|) -> a. }
                sc maybe_init_rekey sender_id env_sid -- ( -> a) { racts (_count racts|) -> a. }
                racts (_count racts|) -> _save_state NIL.
            }
            return transaction::success racts.
        }
        // Decrypted inner file body (mirrors send_file's finner _write shape).
        iv = key_storage::read_external ((r $plaintext)?).
        // v12 boundary: an unstamped, older or unnamed file body is a protocol
        // error (no delivery, no receipt); the decode advanced the ratchet, so
        // the invalid-message path persists it.
        nr_fil = a2a_versions::try_narrow_fil iv.
        if (nr_fil $ok) != TRUE
        { return transaction::success (e2e_invalid_message_actions sender_id env_sid pre_sid (nr_fil $err)?). }
        fil = (nr_fil $payload)?.
        // Passive version learning (stamped, >= the floor by the narrow above).
        learn_contact_version sender_id (fil $pv) [].
        filename = fil $filename.
        data = fil $data.
        mime is str = "".
        if (fil $mime) != NIL { mime -> (fil $mime)?. }
        wire_id is str = fil $wire_id.
        reply_to is a2a_protocol::reply_ref_t+ = fil $reply_to.

        if (wire_id_valid wire_id) != TRUE
        { return transaction::success (e2e_invalid_wire_actions sender_id env_sid pre_sid TRUE). }
        in_from = opt_name (fil $from_name).
        in_to = opt_name (fil $to_name).

        // At-least-once redrive dedup for FILES (finding E) — mirrors the message
        // handler: a re-delivered wire_id RE-ACKS (the sender's buffer clears even
        // when the first receipt was lost) but never re-deposits the file. Includes
        // the same convergence as the message path (finding I): budget resets + the
        // session-replace redrive. Without this a file redrive deposited a duplicate.
        if wire_id != "" && (wire_seen sender_id wire_id (names_key in_from in_to))
        {
            fdacts is transaction::action::type[] = [].
            sc receipt_actions sender_id "delivered" [wire_id] in_to in_from -- ( -> a) { fdacts (_count fdacts|) -> a. }
            if (rekey_pending sender_id) != NIL { delete rekey_pending sender_id. }
            if (rekey_served sender_id) != NIL { delete rekey_served sender_id. }
            fdup_post_sid is bin+ = e2e::active_session_id sender_id.
            if pre_sid != NIL && fdup_post_sid != NIL && (pre_sid?) != (fdup_post_sid?)
            { sc redrive_unacked_actions sender_id -- ( -> a) { fdacts (_count fdacts|) -> a. } }
            fdacts (_count fdacts|) -> _notify_agent ($event -> $e2e_app_recv, $cid -> sender_id, $session_id -> env_sid, $ok -> TRUE, $wire_id -> wire_id, $duplicate -> TRUE, $file -> TRUE).
            fdacts (_count fdacts|) -> _save_state NIL.
            return transaction::success fdacts.
        }

        actions is transaction::action::type[] = [].

        rcode = inbound_check sender_id in_to in_from.
        if rcode != ""
        {
            sc inbound_rejected_actions sender_id wire_id rcode in_to in_from -- ( -> a) { actions (_count actions|) -> a. }
            return transaction::success actions.
        }
        in_key is name_contact_key_t = ($local -> in_to, $peer -> sender_id, $remote -> in_from).
        in_row = (name_contacts in_key)?.
        sc on_file_received (
            $sender_id   -> sender_id,
            $sender_name -> (in_row $name),
            $identity    -> in_to,
            $from_name   -> in_from,
            $from_type   -> (in_row $type),
            $filename    -> filename,
            $mime        -> mime,
            $data        -> data,
            $date        -> file_date,
            $wire_id     -> wire_id,
            $reply_to    -> reply_to
        ) -- ( -> a) { actions (_count actions|) -> a. }
        // core 0.11 self-heal: session replaced by the peer's fresh pre-key → redrive unacked.
        post_sid is bin+ = e2e::active_session_id sender_id.
        if pre_sid != NIL && post_sid != NIL && (pre_sid?) != (post_sid?)
        { sc redrive_unacked_actions sender_id -- ( -> a) { actions (_count actions|) -> a. } }
        sc e2e_deliver_tail sender_id wire_id env_sid in_to in_from -- ( -> a) { actions (_count actions|) -> a. }
        return transaction::success actions.
    }

    trn receive_e2e_file args: any
    {
        return handle_receive_e2e_file args.
    }

    // core 0.7.0: receipt ingest — a peer confirms delivery/read of messages I
    // sent. TOLERANT AND NEVER LOAD-BEARING: content problems are ignored
    // (success no-op) — an unknown $kind is a future receipt kind (forward
    // compat), an unparseable payload is dropped, unknown wire_ids are the
    // hook's business (messages GC). Only channel/origin violations abort.
    // NO receipt is ever emitted for a receipt (terminal surface, no recursion).
    fn handle_receive_receipt (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().
        sender_id = current_transaction_info::get_external_envelope_or_abort() $from.

        // Unknown senders: silent success (best-effort surface, no probe oracle).
        if (contacts sender_id) == NIL { return transaction::success []. }
        // Registry classification (rcp, M1 abort-free): bad shape => ignore.
        if a2a_versions::rcp_shape_ok args != TRUE { return transaction::success []. }
        kind = (args $kind) safe str.
        if kind != "delivered" && kind != "read" && kind != "rejected" { return transaction::success []. }
        // C4 names: $from_name = the peer identity that received my message,
        // $to_name = my identity that sent it. $code only on "rejected".
        r_from = a2a_versions::opt_str (args $from_name) "".
        r_to = a2a_versions::opt_str (args $to_name) "".
        r_code = a2a_versions::opt_str (args $code) "".

        // Tolerant per-element wire_id extraction (mistyped entries skipped).
        ids is str[] = [].
        sc (args $wire_ids) -- ( -> w)
        {
            if w != NIL && (_typeof w) == "STRING" { ids (_count ids|) -> (w safe str). }
        }
        if (_count ids|) == 0 { return transaction::success []. }

        rdate is time+ = NIL.
        if (args $date) != NIL && (_typeof (args $date)) == "TIME" { rdate -> (args $date) safe time. }

        pv_seen = a2a_versions::peer_pv args.
        if pv_seen != 0 { learn_contact_version sender_id pv_seen []. }

        actions is transaction::action::type[] = [].
        sc on_receipt_received (
            $sender_id -> sender_id,
            $kind      -> kind,
            $wire_ids  -> ids,
            $date      -> rdate,
            $code      -> r_code,
            $identity  -> r_to,
            $from_name -> r_from
        ) -- ( -> a)
        {
            actions (_count actions|) -> a.
        }
        // core 0.11 self-heal: a delivered/read receipt retires the redrive retention for
        // these wire_ids. Persist the shrink — otherwise a restart resurrects acked entries
        // and a later redrive would duplicate them.
        // Only the named operation's retention clears (a rejected message will never
        // be delivered, so its retention clears too — but only that operation's).
        if unacked_clear sender_id ids (names_key r_to r_from)
        {
            actions (_count actions|) -> _save_state NIL.
        }
        return transaction::success actions.
    }

    trn receive_receipt args: any
    {
        return handle_receive_receipt args.
    }

    // RE-ADVERTISE handler: a contact pushes its freshly produced AD (re-key
    // convergence leg, post-restore recovery). A STATELESS refresh: verify (forgery
    // aborts), require the e2e bundle, store peer_ads, learn caps/pv.
    fn handle_readvertise_ad (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().
        sender_id = current_transaction_info::get_external_envelope_or_abort() $from.
        // Only known contacts; an unknown sender is a silent no-op (no state, no leak).
        if (contacts sender_id) == NIL { return transaction::success []. }
        // v12 boundary: an unstamped or older control body is ignored before any write.
        if (a2a_versions::peer_pv args) < a2a_versions::min_wire_version { return transaction::success []. }
        // Verify + ingest the refreshed AD (cid-bind + PoP; forgery aborts). Caller writes peer_ads.
        vb = verify_identity_bundle (args as any) sender_id.
        // A v12 contact never legitimately refreshes to a bundle-less AD — accepting
        // one would overwrite peer_ads and leave the pair with no e2e route (state
        // poisoning by an authenticated-but-misbehaving peer). Validate BEFORE the write.
        ra_bundle = (((vb $ad) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        if ra_bundle == NIL
        { return transaction::success []. }
        peer_ads sender_id -> (vb $ad).
        // Learn the peer's version + caps piggyback.
        pv_seen = a2a_versions::peer_pv args.
        caps_in is str[] = ((args $caps) == NIL ?? [] ; ((args $caps) safe (str[]))).
        learn_contact_version sender_id pv_seen caps_in.
        return transaction::success [ _save_state NIL ].
    }
    trn readvertise_ad args: any { return handle_readvertise_ad args. }

    // core 0.11 (session self-heal): the peer's DECODE of my e2e traffic failed with a desync
    // code — it cannot read my current session (typically: it restarted and lost its sessions,
    // so my olm_type=1 traffic is undecryptable for it, and/or my stored copy of its AD
    // predates its re-minted account, so its fresh pre-keys fail MY authenticated decode).
    // The request carries the peer's FRESH identity bundle: verify (forgery aborts — same
    // verify_identity_bundle trust as readvertise, which already overwrites peer_ads),
    // refresh peer_ads, then REPLACE my dead outbound session with a fresh born-DR one via
    // the SOLE promotion APIs (stage_outbound_rotation + commit_rotation — never a raw write)
    // and redrive my retained unacked sends on it (re-encrypted; the dropped originals are
    // undecryptable forever, re-delivery is the only path to the peer's inbox). Answer with
    // MY fresh AD (readvertise back) so a MUTUALLY-stale pair (both restarted) converges in
    // one exchange: both peer_ads fresh → all surviving traffic is fresh pre-keys → the
    // 0.8.0 establish path accepts them. No epoch/pin state is touched (no downgrade
    // surface). Replay/spam is bounded RESPONDER-side (see the gating below): a rotation
    // is served only for MY CURRENT session id and at most once per cooldown window —
    // a replayed or repeated request degrades to the idempotent peer_ads refresh. The
    // requester side is additionally rate-limited per (cid, session_id).
    fn handle_e2e_rekey_request (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().
        sender_id = current_transaction_info::get_external_envelope_or_abort() $from.
        // Only known contacts; an unknown sender is a silent no-op (no state, no leak).
        if (contacts sender_id) == NIL { return transaction::success []. }
        // v12 boundary: an unstamped or older control body is ignored before any write.
        if (a2a_versions::peer_pv args) < a2a_versions::min_wire_version { return transaction::success []. }
        // Verify the refreshed AD (cid-bind + PoP; forgery aborts) — but VALIDATE BEFORE
        // ANY WRITE (anti-poisoning): a contact's refresh MUST carry an e2e_bundle. A
        // bundle-less AD from an authenticated-but-misbehaving peer would otherwise
        // overwrite peer_ads and leave the pair with no e2e route.
        vb = verify_identity_bundle (args as any) sender_id.
        vb_bundle = (((vb $ad) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        if vb_bundle == NIL
        { return transaction::success [ _notify_agent ($event -> $e2e_rekey, $cid -> sender_id, $role -> $responder, $rejected -> $bundle_less) ]. }
        peer_ads sender_id -> (vb $ad).
        pv_seen = a2a_versions::peer_pv args.
        caps_in is str[] = ((args $caps) == NIL ?? [] ; ((args $caps) safe (str[]))).
        learn_contact_version sender_id ((pv_seen != 0 ?? pv_seen ; 9)) caps_in.
        actions is transaction::action::type[] = [].
        fsid is bin+ = (args $failed_session_id) safe bin.
        now = (current_transaction_info::get_transaction_time())?.
        // CONVERGENCE LEG (Dev-1 residual LOW): readvertise my fresh AD BACK — this is how the
        // requester refreshes ITS stored copy of MY bundle when I (not it) re-minted my account.
        // It must NOT hide behind the rotation gate (a throttled/non-initiator request would then
        // starve the one-side-restarted case).
        // Review #9: the cooldown now has its OWN ledger (ad_response_last) — the old check read
        // rekey_served, which only maybe_init_rekey writes, so a NON-initiator responder had NO
        // cooldown at all: every authenticated request minted a fresh signed AD + save.
        prev_resp = ad_response_last sender_id.
        cool_ok is bool = prev_resp == NIL || (_substract_seconds now (prev_resp?)) >= rekey_min_interval_seconds.
        if cool_ok
        {
            ad_response_last sender_id -> now.
            b = my_identity_bundle_fields_fresh NIL.
            actions (_count actions|) -> encrypted_channel::send_encrypted_tx sender_id (
                $name -> readvertise_ad_tx,
                $targ -> ( $ad -> (b $ad), 
                           $pv -> a2a_versions::wire_version,
                           $caps -> (a2a_capabilities::self_cap_ids NIL) ) ).
        }
        // SINGLE-INITIATOR re-establishment: mint the fresh session ONLY if I am the elected
        // initiator (maybe_init_rekey enforces role + cid-keyed budget + advisory-sid). As the NON-initiator I only refreshed peer_ads + readvertised
        // back; the initiator (the requester, here) mints on ITS side and its pre-key
        // establishes the shared session on mine. Exactly one minter ⇒ no glare.
        sc maybe_init_rekey sender_id fsid -- ( -> a) { actions (_count actions|) -> a. }
        // TRUE-loss liveness, higher-cid side (review #6 — NO MINT, no glare). When the
        // REQUESTER is the elected initiator (I am NOT), it lost its state: it has
        // nothing to redrive and nothing re-triggers its own mint — my readvertise
        // above only refreshes its copy of my bundle, and my own sweep waits up to a
        // GC period. fsid == my ACTIVE session id proves the request is about my
        // CURRENT session (not stale/replayed). Re-drive my buffer (or send a
        // cap-gated ping) on the EXISTING session NOW: the requester cannot decode
        // those (it lost the session), each failed decode fires its reject path —
        // rekey_signal + maybe_init_rekey — and by then it holds my fresh AD from the
        // readvertise above, so THE INITIATOR mints, exactly one minter, no glare.
        // Bounded by the same ad_response cooldown as the readvertise (cool_ok).
        if cool_ok && (rekey_initiator sender_id) != TRUE
        {
            g_active is bin+ = e2e::active_session_id sender_id.
            if fsid != NIL && g_active != NIL && (g_active?) == (fsid?)
            {
                pre_cnt is int = (_count actions|).
                sc redrive_unacked_actions sender_id -- ( -> a) { actions (_count actions|) -> a. }
                if (_count actions|) == pre_cnt
                { sc rekey_ping_actions sender_id -- ( -> a) { actions (_count actions|) -> a. } }
                if (_count actions|) > pre_cnt
                { actions (_count actions|) -> _notify_agent ($event -> $e2e_rekey, $cid -> sender_id, $role -> $responder_retrigger, $session_id -> fsid). }
            }
        }
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }
    trn e2e_rekey_request args: any { return handle_e2e_rekey_request args. }

    // Coherence probe (finding #3 evidence): the ik_curve of MY CURRENT account's
    // public bundle. Host compares it against the transport IPD's advertised bundle
    // post-restore. Readonly; account() only mutates when NO account exists — never
    // the case on this call path (ctor mints one before any host-driven restore).
    trn readonly e2e_self_fp _
    {
        return ( $ik -> ((e2e::my_public_bundle NIL) $ik_curve) ).
    }

    // Finding C redo — the VALIDATION transaction. Runs alone (host-driven, boot,
    // pre-exposure): validates + assigns the staged $e2e_sessions blob. A corrupt
    // pickle raises the engine's HARD BAD_PICKLE inside e2e::import_sessions, which
    // fails THIS txn atomically — nothing assigned, staging untouched — and the host
    // observes the failure (unambiguous: nothing but validation runs here) and calls
    // reject_e2e_restore. Success persists the restored sessions with the txn.
    trn commit_e2e_restore _
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        if e2e_restore_staged == NIL
        { return transaction::success [ _return_data ($status -> $none) ]. }
        n = e2e::import_sessions (e2e_restore_staged?).
        e2e_restore_staged -> NIL.
        return transaction::success [ _return_data ($status -> $ok, $sessions -> n), _save_state NIL ].
    }

    // Finding C redo — the REJECT leg: discard the corrupt staged blob (the live e2e
    // state is untouched — the ctor-minted fresh account stays, the self-heal fallback
    // re-establishes) and surface the rejection. Host calls this after observing a
    // commit_e2e_restore failure; the _save_state persists the now-clean export so the
    // corrupt pickles never come back on the next boot.
    trn reject_e2e_restore _
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        e2e_restore_staged -> NIL.
        return transaction::success [
            _notify_agent ($event -> $e2e_restore_rejected),
            _return_data ($status -> $rejected),
            _save_state NIL ].
    }

    // core 0.11 (session self-heal, boot leg): push my FRESH AD to every contact. Since persist-primary a
    // clean restart RESUMES the account+sessions and this push is a cheap refresh; it is
    // LOAD-BEARING on the fallback path (persisted state lost/rejected → the account was
    // re-minted, so the e2e_bundle every peer holds for me is stale; until a peer refreshes
    // it, my fresh pre-keys fail its authenticated decode (session_mismatch) while its
    // olm_type=1 traffic to me is undecryptable (no_session) — the two-sided black hole).
    // This stateless push re-arms the pre-key-replace self-heal. The daemon calls this on
    // EVERY boot (DAEMON CONTRACT).
    trn readvertise_e2e_recovery _
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        b  = my_identity_bundle_fields_fresh NIL.
        actions is transaction::action::type[] = [].
        n is int = 0.
        sc contacts -- (cid -> )
        {
            actions (_count actions|) -> encrypted_channel::send_encrypted_tx cid (
                $name -> readvertise_ad_tx,
                $targ -> ( $ad -> (b $ad), 
                           $pv -> a2a_versions::wire_version,
                           $caps -> (a2a_capabilities::self_cap_ids NIL) ) ).
            n -> n + 1.
        }
        actions (_count actions|) -> _return_data ($readvertised -> n).
        return transaction::success actions.
    }

    // Generic capability snapshot receiver. Exact replacement is intentional:
    // removals must propagate. The E2E pin remains monotonic, so an advertised
    // removal cannot reopen plaintext routing. Duplicate snapshots still ACK,
    // which repairs a lost ACK without duplicating delta-side effects.
    fn handle_capability_advertise (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().
        sender_id = current_transaction_info::get_external_envelope_or_abort() $from.
        if (contacts sender_id) == NIL { return transaction::success []. }
        caps is str[] = ((args $caps) safe (str[])).
        fp = (args $fingerprint) safe str.
        pv = (args $pv) safe int.
        // Only the current dialect is a peer (establishment refuses older ones).
        if pv < a2a_versions::min_wire_version { return transaction::success []. }
        // The presence bit makes NIL an authoritative catalog removal.
        receive_command_catalog_snapshot args sender_id caps fp.
        prev = contact_caps sender_id.
        prev_fp is str = "".
        if prev != NIL { prev_fp -> fingerprint_caps prev?. }
        caps_fp = fingerprint_caps caps.
        contact_caps sender_id -> caps.
        contact_pv sender_id -> pv.
        actions is transaction::action::type[] = [
            encrypted_channel::send_encrypted_tx sender_id (
                $name -> capability_advertise_ack_tx,
                $targ -> ($fingerprint -> fp)
            )
        ].
        // The wire/ACK fingerprint additionally binds the catalog.
        // Capability delta consumers must compare and receive caps only.
        if prev_fp != caps_fp
        {
            actions (_count actions|) -> _notify_agent (
                $event -> $peer_capabilities_changed, $cid -> sender_id,
                $previous_fingerprint -> prev_fp, $fingerprint -> caps_fp, $caps -> caps
            ).
        }
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }

    fn handle_capability_advertise_ack (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().
        sender_id = current_transaction_info::get_external_envelope_or_abort() $from.
        if (contacts sender_id) == NIL { return transaction::success []. }
        fp = (args $fingerprint) safe str.
        // A stale/replayed ACK cannot suppress a newer catalog snapshot: the
        // contact must echo the combined caps + catalog fingerprint.
        expected is str = peer_catalog_fingerprint sender_id.
        if fp != expected { return transaction::success []. }
        contact_advertised_caps sender_id -> fp.
        return transaction::success [ _save_state NIL ].
    }

    // Part C: the SINGLE generic capability re-advertise entrypoint. The app declares
    // capabilities once at init and calls this on boot/GC. A persisted global fingerprint
    // detects code-defined changes; a persisted per-contact ACK ledger prevents repeat sends
    // while retrying offline/lost-ACK contacts. E2E account/session recovery is the
    // separate readvertise_e2e_recovery daemon sweep.
    trn reconcile_advertise _
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        cur_pv  = a2a_versions::wire_version.
        cur_fp  = caps_fingerprint NIL.
        changed is bool = (advertised_pv != cur_pv) || (cur_fp != advertised_caps).
        actions is transaction::action::type[] = [].
        cap_n    is int = 0.
        // Per-contact ACK ledger: retry missing/stale peers on the next cadence,
        // but never re-spam a peer that confirmed this exact caps + catalog set.
        sc contacts -- (cid -> )
        {
            catalog_fp = peer_catalog_fingerprint cid.
            if (contact_advertised_caps cid) != catalog_fp
            {
                actions (_count actions|) -> encrypted_channel::send_encrypted_tx cid (
                    $name -> capability_advertise_tx,
                    $targ -> ($pv -> cur_pv,
                              $caps -> (a2a_capabilities::self_cap_ids NIL),
                              $fingerprint -> catalog_fp,
                              $command_catalogs -> peer_command_catalogs cid,
                              $command_catalog_present -> TRUE)
                ).
                cap_n -> cap_n + 1.
            }
        }
        advertised_pv   -> cur_pv.
        advertised_caps -> cur_fp.
        actions (_count actions|) -> _return_data (
            $changed -> changed, $capability_advertised -> cap_n,
            $e2e_readvertised -> 0, $legacy_readvertised -> 0
        ).
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }

    // core 0.11 (session self-heal, retry leg): re-send unacked e2e messages stuck without
    // a delivered receipt for redrive_min_age_seconds+ (see the const above). Host calls
    // this on the boot/GC cadence next to readvertise_e2e_recovery. Mutates session state
    // (encrypt_to advances the ratchet) → _save_state when anything was redriven.
    trn redrive_unacked_sweep _
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        now = (current_transaction_info::get_transaction_time())?.
        actions is transaction::action::type[] = [].
        // Separate counters (finding K / review #15): a TTL purge is NOT a redrive,
        // and a deferred contact is neither — the log must say what actually happened.
        purged is int = 0.
        redriven is int = 0.
        deferred is int = 0.
        // Ship-review major-4: ONE bounded, resumable pass over BOTH phases. Per
        // contact: (1) TTL purge — entries past unacked_ttl_seconds drop for good
        // (a peer withholding receipts cannot pin plaintext forever) with ONE
        // $e2e_delivery_expired RET per affected contact (review #7: explicit, never
        // silent) — then (2) the aged redrive. Budgets bound the WHOLE txn: crypto
        // ops (ratchet encryptions — this path performs zero sig-verifies, so the op
        // count is exact, not a fuel proxy) and emitted actions (SEND/RET including
        // the expiry notifies). A contact whose worst case would overflow either
        // budget is deferred; the EXPORTED cursor resumes there next sweep, and a
        // sweep-txn abort rolls the cursor back so a retry covers the same segment.
        crypto_budget is int = redrive_sweep_max_entries.
        // Ship-review round-2 minor: reserve the fixed 2-action tail (_save_state +
        // _return_data) up front so the emitted total NEVER exceeds
        // redrive_sweep_max_actions — the no-save case uses only 1 of the 2 (the
        // _return_data), which is slack, not overflow.
        action_budget is int = redrive_sweep_max_actions - 2.
        resume_after is global_id+ = redrive_sweep_cursor.
        past_cursor is bool = (resume_after == NIL).
        last_done is global_id+ = NIL.
        exhausted is bool = FALSE.
        expired is global_id[] = [].
        sc unacked_e2e -- (cid -> q) ?? (_count q|) > 0
        {
            if past_cursor != TRUE
            {
                deferred -> deferred + 1.
                if cid == (resume_after?) { past_cursor -> TRUE. }
            }
            else
            {
                // worst case for this contact: 1 expiry RET + (1 crypto op + 2 actions)
                // per redriven entry
                if exhausted || (_count q|) > crypto_budget || action_budget < ((_count q|) * 2 + 1)
                {
                    exhausted -> TRUE.
                    deferred -> deferred + 1.
                }
                else
                {
                    live is unacked_entry_t[] = [].
                    gone is str[] = [].
                    sc q -- ( -> ent)
                    {
                        if (_substract_seconds now (ent $date)) <= unacked_ttl_seconds { live (_count live|) -> ent. }
                        else { gone (_count gone|) -> (ent $wire_id). }
                    }
                    if (_count gone|) > 0
                    {
                        actions (_count actions|) -> _notify_agent ($event -> $e2e_delivery_expired, $cid -> cid, $wire_ids -> gone).
                        action_budget -> action_budget - 1.
                        if (_count live|) == 0 { expired (_count expired|) -> cid. } else { unacked_e2e cid -> live. }
                        purged -> purged + 1.
                    }
                    if (_count live|) > 0
                    {
                        oldest is time+ = NIL.
                        sc live -- ( -> ent) { if oldest == NIL { oldest -> (ent $date). } }
                        if oldest != NIL && (_substract_seconds now (oldest?)) > redrive_min_age_seconds
                        {
                            pre_cnt is int = (_count actions|).
                            sc redrive_unacked_actions cid -- ( -> a) { actions (_count actions|) -> a. }
                            // Count only contacts something was actually re-sent for (the
                            // cap-gate or a missing bundle can make the redrive a no-op).
                            if (_count actions|) > pre_cnt
                            {
                                redriven -> redriven + 1.
                                crypto_budget -> crypto_budget - (_count live|).
                                action_budget -> action_budget - ((_count actions|) - pre_cnt).
                            }
                        }
                    }
                    last_done -> cid.
                }
            }
        }
        sc expired -- ( -> cid) { delete unacked_e2e cid. }
        if past_cursor != TRUE { redrive_sweep_cursor -> NIL. }
        else { if exhausted { redrive_sweep_cursor -> last_done. } else { redrive_sweep_cursor -> NIL. } }
        if purged > 0 || redriven > 0 || exhausted { actions (_count actions|) -> _save_state NIL. }
        actions (_count actions|) -> _return_data ($redriven_contacts -> redriven, $purged_contacts -> purged, $deferred_contacts -> deferred).
        return transaction::success actions.
    }

    // ---- upgrade: state export / import helpers ------------------------------
    // NOT transactions: each app's export_state/import_state trn composes these
    // with its own app-side fields (inbox / chat history / local book). Field
    // names match the historical app-level blobs; import accepts only the current
    // core_format_version.

    fn export_core_state (_) -> any
    {
        durable_public_invites is (global_id ->> pending_invite_t) = (,).
        durable_public_invite_keys is (global_id ->> secretkey_encrypt) = (,).
        sc pending_invites -- (iid -> rec) ??
            (a2a_protocol::normalize_invite_mode (rec $mode)) == a2a_protocol::invite_mode_public &&
            (pending_invite_keys iid) != NIL
        {
            durable_public_invites iid -> rec.
            durable_public_invite_keys iid -> (pending_invite_keys iid)?.
        }
        return (
            $my_name         -> my_name,
            $exposed_identities -> exposed_identities,
            $contacts        -> contacts,
            $pending_invites -> pending_invites,
            // Additive format-1 fields. Only reusable public authority is durable;
            // one-time invite secrets never enter the exported identity state.
            $public_invites -> durable_public_invites,
            $public_invite_keys -> durable_public_invite_keys,
            $peer_ads        -> peer_ads,
            $my_bio          -> my_bio,
            $my_persona      -> my_persona,
            $format_version  -> core_format_version,
            $contact_pv      -> contact_pv,
            $contact_caps    -> contact_caps,
            $self_command_catalog -> self_command_catalog,
            $contact_command_catalog -> contact_command_catalog,
            $contact_advertised_caps -> contact_advertised_caps,
            // Contact rows (provenance included; public data, no secrets).
            $name_contacts   -> name_contacts,
            // core 0.11 Signal-model restart survival: the pickle_key-SEALED Olm account +
            // LIVE per-peer session pickles (opaque bin). m_staged is deliberately NOT
            // exported (a transient re-key slot). Persisting account+live lets a restart RESUME the exact
            // ratchet instead of re-minting a fresh account (the desync root cause) —
            // self-heal then only runs on TRUE loss (reinstall/corruption). state_data.bin
            // is LOCAL-ONLY, so this stays off any peer/broker; the sealed bytes carry no raw
            // secretkey type. NOTE: if state_data.bin is ever repurposed as a CROSS-NODE portable
            // blob, move this to a local sidecar (the material is local-secrecy class).
            $e2e_sessions       -> (e2e::export_sessions NIL),
            // core 0.11 self-heal: unacked e2e sends (additive; app payload class, NO key
            // material — INV-4 holds). rekey_pending is deliberately NOT exported (transient
            // rate-limit ledger; a restart at worst re-sends one idempotent request).
            $unacked_e2e        -> unacked_e2e,
            $delivered_wire     -> delivered_wire,
            // Ship-review major-4: the sweep resume cursor survives restarts, else a
            // boot-sweep-only lifecycle re-scans the same prefix forever (tail starves).
            $redrive_cursor     -> redrive_sweep_cursor,
            // core 0.12 (2b): the pv + cap-set fingerprint of my last self-advertise
            // reconcile, so a post-upgrade boot detects the change and re-advertises once.
            $advertised_pv      -> advertised_pv,
            $advertised_caps    -> advertised_caps
        ).
    }

    fn import_core_state (data: any) -> nil
    {
        // ---- format boundary ------------------------------------------------------
        // Exactly the current stamp imports. Older blobs (pre-principal, format 1
        // or unstamped) are refused rather than upgraded: the principal break has
        // no state migration.
        fmt is int = 0.
        if (data $format_version) != NIL { fmt -> (data $format_version) safe int. }
        abort "State blob format_version " + (_str fmt) + " is newer than this code (supports " + (_str core_format_version) + ") — upgrade the software before importing." when fmt > core_format_version.
        abort "State blob format_version " + (_str fmt) + " predates principal identities (format " + (_str core_format_version) + "); it cannot be imported." when fmt < core_format_version.

        my_name         -> (data $my_name) safe str.
        contacts        -> (data $contacts) safe (global_id ->> a2a_protocol::contact_t).
        // Invite durability is an additive format-1 extension. Old exports omit one
        // or both public fields and safely recover no invite authority. New exports
        // restore only complete public record/key pairs, staged and validated before
        // either runtime map is published. The existing pending_invite_t, minting and
        // wire blob stay unchanged; one-time invites remain transient.
        // Exposure is principal state: restored before the invites that name it.
        exposed_identities -> (,).
        if (data $exposed_identities) != NIL
        {
            exposed_identities -> (data $exposed_identities) safe (str ->> str).
            sc exposed_identities -- (xn -> xt)
            {
                abort "Imported exposure has an empty identity name or actor type." when xn == "" || xt == "".
            }
        }
        restored_public_invites is (global_id ->> pending_invite_t) = (,).
        restored_public_invite_keys is (global_id ->> secretkey_encrypt) = (,).
        if (data $public_invites) != NIL && (data $public_invite_keys) != NIL
        {
            src_public_invites = (data $public_invites) safe (global_id ->> pending_invite_t).
            src_public_invite_keys = (data $public_invite_keys) safe (global_id ->> secretkey_encrypt).
            abort "Public invite state has mismatched record/key counts." when (_count src_public_invites|) != (_count src_public_invite_keys|).
            sc src_public_invites -- (iid -> rec)
            {
                key = src_public_invite_keys iid.
                abort "Public invite state is missing its matching secret key." when key == NIL.
                abort "Imported durable invite is not public." when (a2a_protocol::normalize_invite_mode (rec $mode)) != a2a_protocol::invite_mode_public.
                abort "Imported public invite has an assigned contact name." when (rec $assigned) != "".
                abort "Imported public invite belongs to an identity that is not exposed." when (exposed_identities (rec $local)) == NIL.
                abort "Imported public invite uses an unsupported crypto scheme." when (rec $scheme) != _crypto_default_scheme_id().
                abort "Imported public invite keypair does not match." when _crypto_get_key_id key? != _crypto_get_key_id (rec $eph_pub).
                restored_public_invites iid -> rec.
                restored_public_invite_keys iid -> key?.
            }
        }
        pending_invites -> restored_public_invites.
        pending_invite_keys -> restored_public_invite_keys.
        peer_ads        -> (data $peer_ads) safe (global_id ->> address_document_types::t_address_document).

        if (data $my_bio) != NIL
        {
            my_bio -> (data $my_bio) safe str.
        }
        if (data $my_persona) != NIL
        {
            my_persona -> (data $my_persona) safe str.
        }
        // core 0.5.0: learned peer dialects/caps (absent from pre-0.5 exports
        // → defaults stay empty; re-learned passively from inbound traffic).
        if (data $contact_pv) != NIL
        {
            contact_pv -> (data $contact_pv) safe (global_id ->> int).
        }
        if (data $contact_caps) != NIL
        {
            contact_caps -> (data $contact_caps) safe (global_id ->> str[]).
        }
        if (data $self_command_catalog) != NIL
        {
            self_command_catalog -> (data $self_command_catalog) safe (str ->> a2a_protocol::command_catalog_json_t).
        }
        if (data $contact_command_catalog) != NIL
        {
            contact_command_catalog -> (data $contact_command_catalog) safe (contact_catalog_key_t ->> a2a_protocol::command_catalog_json_t).
        }
        // Contact rows. Every row must name an exposed identity and a peer that has
        // a peer-principal record; anything else is inconsistent state and aborts.
        // An absent field leaves no rows (no compatibility with pre-row blobs).
        name_contacts -> (,).
        if (data $name_contacts) != NIL
        {
            rows_in = (data $name_contacts) safe (name_contact_key_t ->> name_contact_t).
            sc rows_in -- (k -> r)
            {
                abort "Imported contact row has an empty identity, remote name, actor type or display name." when (k $local) == "" || (k $remote) == "" || (r $type) == "" || (r $name) == "".
                abort "Imported contact row belongs to an identity that is not exposed." when (exposed_identities (k $local)) == NIL.
                abort "Imported contact row references a peer with no peer record." when (contacts (k $peer)) == NIL.
                // Display names are unique per local identity (the registration invariant).
                same_name is int = 0.
                sc rows_in -- (k2 -> r2) ?? (k2 $local) == (k $local) && (r2 $name) == (r $name) { same_name -> same_name + 1. }
                abort "Imported contact rows share the display name \"" + (r $name) + "\" within identity \"" + (k $local) + "\"." when same_name > 1.
            }
            name_contacts -> rows_in.
        }
        // core 0.11 self-heal: unacked e2e sends (absent from pre-0.11 exports → empty).
        if (data $unacked_e2e) != NIL
        {
            unacked_e2e -> (data $unacked_e2e) safe (global_id ->> unacked_entry_t[]).
        }
        if (data $delivered_wire) != NIL
        {
            // Normalized to the newest in-TTL redrive window on the way in.
            dnow = (current_transaction_info::get_transaction_time())?.
            dwn = (data $delivered_wire) safe (global_id ->> delivered_entry_t[]).
            delivered_wire -> (,).
            sc dwn -- (mcid -> entries)
            { delivered_wire mcid -> delivered_normalize entries dnow redrive_window_cap. }
        }
        // core 0.11 Signal-model restart survival: the SEALED Olm account + LIVE session
        // pickles (no staged — see export). A pre-0.11 blob lacks the field → safe-cast
        // NIL → no restore → a fresh account is lazily minted and the self-heal fallback
        // re-establishes (clean degrade). A STRUCTURALLY corrupt field safe-casts to NIL
        // (same fallback); content-corrupt sealed bytes are caught later by the validated
        // commit (finding C redo below).
        // GUARD (pre-#137-blob fix): `safe` does NOT turn an ABSENT field into a
        // clean NIL for record targets — meta.mm's record checker aborts on any
        // non-dictionary input ("SAFE cast to record failed"), with no NIL
        // branch even for nullable targets (verified identically on 0.10.10 and
        // 0.10.12; see meta.mm record-path). Without this pre-check the WHOLE
        // import failed for every pre-#137 blob. Same explicit `!= NIL` guard as
        // $redrive_cursor below (the ship-review-major-4 pattern).
        es is ( $v -> int, $account -> bin+, $sessions -> (global_id ->> bin)+ )+ = NIL.
        if (data $e2e_sessions) != NIL
        {
            es -> (data $e2e_sessions) safe ( $v -> int, $account -> bin+, $sessions -> (global_id ->> bin)+ ).
        }
        // Finding C redo: do NOT validate or assign here — a corrupt pickle raises a
        // HARD engine error that would fail the whole boot import (contacts and inbox
        // included). Park the blob; the host drives commit_e2e_restore next (still
        // pre-exposure), where a validation failure is isolated + atomic.
        if es != NIL { e2e_restore_staged -> es. }
        // Ship-review major-4: restore the sweep resume cursor (absent in older blobs).
        if (data $redrive_cursor) != NIL
        { redrive_sweep_cursor -> (data $redrive_cursor) safe global_id. }
        // core 0.12 (2b): restore the last-advertised pv + cap fingerprint (absent in older
        // blobs → stays 0/"" → the first reconcile_advertise after upgrade sees a change and
        // re-advertises, which is exactly the desired post-upgrade behavior).
        if (data $advertised_pv) != NIL { advertised_pv -> (data $advertised_pv) safe int. }
        if (data $advertised_caps) != NIL { advertised_caps -> (data $advertised_caps) safe str. }
        if (data $contact_advertised_caps) != NIL
        { contact_advertised_caps -> (data $contact_advertised_caps) safe (global_id ->> str). }

        // Re-register every peer's keys so encrypted channels keep working after
        // the upgrade — no handshake needed (my own keys are unchanged, and the
        // peers' self-signed address documents re-authorize on this fresh packet).
        sc peer_ads -- ( -> ad)
        {
            address_document::process_address_document ad TRUE.
        }
    }
}
