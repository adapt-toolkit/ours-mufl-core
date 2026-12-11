// Recovery test actor — current-protocol e2e recovery cells (decode seam, re-key
// rotation API, atomicity, decode guard, capability reconcile, reload, key wipe).
//
// SPLIT from test_actor.mu deliberately (same reason as corpus_actor.mu): the
// compiler bounds meta-stage type-level reduction PER COMPILED UNIT (1M steps).
// test_actor loads BOTH heavy libraries a2a_messaging (139KB) AND a2a_notifications
// (57KB) and already sits at the fuel ceiling. a2a_messaging has ZERO references to
// a2a_notifications (the dep is one-way: notifications -> messaging), so a
// messaging/e2e-focused unit can drop a2a_notifications entirely and reclaim
// its whole reduction budget.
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
    hidden
    {
        fn _return_data (payload: any) = (transaction::action::return_data ($kind -> $data, $payload -> payload)).
        // Host wiring the crypto facade needs at runtime (Phase-B e2e qa trns):
        // _read_or_abort deserializes blobs; key_storage derives the e2e pickle key
        // from the identity signing secret; encrypted_channel is a2a_messaging's dep.
        _read_or_abort = grab( _read_or_abort ).
        key_storage::init ($_read_or_abort -> _read_or_abort).
        encrypted_channel::init ($_read_or_abort -> _read_or_abort).
        // Increment-B app-e2e delivery observability: the storage hooks RECORD the last delivered
        // message/file into these mutables so the driver can prove handle_receive_e2e_message
        // actually decrypted + delivered the plaintext to the app hook (not just decoded it). The
        // togglable qa_recv_abort makes the message hook ABORT — used to prove must-fix-C rollback
        // (the do_ic promotion + pins + flush roll back with the tx when delivery aborts).
        qa_recv_text is str = "".
        qa_recv_wire is str = "".
        qa_recv_wires is str = "".
        qa_recv_texts is str = "".
        qa_recv_kinds is str = "".
        qa_recv_reply_wires is str = "".
        qa_recv_file is str = "".
        qa_recv_flen is int = 0.
        qa_recv_count is int = 0.
        qa_recv_abort is bool = FALSE.
        // a2a_messaging needs its own _read_or_abort + storage hooks (the migration
        // handlers deserialize snapshots via it). The message/file hooks RECORD delivery.
        a2a_messaging::init (
            $_read_or_abort      -> _read_or_abort,
            $on_message_received -> fn (a: any) -> transaction::action::type[] {
                abort "qa_recv_abort: app hook rejected the message (must-fix-C rollback probe)" WHEN qa_recv_abort.
                qa_recv_text -> ((a $text) safe str).
                qa_recv_texts -> qa_recv_texts + qa_recv_text + "|".
                if (a $wire_id) != NIL
                {
                    qa_recv_wire -> ((a $wire_id) safe str).
                    qa_recv_wires -> qa_recv_wires + qa_recv_wire + ",".
                }
                kind is a2a_protocol::message_kind_t = a2a_protocol::message_kind_text.
                if (a $message_kind) != NIL { kind -> ((a $message_kind) safe a2a_protocol::message_kind_t). }
                qa_recv_kinds -> qa_recv_kinds + (_str kind) + ",".
                reply_wire is str = "-".
                if (a $reply_to) != NIL { reply_wire -> ((a $reply_to) $wire_id) safe str. }
                qa_recv_reply_wires -> qa_recv_reply_wires + reply_wire + ",".
                qa_recv_count -> (qa_recv_count + 1).
                return []. },
            $on_message_sent     -> fn (_: any) -> transaction::action::type[] { return []. },
            $on_contact_removed  -> fn (_: any) -> transaction::action::type[] { return []. },
            $on_file_received    -> fn (a: any) -> transaction::action::type[] {
                qa_recv_file -> ((a $filename) safe str).
                qa_recv_flen -> (_binlen ((a $data) safe bin)).
                qa_recv_count -> (qa_recv_count + 1).
                return []. },
            $on_file_sent        -> fn (_: any) -> transaction::action::type[] { return []. },
            $on_receipt_received -> fn (_: any) -> transaction::action::type[] { return []. }
        ).
        // Phase-B decode-seam test hook: a togglable "migration pending" flag the installed
        // e2e hook reads, so the driver can exercise decrypt_and_commit's stage-vs-replace
        // decision (in the real inbound path) without wiring the full core FSM.
        qa_mig_pending is bool = FALSE.
    }

    trn qa_mig_import_pre_dr _
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        // A faithful PRE-0.11 / pre-stamp (v0) blob: the original-schema required
        // fields only — NO $format_version (absent stamp == version 0 per the
        // migration contract) and, critically, NO $e2e_sessions. This is what
        // every deployed consumer's state_data.bin looks like before the DR
        // upgrade. Import must SUCCEED (the #137 gap: the unguarded
        // $e2e_sessions record-cast raised "SAFE cast to record failed" on this
        // exact shape, failing the whole import — contacts included).
        a2a_messaging::import_core_state ( $my_name -> "pre-dr", $contacts -> (,), $peer_ads -> (,) ).
        exp = a2a_messaging::export_core_state NIL.
        return transaction::success [ _return_data (
            $imported_name  -> (exp $my_name),
            $format_stamped -> ((exp $format_version) != NIL)
        ) ].
    }

    // ---- Phase-B staged-rotation exercise (adapt e2e §5.5) ----------------
    // Thin qa wrappers over the adapt e2e facade so a two-node driver can drive
    // establish -> stage -> commit and assert the rotate-once property. The driver
    // shuttles the opaque envelope fields + the sender's e2e identity key between
    // two packets (there is no core FSM here — this is the crypto-layer property).
    trn readonly qa_e2e_bundle _ { return ($bundle -> (_write (e2e::my_public_bundle()))). }
    trn readonly qa_e2e_ik _ { return ($ik -> ((e2e::my_public_bundle()) $ik_curve)). }

    // Establish the LIVE session (encrypt_to lazily creates it) and emit the pre-key envelope.
    trn qa_e2e_first_send _:($cid -> cid: global_id, $pt -> pt: bin, $peer -> peer_blob: bin)
    {
        peer = (_read_or_abort peer_blob) safe address_document_types::t_e2e_bundle.
        env = e2e::encrypt_to cid pt peer.
        e = env $e2e_envelope.
        return transaction::success [ _return_data ($session_id -> (e $session_id), $olm_type -> (e $olm_type), $ciphertext -> (e $ciphertext)) ].
    }

    // Receive on the LIVE session (decode-seam: establishes/decrypts + commits m_sessions).
    trn qa_e2e_recv _:($from -> from_cid: global_id, $ik -> ik: bin, $olm_type -> ot: int, $ciphertext -> ct: bin)
    {
        r = e2e::decrypt_and_commit from_cid ik ot ct.
        pt is bin+ = NIL.  if r $ok { pt -> (r $plaintext) as bin. }
        return transaction::success [ _return_data ( $ok -> (r $ok), $plaintext -> pt,
            $code -> ((r $ok) ?? "" ; ((r $error)?) $code) ) ].
    }

    // Stage a FRESH outbound rotation (live session untouched); returns the staged session id.
    trn qa_e2e_stage_out _:($cid -> cid: global_id, $peer -> peer_blob: bin)
    {
        peer = (_read_or_abort peer_blob) safe address_document_types::t_e2e_bundle.
        return transaction::success [ _return_data ($sid -> (e2e::stage_outbound_rotation cid peer)) ].
    }

    // Encrypt on the STAGED session (pre-key on the fresh session).
    trn qa_e2e_enc_staged _:($cid -> cid: global_id, $pt -> pt: bin)
    {
        env = e2e::encrypt_staged cid pt.
        e = env $e2e_envelope.
        return transaction::success [ _return_data ($session_id -> (e $session_id), $olm_type -> (e $olm_type), $ciphertext -> (e $ciphertext)) ].
    }

    // Stage an INBOUND rotation from the peer's pre-key (m_sessions untouched).
    trn qa_e2e_stage_in _:($from -> from_cid: global_id, $ik -> ik: bin, $ciphertext -> ct: bin)
    {
        r = e2e::stage_inbound_rotation from_cid ik ct.
        pt is bin+ = NIL.  if r $ok { pt -> (r $plaintext) as bin. }
        return transaction::success [ _return_data ( $ok -> (r $ok), $plaintext -> pt,
            $code -> ((r $ok) ?? "" ; ((r $error)?) $code) ) ].
    }

    // Promote staged -> active (idempotent; NIL if nothing staged).
    trn qa_e2e_commit _:($cid -> cid: global_id)
    {
        sid = e2e::commit_rotation cid.
        return transaction::success [ _return_data ($sid -> sid, $committed -> (sid != NIL)) ].
    }

    trn readonly qa_e2e_active _:($cid -> cid: global_id) { return ($sid -> (e2e::active_session_id cid)). }
    trn readonly qa_e2e_staged _:($cid -> cid: global_id) { return ($sid -> (e2e::staged_session_id cid)). }

    // Phase D §5.6 — the app-data route verdict for a cid (5-state).
    trn readonly qa_e2e_route _:($cid -> cid: global_id) { return ($route -> (a2a_messaging::e2e_route cid)). }

    // ── Increment-B app-e2e delivery observability. qa_recv_last surfaces the last plaintext the
    // on_message_received hook stored (proof handle_receive_e2e_message decrypted + delivered it);
    // qa_recv_reset clears it between assertions; qa_recv_set_abort toggles the must-fix-C rollback
    // probe (the app hook aborts → the do_ic promotion rolls back with the tx).
    trn readonly qa_recv_last _ { return ($text -> qa_recv_text, $wire -> qa_recv_wire, $wires -> qa_recv_wires,
        $texts -> qa_recv_texts, $kinds -> qa_recv_kinds, $reply_wires -> qa_recv_reply_wires,
        $count -> qa_recv_count, $filename -> qa_recv_file, $flen -> qa_recv_flen). }
    trn qa_recv_reset _ { qa_recv_text -> "".  qa_recv_wire -> "".  qa_recv_wires -> "".  qa_recv_texts -> "".
        qa_recv_kinds -> "".  qa_recv_reply_wires -> "".  qa_recv_file -> "".  qa_recv_flen -> 0.
        qa_recv_count -> 0.
        return transaction::success [ _return_data ($ok -> TRUE) ]. }
    trn qa_recv_set_abort _:($abort -> ab: bool) { qa_recv_abort -> ab.  return transaction::success [ _return_data ($abort -> qa_recv_abort) ]. }

    // ── Full-state persistence (reload port). The host stores the WHOLE export_core_state
    // as ONE opaque field $core (design §3) and replays it on boot; commit_e2e_restore then
    // installs the restored $e2e_sessions. Same shape as test_actor.mu and the mcp host.
    trn readonly export_state _ { return ($core -> (a2a_messaging::export_core_state NIL)). }
    trn import_state data: any
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        a2a_messaging::import_core_state (data $core).
        return transaction::success [ _return_data ($imported -> TRUE) ].
    }

    trn qa_init_caps _:($advertise -> adv: str[])
    {
        a2a_capabilities::init (
            $describe -> fn (_: any) -> a2a_capabilities::app_manifest_t
            { return ($version -> 1, $app_id -> "mig.actor", $name -> "actor", $description -> "", $capabilities -> (,)). },
            $supported -> [], $handlers -> (,),
            $on_unknown -> fn (_: any) -> transaction::action::type[] { return []. },
            $authorizer -> NIL, $advertise -> adv,
            $on_advertise -> a2a_messaging::handle_capability_advertise,
            $on_advertise_ack -> a2a_messaging::handle_capability_advertise_ack ).
        return transaction::success [ _return_data ($set -> TRUE) ].
    }
    trn qa_learn_peer _:($cid -> cid: global_id, $pv -> pv: int, $caps -> caps: str[])
    {
        a2a_messaging::learn_contact_version cid pv caps.
        return transaction::success [ _return_data ($ok -> TRUE) ].
    }
    trn readonly qa_cap_state _:($cid -> cid: global_id)
    {
        pc = a2a_messaging::contact_caps cid.
        confirmed = a2a_messaging::contact_advertised_caps cid.
        exported = (a2a_messaging::export_core_state NIL) $contact_advertised_caps cid.
        current is str = a2a_messaging::caps_fingerprint NIL.
        peer_pv = a2a_messaging::contact_pv cid.
        if peer_pv != NIL && peer_pv? >= 11
        {
            current -> (current + "|") + (_str (_value_id (a2a_messaging::get_self_command_catalog NIL))).
        }
        return (
            $caps -> (pc == NIL ?? [] ; pc?),
            $confirmed -> (confirmed == NIL ?? "" ; confirmed?),
            $confirmed_persisted -> (exported != NIL && exported? == (confirmed == NIL ?? "" ; confirmed?)),
            $current -> current
        ).
    }
    trn qa_clear_cap_ack _:($cid -> cid: global_id)
    {
        if (a2a_messaging::contact_advertised_caps cid) != NIL
        { delete a2a_messaging::contact_advertised_caps cid. }
        return transaction::success [ _return_data ($cleared -> TRUE) ].
    }
    trn readonly qa_receipt_gate _:($cid -> cid: global_id)
    { return ($enabled -> (a2a_messaging::receipt_gate cid)). }

    // Evidence probe for the existing E2E redrive mechanism: retain one fully
    // typed v10 message, then invoke the production redrive path unchanged.
    trn qa_typed_redrive _:($cid -> cid: global_id)
    {
        now = (current_transaction_info::get_transaction_time())?.
        reply is a2a_protocol::reply_ref_t+ = ($wire_id -> "typed-origin", $sentence -> 3).
        inner = _write ($text -> "{\"result\":\"typed-redrive\"}", $wire_id -> "typed-redrive-w",
            $reply_to -> reply, $pv -> a2a_versions::wire_version,
            $message_kind -> a2a_protocol::message_kind_command_result,
            $from_name -> "self", $to_name -> "self").
        delete a2a_messaging::unacked_e2e cid.
        a2a_messaging::unacked_note cid "m" "typed-redrive-w" inner now (a2a_messaging::names_key "self" "self").
        acts is transaction::action::type[] = a2a_messaging::redrive_unacked_actions cid.
        acts (_count acts|) -> _return_data ($actions -> (_count acts|)).
        return transaction::success acts.
    }

    // ---- decode_migration_envelope GUARD matrix (point-1 divergence + binding + forgery/replay) ----
    // This packet's OWN address document (e2e bundle + sign keys), so a receiver can authenticate a
    // migration envelope as coming from this cid (the sender AD decode_migration_envelope binds to).
    trn readonly qa_produce_ad _ { return ($ad -> (_write (address_document::produce_my_address_document()))). }
    // Encrypt on the STAGED session and return the FULL e2e envelope + emsig (blobs), so the driver
    // can feed them (and tampered variants) to qa_mig_decode.
    trn qa_mig_enc_full _:($cid -> cid: global_id, $pt -> pt: bin)
    {
        env = e2e::encrypt_staged cid pt.
        return transaction::success [ _return_data ($env -> (_write (env $e2e_envelope)), $emsig -> (_write (env $emsignature))) ].
    }
    // Drive e2e::decode_migration_envelope with driver-supplied (tamperable) from/to/AD/env/emsig.
    // Forgery — bad wire_pv (S2), tampered/foreign emsig or wrong $to (S1), AD.cid≠from_cid (binding)
    // — ABORTS the tx (§1.1); an Olm-level failure / replayed pre-key returns $ok=FALSE. Proves the
    // shared S1/S2 path is REAL (not a no-op → the recv_authenticated divergence guard) and that the
    // forgery-abort vs replay-reject split + decode_migration_envelope's own binding gates hold.
    // pv_override >= 0 rebuilds the envelope with that $pv (to exercise the S2 dialect check).
    trn qa_mig_decode _:($from -> from_cid: global_id, $to -> to_cid: global_id, $ad -> ad_blob: bin, $env -> env_blob: bin, $emsig -> emsig_blob: bin, $pv_override -> pvo: int)
    {
        ad = (_read_or_abort ad_blob) safe address_document_types::t_address_document.
        e0 = (_read_or_abort env_blob) safe e2e::t_e2e_envelope.
        emsig = (_read_or_abort emsig_blob) safe crypto_signature.
        env is e2e::t_e2e_envelope+ = e0.
        if pvo >= 0 { env -> ( $session_id -> ((e0?) $session_id), $olm_type -> ((e0?) $olm_type), $ciphertext -> ((e0?) $ciphertext), $pv -> pvo ) safe e2e::t_e2e_envelope. }
        r = e2e::decode_migration_envelope from_cid to_cid (ad?) (env?) (emsig?).
        pt is bin+ = NIL.  if r $ok { pt -> (r $plaintext) as bin. }
        return transaction::success [ _return_data ( $ok -> (r $ok), $plaintext -> pt, $code -> ((r $ok) ?? "" ; ((r $error)?) $code) ) ].
    }

    // Decode-seam test controls: install a mig-pending hook that reads the togglable flag,
    // then flip the flag to steer decrypt_and_commit's stage-vs-replace decision.
    trn qa_e2e_install_mig_hook _
    {
        e2e::set_mig_pending_hook (fn (_: global_id) -> bool { return qa_mig_pending. }).
        return transaction::success [ _return_data ($ok -> TRUE) ].
    }
    trn qa_e2e_set_mig_pending _:($pending -> p: bool)
    {
        qa_mig_pending -> p.
        return transaction::success [ _return_data ($pending -> qa_mig_pending) ].
    }

    // ---- Cross-library atomicity gate (spec §5.5 / plan B gate 5, blocks C/D) ----
    // Within ONE transaction: write ADAPT-library state (e2e m_staged via
    // stage_outbound_rotation), write CORE-library state (a2a_messaging
    // contact_pv), then ABORT. With cross-library atomic rollback a subsequent
    // read sees NEITHER write — the property the re-key and receive paths rely on.
    trn qa_atomicity_abort _:($cid -> cid: global_id, $peer -> peer_blob: bin)
    {
        peer = (_read_or_abort peer_blob) safe address_document_types::t_e2e_bundle.
        // 1) ADAPT-library state write (e2e packet state):
        sid = e2e::stage_outbound_rotation cid peer.
        // 2) CORE-library state write (a2a_messaging packet state):
        a2a_messaging::contact_pv cid -> 99.
        // 3) ABORT the whole tx AFTER both cross-library writes. Any transaction::action
        //    (send / _save_state) would ride the success return, which is never reached — so
        //    a queued action is inherently discarded on abort (MUFL actions fire ONLY on
        //    success). The load-bearing question is whether the two cross-LIBRARY STATE writes
        //    above roll back together; qa_atomicity_check reads them after.
        abort ("atomicity probe: forced rollback after adapt-write + core-write (staged " + (_str (_value_id sid)) + ")") when TRUE.
        return transaction::success [ _return_data ($unreachable -> TRUE) ].
    }
    // Fault injection (MigrationReview): a self-heal REPLACE on a live session whose inner
    // dispatch then ABORTS. decrypt_and_commit replaces m_sessions[from_cid] (0.8.0 self-heal),
    // then we abort — modelling the inner tx failing. If the decode tx is atomic, the replace
    // rolls back and the live session is UNCHANGED (the immediate-replace design is only safe
    // BECAUSE of this; without it, an aborted dispatch would clobber the live session — the very
    // unilateral-reset the seam closes).
    trn qa_e2e_recv_abort _:($from -> from_cid: global_id, $ik -> ik: bin, $olm_type -> ot: int, $ciphertext -> ct: bin)
    {
        r = e2e::decrypt_and_commit from_cid ik ot ct.
        abort ("fault-injection: inner dispatch aborts after self-heal replace (ok=" + (_str (r $ok)) + ")") when TRUE.
        return transaction::success [ _return_data ($ok -> (r $ok)) ].
    }

    // Read both libraries' state for `cid` AFTER the aborted tx: both must be absent.
    trn readonly qa_atomicity_check _:($cid -> cid: global_id)
    {
        return (
            $core_present  -> ((a2a_messaging::contact_pv cid) != NIL),
            $adapt_present -> ((e2e::staged_session_id cid) != NIL)
        ).
    }
}
