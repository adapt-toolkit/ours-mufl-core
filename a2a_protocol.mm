// Shared ours protocol library.
//
// The wire-facing shapes and verification logic common to every ours
// packet (the agent/MCP packet, the web messenger, and future clients).
// Everything here is network protocol surface: peers exchange these shapes
// byte-for-byte, so any change is a protocol revision — keep the shapes
// backward-compatible and bump version.mm with every edit to this core.
library a2a_protocol loads library
    key_utils,
    key_storage,
    address_document_types,
    a2a_capabilities
{
    metadef contact_t: ($name -> str, $container_id -> global_id).

    // Wire-v10 typed application messages. These remain ordinary message
    // payloads; the kind only tells the host how to interpret the opaque body.
    metadef message_kind_t: <$text, $command, $command_result>.
    message_kind_text is message_kind_t = $text.
    message_kind_command is message_kind_t = $command.
    message_kind_command_result is message_kind_t = $command_result.

    // JSON produced and validated by the TypeScript SDK. MUFL deliberately
    // treats the catalog as an opaque string and never parses JSON Schema.
    metadef command_catalog_json_t: str.

    // ---- core 3.0 ephemeral-key slim invite -----------------------------
    // THE invite shape. Carries ONLY an ephemeral encryption pubkey, the inviter
    // principal's routing cid, the inviting identity's name and actor type, the
    // crypto scheme id and the advisory mode — NO identity keys, NO self-sigs.
    // Address documents move to a two-message ENCRYPTED hop after redemption:
    //
    //   (OOB)  inviter ─► responder : invite_eph_t (this shape)
    //   leg 1  responder ─► inviter : submit_invite_response (BARE send; a box to
    //          eph_pub_inviter) — cleartext envelope:
    //            { $invite_id -> global_id, $attempt -> global_id /*redemption attempt*/,
    //              $epk -> publickey_encrypt /*responder eph pub*/,
    //              $v -> int /*scheme*/, $data -> crypto_message }
    //          $attempt is minted fresh per add_contact; the responder keys its
    //          pending_redemptions / pending_redemption_keys by it (each record holds
    //          its $invite_id), so concurrent redemptions of one invite never collide.
    //          Leg 2 refuses a missing $attempt before consuming the invite.
    //   leg 3  inviter ─► responder : complete_invite (ALSO a BARE send; a box to the
    //          RESPONDER's eph pub from leg 1 — it cannot ride encrypted_channel because
    //          the responder has not registered the inviter yet). Same envelope shape;
    //          $attempt echoes leg 1's value, and the responder requires it to name a
    //          pending redemption whose $invite_id equals the envelope's $invite_id.
    //   Both boxes' `data` decrypt to the identity bundle of the acting identity:
    //            { $ad -> t_address_document /*the principal's AD*/,
    //              $name -> str /*identity name*/, $type -> str /*actor type*/,
    //              $invite_id -> global_id, $pv, $caps, $command_catalog }
    //   The redeemer checks that leg 3's $name/$type equal this blob's $l/$t.
    //   After leg 3, both sides hold the other's verified AD and encrypted_channel
    //   resumes for all subsequent send_message traffic.
    //   $d invite_id (inviter side: correlates leg 1 to the stored eph privkey; single-use)
    //   $c inviter principal container_id (routing target + identity pin)
    //   $l inviting identity name   $t inviting identity actor type (free-form,
    //      descriptive only — nothing authorizes off it)
    //   $k eph_pub_inviter   $v scheme id
    //   $m invite MODE (NULLABLE). One of invite_mode_* below; NIL reads as ONE-TIME.
    //     ADVISORY ON THE WIRE, BY DESIGN: the mode that actually governs whether a
    //     redemption consumes the invite is the one in the INVITER's own
    //     pending_invites record (a2a_messaging::pending_invite_t $mode). This field
    //     exists so the REDEEMER can see how it was let in — the symmetric half of
    //     the provenance the inviter records in contact_origin — and so a client can
    //     warn "this is a public invite" before redeeming. Nothing authorizes off it.
    // Closed ADAPT enum, not an integer flag. The wire representation is the
    // stable symbolic value itself ("one_time" / "public"), which keeps every
    // mode-bearing surface self-describing and lets the type boundary reject an
    // unknown value before it can influence invite consumption.
    metadef invite_mode_t: <$one_time, $public>.

    metadef invite_eph_t: (
        $d -> global_id,
        $c -> global_id,
        $l -> str,
        $t -> str,
        $k -> publickey_encrypt,
        $v -> int,
        $m -> invite_mode_t+
    ).

    // ---- invite modes (core 0.13) ---------------------------------------
    // ONE-TIME (the historical and DEFAULT behaviour): the first valid redemption
    // consumes the invite; a second redeemer gets "Unknown or already-redeemed
    // invite." Suitable for handing to one named peer out of band.
    invite_mode_one_time is invite_mode_t = $one_time.
    // PUBLIC / reusable: the invite survives redemption and may be redeemed by
    // many distinct peers — the mode you post openly. Each redemption still runs
    // the full leg-1/2/3 handshake and yields its OWN authenticated session; see
    // a2a_messaging::handle_submit_invite_response for why no secret or session
    // state is shared between redeemers. A public invite has no expiry, so
    // revocation (a2a_messaging::revoke_invite) is the ONLY way to close it —
    // that is why revocation ships together with this mode, not after it.
    invite_mode_public is invite_mode_t = $public.
    // Normalize the sole compatibility case: a pre-0.13 wire/state record has no
    // mode. The enum itself is closed, so an unknown present value is rejected by
    // the typed wire/state boundary rather than silently becoming permissive.
    fn normalize_invite_mode (m: invite_mode_t+) -> invite_mode_t
    {
        return (m == NIL ?? invite_mode_one_time ; m?).
    }

    // ---- contact provenance (core 0.13) ---------------------------------
    // How a contact entered the book. Recorded at first registration and never
    // rewritten, so it stays a fact about the ORIGINAL admission decision.
    // Consumed by nothing in this core today: it is the substrate a future trust
    // level needs, captured now because it cannot be reconstructed later.
    origin_invite_one_time = "invite_one_time".  // redeemed a one-time invite I minted
    origin_invite_public   = "invite_public".    // walked in through a PUBLICLY POSTED reusable invite
    origin_invite_redeemed = "invite_redeemed".  // I redeemed THEIR invite (responder side)
    // $invite_id is str+, NOT global_id+, deliberately. It is a LOCAL provenance
    // label that nothing ever routes or authenticates on, and `safe global_id`
    // hex-validates — so a corrupt byte in a state blob would abort the import of an
    // entry that is only ever displayed. str+ keeps a malformed value DROPPABLE by a
    // shape guard instead of fatal. Wire-compatible with existing exports: a
    // previously written global_id rides STRING at runtime and imports unchanged.
    metadef contact_origin_t: ($via -> str, $invite_id -> str+, $at -> time).

    // A reply pointer carried on a message: the stable wire id of the message
    // being replied to, plus an optional 1-based sentence index into that
    // message's text. wire_id is the stringified _new_id the sender stamped on
    // the original (msg_id is receiver-local, so it cannot be referenced across
    // sides). The recipient resolves this against its own copy of the referenced
    // message IF it still holds it — agents GC fast, so this is best-effort
    // context for the recipient, not durable thread state.
    metadef reply_ref_t: ($wire_id -> str, $sentence -> int+).

    // (core 3.0: rebuild_peer_address_document was removed — the inviter's address
    // document now travels whole, inside the boxed leg-1/leg-3 identity bundle, and
    // is replayed directly through address_document::process_address_document; there
    // is no longer a key-list-only invite to reconstruct an AD from.)
}
