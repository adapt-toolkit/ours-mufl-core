// Shared ours notifications library — protocol-level Notifications-as-a-Service.
//
// ONE library, TWO halves (split by state):
//
//   - CLIENT half (compiled into every consumer): register with a notification
//     service, request per-contact scoped tokens (issue_tokens), export a
//     per-contact handout blob (notify_address_t), send_notification to any
//     handout, relay mark_read.
//   - SERVICE half (exercised only by a notifier packet): registration + token
//     state, post_notification ingest, and the app hooks a host daemon consumes
//     for storage + WebPush egress. A packet "is" a notification service by
//     USING this half and advertising cap_notifications — no node-type enum.
//
// Trust model: the payload is NOT end-to-end private — the
// service reads every payload and delivers plaintext to the device (transport
// legs are encrypted by the wire and by WebPush itself). Tokens are PER-CONTACT
// scoped: every token names the one sender ($scope == row_scope of one contact row, C4b) it was
// issued for, and sender authorization is possession of that scoped token PLUS
// sender binding (the signature-verified envelope $from must equal $scope), so
// a stolen token is useless without the named contact's signing key.
// post_notification arrives as a BARE signed send from a packet the service
// never met (the invite-leg precedent), NOT over an encrypted channel. There
// is no anti-spam; per-contact rotation/revocation is the recovery path for a
// leaked/spammed handout — a leak only ever exposes one relationship's channel.
//
// Delivery/storage stay APP-SIDE (the core's architectural rule): this library
// validates + resolves and hands (notification, bindings) to injected hooks;
// the host daemon does WebPush HTTP and owns the notification log. mark_read
// therefore validates the caller and delegates ids (NIL = all) to a hook.
//
// Routing: brand-new surface, no legacy clients — every inbound name is
// LIBRARY-routed ::a2a_notifications::<name> (the receive_file_tx precedent).
library a2a_notifications loads libraries
    key_storage,
    current_transaction_info,
    encrypted_channel,
    a2a_versions,
    a2a_protocol,
    a2a_capabilities,
    a2a_messaging
    uses transactions
{
    // Network-visible inbound transaction names (embedded in what peers send).
    register_tx             = "::a2a_notifications::register".
    confirm_registration_tx = "::a2a_notifications::confirm_registration".
    update_bindings_tx      = "::a2a_notifications::update_bindings".
    rotate_token_tx         = "::a2a_notifications::rotate_token".
    unregister_tx           = "::a2a_notifications::unregister".
    post_notification_tx    = "::a2a_notifications::post_notification".
    mark_read_tx            = "::a2a_notifications::mark_read".
    issue_tokens_tx         = "::a2a_notifications::issue_tokens".
    set_sender_muted_tx     = "::a2a_notifications::set_sender_muted".
    revoke_sender_tokens_tx = "::a2a_notifications::revoke_sender_tokens".
    // Maximum senders per issue_tokens call (V12 batch cap — the client wrapper
    // pages >256 into multiple calls automatically).
    issue_max_senders       = 256.

    // WebPush payload ceiling is ~4KB; oversize posts abort on BOTH sides
    // (sender-side in send_notification, service-side in post_notification).
    payload_max_bytes = 4000.

    // ---- wire shapes (all versioned; $c/$s signed-artifact idiom) ----------

    // The per-contact sender token, minted and signed by the SERVICE. One token
    // per (recipient, sender) pair; $token_id is the rotation/revocation handle
    // (revocation is a service-side index lookup, not a signature question).
    // The signature lets a CLIENT verify a handout against the service's pinned
    // keys (check_signature_new_container idiom) — the service itself validates
    // presented tokens by byte-equality against what it stored.
    metadef notify_token_core_t: (
        $version       -> int,        // 1
        $service_cid   -> global_id,  // the issuing service (binds token to one N)
        $recipient_cid -> global_id,  // whom it notifies
        $token_id      -> global_id,  // rotation/revocation handle
        $scope         -> str,        // row_scope of the contact row it is issued to (C4b)
        $iat           -> time
    ).
    metadef notify_token_t: ($c -> notify_token_core_t, $s -> crypto_signature).

    // One WebPush subscription (browser PushSubscription fields).
    metadef webpush_binding_t: (
        $version    -> int,   // 1
        $binding_id -> str,   // app-chosen stable id (e.g. endpoint hash) for replace/remove UX
        $endpoint   -> str,   // push service URL
        $p256dh     -> str,   // client public key, base64url
        $auth       -> str    // auth secret, base64url
    ).

    // The handout blob R gives to senders ("to notify me: this service, this token").
    metadef notify_address_t: (
        $version      -> int,        // 1
        $service_cid  -> global_id,  // bare-send routing target
        $service_name -> str,        // display only
        $token        -> notify_token_t
    ).

    // SERVICE-side registration record (core state on N). Registration carries
    // NO token — per-contact tokens live in notify_sender_tokens, minted only
    // by issue_tokens.
    metadef registration_t: (
        $version       -> int,       // 1
        $recipient_cid -> global_id,
        $bindings      -> webpush_binding_t[],
        $created_at    -> time
    ).

    // CLIENT-side view of my registration (core state on R).
    metadef my_registration_t: (
        $service_cid  -> global_id,
        $service_name -> str,
        $vapid_pub    -> str,        // service's VAPID public key (browser subscribe param)
        $bindings     -> webpush_binding_t[],
        $created_at   -> time
    ).

    // One posted notification as handed to the service app hook (LOG storage is
    // app-side; the daemon owns read/unread status).
    metadef notification_t: (
        $version       -> int,       // 1
        $notif_id      -> str,       // service-stamped (_str of _new_id) — mark_read handle
        $wire_id       -> str,       // sender-stamped, "" tolerated
        $recipient_cid -> global_id,
        $sender_cid    -> global_id, // envelope $from (signature-authenticated; informational)
        $identity      -> str,       // the recipient identity the wake is for (C4b, from the scope)
        $from_name     -> str,       // the sender identity (C4b, from the scope)
        $payload       -> str,       // OPAQUE to the protocol (any payload; service reads it)
        $date          -> time
    ).

    // ---- shared packet state (non-hidden, like contacts/peer_ads) ----------

    // ---- client half (every consumer) ----
    // My registrations, keyed by service cid.
    my_notify_registrations is (global_id ->> my_registration_t) = (,).
    // Service cids with an in-flight register/rotate awaiting confirm (cleared
    // on confirm; gates which senders may plant a confirm_registration — E9).
    pending_notify_registers is (global_id ->> bool) = (,).

    // ---- service half (notifier packet) ----
    // Registrations, keyed by recipient cid.
    notify_registrations is (global_id ->> registration_t) = (,).
    // token_id -> recipient cid. Rotation/unregister DELETES entries, so a
    // revoked token dies on the index lookup — this IS revocation.
    notify_token_index is (global_id ->> global_id) = (,).
    // Set by the host at boot (set_vapid_public_key); echoed in every confirm
    // so the client's browser can pushManager.subscribe against it. PUBLIC key
    // only — the VAPID PRIVATE key never enters packet state.
    vapid_public_key is str = "".

    // ---- service half: per-sender scoped token maps ---------------------------
    // notify_sender_tokens[recipient][sender]: scoped token minted by issue_tokens
    // (E8 idempotent — re-issue keeps existing token; scope == the row scope).
    // The ONLY token store — registration carries no token.
    notify_sender_tokens is (global_id ->> (str ->> notify_token_t)) = (,).
    // notify_sender_muted[recipient][sender]: receive-mute flag set by
    // set_sender_muted. Stores FALSE when muted; ABSENT = enabled.
    notify_sender_muted  is (global_id ->> (str ->> bool)) = (,).

    // ---- client half: mirror of the per-sender tokens from the last confirm
    // my_notify_contact_tokens[service][sender]: the scoped token the service
    // returned for that sender in the confirm_registration; replaced wholesale
    // from $sender_tokens in each confirm (the confirm is the source of truth).
    my_notify_contact_tokens is (global_id ->> (str ->> notify_token_t)) = (,).

    hidden
    {
        _read_or_abort is (bin->any) = fn (_: bin) { abort "_read_or_abort is unset in a2a_notifications (call a2a_notifications::init)." when TRUE. }

        // App-injected hooks, unset-aborting defaults (the a2a_messaging::init
        // pattern). Each receives one record and returns the actions to append.
        //
        // on_notification_posted ($notification -> notification_t,
        //   $bindings -> webpush_binding_t[]): SERVICE side — a validated post.
        //   The daemon appends to its log (status unread) and sends one WebPush
        //   per binding. Zero bindings is valid (logged, nothing pushed).
        on_notification_posted is (any -> transaction::action::type[]) = fn (_: any) -> transaction::action::type[] { abort "on_notification_posted hook is unset in a2a_notifications (call a2a_notifications::init)." when TRUE. return []. }
        // on_notifications_marked_read ($recipient_cid, $notif_ids -> str[]+):
        //   SERVICE side — $notif_ids NIL means ALL. The daemon updates its log
        //   (unknown/foreign ids are ignored there — idempotent).
        on_notifications_marked_read is (any -> transaction::action::type[]) = fn (_: any) -> transaction::action::type[] { abort "on_notifications_marked_read hook is unset in a2a_notifications (call a2a_notifications::init)." when TRUE. return []. }
        // on_unregistered ($recipient_cid): SERVICE side — registration torn
        //   down; the daemon may purge that recipient's log.
        on_unregistered is (any -> transaction::action::type[]) = fn (_: any) -> transaction::action::type[] { abort "on_unregistered hook is unset in a2a_notifications (call a2a_notifications::init)." when TRUE. return []. }
        // on_notify_registration ($service_cid, $registration -> my_registration_t,
        //   $sender_tokens -> (str ->> notify_token_t),
        //   $sender_muted -> (str ->> bool)):
        //   CLIENT side — a confirm landed; the host surfaces $vapid_pub so the
        //   browser can create/refresh its WebPush subscription. $sender_tokens/
        //   $sender_muted are the full per-contact maps from the confirm so a
        //   consumer (the messenger's distribution engine) can diff/mirror them.
        on_notify_registration is (any -> transaction::action::type[]) = fn (_: any) -> transaction::action::type[] { abort "on_notify_registration hook is unset in a2a_notifications (call a2a_notifications::init)." when TRUE. return []. }
    }

    init = fn (_:(
        $_read_or_abort -> read: (bin->any),
        $on_notification_posted -> posted_cb: (any -> transaction::action::type[]),
        $on_notifications_marked_read -> marked_cb: (any -> transaction::action::type[]),
        $on_unregistered -> unregistered_cb: (any -> transaction::action::type[]),
        $on_notify_registration -> registration_cb: (any -> transaction::action::type[])
    ))
    {
        _read_or_abort -> read.
        on_notification_posted -> posted_cb.
        on_notifications_marked_read -> marked_cb.
        on_unregistered -> unregistered_cb.
        on_notify_registration -> registration_cb.
    }

    // ---- shared action builders (the a2a_messaging builders) ---------------
    fn _save_state (_) = (transaction::action::return_data ($kind -> $save_state)).
    fn _return_data (payload: any) = (transaction::action::return_data ($kind -> $data, $payload -> payload)).

    // ---- per-row scope (C4b) ------------------------------------------------
    // Notification tokens are owned by a CONTACT ROW (v3 §10.2, §14.3): the row of
    // the recipient identity `recipient_name` with the sender identity
    // `sender_name` on principal `sender_cid`. The scope string is unambiguous —
    // decimal length prefixes, so no name content can make two rows share a scope —
    // and is only ever built and compared through this fn, never parsed.
    fn row_scope (sender_cid: global_id, sender_name: str, recipient_name: str) -> str
    {
        return (_str sender_cid) + ":" + (_str (_strlen sender_name)) + ":" + sender_name + ":" + (_str (_strlen recipient_name)) + ":" + recipient_name.
    }
    // The scope of one of MY rows, seen from my side as the RECIPIENT of that
    // contact's notifications: the contact (peer cid, remote name) sends, my
    // identity receives.
    fn my_row_scope (identity: str, contact_ref: str) -> str
    {
        key = a2a_messaging::resolve_contact identity contact_ref.
        return row_scope (key $peer) (key $remote) identity.
    }

    // ---- service-side helpers ----------------------------------------------

    // Mint a per-row token for one (recipient, row scope) pair. Detached signature
    // over _value_id. The CALLER stores
    // the notify_sender_tokens slot + index entry.
    fn mint_notify_token_scoped (recipient: global_id, scope: str) -> notify_token_t
    {
        core is notify_token_core_t = (
            $version       -> 1,
            $service_cid   -> _get_container_id(),
            $recipient_cid -> recipient,
            $token_id      -> _new_id "ours notify token",
            $scope         -> scope,
            $iat           -> (current_transaction_info::get_transaction_time())?
        ).
        return ($c -> core, $s -> key_storage::default_sign (_value_id core)).
    }

    // The confirm leg every service-side mutator replies with (register /
    // update_bindings / issue_tokens / rotate_token / … — idempotent): this
    // service's VAPID public key, the registration's current bindings, and the
    // full per-sender token + mute maps (the client mirrors them wholesale —
    // re-confirms are idempotent replays), over the already-established
    // encrypted channel.
    fn confirm_actions (recipient: global_id) -> transaction::action::type[]
    {
        reg = notify_registrations recipient.
        abort "No registration to confirm." when reg == NIL.
        sender_tokens_map is (str ->> notify_token_t) = (,).
        if (notify_sender_tokens recipient) != NIL { sender_tokens_map -> (notify_sender_tokens recipient)?. }
        sender_muted_map is (str ->> bool) = (,).
        if (notify_sender_muted recipient) != NIL { sender_muted_map -> (notify_sender_muted recipient)?. }
        return [
            encrypted_channel::send_encrypted_tx recipient (
                $name -> confirm_registration_tx,
                $targ -> (
                    $vapid_pub     -> vapid_public_key,
                    $bindings      -> (reg? $bindings),
                    $sender_tokens -> sender_tokens_map,
                    $sender_muted  -> sender_muted_map,
                    $pv -> a2a_versions::wire_version
                )
            )
        ].
    }

    // ---- CAP-1 gate (SPEC §4, core 0.5.0) -------------------------------------
    // No capability-gated traffic to a contact that positively does NOT
    // advertise the capability. Deny ONLY on positive evidence: the peer
    // piggybacked a NON-EMPTY capability set (0.5.0 invite/restore legs) that
    // lacks core.notifications. Unknown / absent / empty caps PASS — pre-0.5
    // peers and pre-0.5-established contacts keep working (fail-open, aligned
    // with "old peers never crash"; owner-approved interpretation).
    fn peer_lacks_notifications (target: global_id) -> bool
    {
        caps = a2a_messaging::contact_caps target.
        if caps == NIL { return FALSE. }
        if (_count caps?|) == 0 { return FALSE. }
        found is bool = FALSE.
        sc caps? -- ( -> c)
        {
            if c == a2a_capabilities::cap_notifications { found -> TRUE. break. }
        }
        return found != TRUE.
    }

    // The CAP-1 denial, AS DATA (degrade, never abort user flows): the caller
    // gets a structured $ok/$error result it can render; nothing is sent.
    fn cap1_denial (target: global_id) -> transaction::results::type
    {
        return transaction::success [
            _return_data (
                $ok -> FALSE,
                $error -> (
                    $code     -> "capability_not_advertised",
                    $cap      -> a2a_capabilities::cap_notifications,
                    $message  -> "This contact's app does not advertise notification support (core.notifications), so notifications to it are disabled. Base messaging still works.",
                    $peer_cid -> target
                )
            )
        ].
    }

    // ---- client transactions (user-origin) -----------------------------------

    // Enroll with a notification service (must already be a contact — the
    // normal invite/introduction machinery; no new connection flow). $bindings
    // may be NIL: register first, add bindings once the browser subscribed
    // (E11 — zero bindings is a valid registration).
    trn notify_register _:($service -> service_ref: str, $bindings -> bindings: webpush_binding_t[]+)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).

        target_id = a2a_messaging::resolve_peer service_ref.
        // CAP-1: registering IS the start of capability-gated traffic — deny
        // as data when the service positively lacks core.notifications.
        if peer_lacks_notifications target_id { return cap1_denial target_id. }
        pending_notify_registers target_id -> TRUE.

        return encrypted_channel::execute_transaction target_id (fn (_) -> transaction::results::type {
            return transaction::success [
                encrypted_channel::send_encrypted_tx target_id (
                    $name -> register_tx,
                    $targ -> ($bindings -> bindings, $pv -> a2a_versions::wire_version)
                ),
                _return_data ($sent_to -> target_id),
                _save_state NIL
            ].
        }).
    }

    // Replace-all bindings update (the service re-confirms, which refreshes the
    // client copy too). Requires an existing registration with that service.
    trn notify_update_bindings _:($service -> service_ref: str, $bindings -> bindings: webpush_binding_t[])
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).

        target_id = a2a_messaging::resolve_peer service_ref.
        abort "No notification registration with that service." when (my_notify_registrations target_id) == NIL.

        return encrypted_channel::execute_transaction target_id (fn (_) -> transaction::results::type {
            return transaction::success [
                encrypted_channel::send_encrypted_tx target_id (
                    $name -> update_bindings_tx,
                    $targ -> ($bindings -> bindings, $pv -> a2a_versions::wire_version)
                ),
                _return_data ($sent_to -> target_id)
            ].
        }).
    }

    // Replace a single sender's scoped token OR all scoped tokens.
    // $contact present → rotate ONLY that sender's slot; $contact NIL →
    // rotate ALL scoped slots (panic button). Recovery path for a leaked token
    // or wholesale reset.
    trn notify_rotate_token _:($service -> service_ref: str, $identity -> identity: str+, $contact -> contact_ref: str+)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).

        target_id = a2a_messaging::resolve_peer service_ref.
        abort "No notification registration with that service." when (my_notify_registrations target_id) == NIL.
        pending_notify_registers target_id -> TRUE.

        // Resolve the optional $contact before entering the execute_transaction lambda
        // (resolve_contact reads state; resolving inside the callback is not needed).
        // sender_id NIL → rotate-all path on the service; non-NIL → per-sender path.
        sender_id is str+ = NIL.
        if contact_ref != NIL
        {
            abort "notify_rotate_token needs $identity with $contact." when identity == NIL.
            sender_id -> my_row_scope (identity?) (contact_ref?).
        }

        return encrypted_channel::execute_transaction target_id (fn (_) -> transaction::results::type {
            // Build $targ: $sender present → service picks per-sender path;
            // absent (empty tuple) → service picks rotate-all path.
            targ is any = ($pv -> a2a_versions::wire_version).
            if sender_id != NIL { targ -> ($sender -> sender_id?, $pv -> a2a_versions::wire_version). }
            return transaction::success [
                encrypted_channel::send_encrypted_tx target_id (
                    $name -> rotate_token_tx,
                    $targ -> targ
                ),
                _return_data ($sent_to -> target_id),
                _save_state NIL
            ].
        }).
    }

    // Tell the service to mute or unmute notifications from a given sender.
    // $muted TRUE → block; FALSE → unblock (delete entry — absent = enabled).
    // Runtime-only: no token change, no re-index. Service re-confirms so alice's state
    // mirror stays coherent. $contact is the sender's global_id (cid string accepted by SDK).
    trn notify_set_sender_muted _:($service -> service_ref: str, $identity -> identity: str, $contact -> contact_ref: str, $muted -> muted: bool)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).

        target_id = a2a_messaging::resolve_peer service_ref.
        contact_id = my_row_scope identity contact_ref.
        abort "No notification registration with that service." when (my_notify_registrations target_id) == NIL.

        return encrypted_channel::execute_transaction target_id (fn (_) -> transaction::results::type {
            return transaction::success [
                encrypted_channel::send_encrypted_tx target_id (
                    $name -> set_sender_muted_tx,
                    $targ -> ($sender -> contact_id, $muted -> muted, $pv -> a2a_versions::wire_version)
                ),
                _return_data ($sent_to -> target_id),
                _save_state NIL
            ].
        }).
    }

    // Tell the service to revoke the scoped tokens for each listed contact — no
    // re-mint (revoke-without-replace). Service deletes each sender's
    // index entry and notify_sender_tokens slot; posts against those token_ids abort at
    // step 3 (index lookup). Empty list / unknown-sender slots: tolerated (E4/E8).
    trn notify_revoke_contact_tokens _:($service -> service_ref: str, $identity -> identity: str, $contacts -> contact_refs: str[])
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).

        target_id = a2a_messaging::resolve_peer service_ref.
        contacts is str[] = [].
        sc contact_refs -- ( -> cr) { contacts (_count contacts|) -> (my_row_scope identity cr). }
        abort "No notification registration with that service." when (my_notify_registrations target_id) == NIL.

        return encrypted_channel::execute_transaction target_id (fn (_) -> transaction::results::type {
            return transaction::success [
                encrypted_channel::send_encrypted_tx target_id (
                    $name -> revoke_sender_tokens_tx,
                    $targ -> ($senders -> contacts, $pv -> a2a_versions::wire_version)
                ),
                _return_data ($sent_to -> target_id),
                _save_state NIL
            ].
        }).
    }

    // Relay a mark-read to the service's daemon log. $notif_ids NIL means mark
    // ALL my notifications read — the default an app fires on open. "Dismiss"
    // == mark_read in v1 (one verb, no separate dismissed state).
    trn notify_mark_read _:($service -> service_ref: str, $notif_ids -> notif_ids: str[]+)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).

        target_id = a2a_messaging::resolve_peer service_ref.
        abort "No notification registration with that service." when (my_notify_registrations target_id) == NIL.

        return encrypted_channel::execute_transaction target_id (fn (_) -> transaction::results::type {
            return transaction::success [
                encrypted_channel::send_encrypted_tx target_id (
                    $name -> mark_read_tx,
                    $targ -> ($notif_ids -> notif_ids, $pv -> a2a_versions::wire_version)
                ),
                _return_data ($sent_to -> target_id)
            ].
        }).
    }

    // Full teardown with a service: tell it to drop my registration, clear my
    // local copy. (Revoke-without-replace == unregister; rotation is the
    // keep-registered recovery path.)
    trn notify_unregister _:($service -> service_ref: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).

        target_id = a2a_messaging::resolve_peer service_ref.
        if (my_notify_registrations target_id) != NIL { delete my_notify_registrations target_id. }
        if (pending_notify_registers target_id) != NIL { delete pending_notify_registers target_id. }
        // The contact-token mirror goes with the registration: the service
        // purges its token store on unregister, so a kept mirror would be a
        // stale-token source (e.g. a distribution engine rebuilding handout
        // blobs from it after the tokens died at the service).
        if (my_notify_contact_tokens target_id) != NIL { delete my_notify_contact_tokens target_id. }

        return encrypted_channel::execute_transaction target_id (fn (_) -> transaction::results::type {
            return transaction::success [
                encrypted_channel::send_encrypted_tx target_id (
                    $name -> unregister_tx,
                    $targ -> ($pv -> a2a_versions::wire_version,)
                ),
                _return_data ($sent_to -> target_id),
                _save_state NIL
            ].
        }).
    }

    // Ask the service to mint scoped tokens for each contact in $contacts. The
    // service cap is issue_max_senders (256) per call; this wrapper pages the
    // list into batches automatically so callers never need to handle paging.
    // Re-issuing a contact the service already has a token for is idempotent (E8).
    // Requires an existing registration with the service.
    trn notify_issue_tokens _:($service -> service_ref: str, $identity -> identity: str, $contacts -> contact_refs: str[])
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).

        target_id = a2a_messaging::resolve_peer service_ref.
        contacts is str[] = [].
        sc contact_refs -- ( -> cr) { contacts (_count contacts|) -> (my_row_scope identity cr). }
        abort "No notification registration with that service." when (my_notify_registrations target_id) == NIL.

        return encrypted_channel::execute_transaction target_id (fn (_) -> transaction::results::type {
            // Page the contact list into batches of issue_max_senders.
            batch is str[] = [].
            actions is transaction::action::type[] = [].
            sc contacts -- ( -> sender)
            {
                batch (_count batch|) -> sender.
                if (_count batch) == issue_max_senders
                {
                    actions (_count actions|) -> encrypted_channel::send_encrypted_tx target_id (
                        $name -> issue_tokens_tx,
                        $targ -> ($senders -> batch, $pv -> a2a_versions::wire_version)
                    ).
                    batch -> [].
                }
            }
            if (_count batch) > 0
            {
                actions (_count actions|) -> encrypted_channel::send_encrypted_tx target_id (
                    $name -> issue_tokens_tx,
                    $targ -> ($senders -> batch, $pv -> a2a_versions::wire_version)
                ).
            }
            actions (_count actions|) -> _return_data ($sent_to -> target_id).
            actions (_count actions|) -> _save_state NIL.
            return transaction::success actions.
        }).
    }

    // Export the per-contact handout blob for one contact ("to notify me: this
    // service, this contact's scoped token"). The token must already exist in
    // my_notify_contact_tokens (i.e. a confirm after notify_issue_tokens has
    // landed). Distribution is out of protocol — it rides ordinary
    // send_message/send_file or the messenger's distribution engine.
    fn build_notify_address (service_ref: str, identity: str, contact_ref: str) -> bin
    {
        target_id = a2a_messaging::resolve_peer service_ref.
        reg = my_notify_registrations target_id.
        abort "No notification registration with that service." when reg == NIL.
        contact_id = my_row_scope identity contact_ref.
        outer = my_notify_contact_tokens target_id.
        abort "No scoped token for that contact — call notify_issue_tokens first." when outer == NIL.
        tok = (outer?) contact_id.
        abort "No scoped token for that contact — call notify_issue_tokens first." when tok == NIL.
        addr is notify_address_t = (
            $version      -> 1,
            $service_cid  -> (reg? $service_cid),
            $service_name -> (reg? $service_name),
            $token        -> tok?
        ).
        return _write addr.
    }

    trn readonly export_notify_address _:($service -> service_ref: str, $identity -> identity: str, $contact -> contact_ref: str)
    {
        blob = build_notify_address service_ref identity contact_ref.
        return ($blob -> blob, $service_cid -> (_str (a2a_messaging::resolve_peer service_ref))).
    }

    // THE parallel of send_message, against a handout instead of a contact:
    // parse the blob, stamp a wire_id from the shared _new_id namespace, and
    // emit ONE BARE signed send of post_notification to the blob's service —
    // deliberately NOT send_encrypted_tx (the sender never has a channel with
    // the service; the token is the sole authorization) and deliberately NO
    // monitoring copy (D-4: the forced-monitoring contract covers messages;
    // notifications are wake-up signals). Fire-and-forget: no response leg.
    // Parse and structurally validate a handout. The notification service is
    // the final authorization authority (live token index + exact stored token
    // + sender scope); a sender intentionally need not be its contact and thus
    // does not necessarily possess service keys for local signature checking.
    fn decode_notify_address (address_blob: bin) -> notify_address_t
    {
        addr = (_read_or_abort address_blob) safe notify_address_t.
        abort "Unsupported notify address version." when (addr $version) != 1.
        abort "Unsupported notify token version." when (addr $token $c $version) != 1.
        abort "Notify address service does not match its token." when (addr $service_cid) != (addr $token $c $service_cid).
        return addr.
    }

    // Reusable fire-and-forget builder. The caller supplies wire_id so a post
    // produced by send_message carries that message's actual stable id.
    // $from_name: my sending identity; $to_name: the recipient identity the handout
    // came from. The token must be scoped to exactly that row.
    fn notification_send_action (address_blob: bin, payload: str, wire_id: str, from_name: str, to_name: str) -> transaction::action::type
    {
        addr = decode_notify_address address_blob.
        abort "Notification payload exceeds " + (_str payload_max_bytes) + " bytes." when (_strlen payload) > payload_max_bytes.
        abort "Notify address is not scoped to this identity pair." when (addr $token $c $scope) != row_scope (_get_container_id()) from_name to_name.
        return transaction::action::send (addr $service_cid) (
            $name -> post_notification_tx,
            $targ -> (
                $token     -> (addr $token),
                $payload   -> payload,
                $wire_id   -> wire_id,
                $from_name -> from_name,
                $to_name   -> to_name,
                $pv -> a2a_versions::wire_version
            )
        ).
    }

    trn send_notification _:($address -> address_blob: bin, $payload -> payload: str, $identity -> identity: str, $to_name -> to_name: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).

        wire_id = _str (_new_id "ours notification").
        addr = decode_notify_address address_blob.
        return transaction::success [
            notification_send_action address_blob payload wire_id identity to_name,
            _return_data ($sent_to -> (addr $service_cid), $wire_id -> wire_id)
        ].
    }

    // ---- service transactions -------------------------------------------------

    // Host-fired at daemon boot: the VAPID PUBLIC key echoed in every confirm
    // (the browser needs it as applicationServerKey). The PRIVATE key stays in
    // the daemon's env/file — it must never enter packet state.
    trn set_vapid_public_key _:($key -> key: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        vapid_public_key -> key.
        return transaction::success [
            _return_data ($ok -> TRUE),
            _save_state NIL
        ].
    }

    // SERVICE inbound: enroll the channel-authenticated sender. Registration
    // mints NO token — per-contact scoped tokens are minted exclusively by
    // issue_tokens. Re-register is idempotent recovery (E8): existing scoped
    // tokens stay untouched (already-distributed handouts stay valid) and
    // bindings are replaced only when provided; the confirm is re-sent either way.
    fn handle_register (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().

        recipient = current_transaction_info::get_external_envelope_or_abort() $from.
        bindings is webpush_binding_t[] = [].
        if (args $bindings) != NIL { bindings -> (args $bindings) safe (webpush_binding_t[]). }

        existing = notify_registrations recipient.
        if existing != NIL
        {
            // E8: replace bindings only when the caller sent some. Registration
            // mints NOTHING — per-contact tokens come only from issue_tokens.
            if (args $bindings) != NIL
            {
                notify_registrations recipient -> (
                    $version       -> (existing? $version),
                    $recipient_cid -> (existing? $recipient_cid),
                    $bindings      -> bindings,
                    $created_at    -> (existing? $created_at)
                ).
            }
        }
        else
        {
            notify_registrations recipient -> (
                $version       -> 1,
                $recipient_cid -> recipient,
                $bindings      -> bindings,
                $created_at    -> (current_transaction_info::get_transaction_time())?
            ).
        }

        actions is transaction::action::type[] = confirm_actions recipient.
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }

    // SERVICE inbound: replace-all bindings for a registered sender; re-confirm.
    fn handle_update_bindings (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().

        recipient = current_transaction_info::get_external_envelope_or_abort() $from.
        existing = notify_registrations recipient.
        abort "No notification registration for this sender." when existing == NIL.

        bindings is webpush_binding_t[] = [].
        if (args $bindings) != NIL { bindings -> (args $bindings) safe (webpush_binding_t[]). }
        notify_registrations recipient -> (
            $version       -> (existing? $version),
            $recipient_cid -> (existing? $recipient_cid),
            $bindings      -> bindings,
            $created_at    -> (existing? $created_at)
        ).

        actions is transaction::action::type[] = confirm_actions recipient.
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }

    // SERVICE inbound: mint (or re-use) a scoped token for each requested sender
    // cid and return the current per-sender map in the confirm.
    //
    //   $senders: str[]+ (row scopes)  — non-empty, max issue_max_senders (batch cap).
    //
    // Edge cases:
    //   E8: re-issue for an already-known sender keeps the existing token bytes
    //       unchanged (idempotent — test proves byte-stability across repeat calls).
    //   V11: empty $senders → abort (the type is non-empty; no partial mints).
    //   V12: >issue_max_senders entries → abort; client wrapper pages for you.
    // The handler does NOT check whether each sender is a contact of either side —
    // that is intentional (V1: service cannot know R's contact set; any cid R
    // names is eligible for a scoped token).
    fn handle_issue_tokens (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().

        recipient = current_transaction_info::get_external_envelope_or_abort() $from.
        abort "No notification registration for this sender." when (notify_registrations recipient) == NIL.

        senders is str[] = (args $senders) safe (str[]).
        abort "issue_tokens requires at least one sender ($senders must be non-empty — V11)." when (_count senders) == 0.
        abort "issue_tokens batch exceeds the " + (_str issue_max_senders) + "-sender cap — V12." when (_count senders) > issue_max_senders.

        // E8: load existing per-sender map for this recipient (may be empty on
        // the first call).
        existing_map is (str ->> notify_token_t) = (,).
        if (notify_sender_tokens recipient) != NIL { existing_map -> (notify_sender_tokens recipient)?. }

        sc senders -- ( -> sender)
        {
            // Only mint when there is no existing token for this sender.
            if (existing_map sender) == NIL
            {
                token = mint_notify_token_scoped recipient sender.
                existing_map sender -> token.
                notify_token_index (token $c $token_id) -> recipient.
            }
        }
        notify_sender_tokens recipient -> existing_map.

        actions is transaction::action::type[] = confirm_actions recipient.
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }

    // SERVICE inbound: atomically replace tokens — two paths:
    // · $sender present → per-sender path: rotate ONLY that sender's scoped
    //   token; old token_id dies on index delete; fresh scoped token minted / stored /
    //   indexed in the same transaction. Other senders untouched.
    // · $sender absent/NIL → rotate-all (panic button): every scoped slot in
    //   notify_sender_tokens. Keys collected first to avoid mutation-while-iterating;
    //   each old index entry deleted and new token minted / stored / indexed.
    fn handle_rotate_token (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().

        recipient = current_transaction_info::get_external_envelope_or_abort() $from.
        existing = notify_registrations recipient.
        abort "No notification registration for this sender." when existing == NIL.

        sender is str+ = NIL.
        if (args $sender) != NIL { sender -> (args $sender) safe str. }

        if sender != NIL
        {
            // Per-sender path: rotate exactly one scoped token atomically.
            sender_cid = sender?.
            existing_map is (str ->> notify_token_t) = (,).
            if (notify_sender_tokens recipient) != NIL { existing_map -> (notify_sender_tokens recipient)?. }
            old_tok = existing_map sender_cid.
            abort "No scoped token for this sender." when old_tok == NIL.
            delete notify_token_index (old_tok? $c $token_id).
            new_tok = mint_notify_token_scoped recipient sender_cid.
            existing_map sender_cid -> new_tok.
            notify_sender_tokens recipient -> existing_map.
            notify_token_index (new_tok $c $token_id) -> recipient.
        }
        else
        {
            // Rotate-all path (Q9 panic button): every scoped slot. Keys are
            // collected first (two-pass — avoid mutation-while-iterating the
            // map), then each slot rotates atomically. No scoped tokens yet →
            // no-op rotate; the confirm still replays the (empty) maps.
            if (notify_sender_tokens recipient) != NIL
            {
                existing_map is (str ->> notify_token_t) = (,).
                existing_map -> (notify_sender_tokens recipient)?.
                sender_keys is str[] = [].
                sc existing_map -- (s -> _) { sender_keys (_count sender_keys|) -> s. }
                sc sender_keys -- ( -> s)
                {
                    old_tok = existing_map s.
                    if old_tok != NIL
                    {
                        delete notify_token_index (old_tok? $c $token_id).
                        new_tok = mint_notify_token_scoped recipient s.
                        existing_map s -> new_tok.
                        notify_token_index (new_tok $c $token_id) -> recipient.
                    }
                }
                notify_sender_tokens recipient -> existing_map.
            }
        }

        actions is transaction::action::type[] = confirm_actions recipient.
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }

    // SERVICE inbound: toggle the receive-mute flag for a named sender:
    // $muted TRUE → write notify_sender_muted[recipient][sender] -> FALSE (the map
    //   stores FALSE when receive-disabled — present entry = muted).
    // $muted FALSE → DELETE the entry — absent = enabled, keeps state minimal.
    // Runtime-only: no token change, no re-index. Replies confirm so the client
    // mirror stays coherent. Gate: registered-recipient only (shared gate pattern).
    fn handle_set_sender_muted (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().

        recipient = current_transaction_info::get_external_envelope_or_abort() $from.
        abort "No notification registration for this sender." when (notify_registrations recipient) == NIL.

        sender = (args $sender) safe str.
        muted  = (args $muted)  safe bool.

        inner is (str ->> bool) = (,).
        if (notify_sender_muted recipient) != NIL { inner -> (notify_sender_muted recipient)?. }

        if muted == TRUE
        {
            // Mute: store FALSE (= receive-disabled map semantics;
            // present entry = muted, absent = enabled — keeps state minimal).
            inner sender -> FALSE.
        }
        else
        {
            // Unmute: delete entry — absent = enabled (minimal-state rule).
            if (inner sender) != NIL { delete inner sender. }
        }
        notify_sender_muted recipient -> inner.

        actions is transaction::action::type[] = confirm_actions recipient.
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }

    // SERVICE inbound: revoke the scoped tokens for each listed sender — no
    // re-mint (revoke-without-replace). For each sender in $senders:
    // delete its token_id from notify_token_index (posts against those token_ids
    // abort at step 3) and remove its slot from notify_sender_tokens.
    // Re-confirms once after all senders processed. Idempotent: unknown senders
    // and absent slots are tolerated — delete of absent = no-op (E4/E8).
    fn handle_revoke_sender_tokens (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().

        recipient = current_transaction_info::get_external_envelope_or_abort() $from.
        abort "No notification registration for this sender." when (notify_registrations recipient) == NIL.

        senders is str[] = (args $senders) safe (str[]).

        existing_map is (str ->> notify_token_t) = (,).
        if (notify_sender_tokens recipient) != NIL { existing_map -> (notify_sender_tokens recipient)?. }

        sc senders -- ( -> sender)
        {
            old_tok = existing_map sender.
            if old_tok != NIL
            {
                // Revoke: drop index entry (posts using this token_id abort at step
                // 3) and remove the sender slot (no re-mint).
                delete notify_token_index (old_tok? $c $token_id).
                delete existing_map sender.
            }
            // Unknown sender: no-op (delete of absent slot tolerated — E4/E8).
        }
        notify_sender_tokens recipient -> existing_map.

        actions is transaction::action::type[] = confirm_actions recipient.
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }

    // SERVICE inbound: full teardown for a registered sender — registration,
    // every scoped token (slot + index entry) and the mute map removed, then
    // the hook lets the daemon purge its log (hook actions before the save,
    // the remove_contact composition). Re-register + issue_tokens starts from
    // a clean slate (old handouts die at the index lookup — E4).
    fn handle_unregister (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().

        recipient = current_transaction_info::get_external_envelope_or_abort() $from.
        existing = notify_registrations recipient.
        abort "No notification registration for this sender." when existing == NIL.

        // Revoke every scoped token: two-pass (collect keys, then delete) to
        // avoid mutation-while-iterating.
        if (notify_sender_tokens recipient) != NIL
        {
            token_map is (str ->> notify_token_t) = (notify_sender_tokens recipient)?.
            sender_keys is str[] = [].
            sc token_map -- (s -> _) { sender_keys (_count sender_keys|) -> s. }
            sc sender_keys -- ( -> s)
            {
                tok = token_map s.
                if tok != NIL { delete notify_token_index (tok? $c $token_id). }
            }
            delete notify_sender_tokens recipient.
        }
        if (notify_sender_muted recipient) != NIL { delete notify_sender_muted recipient. }
        delete notify_registrations recipient.

        actions is transaction::action::type[] = [].
        sc on_unregistered ($recipient_cid -> recipient) -- ( -> a)
        {
            actions (_count actions|) -> a.
        }
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }

    // SERVICE inbound: a registered sender marks its notifications read. The
    // ids (or NIL = ALL) pass straight through to the daemon hook — the daemon
    // updates its log and ignores non-matching ids (E7, idempotent). The hook
    // only ever receives the CALLER's own recipient_cid, so one recipient can
    // never mark another's notifications.
    fn handle_mark_read (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().

        recipient = current_transaction_info::get_external_envelope_or_abort() $from.
        abort "No notification registration for this sender." when (notify_registrations recipient) == NIL.

        notif_ids is str[]+ = NIL.
        if (args $notif_ids) != NIL { notif_ids -> (args $notif_ids) safe (str[]). }

        return transaction::success (on_notifications_marked_read (
            $recipient_cid -> recipient,
            $notif_ids     -> notif_ids
        )).
    }

    // CLIENT inbound: a service confirmed (or refreshed) my registration. Only
    // a service I am PENDING with or ALREADY registered with may plant one —
    // an unsolicited confirm from any other contact aborts (E9).
    fn handle_confirm_registration (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort().

        sender_id = current_transaction_info::get_external_envelope_or_abort() $from.
        abort "Unsolicited registration confirm." when (pending_notify_registers sender_id) == NIL && (my_notify_registrations sender_id) == NIL.

        vapid_pub = (args $vapid_pub) safe str.
        bindings is webpush_binding_t[] = [].
        if (args $bindings) != NIL { bindings -> (args $bindings) safe (webpush_binding_t[]). }

        service_name is str = "".
        c = a2a_messaging::contacts sender_id.
        if c != NIL { service_name -> c? $name. }

        myreg is my_registration_t = (
            $service_cid  -> sender_id,
            $service_name -> service_name,
            $vapid_pub    -> vapid_pub,
            $bindings     -> bindings,
            $created_at   -> (current_transaction_info::get_transaction_time())?
        ).
        my_notify_registrations sender_id -> myreg.
        if (pending_notify_registers sender_id) != NIL { delete pending_notify_registers sender_id. }

        // Replace the contact-token mirror from the confirm wholesale — the
        // confirm is the single source of truth; re-confirms are idempotent
        // replays. The mute map is passed through to the hook so a consumer
        // (e.g. the messenger's distribution engine) can mirror it too.
        // C4b (review #206): only scopes of rows I still hold are mirrored. A
        // delayed confirm issued before a row's removal must not bring its token
        // back; the service slot itself is revoked by the row-removed hook.
        mine is (str ->> bool) = (,).
        sc a2a_messaging::name_contacts -- (k -> _) { mine (row_scope (k $peer) (k $remote) (k $local)) -> TRUE. }
        sender_tokens_map is (str ->> notify_token_t) = (,).
        if (args $sender_tokens) != NIL
        {
            sc ((args $sender_tokens) safe (str ->> notify_token_t)) -- (sc_ -> t) { if (mine sc_) != NIL { sender_tokens_map sc_ -> t. } }
        }
        my_notify_contact_tokens sender_id -> sender_tokens_map.
        sender_muted_map is (str ->> bool) = (,).
        if (args $sender_muted) != NIL
        {
            sc ((args $sender_muted) safe (str ->> bool)) -- (sc_ -> m) { if (mine sc_) != NIL { sender_muted_map sc_ -> m. } }
        }

        actions is transaction::action::type[] = [].
        sc on_notify_registration ($service_cid -> sender_id, $registration -> myreg,
                                   $sender_tokens -> sender_tokens_map, $sender_muted -> sender_muted_map) -- ( -> a)
        {
            actions (_count actions|) -> a.
        }
        actions (_count actions|) -> _save_state NIL.
        return transaction::success actions.
    }

    // SERVICE inbound: the notification ingest. The ONE inbound that accepts a
    // BARE signed send (origin external, NO check_encrypted_or_abort by
    // design): the sender is typically a packet this service never met, and the
    // token is the sole authorization. Validation order matters (abort on first
    // failure, mutate nothing):
    //   1. parse-safe + version   2. minted by THIS service   3. live index
    //   entry matching $recipient_cid (rotation/revocation/unregister deletes
    //   entries, so revocation is a state lookup)   4. sender binding — the
    //   signature-verified envelope $from must equal the token's $scope
    //   (evaluated before byte-equality: mufl has no reverse _str() to recover
    //   a global_id from the scope string; observably equivalent to the intended
    //   order)   5. byte-equality vs the STORED token in
    //   notify_sender_tokens[recipient][sender] (_value_id) — forging any
    //   field, $scope included, requires possessing the exact minted artifact;
    //   no signature re-verification is needed because we compare against what
    //   we ourselves stored   6. mute check (FALSE stored = muted, absent =
    //   enabled)   7. payload cap.
    // All checks precede hook/store writes. Fire-and-forget: no reply
    // leg — an aborted post is invisible to the sender (mute is unprobeable).
    fn handle_post_notification (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).

        sender_id = current_transaction_info::get_external_envelope_or_abort() $from.

        token = (args $token) safe notify_token_t.
        abort "Unsupported notify token version." when (token $c $version) != 1.
        abort "Token was not minted by this service." when (token $c $service_cid) != _get_container_id().
        indexed = notify_token_index (token $c $token_id).
        abort "Unknown or revoked notification token." when indexed == NIL.
        abort "Token recipient does not match its index entry." when indexed? != (token $c $recipient_cid).
        reg = notify_registrations (token $c $recipient_cid).
        abort "No registration for the token's recipient." when reg == NIL.

        // Row binding (C4b): the token's $scope must be exactly the row of the
        // signature-authenticated envelope $from with the claimed sender and
        // recipient identity names. Any other scope dies here.
        from_name = a2a_versions::opt_str (args $from_name) "".
        to_name = a2a_versions::opt_str (args $to_name) "".
        scope = row_scope sender_id from_name to_name.
        abort "Token is not bound to this sender." when (token $c $scope) != scope.
        // Byte-equality vs notify_sender_tokens[recipient][scope]. Absent
        // outer map or absent slot both abort (never-issued or revoked).
        scoped_outer = notify_sender_tokens (token $c $recipient_cid).
        abort "Token is not bound to this sender." when scoped_outer == NIL.
        scoped_tok_entry = (scoped_outer?) scope.
        abort "Token is not bound to this sender." when scoped_tok_entry == NIL.
        abort "Presented token does not match the stored registration." when (_value_id token) != (_value_id scoped_tok_entry?).
        // Mute check: FALSE stored = muted; absent = enabled.
        muted_outer = notify_sender_muted (token $c $recipient_cid).
        if muted_outer != NIL
        {
            muted_entry = muted_outer? scope.
            abort "Notifications from this sender are disabled." when muted_entry != NIL.
        }

        payload = (args $payload) safe str.
        abort "Notification payload exceeds " + (_str payload_max_bytes) + " bytes." when (_strlen payload) > payload_max_bytes.

        wire_id is str = "".
        if (args $wire_id) != NIL { wire_id -> (args $wire_id) safe str. }

        notification is notification_t = (
            $version       -> 1,
            $notif_id      -> _str (_new_id "ours notif"),
            $wire_id       -> wire_id,
            $recipient_cid -> (token $c $recipient_cid),
            $sender_cid    -> sender_id,
            $identity      -> to_name,
            $from_name     -> from_name,
            $payload       -> payload,
            $date          -> (current_transaction_info::get_transaction_time())?
        ).
        return transaction::success (on_notification_posted (
            $notification -> notification,
            $bindings     -> (reg? $bindings)
        )).
    }

    // Inbound trn stubs (declared AFTER their handlers — define-before-use).
    trn register args: any { return handle_register args. }
    trn update_bindings args: any { return handle_update_bindings args. }
    trn rotate_token args: any { return handle_rotate_token args. }
    trn unregister args: any { return handle_unregister args. }
    trn mark_read args: any { return handle_mark_read args. }
    trn confirm_registration args: any { return handle_confirm_registration args. }
    trn post_notification args: any { return handle_post_notification args. }
    trn issue_tokens args: any { return handle_issue_tokens args. }
    trn set_sender_muted args: any { return handle_set_sender_muted args. }
    trn revoke_sender_tokens args: any { return handle_revoke_sender_tokens args. }

    // ---- upgrade: state export / import helpers ------------------------------
    // NOT transactions: each app's export_state/import_state composes these with
    // its other state (the export_core_state contract). No secret material lives
    // in either half by construction — the VAPID private key never enters packet
    // state, and tokens are bearer artifacts the state must keep anyway.

    fn export_notify_state (_) -> any
    {
        return (
            $my_notify_registrations  -> my_notify_registrations,
            $notify_registrations     -> notify_registrations,
            $notify_token_index       -> notify_token_index,
            $vapid_public_key         -> vapid_public_key,
            $notify_sender_tokens     -> notify_sender_tokens,
            $notify_sender_muted      -> notify_sender_muted,
            $my_notify_contact_tokens -> my_notify_contact_tokens
        ).
    }

    fn import_notify_state (data: any) -> nil
    {
        // Every field is optional (an export that predates this LIBRARY —
        // i.e. carries no notify fields at all — imports unchanged with the
        // defaults in place; 0.3-era exports with token-bearing registration
        // records are NOT a supported input, no such deployments exist).
        // pending_notify_registers is transient by design: an in-flight
        // register/rotate does not survive an export/import (re-register is
        // idempotent — E8).
        if (data $my_notify_registrations) != NIL
        {
            my_notify_registrations -> (data $my_notify_registrations) safe (global_id ->> my_registration_t).
        }
        if (data $notify_registrations) != NIL
        {
            notify_registrations -> (data $notify_registrations) safe (global_id ->> registration_t).
        }
        if (data $notify_token_index) != NIL
        {
            notify_token_index -> (data $notify_token_index) safe (global_id ->> global_id).
        }
        if (data $vapid_public_key) != NIL
        {
            vapid_public_key -> (data $vapid_public_key) safe str.
        }
        // v2 fields: individually guarded so a v1-era export imports cleanly
        // with the defaults (empty maps) in place — fixture test relies on this.
        if (data $notify_sender_tokens) != NIL
        {
            notify_sender_tokens -> (data $notify_sender_tokens) safe (global_id ->> (str ->> notify_token_t)).
        }
        if (data $notify_sender_muted) != NIL
        {
            notify_sender_muted -> (data $notify_sender_muted) safe (global_id ->> (str ->> bool)).
        }
        if (data $my_notify_contact_tokens) != NIL
        {
            my_notify_contact_tokens -> (data $my_notify_contact_tokens) safe (global_id ->> (str ->> notify_token_t)).
        }
        pending_notify_registers -> (,).
    }
}
