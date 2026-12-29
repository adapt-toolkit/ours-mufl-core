// App-e2e RECEIVE-path recovery test actor (bounded wire IDs, duplicate semantics).
//
// A separate compiled unit because the compiler bounds meta-stage type-level
// reduction PER COMPILED UNIT (~1M steps); this lean unit loads a2a_messaging
// and only the qa surface its cells drive.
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
    // The agent id of the drivers' "self" (tests/agents.mjs).
    self_agent = "06c604b332b386b6cce8355ccf27fffd".

    hidden
    {
        fn _return_data (payload: any) = (transaction::action::return_data ($kind -> $data, $payload -> payload)).
        fn _save_state (_) = (transaction::action::return_data ($kind -> $save_state)).
        _read_or_abort = grab( _read_or_abort ).
        key_storage::init ($_read_or_abort -> _read_or_abort).
        encrypted_channel::init ($_read_or_abort -> _read_or_abort).
        // RECORDING storage hooks — surface the last delivered message/file so the driver can prove
        // handle_receive_e2e_message/_file decrypted + DELIVERED the plaintext to the app hook.
        // qa_recv_abort makes the message hook ABORT (must-fix-C rollback probe).
        qa_recv_text is str = "".
        qa_recv_wire is str = "".
        qa_recv_kind is a2a_protocol::message_kind_t+ = NIL.
        qa_recv_reply_wire is str = "".
        qa_recv_file is str = "".
        qa_recv_flen is int = 0.
        qa_recv_count is int = 0.
        qa_receipt_count is int = 0.
        qa_recv_abort is bool = FALSE.
        a2a_messaging::init (
            $_read_or_abort      -> _read_or_abort,
            $on_message_received -> fn (a: any) -> transaction::action::type[] {
                abort "qa_recv_abort: app hook rejected the message (must-fix-C rollback probe)" WHEN qa_recv_abort.
                qa_recv_text -> ((a $text) safe str).
                if (a $wire_id) != NIL { qa_recv_wire -> ((a $wire_id) safe str). }
                qa_recv_kind -> a2a_protocol::message_kind_text.
                if (a $message_kind) != NIL { qa_recv_kind -> ((a $message_kind) safe a2a_protocol::message_kind_t). }
                qa_recv_reply_wire -> "".
                if (a $reply_to) != NIL { qa_recv_reply_wire -> ((a $reply_to) $wire_id) safe str. }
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
            $on_receipt_received -> fn (_: any) -> transaction::action::type[] { qa_receipt_count -> qa_receipt_count + 1. return []. }
        ).
    }

    // ── e2e crypto-layer wrappers (shuttle opaque envelope fields + the peer ik between packets).
    trn readonly qa_e2e_bundle _ { return ($bundle -> (_write (e2e::my_public_bundle()))). }
    trn readonly qa_e2e_ik _ { return ($ik -> ((e2e::my_public_bundle()) $ik_curve)). }

    trn qa_e2e_first_send _:($cid -> cid: global_id, $pt -> pt: bin, $peer -> peer_blob: bin)
    {
        peer = (_read_or_abort peer_blob) safe address_document_types::t_e2e_bundle.
        env = e2e::encrypt_to cid pt peer.
        e = env $e2e_envelope.
        return transaction::success [ _return_data ($session_id -> (e $session_id), $olm_type -> (e $olm_type), $ciphertext -> (e $ciphertext)) ].
    }

    trn qa_e2e_recv _:($from -> from_cid: global_id, $ik -> ik: bin, $olm_type -> ot: int, $ciphertext -> ct: bin)
    {
        r = e2e::decrypt_and_commit from_cid ik ot ct.
        pt is bin+ = NIL.  if r $ok { pt -> (r $plaintext) as bin. }
        return transaction::success [ _return_data ( $ok -> (r $ok), $plaintext -> pt ) ].
    }

    // ── delivery observability + the must-fix-C rollback probe.
    trn readonly qa_recv_last _ { return ($text -> qa_recv_text, $wire -> qa_recv_wire, $message_kind -> qa_recv_kind,
        $reply_wire -> qa_recv_reply_wire, $count -> qa_recv_count, $filename -> qa_recv_file, $flen -> qa_recv_flen). }
    trn qa_recv_reset _ { qa_recv_text -> "".  qa_recv_wire -> "".  qa_recv_kind -> NIL.  qa_recv_reply_wire -> "".
        qa_recv_file -> "".  qa_recv_flen -> 0.  return transaction::success [ _return_data ($ok -> TRUE) ]. }
    trn readonly qa_receipt_count _ { return ($count -> qa_receipt_count). }
    trn readonly qa_dedup_count _:($cid -> cid: global_id)
    {
        q = a2a_messaging::delivered_wire cid.
        n is int = 0.
        if q != NIL { n -> _count q?|. }
        return ($count -> n).
    }
    trn qa_seed_dedup _:($cid -> cid: global_id, $expired_wire -> expired: str, $fresh_wires -> fresh: str[])
    {
        now = (current_transaction_info::get_transaction_time())?.
        ancient = _time_from_seconds_and_nanoseconds_since_epoch 0 0.
        // Seeded as deliveries of the named operation self -> self (both mkNodes expose 'self').
        nk = a2a_messaging::operation_key self_agent self_agent.
        q is a2a_messaging::delivered_entry_t[] = [($w -> expired, $d -> ancient, $k -> nk)].
        sc fresh -- ( -> w) { q (_count q|) -> ($w -> w, $d -> now, $k -> nk). }
        a2a_messaging::delivered_wire cid -> q.
        return transaction::success [ _return_data ($count -> (_count q|)), _save_state NIL ].
    }

    // Authenticated E2E app send with a caller-selected compatibility wire ID.
    // This drives the production receive handlers while allowing exact 128/129 and
    // duplicate-ID cases that the public send APIs (correctly) randomize.
    trn qa_send_custom_message _:($cid -> cid: global_id, $text -> text: str, $wire_id -> wid: str)
    {
        epb = ((((a2a_messaging::peer_ads cid)?) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        inner = _write ($text -> text, $wire_id -> wid, $reply_to -> NIL,
                        $pv -> a2a_versions::wire_version, $message_kind -> a2a_protocol::message_kind_text,
                        $from_agent -> self_agent, $to_agent -> self_agent).
        env = e2e::encrypt_to cid inner epb.
        return transaction::success [
            encrypted_channel::send_encrypted_tx cid ($name -> a2a_messaging::receive_e2e_message_tx,
                $targ -> ($e2e_envelope -> (env $e2e_envelope), $emsignature -> (env $emsignature))),
            _return_data ($sent -> TRUE), _save_state NIL ].
    }
    trn qa_send_custom_file _:($cid -> cid: global_id, $filename -> filename: str, $wire_id -> wid: str)
    {
        epb = ((((a2a_messaging::peer_ads cid)?) as any) $identity $e2e_bundle) safe address_document_types::t_e2e_bundle.
        inner = _write ($filename -> filename, $mime -> "application/octet-stream", $data -> (_write "x"), $wire_id -> wid, $reply_to -> NIL, $pv -> a2a_versions::wire_version,
                        $from_agent -> self_agent, $to_agent -> self_agent).
        env = e2e::encrypt_to cid inner epb.
        return transaction::success [
            encrypted_channel::send_encrypted_tx cid ($name -> a2a_messaging::receive_e2e_file_tx,
                $targ -> ($e2e_envelope -> (env $e2e_envelope), $emsignature -> (env $emsignature))),
            _return_data ($sent -> TRUE), _save_state NIL ].
    }

    // Learn a peer's version/caps.
    trn qa_learn_peer _:($cid -> cid: global_id, $pv -> pv: int, $caps -> caps: str[])
    {
        a2a_messaging::learn_contact_version cid pv caps.
        return transaction::success [ _return_data ($ok -> TRUE) ].
    }

    // (Re)declare this node's advertised caps.
    trn qa_init_caps _:($advertise -> adv: str[])
    {
        a2a_capabilities::init (
            $describe -> fn (_: any) -> a2a_capabilities::app_manifest_t
            { return ($version -> 1, $app_id -> "migapp.actor", $name -> "actor", $description -> "", $capabilities -> (,)). },
            $supported -> [], $handlers -> (,),
            $on_unknown -> fn (_: any) -> transaction::action::type[] { return []. },
            $authorizer -> NIL, $advertise -> adv ).
        return transaction::success [ _return_data ($set -> TRUE) ].
    }

}
