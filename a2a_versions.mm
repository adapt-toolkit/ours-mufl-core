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
    // Application and control bodies (wire 12). Each surface has one shape;
    // a future change adds a new shape here instead of an ad-hoc read.
    // ========================================================================

    // Application message body (the decrypted e2e inner body). v12: typed kind and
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
    // v12 boundary: the $pv stamp is required and must be >= min_wire_version,
    // and both names are required; an unstamped or older receipt is ignored
    // before any version learning, hook or retention change.
    // $wire_ids must be a real list (lists ride IMMUTABLE_DICTIONARY at
    // runtime): iterating a scalar would char-walk strings / abort on ints.
    fn rcp_shape_ok (raw: any) -> bool
    {
        ids = raw $wire_ids.
        return peer_pv raw >= min_wire_version
            && is_str (raw $kind) && ids != NIL && (_typeof ids) == "IMMUTABLE_DICTIONARY"
            && is_str (raw $from_name) && is_str (raw $to_name)
            && ((raw $code) == NIL || is_str (raw $code)).
    }

    // Contact-removal notice (the e2e $contact_removal inner body). v12: both
    // names are required and select the one removed row — $from_name (the
    // remover's identity) and $to_name (the receiver's identity). There is no
    // nameless "remove every row" form. DELIBERATELY NO TARGET ID: the removed
    // peer is the authenticated envelope sender, so a contact can only ever
    // remove its own rows. $reason is metadata only, never a gate.
    metadef rmv_payload_t: (
        $reason    -> str+,
        $pv        -> int,
        $from_name -> str,
        $to_name   -> str
    ).
    rmv_max_version = 12.
    metadef rmv_narrowed_t: ($ok -> bool, $payload -> rmv_payload_t+, $err -> version_error_t+).
    fn try_narrow_rmv (raw: any) -> rmv_narrowed_t
    {
        v = peer_pv raw.
        if v < min_wire_version
        { return ($ok -> FALSE, $payload -> NIL, $err -> too_old_error "rmv" v rmv_max_version). }
        r = raw $reason.
        if (r != NIL && is_str r != TRUE) || is_str (raw $from_name) != TRUE || is_str (raw $to_name) != TRUE
        { return ($ok -> FALSE, $payload -> NIL, $err -> shape_error "rmv" v rmv_max_version). }
        return ($ok -> TRUE, $payload -> (raw safe rmv_payload_t), $err -> NIL).
    }

    // File body (the decrypted e2e file inner body). v12: stamped, both ends named.
    metadef fil_payload_t: (
        $filename  -> str,
        $data      -> bin,
        $mime      -> str+,
        $wire_id   -> str,
        $reply_to  -> a2a_protocol::reply_ref_t+,
        $pv        -> int,
        $from_name -> str,
        $to_name   -> str
    ).
    fil_max_version = 12.
    metadef fil_narrowed_t: ($ok -> bool, $payload -> fil_payload_t+, $err -> version_error_t+).
    fn try_narrow_fil (raw: any) -> fil_narrowed_t
    {
        v = peer_pv raw.
        if v < min_wire_version
        { return ($ok -> FALSE, $payload -> NIL, $err -> too_old_error "fil" v fil_max_version). }
        reply = raw $reply_to.
        m = raw $mime.
        if is_str (raw $filename) != TRUE || (raw $data) == NIL || (_typeof (raw $data)) != "BINARY"
            || (m != NIL && is_str m != TRUE) || is_str (raw $wire_id) != TRUE
            || is_str (raw $from_name) != TRUE || is_str (raw $to_name) != TRUE
            || (reply != NIL && (is_str (reply $wire_id) != TRUE
                || ((reply $sentence) != NIL && is_int (reply $sentence) != TRUE)))
        { return ($ok -> FALSE, $payload -> NIL, $err -> shape_error "fil" v fil_max_version). }
        return ($ok -> TRUE, $payload -> (raw safe fil_payload_t), $err -> NIL).
    }
}
