// Self-contained test actor for the core-3.0 ephemeral-invite suite
// (T/V/RC-series).
//
// DERIVED locally for the core repo — it does NOT vendor any consumer/daemon
// source. It loads only the shared core libraries this suite exercises
// (a2a_protocol + a2a_messaging + their stdlib deps) and provides the MINIMUM
// host wiring a packet needs: the storage hooks a2a_messaging::init requires, a
// tiny inbox, export/import wrappers (migration scenario), and the
// `qa_*` probe trns the driver uses to inject adversarial inputs and read state.
//
// The compiler bounds meta-stage type-level reduction PER COMPILED UNIT (adapt
// src/eval/meta_reduction_fuel.h, 1M steps), so focused cells live in separate
// units (corpus/mig/migapp actors).
//
// The invite redeem flow, send_message and export/import do not depend on
// a2a_capabilities init; only the advertise/receipt probes wire it. The redeem
// transactions themselves (generate_invite / add_contact /
// submit_invite_response / complete_invite) live in a2a_messaging and are
// library-routed, so no ::actor:: shim is needed.

application actor loads libraries
    identity_proof_document,
    attestation_document,
    native_attestation_document,
    transaction_message_decoder,
    address_document,
    address_document_types,
    key_utils,
    key_storage,
    e2e,
    continuation,
    encrypted_channel,
    a2a_versions,
    a2a_capabilities,
    a2a_protocol,
    a2a_messaging,
    current_transaction_info,
    protocol_container,
    version
    uses transactions
{
    // The agent id of the drivers' "self" (tests/agents.mjs), and of the agent the
    // crafted invites and completions name.
    self_agent = "06c604b332b386b6cce8355ccf27fffd".
    fake_agent = "84561dc79ffa757046295d9ba015b60c".

    hidden
    {
        // Minimal inbox (the app owns message storage; the core calls the hook).
        metadef msg_t: ($sender -> global_id, $text -> str, $wire_id -> str, $reply_wire -> str, $message_kind -> a2a_protocol::message_kind_t,
                        $identity -> str+, $from_agent -> str+, $from_type -> str+, $sender_name -> str+).
        inbox is msg_t[] = [].

        // Minimal file store (the app owns file storage; the core calls the hook).
        metadef file_t: ($sender -> global_id, $filename -> str, $mime -> str, $wire_id -> str, $reply_wire -> str).
        files is file_t[] = [].

        // Wire the deserialization primitive into the libraries that need it.
        _read_or_abort = grab( _read_or_abort ).
        key_storage::init ($_read_or_abort -> _read_or_abort).
        encrypted_channel::init ($_read_or_abort -> _read_or_abort).

        // Host-protocol action helpers (the driver resolves on kind "data").
        fn _save_state (_) = (transaction::action::return_data ($kind -> $save_state)).
        fn _return_data (payload: any) = (transaction::action::return_data ($kind -> $data, $payload -> payload)).
        fn _notify_agent (payload: any) = (transaction::action::return_data ($kind -> $notify_agent, $payload -> payload)).

        // Receipt consumer log (core 0.7.0) — the driver's RC-series probe.
        receipts_log is any[] = [].

        // core 0.13 TEST-ONLY probe ephemerals (cross-redeemer leg-1 isolation).
        // Hidden and fixture-local: never exported, never reachable from production.
        qa_leg1_keys is (str ->> secretkey_encrypt) = (,).

        // Storage hooks: deposit inbound messages; send/remove are no-ops.
        a2a_messaging::init (
            $_read_or_abort -> _read_or_abort,
            $on_message_received -> fn (arg: any) -> transaction::action::type[]
            {
                sid = (arg $sender_id) safe global_id.
                txt = (arg $text) safe str.
                wid is str = "".
                if (arg $wire_id) != NIL { wid -> (arg $wire_id) safe str. }
                rw is str = "".
                if (arg $reply_to) != NIL { rw -> ((arg $reply_to) $wire_id) safe str. }
                mk is a2a_protocol::message_kind_t = a2a_protocol::message_kind_text.
                if (arg $message_kind) != NIL { mk -> (arg $message_kind) safe a2a_protocol::message_kind_t. }
                inbox (_count inbox|) -> ($sender -> sid, $text -> txt, $wire_id -> wid, $reply_wire -> rw, $message_kind -> mk,
                                          $identity -> ((arg $identity) safe str), $from_agent -> ((arg $from_agent) safe str),
                                          $from_type -> ((arg $from_type) safe str), $sender_name -> ((arg $sender_name) safe str),
                                          $link -> ((arg $link) == TRUE)).
                return [ _notify_agent ($event -> $message_received), _save_state NIL ].
            },
            $on_message_sent -> fn (_: any) -> transaction::action::type[] { return []. },
            $on_contact_removed -> fn (_: any) -> transaction::action::type[] { return []. },
            $on_file_received -> fn (arg: any) -> transaction::action::type[]
            {
                sid = (arg $sender_id) safe global_id.
                fname = (arg $filename) safe str.
                mt = (arg $mime) safe str.
                wid is str = "".
                if (arg $wire_id) != NIL { wid -> (arg $wire_id) safe str. }
                rw is str = "".
                if (arg $reply_to) != NIL { rw -> ((arg $reply_to) $wire_id) safe str. }
                files (_count files|) -> ($sender -> sid, $filename -> fname, $mime -> mt, $wire_id -> wid, $reply_wire -> rw).
                return [ _notify_agent ($event -> $file_received), _save_state NIL ].
            },
            $on_file_sent -> fn (_: any) -> transaction::action::type[] { return []. },
            $on_receipt_received -> fn (arg: any) -> transaction::action::type[]
            {
                receipts_log (_count receipts_log|) -> arg.
                return [ _notify_agent ($event -> $receipt_received), _save_state NIL ].
            }
        ).

    }

    // ---- minimal host surface used by the driver ----
    trn readonly list_incoming_messages _ { return ($inbox -> inbox). }
    trn readonly list_incoming_files _ { return ($files -> files). }

    trn readonly export_address_document _ { return (_write address_document::get_my_address_document()). }

    // export/import wrappers (migration scenario): the core state under $core, as a
    // host would compose it. (The app inbox is not part of this suite's migration
    // assertions, so it is omitted to keep the fixture minimal.)
    trn readonly export_state _ { return ($core -> (a2a_messaging::export_core_state NIL)). }
    trn import_state data: any
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        a2a_messaging::import_core_state (data $core).
        return transaction::success [ _return_data ($imported -> TRUE), _save_state NIL ].
    }

    // ================= TEST PROBES =================
    trn readonly qa_my_cid _ { return ($cid -> _get_container_id()). }
    trn readonly qa_export_ad _ { return ($ad -> (_write address_document::get_my_address_document())). }

    // Counts over the (non-hidden) core state — for receiver-side assertions.
    trn readonly qa_state _
    {
        return (
            $n_contacts -> (_count a2a_messaging::contacts),
            $n_rows -> (_count a2a_messaging::name_contacts),
            $n_peer_ads -> (_count a2a_messaging::peer_ads),
            $n_pending_invites -> (_count a2a_messaging::pending_invites),
            $n_pending_redemptions -> (_count a2a_messaging::pending_redemptions)
        ).
    }

    // export-secrecy: hand back export_core_state so the driver confirms neither
    // ephemeral secret store appears in the portable export.
    trn readonly qa_export_core _ { return ($core -> (a2a_messaging::export_core_state NIL)). }

    // ---- receive-side E2E dedup window QA ----
    trn qa_dedup_note _:($contact -> cid: global_id, $wire_id -> wid: str)
    {
        a2a_messaging::delivered_note cid wid "".
        return transaction::success [ _return_data ($noted -> TRUE), _save_state NIL ].
    }
    trn readonly qa_dedup_state _:($contact -> cid: global_id)
    {
        q = a2a_messaging::delivered_wire cid.
        ids is str[] = [].
        bytes is int = 0.
        if q != NIL
        {
            sc q? -- ( -> e) { ids (_count ids|) -> (e $w). }
            bytes -> _binlen (_write q?).
        }
        return ($count -> (_count ids|), $ids -> ids, $serialized_bytes -> bytes).
    }
    trn readonly qa_dedup_seen _:($contact -> cid: global_id, $wire_id -> wid: str)
    { return ($seen -> (a2a_messaging::wire_seen cid wid "")). }
    trn qa_dedup_seed _:($contact -> cid: global_id, $wire_ids -> wids: str[], $expire_first -> expire_first: bool)
    {
        now = (current_transaction_info::get_transaction_time())?.
        ancient = _time_from_seconds_and_nanoseconds_since_epoch 0 0.
        q is a2a_messaging::delivered_entry_t[] = [].
        i is int = 0.
        sc wids -- ( -> w)
        {
            d = now.
            if expire_first && i == 0 { d -> ancient. }
            q (_count q|) -> ($w -> w, $d -> d, $k -> "").
            i -> i + 1.
        }
        a2a_messaging::delivered_wire cid -> q.
        return transaction::success [ _return_data ($seeded -> (_count wids|)), _save_state NIL ].
    }
    trn qa_dedup_import _:($contact -> cid: global_id, $wire_ids -> wids: str[], $legacy -> legacy: bool)
    {
        now = (current_transaction_info::get_transaction_time())?.
        current is a2a_messaging::delivered_entry_t[] = [].
        old is str[] = [].
        sc wids -- ( -> w)
        {
            current (_count current|) -> ($w -> w, $d -> now, $k -> "").
            old (_count old|) -> w.
        }
        if legacy
        {
            dw_old is (global_id ->> str[]) = (,).
            dw_old cid -> old.
            a2a_messaging::import_core_state ($format_version -> a2a_messaging::core_format_version, $contacts -> (,), $peer_ads -> (,), $delivered_wire -> dw_old).
        }
        else
        {
            dw_new is (global_id ->> a2a_messaging::delivered_entry_t[]) = (,).
            dw_new cid -> current.
            a2a_messaging::import_core_state ($format_version -> a2a_messaging::core_format_version, $contacts -> (,), $peer_ads -> (,), $delivered_wire -> dw_new).
        }
        return transaction::success [ _return_data ($imported -> (_count wids|)), _save_state NIL ].
    }
    trn qa_dedup_restart _
    {
        state = a2a_messaging::export_core_state NIL.
        a2a_messaging::import_core_state state.
        return transaction::success [ _return_data ($restarted -> TRUE), _save_state NIL ].
    }
    trn qa_unacked_fill _:($contact -> cid: global_id, $wire_ids -> wids: str[])
    {
        now = (current_transaction_info::get_transaction_time())?.
        sc wids -- ( -> w)
        {
            a2a_messaging::unacked_note cid "m" w (_write ($wire_id -> w)) now "".
        }
        q = a2a_messaging::unacked_e2e cid.
        n is int = 0.
        if q != NIL { n -> _count q?|. }
        return transaction::success [ _return_data ($count -> n), _save_state NIL ].
    }

    trn qa_import_mismatched_public_key _
    {
        data = a2a_messaging::export_core_state NIL.
        bad_keys is (global_id ->> secretkey_encrypt) = (,).
        sc a2a_messaging::pending_invites -- (iid -> rec) ?? (_count bad_keys|) == 0 &&
            (a2a_protocol::normalize_invite_mode (rec $mode)) == a2a_protocol::invite_mode_public
        {
            substitute = _crypto_construct_encryption_keypair (rec $scheme).
            bad_keys iid -> (substitute $secret_key).
        }
        abort "qa_import_mismatched_public_key requires one public invite" when (_count bad_keys|) != 1.
        data $public_invite_keys -> bad_keys.
        a2a_messaging::import_core_state data.
        return transaction::success [ _return_data ($unexpected_success -> TRUE) ].
    }

    trn qa_import_without_public_fields _
    {
        data = a2a_messaging::export_core_state NIL.
        data $public_invites -> NIL.
        data $public_invite_keys -> NIL.
        a2a_messaging::import_core_state data.
        return transaction::success [ _return_data ($imported -> TRUE), _save_state NIL ].
    }

    // Drop every peer address document (an inconsistent state no supported path
    // produces) — used to prove sends refuse plainly instead of queueing.
    trn qa_strip_peer_ads _
    {
        a2a_messaging::peer_ads -> (,).
        return transaction::success [ _return_data ($stripped -> TRUE) ].
    }

    // ---- adversarial leg-1 senders (bare-send a crafted submit_invite_response) ----
    trn qa_leg1_badbox _:($invite -> blob: bin)
    {
        inv = (_read_or_abort blob) safe a2a_protocol::invite_eph_t.
        kpr = _crypto_construct_encryption_keypair (inv $v).
        wrong = _crypto_construct_encryption_keypair (inv $v).
        payload = _write ($ad -> (address_document::get_my_address_document()), $invite_id -> (inv $d)).
        data = _crypto_encrypt_message (kpr $secret_key) (wrong $public_key) payload.
        return transaction::success [
            transaction::action::send (inv $c) ($name -> "::a2a_messaging::submit_invite_response", $targ -> ($invite_id -> (inv $d), $epk -> (kpr $public_key), $v -> (inv $v), $data -> data)),
            _return_data ($sent -> TRUE)
        ].
    }
    trn qa_leg1_foreign_ad _:($invite -> blob: bin, $foreign_ad -> fad: bin)
    {
        inv = (_read_or_abort blob) safe a2a_protocol::invite_eph_t.
        kpr = _crypto_construct_encryption_keypair (inv $v).
        // Bound `any`, not `safe t_address_document`: the AD is embedded as the
        // `$ad -> any` payload field and re-verified downstream; casting to the
        // full AD type here needlessly deepens meta-stage type reduction (AD-v2
        // embeds t_e2e_bundle) — the per-unit fuel budget is scarce (corpus split).
        foreign = _read_or_abort fad.
        payload = _write ($ad -> foreign, $invite_id -> (inv $d), $agent_id -> fake_agent, $agent_name -> "Forger", $principal_name -> "forger@host", $type -> "agent", $bio -> "", $pv -> a2a_versions::wire_version, $caps -> []).
        data = _crypto_encrypt_message (kpr $secret_key) (inv $k) payload.
        return transaction::success [
            transaction::action::send (inv $c) ($name -> "::a2a_messaging::submit_invite_response", $targ -> ($invite_id -> (inv $d), $attempt -> (_new_id "qa attempt"), $epk -> (kpr $public_key), $v -> (inv $v), $data -> data)),
            _return_data ($sent -> TRUE)
        ].
    }
    trn qa_leg1_forged_ad _:($invite -> blob: bin)
    {
        inv = (_read_or_abort blob) safe a2a_protocol::invite_eph_t.
        kpr = _crypto_construct_encryption_keypair (inv $v).
        my_ad = address_document::get_my_address_document().
        forged = ($version -> (my_ad $version), $identity -> (my_ad $identity), $authorizations -> (,)).   // untyped: embedded as $ad -> any, verified downstream (fuel budget)
        payload = _write ($ad -> forged, $invite_id -> (inv $d), $agent_id -> fake_agent, $agent_name -> "Forger", $principal_name -> "forger@host", $type -> "agent", $bio -> "", $pv -> a2a_versions::wire_version, $caps -> []).
        data = _crypto_encrypt_message (kpr $secret_key) (inv $k) payload.
        return transaction::success [
            transaction::action::send (inv $c) ($name -> "::a2a_messaging::submit_invite_response", $targ -> ($invite_id -> (inv $d), $attempt -> (_new_id "qa attempt"), $epk -> (kpr $public_key), $v -> (inv $v), $data -> data)),
            _return_data ($sent -> TRUE)
        ].
    }

    // ---- pre-break invite blob (C5a, Critic #229/#230) ----
    // Builds an invite with the EXACT record shape main@484a18a minted
    // (a2a_messaging.mm mint_eph_invite, lines 1737-1745; invite_eph_t in
    // a2a_protocol.mm lines 130-138): $d invite id, $c container id, $n single
    // principal name, $k ephemeral public key, $v crypto scheme, $iv invite
    // version (invite_current_version = 1 there), $m mode. No inviter state is
    // written: the cell only checks the redeemer's refusal and unchanged state.
    trn readonly qa_make_prebreak_invite _
    {
        scheme = _crypto_default_scheme_id().
        kp = _crypto_construct_encryption_keypair scheme.
        my_ad = address_document::get_my_address_document().
        return _write (
            $d -> (_new_id "ours invite"),
            $c -> (my_ad $identity $container_id),
            $n -> "PrebreakInviter",
            $k -> (kp $public_key),
            $v -> scheme,
            $iv -> 1,
            $m -> a2a_protocol::invite_mode_one_time
        ).
    }

    // The exact wire-12 invite (core 1.0): identity name and type, no agent id and
    // no principal name.
    trn readonly qa_make_wire12_invite _
    {
        scheme = _crypto_default_scheme_id().
        kp = _crypto_construct_encryption_keypair scheme.
        my_ad = address_document::get_my_address_document().
        return _write (
            $d -> (_new_id "ours invite"),
            $c -> (my_ad $identity $container_id),
            $l -> "planner",
            $t -> "agent",
            $k -> (kp $public_key),
            $v -> scheme,
            $m -> a2a_protocol::invite_mode_one_time
        ).
    }

    // Rewrite the introduced names or agent id of a REAL invite, as a third party
    // passing it on could. NIL keeps a field.
    trn readonly qa_alter_invite _:($invite -> blob: bin, $a -> a: str+, $l -> l: str+, $p -> p: str+)
    {
        inv = (_read_or_abort blob) safe a2a_protocol::invite_eph_t.
        if a != NIL { inv $a -> a?. }
        if l != NIL { inv $l -> l?. }
        if p != NIL { inv $p -> p?. }
        return _write inv.
    }

    // ---- cross-version leg-1 senders (PLAN Step 4.1) ----
    // Emit a submit_invite_response whose BOXED payload is the EXACT wire shape
    // of a given core version's sender — the 0.2.0 ($shape "v2": no $name, no
    // $pv), 0.3.0 ("v3": +$name), 0.5.0 ("v5": +$pv/$caps), or a BELOW-FLOOR
    // dialect ("too_old": v2 fields + $pv -> 1, the Addition A/B injection).
    // Sender-side emulation only: the responder-side completion stores are
    // hidden (INV-4), so the inviter-side outcome + the leg-3 ARRIVAL at this
    // packet (visible as its gate abort) are what the driver asserts.
    trn qa_send_versioned_leg1 _:($invite -> blob: bin, $shape -> shape: str, $name -> name: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        inv = (_read_or_abort blob) safe a2a_protocol::invite_eph_t.
        kpr = _crypto_construct_encryption_keypair (inv $v).
        my_ad = address_document::get_my_address_document().

        payload is bin+ = NIL.
        if shape == "v2"
        {
            payload -> (_write ($ad -> my_ad, $invite_id -> (inv $d))).
        }
        if shape == "v3"
        {
            payload -> (_write ($ad -> my_ad, $invite_id -> (inv $d), $name -> name)).
        }
        if shape == "v5"
        {
            // literal 5: this shape emulates a 0.5.0 sender (wire_version moved on).
            payload -> (_write ($ad -> my_ad, $invite_id -> (inv $d), $name -> name, $pv -> 5, $caps -> ["core.notifications"])).
        }
        // Current shape with an EMPTY actor type (the non-empty boundary).
        // Valid current shape; the ENVELOPE omits $attempt ("v13_no_attempt") or
        // carries a malformed one ("v13_bad_attempt").
        if shape == "v13_no_attempt" || shape == "v13_bad_attempt"
        {
            payload -> (_write ($ad -> my_ad, $invite_id -> (inv $d), $agent_id -> fake_agent, $agent_name -> name, $principal_name -> "old@host", $type -> "agent", $bio -> "", $pv -> a2a_versions::wire_version, $caps -> [])).
        }
        if shape == "v13_empty_type"
        {
            payload -> (_write ($ad -> my_ad, $invite_id -> (inv $d), $agent_id -> fake_agent, $agent_name -> name, $principal_name -> "old@host", $type -> "", $bio -> "", $pv -> a2a_versions::wire_version, $caps -> [])).
        }
        // PREBREAK v11: the exact field set of the main@484a18a leg-1 producer
        // (a2a_messaging.mm add_contact, lines 1863-1873 — hierarchy slots NIL
        // for a root agent, no $type, no $attempt in the envelope below). The
        // box is addressed to a CURRENT invite, so this proves inviter-side
        // refusal of an old redeemer's body; old INVITE blobs are refused
        // redeemer-side (qa_make_prebreak_invite / test.mjs V0).
        if shape == "v11"
        {
            payload -> (_write ($ad -> my_ad, $cert -> NIL, $root_profile -> NIL, $cp_binding -> NIL, $invite_id -> (inv $d), $name -> name, $pv -> 11, $caps -> ["core.notifications"], $command_catalog -> NIL)).
        }
        // The exact wire-12 leg-1 body (core 1.0): one identity name, no agent id.
        if shape == "v12"
        {
            payload -> (_write ($ad -> my_ad, $invite_id -> (inv $d), $name -> name, $type -> "agent", $pv -> 12, $caps -> [], $command_catalog -> NIL)).
        }
        if shape == "too_old"
        {
            payload -> (_write ($ad -> my_ad, $invite_id -> (inv $d), $pv -> 1)).
        }
        abort "qa_send_versioned_leg1: unknown shape " + shape when payload == NIL.

        data = _crypto_encrypt_message (kpr $secret_key) (inv $k) payload?.
        if shape == "v13_bad_attempt"
        {
            return transaction::success [
                transaction::action::send (inv $c) (
                    $name -> "::a2a_messaging::submit_invite_response",
                    $targ -> ($invite_id -> (inv $d), $attempt -> "not-a-correlation-id", $epk -> (kpr $public_key), $v -> (inv $v), $data -> data)
                ),
                _return_data ($sent -> TRUE, $shape -> shape)
            ].
        }
        return transaction::success [
            transaction::action::send (inv $c) (
                $name -> "::a2a_messaging::submit_invite_response",
                $targ -> ($invite_id -> (inv $d), $epk -> (kpr $public_key), $v -> (inv $v), $data -> data)
            ),
            _return_data ($sent -> TRUE, $shape -> shape)
        ].
    }

    // Passive version learning probe: the contact_pv map (cid -> learned wire
    // dialect; absent = nothing learned yet, 0 = pre-0.5 peer).
    trn readonly qa_contact_pv _
    {
        return ($contact_pv -> a2a_messaging::contact_pv, $contact_caps -> a2a_messaging::contact_caps).
    }

    // Per-cid probes (precise driver assertions, no map-dump parsing):
    // learned dialect (-1 = nothing learned), advertised caps, contact name.
    trn readonly qa_contact_pv_of _:($cid -> cid: global_id)
    {
        p = a2a_messaging::contact_pv cid.
        caps = a2a_messaging::contact_caps cid.
        empty is str[] = [].
        return (
            $pv   -> (p == NIL ?? 0 - 1 ; p?),
            $caps -> (caps == NIL ?? empty ; caps?)
        ).
    }
    trn readonly qa_contact_name _:($cid -> cid: global_id)
    {
        c = a2a_messaging::contacts cid.
        return ($name -> (c == NIL ?? "" ; (c? $name))).
    }

    // Inject a learned capability set for a contact — drives the CAP-1 gate
    // tests (positive-evidence denial vs unknown/empty pass-through).
    trn qa_set_contact_caps _:($cid -> cid: global_id, $caps -> caps: str[])
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        a2a_messaging::contact_caps cid -> caps.
        return transaction::success [ _return_data ($set -> TRUE), _save_state NIL ].
    }

    // Force a contact's stored display name, bypassing register_row (peer label only) —
    // simulates a pre-uniqueness book (or a hypothetical write site that skips
    // the helper) so the resolver's ambiguity abort can be exercised against
    // REAL contacts with live channels, which no public surface can produce
    // once ordinal suffixing is in place.
    trn qa_force_contact_name _:($cid -> cid: global_id, $name -> name: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        a2a_messaging::contacts cid -> ($name -> name, $container_id -> cid).
        return transaction::success [ _return_data ($forced -> name), _save_state NIL ].
    }

    // Inject a learned dialect for a contact — arranges the "peer was v2 at
    // invite time" precondition of the upgrade scenario (V7) on a pair that
    // has a live encrypted channel (V1 proves the real v2 leg-1 learns 2).
    trn qa_set_contact_pv _:($cid -> cid: global_id, $pv -> pv: int)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        a2a_messaging::contact_pv cid -> pv.
        return transaction::success [ _return_data ($set -> TRUE), _save_state NIL ].
    }

    // C5: catalogs are per name; $identity defaults to "self".
    trn qa_set_command_catalog _:($catalog -> catalog: str+, $identity -> identity: str+)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        a2a_messaging::set_self_command_catalog (identity == NIL ?? self_agent ; identity?) catalog.
        return transaction::success [ _return_data ($set -> TRUE), _save_state NIL ].
    }

    // Delayed pre-catalog ACK injector: proves a caps-only fingerprint cannot
    // settle the v11 combined caps+catalog ledger after a catalog change.
    trn qa_send_caps_only_ack _:($target -> tgt: global_id, $fingerprint -> fp: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        return transaction::success [
            encrypted_channel::send_encrypted_tx tgt (
                $name -> "::a2a_capabilities::advertise_ack",
                $targ -> ($fingerprint -> fp)
            ),
            _return_data ($sent -> TRUE)
        ].
    }

    trn qa_clear_capability_ack _:($cid -> cid: global_id)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        if a2a_messaging::contact_advertised_caps cid != NIL
        { delete a2a_messaging::contact_advertised_caps cid. }
        return transaction::success [ _return_data ($cleared -> TRUE), _save_state NIL ].
    }

    trn qa_set_contact_command_catalog _:($cid -> cid: global_id, $catalog -> catalog: str+, $remote -> remote: str+)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        a2a_messaging::learn_contact_command_catalog cid (remote == NIL ?? self_agent ; remote?) catalog.
        return transaction::success [ _return_data ($set -> TRUE), _save_state NIL ].
    }

    trn readonly qa_get_command_catalogs _:($cid -> cid: global_id, $identity -> identity: str+, $remote -> remote: str+)
    {
        return ($self -> (a2a_messaging::get_self_command_catalog (identity == NIL ?? self_agent ; identity?)),
                $contact -> (a2a_messaging::get_contact_command_catalog cid (remote == NIL ?? self_agent ; remote?))).
    }

    // Typed test-only mint seam: compilation and transaction argument validation
    // prove that invite mode is the same closed enum all the way into the shared
    // construction helper (rather than an integer/string flag at this boundary).
    trn qa_mint_mode_invite _:($mode -> mode: a2a_protocol::invite_mode_t)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        minted = a2a_messaging::mint_eph_invite self_agent (a2a_messaging::require_exposed self_agent) ($agent_name -> "self", $principal_name -> "tester@host", $bio -> "") "" mode.
        return transaction::success [
            _return_data ($invite -> (minted $blob), $invite_id -> (minted $invite_id)),
            _save_state NIL
        ].
    }

    // Decode the real invite blob through invite_eph_t and surface its enum. This
    // checks that the mode did not become an untyped integer/string on the wire.
    trn readonly qa_read_invite_mode _:($invite -> invite_blob: bin)
    {
        inv = (_read_or_abort invite_blob) safe a2a_protocol::invite_eph_t.
        return ($mode -> (a2a_protocol::normalize_invite_mode (inv $m))).
    }

    // ---- core 0.13 cross-redeemer leg-1 confidentiality QA ----
    // TEST-ONLY, AND DELIBERATELY ONLY HERE. These probes hand back raw leg-1
    // ciphertext and attempt decryption with a CHOSEN ephemeral. They exist to produce
    // NEGATIVE evidence (a wrong-key open must FAIL) and are confined to this QA
    // fixture: actor.mu, the production unit, defines none of them, they are not
    // reachable from any advertised capability or MCP tool, and the driver asserts
    // that invoking them on a production packet fails.
    //
    // WHY THE PROBE KEYS STAND IN FOR pending_redemption_keys: that store is `hidden`
    // in a2a_messaging, so only that library can read it. Exposing a peek would put a
    // secret-reading accessor into the PRODUCTION core purely for a test — a strictly
    // worse trade than this. The property under test is unaffected: each redeemer
    // boxes with an INDEPENDENT ephemeral of its own, so "B's ephemeral cannot open
    // A's box" is a property of the key pairing, not of which store holds the key.
    // The boxes are built against the REAL published invite's ephemeral pubkey.

    // Mint a probe ephemeral under `tag`; returns only its PUBLIC half.
    trn qa_mint_probe_key _:($tag -> tag: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        kp = _crypto_construct_encryption_keypair (_crypto_default_scheme_id()).
        qa_leg1_keys tag -> (kp $secret_key).
        return transaction::success [ _return_data ($pub -> (kp $public_key)), _save_state NIL ].
    }

    // Build a leg-1-shaped box to `to_pub` with a FRESH sender ephemeral, exactly as
    // add_contact boxes its identity bundle to the invite's ephemeral pubkey. Returns
    // what travels on the wire ($epk + $data). Nothing is sent: the isolation property
    // is a property of the box, not of delivery.
    trn qa_leg1_box _:($to_pub -> to_pub: publickey_encrypt, $tag -> tag: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        kp = _crypto_construct_encryption_keypair (_crypto_default_scheme_id()).
        payload = _write ($probe -> tag).
        data = _crypto_encrypt_message (kp $secret_key) to_pub payload.
        return transaction::success [
            _return_data ($epk -> (kp $public_key), $data -> data),
            _save_state NIL
        ].
    }

    // Attempt to open `data` with the ephemeral stored under `key_tag`.
    // _crypto_decrypt_message ABORTS on a wrong key, so a failed open surfaces to the
    // driver as a REJECTED transaction — which is the negative evidence being sought.
    // A successful open resolves and echoes the probe marker, proving it really opened
    // the intended plaintext rather than merely not crashing.
    trn qa_try_open_leg1 _:($epk -> epk: publickey_encrypt, $data -> data: crypto_message, $key_tag -> key_tag: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        sk = qa_leg1_keys key_tag abort "qa_try_open_leg1: no such probe key" WHEN IS NIL.
        pt = _crypto_decrypt_message sk? epk data.
        iv2 = key_storage::read_external pt.
        marker is str = "".
        if (iv2 $probe) != NIL { marker -> (iv2 $probe) safe str. }
        return transaction::success [ _return_data ($opened -> TRUE, $marker -> marker) ].
    }

    // Report what a published invite blob actually carries, so the driver can assert
    // it exposes only the PUBLIC ephemeral half — nothing able to open a leg-1 box.
    trn readonly qa_invite_fields _:($invite -> blob: bin)
    {
        inv = (_read_or_abort blob) safe a2a_protocol::invite_eph_t.
        return ($has_pub -> ((inv $k) != NIL), $eph_pub -> (inv $k), $mode -> (inv $m), $raw -> (_read_or_abort blob)).
    }

    // ---- import-boundary QA ----
    // Import a minimal core blob whose restored exposure maps `name` to `type`
    // (empty values included) — drives the import-boundary non-empty check.
    trn qa_import_exposure _:($name -> xn: str, $type -> xt: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        exposure is (str ->> str) = (,).
        exposure xn -> xt.
        a2a_messaging::import_core_state (
            $format_version -> a2a_messaging::core_format_version,
            $exposed_identities -> exposure,
            $contacts -> (,),
            $peer_ads -> (,)
        ).
        return transaction::success [ _return_data ($imported -> TRUE), _save_state NIL ].
    }

    // Import a MINIMAL pre-principal core blob: $fmt NIL = unstamped (format 0),
    // else that stamp. Only the current format imports; older stamps are refused.
    trn qa_import_legacy_core _:($fmt -> fmt: int+)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        blob is any = ($contacts -> (,), $peer_ads -> (,)).
        if fmt != NIL { blob -> ($format_version -> fmt?, $contacts -> (,), $peer_ads -> (,)). }
        a2a_messaging::import_core_state blob.
        return transaction::success [ _return_data ($imported -> TRUE), _save_state NIL ].
    }

    // Import a minimal blob holding one contact row for `local` on `peer` (a peer
    // record is included). `expose` controls whether `local` is in the imported
    // exposure; `remote`/`type` set the row's remote agent id and actor type; `dup`
    // adds a second row of the same agent with the same contact name — drives the
    // import-boundary row checks.
    trn qa_import_row _:($local -> local: str, $peer -> peer: global_id, $expose -> expose: bool, $remote -> remote: str, $type -> rtype: str, $dup -> dup: bool)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        now = (current_transaction_info::get_transaction_time())?.
        exposure is (str ->> str) = (,).
        exposure self_agent -> "agent".
        if expose { exposure local -> "agent". }
        rows is (a2a_messaging::name_contact_key_t ->> a2a_messaging::name_contact_t) = (,).
        rk is a2a_messaging::name_contact_key_t = ($local -> local, $peer -> peer, $remote -> remote).
        rows rk -> ($name -> "Far", $introduced_as -> "Far", $bio -> "", $type -> rtype, $origin -> ($via -> "invite_one_time", $invite_id -> NIL, $at -> now)).
        // $dup: a second row of the same identity (another remote agent) with the same contact name.
        if dup
        {
            rk2 is a2a_messaging::name_contact_key_t = ($local -> local, $peer -> peer, $remote -> fake_agent).
            rows rk2 -> ($name -> "Far", $introduced_as -> "Far", $bio -> "", $type -> rtype, $origin -> ($via -> "invite_one_time", $invite_id -> NIL, $at -> now)).
        }
        peers is (global_id ->> a2a_protocol::contact_t) = (,).
        peers peer -> ($name -> "far@host", $container_id -> peer).
        a2a_messaging::import_core_state (
            $format_version -> a2a_messaging::core_format_version,
            $exposed_identities -> exposure,
            $contacts -> peers,
            $peer_ads -> (,),
            $name_contacts -> rows
        ).
        return transaction::success [ _return_data ($imported -> TRUE), _save_state NIL ].
    }

    // ---- core 0.7.0 receipts QA (RC-series) ----
    trn readonly qa_receipts_log _ { return ($log -> receipts_log). }
    trn readonly qa_receipt_expectation _:($cid -> cid: global_id)
    {
        return ($state -> (a2a_messaging::receipt_expectation cid)).
    }
    // (Re)declare this node's advertised protocol caps — drives the emit gate's
    // self side (a2a_capabilities::init is re-callable; empty handlers, stub
    // describe: receipts ids are $advertise-class, no control verbs).
    trn qa_init_caps _:($advertise -> adv: str[])
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        a2a_capabilities::init (
            $describe -> fn (_: any) -> a2a_capabilities::app_manifest_t
            {
                return ($version -> 1, $app_id -> "test.actor", $name -> "actor",
                        $description -> "", $capabilities -> (,)).
            },
            $supported -> [],
            $handlers -> (,),
            $on_unknown -> fn (_: any) -> transaction::action::type[] { return []. },
            $authorizer -> NIL,
            $on_advertise -> a2a_messaging::handle_capability_advertise,
            $on_advertise_ack -> a2a_messaging::handle_capability_advertise_ack,
            $advertise -> adv
        ).
        return transaction::success [ _return_data ($set -> TRUE) ].
    }

    // Consumer read-path emission (the get/mark-read moment): appends the core
    // read_receipt_actions for ids just transitioned unread->read.
    trn qa_mark_read _:($contact -> cid: global_id, $wire_ids -> wids: str[], $identity -> identity: str, $remote -> remote: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        actions is transaction::action::type[] = [].
        sc a2a_messaging::read_receipt_actions cid wids identity remote -- ( -> a)
        {
            actions (_count actions|) -> a.
        }
        actions (_count actions|) -> _return_data ($sent -> ((_count actions) > 0)).
        return transaction::success actions.
    }
    // C4: send a message with CHOSEN names (or none) over e2e. Drives the inbound
    // check cells (identity_not_found / not_a_contact / nameless).
    trn qa_send_raw_msg _:($target -> tgt: global_id, $from_agent -> fname: str, $to_agent -> tname: str, $text -> text: str, $wire_id -> wid: str, $named -> named: bool)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        body is any = ($text -> text, $wire_id -> wid, $reply_to -> NIL, $pv -> a2a_versions::wire_version,
                       $message_kind -> a2a_protocol::message_kind_text, $from_agent -> fname, $to_agent -> tname).
        if named != TRUE { body -> ($text -> text, $wire_id -> wid, $reply_to -> NIL, $pv -> 10, $message_kind -> a2a_protocol::message_kind_text). }
        epb = ((((a2a_messaging::peer_ads tgt)?) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        eenv = e2e::encrypt_to tgt (_write body) epb.
        return transaction::success [
            encrypted_channel::send_encrypted_tx tgt (
                $name -> a2a_messaging::receive_e2e_message_tx,
                $targ -> ( $e2e_envelope -> (eenv $e2e_envelope), $emsignature -> (eenv $emsignature) ) ),
            _return_data ($sent -> TRUE),
            _save_state NIL
        ].
    }
    // C4 review #190: an authenticated e2e removal notice with chosen names
    // (a notice naming a row the receiver does not hold).
    trn qa_send_raw_e2e_removal _:($target -> tgt: global_id, $from_agent -> fname: str, $to_agent -> tname: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        body is any = ($contact_removal -> TRUE, $reason -> "qa", $pv -> a2a_versions::wire_version, $from_agent -> fname, $to_agent -> tname).
        epb = ((((a2a_messaging::peer_ads tgt)?) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        eenv = e2e::encrypt_to tgt (_write body) epb.
        return transaction::success [
            encrypted_channel::send_encrypted_tx tgt (
                $name -> a2a_messaging::receive_e2e_message_tx,
                $targ -> ( $e2e_envelope -> (eenv $e2e_envelope), $emsignature -> (eenv $emsignature) ) ),
            _return_data ($sent -> TRUE),
            _save_state NIL
        ].
    }
    // C4 review #191: an e2e file with chosen names and wire id (dedup cells).
    trn qa_send_raw_e2e_file _:($target -> tgt: global_id, $from_agent -> fname: str, $to_agent -> tname: str, $filename -> fn_: str, $wire_id -> wid: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        body is any = ($filename -> fn_, $mime -> "text/plain", $data -> (_write "qa"), $wire_id -> wid, $reply_to -> NIL,
                       $pv -> a2a_versions::wire_version, $from_agent -> fname, $to_agent -> tname).
        epb = ((((a2a_messaging::peer_ads tgt)?) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        eenv = e2e::encrypt_to tgt (_write body) epb.
        return transaction::success [
            encrypted_channel::send_encrypted_tx tgt (
                $name -> a2a_messaging::receive_e2e_file_tx,
                $targ -> ( $e2e_envelope -> (eenv $e2e_envelope), $emsignature -> (eenv $emsignature) ) ),
            _return_data ($sent -> TRUE),
            _save_state NIL
        ].
    }
    // C5a wire boundary (Critic #229 R1): authenticated inbound bodies in
    // a chosen variant. $surface "file" | "removal" (both e2e) | "receipt"
    // (encrypted channel). $variant:
    //   "v13"        current shape (positive control)
    //   "v11"        exact main@484a18a producer field set (a2a_messaging.mm:
    //                file finner line 2088, removal rinner line 2287, receipt
    //                targ lines 1643-1647): $pv 11, no names
    //   "v12"        core 1.0 fields: $pv 12, both ends by NAME
    //   "unstamped"  current fields without $pv
    //   "unaddressed" $pv 13 without agent ids
    trn qa_send_variant _:($target -> tgt: global_id, $surface -> surface: str, $variant -> variant: str, $from_agent -> fname: str, $to_agent -> tname: str, $wire_id -> wid: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        wv = a2a_versions::wire_version.
        qdata = _write "qa".
        body is any = NIL.
        if surface == "file"
        {
            if variant == "v13" { body -> ($filename -> wid + ".txt", $mime -> "text/plain", $data -> qdata, $wire_id -> wid, $reply_to -> NIL, $pv -> wv, $from_agent -> fname, $to_agent -> tname). }
            if variant == "v11" { body -> ($filename -> wid + ".txt", $mime -> "text/plain", $data -> qdata, $wire_id -> wid, $reply_to -> NIL, $pv -> 11). }
            if variant == "v12" { body -> ($filename -> wid + ".txt", $mime -> "text/plain", $data -> qdata, $wire_id -> wid, $reply_to -> NIL, $pv -> 12, $from_name -> "messenger", $to_name -> "planner"). }
            if variant == "unstamped" { body -> ($filename -> wid + ".txt", $mime -> "text/plain", $data -> qdata, $wire_id -> wid, $reply_to -> NIL, $from_agent -> fname, $to_agent -> tname). }
            if variant == "unaddressed" { body -> ($filename -> wid + ".txt", $mime -> "text/plain", $data -> qdata, $wire_id -> wid, $reply_to -> NIL, $pv -> wv). }
        }
        if surface == "removal"
        {
            if variant == "v13" { body -> ($contact_removal -> TRUE, $reason -> "qa", $pv -> wv, $from_agent -> fname, $to_agent -> tname). }
            if variant == "v11" { body -> ($contact_removal -> TRUE, $reason -> "qa", $pv -> 11). }
            if variant == "v12" { body -> ($contact_removal -> TRUE, $reason -> "qa", $pv -> 12, $from_name -> "messenger", $to_name -> "planner"). }
            if variant == "unstamped" { body -> ($contact_removal -> TRUE, $reason -> "qa", $from_agent -> fname, $to_agent -> tname). }
            if variant == "unaddressed" { body -> ($contact_removal -> TRUE, $reason -> "qa", $pv -> wv). }
        }
        if surface == "receipt"
        {
            now = (current_transaction_info::get_transaction_time())?.
            if variant == "v13" { body -> ($kind -> "delivered", $wire_ids -> [wid], $date -> now, $pv -> wv, $from_agent -> fname, $to_agent -> tname). }
            if variant == "v11" { body -> ($kind -> "delivered", $wire_ids -> [wid], $date -> now, $pv -> 11). }
            if variant == "v12" { body -> ($kind -> "delivered", $wire_ids -> [wid], $date -> now, $pv -> 12, $from_name -> "messenger", $to_name -> "planner"). }
            if variant == "unstamped" { body -> ($kind -> "delivered", $wire_ids -> [wid], $date -> now, $from_agent -> fname, $to_agent -> tname). }
            if variant == "unaddressed" { body -> ($kind -> "delivered", $wire_ids -> [wid], $date -> now, $pv -> wv). }
            abort "qa_send_variant: unknown variant " + variant when body == NIL.
            return encrypted_channel::execute_transaction tgt (fn (_) -> transaction::results::type {
                return transaction::success [
                    encrypted_channel::send_encrypted_tx tgt ($name -> "::a2a_messaging::receive_receipt", $targ -> body),
                    _return_data ($sent -> TRUE) ].
            }).
        }
        abort "qa_send_variant: unknown surface/variant " + surface + "/" + variant when body == NIL.
        epb = ((((a2a_messaging::peer_ads tgt)?) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        eenv = e2e::encrypt_to tgt (_write body) epb.
        return transaction::success [
            encrypted_channel::send_encrypted_tx tgt (
                $name -> (surface == "file" ?? a2a_messaging::receive_e2e_file_tx ; a2a_messaging::receive_e2e_message_tx),
                $targ -> ( $e2e_envelope -> (eenv $e2e_envelope), $emsignature -> (eenv $emsignature) ) ),
            _return_data ($sent -> TRUE),
            _save_state NIL
        ].
    }
    // C5: a command with chosen names and body, sent over the real e2e message
    // path WITHOUT the sender-side catalog/row gate (link-dispatch cells).
    trn qa_send_raw_command _:($target -> tgt: global_id, $from_agent -> fname: str, $to_agent -> tname: str, $text -> txt: str, $wire_id -> wid: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        body = ($text -> txt, $wire_id -> wid, $reply_to -> NIL, $pv -> a2a_versions::wire_version,
                $message_kind -> a2a_protocol::message_kind_command, $from_agent -> fname, $to_agent -> tname).
        epb = ((((a2a_messaging::peer_ads tgt)?) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        eenv = e2e::encrypt_to tgt (_write body) epb.
        return transaction::success [
            encrypted_channel::send_encrypted_tx tgt (
                $name -> a2a_messaging::receive_e2e_message_tx,
                $targ -> ( $e2e_envelope -> (eenv $e2e_envelope), $emsignature -> (eenv $emsignature) ) ),
            _return_data ($sent -> TRUE),
            _save_state NIL
        ].
    }
    // C4: a receipt with chosen names (correlation cells).
    trn qa_send_named_receipt _:($target -> tgt: global_id, $kind -> kind: str, $wire_ids -> wids: str[], $from_agent -> fname: str, $to_agent -> tname: str, $code -> code: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        return encrypted_channel::execute_transaction tgt (fn (_) -> transaction::results::type {
            return transaction::success [
                encrypted_channel::send_encrypted_tx tgt (
                    $name -> "::a2a_messaging::receive_receipt",
                    $targ -> ($kind -> kind, $wire_ids -> wids, $pv -> a2a_versions::wire_version,
                              $from_agent -> fname, $to_agent -> tname, $code -> code)
                ),
                _return_data ($sent -> TRUE)
            ].
        }).
    }
    trn readonly qa_unacked_ids _:($contact -> cid: global_id)
    {
        ids is str[] = [].
        q = a2a_messaging::unacked_e2e cid.
        if q != NIL { sc q? -- ( -> e) { ids (_count ids|) -> (e $wire_id). } }
        return ($ids -> ids).
    }

    // Raw receipt injector (forward-compat / shape-tolerance cells).
    trn qa_send_raw_receipt _:($target -> tgt: global_id, $kind -> kind: any, $wire_ids -> wids: any)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        return encrypted_channel::execute_transaction tgt (fn (_) -> transaction::results::type {
            return transaction::success [
                encrypted_channel::send_encrypted_tx tgt (
                    $name -> "::a2a_messaging::receive_receipt",
                    $targ -> ($kind -> kind, $wire_ids -> wids, $pv -> a2a_versions::wire_version)
                ),
                _return_data ($sent -> TRUE)
            ].
        }).
    }

    // ---- leg-3 isolation helpers ----
    // A fake invite carrying a chosen inviter cid; the named cid never minted it, so
    // its leg-2 aborts (unknown invite) and sends no real leg-3 — leaving the
    // responder with a LIVE redemption + kept eph priv to target.
    trn qa_mint_fake_invite _:($inviter_cid -> icid: global_id)
    {
        scheme = _crypto_default_scheme_id().
        kp = _crypto_construct_encryption_keypair scheme.
        iid = _new_id "fake invite".
        inv is a2a_protocol::invite_eph_t = ($d -> iid, $c -> icid, $a -> fake_agent, $l -> "Fake", $p -> "fake@host", $t -> "agent", $k -> (kp $public_key), $v -> scheme).
        return transaction::success [ _return_data ($blob -> (_write inv), $invite_id -> iid) ].
    }
    // Crafted leg-3 as a BARE BOXED send to the responder's kept eph pubkey.
    // mode: "real" (sender-pin) | "foreign" (cid-bind leg-3) | "forged" (PoP leg-3)
    //     | "match" / "mismatch" (current shape naming the fake invite's identity
    //       "Fake"/"agent" exactly, or a different identity name)
    //     | "empty" (current shape with an EMPTY identity name).
    // A fake invite naming an arbitrary identity/type (empty values included), to
    // drive the redeemer's received-blob validation.
    trn qa_mint_custom_invite _:($inviter_cid -> icid: global_id, $a -> a: str, $l -> l: str, $p -> p: str, $t -> t: str)
    {
        scheme = _crypto_default_scheme_id().
        kp = _crypto_construct_encryption_keypair scheme.
        iid = _new_id "fake invite".
        inv is a2a_protocol::invite_eph_t = ($d -> iid, $c -> icid, $a -> a, $l -> l, $p -> p, $t -> t, $k -> (kp $public_key), $v -> scheme).
        return transaction::success [ _return_data ($blob -> (_write inv), $invite_id -> iid) ].
    }
    // $attempt: the redeemer's per-redemption attempt id (echoed exactly as a real
    // inviter does), NIL to omit it.
    trn qa_send_complete _:($target -> tgt: global_id, $invite_id -> iid: global_id, $attempt -> aid: global_id+, $resp_eph_pub -> rpk: publickey_encrypt, $mode -> mode: str, $foreign_ad -> fad: bin)
    {
        scheme = _crypto_default_scheme_id().
        kpi = _crypto_construct_encryption_keypair scheme.
        my_ad = address_document::get_my_address_document().
        ad = my_ad as any.   // any, not typed AD: embedded as $ad -> any downstream (meta-stage fuel budget)
        if mode == "foreign" { ad -> (_read_or_abort fad). }
        if mode == "forged"  { ad -> ($version -> (my_ad $version), $identity -> (my_ad $identity), $authorizations -> (,)). }
        // Current (v12) shape so the AD gates (cid-bind / PoP) are what is tested,
        // not the version floor. Names the fake invite's identity exactly.
        payload is bin = _write ($ad -> ad, $invite_id -> iid, $agent_id -> fake_agent, $agent_name -> "Fake", $principal_name -> "fake@host", $type -> "agent", $bio -> "",
                                 $pv -> a2a_versions::wire_version, $caps -> []).
        if mode == "match" || mode == "mismatch" || mode == "empty"
        {
            payload -> (_write ($ad -> ad, $invite_id -> iid, $agent_id -> fake_agent, $agent_name -> (mode == "match" ?? "Fake" ; (mode == "empty" ?? "" ; "NotFake")), $principal_name -> "fake@host", $type -> "agent", $bio -> "",
                                $pv -> a2a_versions::wire_version, $caps -> [])).
        }
        data = _crypto_encrypt_message (kpi $secret_key) rpk payload.
        return transaction::success [
            transaction::action::send tgt ($name -> "::a2a_messaging::complete_invite", $targ -> ($invite_id -> iid, $attempt -> aid, $epk -> (kpi $public_key), $v -> scheme, $data -> data)),
            _return_data ($sent -> TRUE)
        ].
    }

}
