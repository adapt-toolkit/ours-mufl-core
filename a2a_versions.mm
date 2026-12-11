// Shared ours versioned-type-registry library.
//
// Principal identities (core 1.0, wire 12) is a clean protocol break: the
// registry accepts exactly ONE shape per wire surface, the current one, and
// every peer below min_wire_version gets the version error as data. For each
// registered surface this library declares the payload metadef, the
// discriminator (the $pv wire-version tag) and the dispatch fns:
//
//   try_narrow_<r> (raw) — below the floor, or a payload that is not the
//       registered shape, returns an ERROR VALUE AS DATA (version_error_t),
//       never an abort. Handlers on async inbound surfaces surface it to the
//       local client via _notify_agent.
//
// A $pv NEWER than the current dialect narrows as the current shape (extra
// fields strip safely). $pv is peer-asserted metadata — it gates parsing and
// diagnostics, NEVER authz.
//
// Depends only on the shared protocol type vocabulary used by registered shapes.
library a2a_versions loads library a2a_protocol
{
    // ---- this build's wire dialect id -------------------------------------
    // Stamped as $pv on every core-originated send (cleartext $targ envelopes,
    // boxed identity bundles and encrypted application bodies). 12: principal
    // identities — named contact rows, names on every application payload,
    // e2e from the first message. Greater than every earlier dialect, so no old
    // payload can read as newer.
    wire_version = 12.
    // The version floor equals the current dialect: older peers are refused
    // with the stable "peer_version_unsupported" error.
    min_wire_version = 12.

    // ---- safety-net reads (COMPAT-1, the layer UNDER the registry, REG-5) --
    // For display/UX-class optional fields ONLY: defense in depth so a bare
    // NIL is never again the only thing between an old peer and an EVAL_ERROR.
    // The registry dispatch above is the documented mechanism; any new `safe`
    // on wire data belongs inside a registry narrow/branch or one of these.
    fn opt_str  (v: any, dflt: str)  -> str  { return (v == NIL ?? dflt ; v safe str). }
    fn opt_int  (v: any, dflt: int)  -> int  { return (v == NIL ?? dflt ; v safe int). }
    fn opt_bool (v: any, dflt: bool) -> bool { return (v == NIL ?? dflt ; v safe bool). }

    // ---- runtime type-domain guards (M1) -----------------------------------
    // `x safe T` ABORTS on a present-but-wrong-DOMAIN field (mufl has no
    // try/catch), so presence checks alone cannot make try_narrow abort-free.
    // Every NON-nullable field a registry cast reads is pre-checked against its
    // _typeof runtime domain (probed on the vendored toolchain, mufl 0.8.0):
    //   str -> "STRING", int -> "INTEGER", bin -> "BINARY",
    //   global_id -> "STRING" (ids are hex strings at runtime).
    // Residual (documented, accepted): `safe global_id` additionally
    // hex-validates, so a STRING that is not valid hex still aborts inside the
    // exact cast. No shipped version's sender can produce that (senders stamp
    // real ids); reaching it requires a hostile hand-crafted box, which is the
    // malformed/tamper class where a hard abort is the correct outcome.
    td_str = "STRING".
    td_int = "INTEGER".

    fn is_str (v: any) -> bool { return v != NIL && (_typeof v) == td_str. }
    fn is_int (v: any) -> bool { return v != NIL && (_typeof v) == td_int. }

    // $pv as sent by the peer; 0 = pre-0.5 peer (never stamped it). Tolerant
    // of a mistyped $pv (non-int => treated as unstamped, shape inference
    // applies) so reading the discriminator itself can never abort (M1).
    fn peer_pv (raw: any) -> int
    {
        p = raw $pv.
        if is_int p != TRUE { return 0. }
        return p safe int.
    }

    // ---- error-as-data (owner Addition A) ----------------------------------
    // The first-class protocol return type for a version-incompatible input:
    // when a peer's wire version is below the floor, or its payload matches no
    // registered version, the handler RETURNS this value as data (via a
    // _notify_agent $protocol_error event on async inbound surfaces) instead
    // of aborting — the MCP server and every client resolve this type and
    // render $message cleanly. Codes are STABLE wire contract:
    //   "peer_version_unsupported"   — peer dialect below min_wire_version
    //   "payload_shape_unrecognized" — matches no registered version >= floor
    metadef version_error_t: (
        $code          -> str,
        $surface       -> str,   // registry id: "sir" | "cin" | "acc" | ...
        $message       -> str,   // human-readable, render-ready
        $peer_version  -> int,   // as read/inferred by the discriminator
        $min_supported -> int,
        $max_supported -> int
    ).

    fn mk_version_error (surface: str, code: str, message: str, peer_version: int, max_supported: int) -> version_error_t
    {
        return (
            $code -> code, $surface -> surface, $message -> message,
            $peer_version -> peer_version,
            $min_supported -> min_wire_version, $max_supported -> max_supported
        ).
    }

    fn too_old_error (surface: str, peer_version: int, max_supported: int) -> version_error_t
    {
        return mk_version_error surface "peer_version_unsupported"
            ("Peer speaks unsupported (too old) protocol version v" + (_str peer_version)
             + "; minimum supported is v" + (_str min_wire_version) + ". Ask the peer to update.")
            peer_version max_supported.
    }

    fn shape_error (surface: str, peer_version: int, max_supported: int) -> version_error_t
    {
        return mk_version_error surface "payload_shape_unrecognized"
            ("Payload matches no supported wire shape of surface '" + surface
             + "' (peer dialect v" + (_str peer_version) + ", supported v"
             + (_str min_wire_version) + "..v" + (_str max_supported) + ").")
            peer_version max_supported.
    }

    // ========================================================================
    // REGISTRY "sir" — submit_invite_response, leg-1 boxed identity bundle.
    // v12 (principal identities, core 1.0): the ONLY registered shape. Every
    // earlier dialect is below min_wire_version and gets the version error.
    // ========================================================================
    // The redeeming identity's name AND actor type; $ad stays `any` — the AD is
    // verified downstream by verify_identity_bundle on the RAW payload.
    metadef sir_payload_t: (
        $ad           -> any,
        $invite_id    -> global_id,
        $name         -> str,
        $type         -> str,
        $pv           -> int,
        $caps         -> str[]+,
        $command_catalog -> str+
    ).
    sir_max_version = 12.

    fn sir_version_of (raw: any) -> int { return peer_pv raw. }

    // Abort-free field + domain probe: the redeeming identity is a NON-EMPTY
    // name and a NON-EMPTY actor type (any custom string is kept verbatim).
    fn sir_shape_ok (raw: any) -> bool
    {
        if (raw $ad) == NIL || is_str (raw $invite_id) != TRUE || is_int (raw $pv) != TRUE { return FALSE. }
        if is_str (raw $name) != TRUE || is_str (raw $type) != TRUE { return FALSE. }
        if ((raw $name) safe str) == "" || ((raw $type) safe str) == "" { return FALSE. }
        if (raw $command_catalog) != NIL && is_str (raw $command_catalog) != TRUE { return FALSE. }
        return TRUE.
    }

    metadef sir_narrowed_t: ($ok -> bool, $payload -> sir_payload_t+, $err -> version_error_t+).

    // Error-as-data dispatch: below the floor -> version error; a NEWER $pv
    // narrows as the current shape (forward compat).
    fn try_narrow_sir (raw: any) -> sir_narrowed_t
    {
        v = sir_version_of raw.
        if v < min_wire_version
        {
            return ($ok -> FALSE, $payload -> NIL, $err -> too_old_error "sir" v sir_max_version).
        }
        if sir_shape_ok raw != TRUE
        {
            return ($ok -> FALSE, $payload -> NIL, $err -> shape_error "sir" v sir_max_version).
        }
        return ($ok -> TRUE, $payload -> raw safe sir_payload_t, $err -> NIL).
    }

    fn sir_caps (p: sir_payload_t) -> str[]
    {
        c = p $caps.
        if c != NIL { return c?. }
        return [].
    }

    // ========================================================================
    // REGISTRY "cin" — complete_invite, leg-3 boxed identity bundle. v12 only:
    // the inviting identity's $name and $type (checked against the invite blob)
    // and its catalog.
    // ========================================================================
    metadef cin_payload_t: (
        $ad           -> any,
        $invite_id    -> global_id,
        $name         -> str,
        $type         -> str,
        $pv           -> int,
        $caps         -> str[]+,
        $command_catalog -> str+
    ).
    cin_max_version = 12.

    fn cin_version_of (raw: any) -> int { return peer_pv raw. }

    fn cin_shape_ok (raw: any) -> bool
    {
        if (raw $ad) == NIL || is_str (raw $invite_id) != TRUE || is_int (raw $pv) != TRUE { return FALSE. }
        if is_str (raw $name) != TRUE || is_str (raw $type) != TRUE { return FALSE. }
        if ((raw $name) safe str) == "" || ((raw $type) safe str) == "" { return FALSE. }
        if (raw $command_catalog) != NIL && is_str (raw $command_catalog) != TRUE { return FALSE. }
        return TRUE.
    }

    metadef cin_narrowed_t: ($ok -> bool, $payload -> cin_payload_t+, $err -> version_error_t+).

    fn try_narrow_cin (raw: any) -> cin_narrowed_t
    {
        v = cin_version_of raw.
        if v < min_wire_version
        {
            return ($ok -> FALSE, $payload -> NIL, $err -> too_old_error "cin" v cin_max_version).
        }
        if cin_shape_ok raw != TRUE
        {
            return ($ok -> FALSE, $payload -> NIL, $err -> shape_error "cin" v cin_max_version).
        }
        return ($ok -> TRUE, $payload -> raw safe cin_payload_t, $err -> NIL).
    }

    fn cin_caps (p: cin_payload_t) -> str[]
    {
        c = p $caps.
        if c != NIL { return c?. }
        return [].
    }

    // ========================================================================
    // Single-version registrations (REG-1) — surfaces whose shape never
    // changed since OSP. Registering them pre-wires the change procedure: a
    // future shape change adds a v<next>_t + one union branch here instead of
    // an ad-hoc read. Their handlers keep field-by-field tolerant reads (the
    // shapes are all-optional beyond the required core); the entries below are
    // the registry index + the $pv learning hook. Remaining envelope surfaces
    // (invite/restore cleartext envelopes,
    // notify_*) are catalogued in COMPATIBILITY.md.
    // ========================================================================

    // Application message body (the decrypted e2e inner body; the legacy
    // receive_message $targ until C5b removes that path). v12: typed kind and
    // both ends named — $from_name (sending identity) and $to_name (receiving
    // identity). The receiver's inbound check decides delivery; the registry
    // only types them.
    metadef msg_payload_t: (
        $text         -> str,
        $wire_id      -> str,
        $reply_to     -> a2a_protocol::reply_ref_t+,
        $pv           -> int,
        $message_kind -> a2a_protocol::message_kind_t,
        $from_name    -> str,
        $to_name      -> str
    ).
    msg_max_version = 12.
    fn rmsg_version_of (raw: any) -> int { return peer_pv raw. }

    metadef msg_narrowed_t: ($ok -> bool, $payload -> msg_payload_t+, $err -> version_error_t+).
    fn try_narrow_msg (raw: any) -> msg_narrowed_t
    {
        v = rmsg_version_of raw.
        if v < min_wire_version
        {
            return ($ok -> FALSE, $payload -> NIL, $err -> too_old_error "msg" v msg_max_version).
        }
        reply = raw $reply_to.
        if is_str (raw $text) != TRUE || is_str (raw $wire_id) != TRUE
            || is_str (raw $from_name) != TRUE || is_str (raw $to_name) != TRUE
            || (reply != NIL && (is_str (reply $wire_id) != TRUE
                || ((reply $sentence) != NIL && is_int (reply $sentence) != TRUE)))
        {
            return ($ok -> FALSE, $payload -> NIL, $err -> shape_error "msg" v msg_max_version).
        }
        // The closed enum SAFE-cast is the membership check. Catch its
        // provisional mismatch so malformed wire input remains error-as-data.
        WHEN provisional abort _kind_error
        {
            narrowed = raw safe msg_payload_t.
            return ($ok -> TRUE, $payload -> narrowed, $err -> NIL).
        }
        return ($ok -> FALSE, $payload -> NIL, $err -> shape_error "msg" v msg_max_version).
    }

    // receive_receipt $targ. v12: the receipt names its sender ($from_name =
    // the identity that received the message) and target ($to_name = the
    // original sender identity); $kind is "delivered" | "read" | "rejected"
    // (frozen id strings), "rejected" with a $code ("identity_not_found" |
    // "not_a_contact").
    metadef rcp_targ_t: (
        $kind      -> str,
        $wire_ids  -> any,
        $date      -> time+,
        $pv        -> int+,
        $from_name -> str,
        $to_name   -> str,
        $code      -> str+
    ).
    // Abort-free classification (M1): the handler IGNORES (success, no-op) any
    // payload failing this — receipts are best-effort UX, never load-bearing.
    // $wire_ids must be a real list (lists ride IMMUTABLE_DICTIONARY at
    // runtime): iterating a scalar would char-walk strings / abort on ints.
    fn rcp_shape_ok (raw: any) -> bool
    {
        ids = raw $wire_ids.
        return is_str (raw $kind) && ids != NIL && (_typeof ids) == "IMMUTABLE_DICTIONARY"
            && ((raw $from_name) == NIL || is_str (raw $from_name))
            && ((raw $to_name) == NIL || is_str (raw $to_name))
            && ((raw $code) == NIL || is_str (raw $code)).
    }

    // receive_contact_removal $targ (core 0.13, class-B new surface — single
    // version). The bilateral half of remove_contact: "I removed you; drop me too."
    //
    // DELIBERATELY CARRIES NO TARGET ID. The receiver removes the CHANNEL-
    // AUTHENTICATED envelope $from and nothing else, so this surface cannot be
    // aimed: a contact can only ever remove ITSELF from my book, never a third
    // party. That property is why the payload is (almost) empty — anything
    // cid-shaped here would be an authorization decision made from attacker-
    // supplied data. $reason is metadata only (diagnostics/UX), never a gate.
    metadef crm_targ_v1_t: (
        $reason -> str+,     // free-text/enum hint, e.g. "user" | "room_close"; NEVER load-bearing
        $pv     -> int+      // wire dialect stamp; nullable so a future unstamped sender degrades
    ).
    // v11 (C4): the notice names the removed row — $from_name (the remover's
    // identity) and $to_name (the receiver's identity). Still no cid field: the
    // removed peer is the authenticated envelope sender, and the names only select
    // which of the sender's rows goes.
    metadef crm_targ_v11_t: (
        $reason    -> str+,
        $pv        -> int+,
        $from_name -> str+,
        $to_name   -> str+
    ).
    metadef crm_targ_t: crm_targ_v1_t.
    // Introduction dialect 9 — this surface cannot predate 0.10 (cf. rcp -> 7,
    // e2e -> 8): an unstamped body is treated as the introducing dialect rather
    // than a pre-0.5 peer, because no pre-0.13 sender emits this transaction at all.
    fn crm_version_of (raw: any) -> int
    {
        pv = peer_pv raw.
        return (pv != 0 ?? pv ; 9).
    }
    // Abort-free classification (M1). Every field of crm_targ_v1_t is NULLABLE,
    // so the exact cast has nothing that can abort on absence — an empty $targ is
    // a VALID removal notice (the sender identity is the whole payload). This
    // stays a fn (not `return TRUE` inlined at the call site) so a future added
    // non-nullable field gets its shape check in the one place REG-4 expects it.
    fn crm_shape_ok (raw: any) -> bool
    {
        r = raw $reason.
        return (r == NIL || is_str r) && ((raw $pv) == NIL || is_int (raw $pv))
            && ((raw $from_name) == NIL || is_str (raw $from_name))
            && ((raw $to_name) == NIL || is_str (raw $to_name)).
    }

    // receive_file $targ (v5 adds only the $pv stamp — same shape).
    metadef rfil_targ_v2_t: (
        $filename -> str,
        $data     -> bin,
        $mime     -> str+,
        $wire_id  -> str+,
        $reply_to -> any,
        $pv       -> int+
    ).
    // v11 (C4): names, as for msg.
    metadef rfil_targ_v11_t: (
        $filename  -> str,
        $data      -> bin,
        $mime      -> str+,
        $wire_id   -> str+,
        $reply_to  -> any,
        $pv        -> int+,
        $from_name -> str,
        $to_name   -> str
    ).
    metadef rfil_targ_t: rfil_targ_v2_t.
    fn rfil_version_of (raw: any) -> int
    {
        pv = peer_pv raw.
        return (pv != 0 ?? pv ; 2).
    }

    // ========================================================================
    // REGISTRY "mgb" — e2e-migration bundle (core 0.9.0, class-B NEW surface,
    // wire 9). The offer ($name e2e_migrate_offer) and ack (e2e_migrate_ack)
    // legs SHARE this one registry, exactly as "rst" serves both restore legs.
    // The payload IS an identity bundle (sir-shape: $ad `any`, verified
    // downstream by verify_identity_bundle on the RAW value, never by this cast)
    // PLUS the agreement fields ($nonce, ack-only $peer_nonce). Introduction
    // dialect 9 — this surface cannot predate 0.9.0, so an unstamped body is
    // malformed (a real sender always stamps $pv, cf. the offer/ack builders).
    // ========================================================================
    metadef mgb_targ_v1_t: (
        $ad           -> any,       // FRESH signed ADv2 (must carry $e2e_bundle — checked downstream)
        $nonce        -> bin,       // sender's proposal nonce (agreement uniquifier, not key material)
        $peer_nonce   -> bin+,      // ack only: echo of the offer nonce (pairs the exchange); absent on offer
        $pv           -> int,       // wire dialect stamp (= wire_version at send); REQUIRED on this surface
        $caps         -> str[]+     // capability piggyback (the missing caps/AD refresh, spec §5.4 step 2)
    ).
    metadef mgb_targ_t:     mgb_targ_v1_t.
    metadef mgb_versions_t: [mgb_targ_v1_t].
    mgb_max_version = 9.

    // Discriminator: $pv when stamped; unstamped defaults to the introduction
    // dialect 9 (cf. e2e -> 8). shape_ok then rejects the unstamped body since
    // every real mgb sender stamps an int $pv.
    fn mgb_version_of (raw: any) -> int
    {
        pv = peer_pv raw.
        return (pv != 0 ?? pv ; 9).
    }

    // Abort-free classification (M1): the load-bearing NON-nullable fields
    // ($ad present, $nonce a real BINARY, $pv a real int) checked before the
    // cast so no-match is error-as-data, not a SAFE-cast abort. Nullable fields
    // ($cert/$root_profile/$cp_binding bin+, $peer_nonce bin+, $caps str[]+) are
    // excluded: absent reads NIL and passes; present-but-mistyped is the
    // hostile/malformed class (aborts in the cast, correctly). $ad is `any`.
    fn mgb_shape_ok (raw: any) -> bool
    {
        n = raw $nonce.
        return (raw $ad) != NIL && n != NIL && (_typeof n) == "BINARY" && is_int (raw $pv).
    }

    metadef mgb_narrowed_t: ($ok -> bool, $payload -> mgb_targ_t+, $err -> version_error_t+).

    // REG-4 dispatch-then-narrow, error-as-data. Single registered version: any
    // $pv >= floor with a valid shape narrows as v1 (class-A forward compat).
    fn try_narrow_mgb (raw: any) -> mgb_narrowed_t
    {
        v = mgb_version_of raw.
        if v < min_wire_version
        {
            return ($ok -> FALSE, $payload -> NIL, $err -> too_old_error "mgb" v mgb_max_version).
        }
        if mgb_shape_ok raw != TRUE
        {
            return ($ok -> FALSE, $payload -> NIL, $err -> shape_error "mgb" v mgb_max_version).
        }
        return ($ok -> TRUE, $payload -> raw safe mgb_targ_v1_t, $err -> NIL).
    }

    // Strict form — same dispatch, aborts with the stable surface-named message.
    fn narrow_mgb (raw: any) -> mgb_targ_t
    {
        r = try_narrow_mgb raw.
        if (r $ok) != TRUE { abort ((r $err)? $message) when TRUE. }
        return (r $payload)?.
    }

    // ========================================================================
    // REGISTRY "mgc" — e2e-migration commit/confirm inner $targ (core 0.9.0,
    // class-B NEW surface, wire 9). Both the commit (e2e_migrate_commit) and
    // confirm (e2e_migrate_confirm) inner transactions SHARE this registry.
    // These ride INSIDE the fresh Olm session (the commit is a PRE_KEY on the
    // staged session; the confirm rides the new session), so $pv is nullable
    // here — the E2E transcript already authenticates the sender. $epoch binds
    // the agreement; $session_id (commit only) must byte-equal the CARRIER
    // envelope's session id, binding the epoch to the concrete fresh session.
    // Both are CANONICAL BYTES (adapt session_id() output) — every comparison in
    // the FSM path is byte-equality on this form, no hex re-encoding anywhere.
    // ========================================================================
    metadef mgc_targ_v1_t: (
        $epoch      -> bin,         // the agreement epoch id (32 bytes, mig_epoch)
        $session_id -> bin+,        // present on COMMIT, absent on CONFIRM
        $pv         -> int+         // nullable: the E2E session authenticates; unstamped defaults to 9
    ).
    metadef mgc_targ_t:     mgc_targ_v1_t.
    metadef mgc_versions_t: [mgc_targ_v1_t].
    mgc_max_version = 9.

    fn mgc_version_of (raw: any) -> int
    {
        pv = peer_pv raw.
        return (pv != 0 ?? pv ; 9).
    }

    // Abort-free classification (M1): $epoch is the only required field (a real
    // BINARY); $session_id, when present, MUST be BINARY (commit form) — absent
    // is the confirm form and passes. $pv is nullable (int+), tolerated absent.
    fn mgc_shape_ok (raw: any) -> bool
    {
        e = raw $epoch.   s = raw $session_id.
        return e != NIL && (_typeof e) == "BINARY" && (s == NIL || (_typeof s) == "BINARY").
    }

    metadef mgc_narrowed_t: ($ok -> bool, $payload -> mgc_targ_t+, $err -> version_error_t+).

    fn try_narrow_mgc (raw: any) -> mgc_narrowed_t
    {
        v = mgc_version_of raw.
        if v < min_wire_version
        {
            return ($ok -> FALSE, $payload -> NIL, $err -> too_old_error "mgc" v mgc_max_version).
        }
        if mgc_shape_ok raw != TRUE
        {
            return ($ok -> FALSE, $payload -> NIL, $err -> shape_error "mgc" v mgc_max_version).
        }
        return ($ok -> TRUE, $payload -> raw safe mgc_targ_v1_t, $err -> NIL).
    }

    fn narrow_mgc (raw: any) -> mgc_targ_t
    {
        r = try_narrow_mgc raw.
        if (r $ok) != TRUE { abort ((r $err)? $message) when TRUE. }
        return (r $payload)?.
    }
}
