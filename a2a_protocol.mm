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
    // THE invite shape (the fat invite_t / invite_role_t were removed in core 3.0
    // together with the old offline-redeem path). Carries ONLY an ephemeral
    // encryption pubkey, the inviter's routing/identity cid, a display name, and
    // the crypto scheme id — NO identity keys, NO self-sigs, NO cert, NO root
    // profile. The inviter's (and responder's) address documents + delegation
    // chains move to a two-message ENCRYPTED hop after redemption:
    //
    //   (OOB)  inviter ─► responder : invite_eph_t (this shape)
    //   leg 1  responder ─► inviter : submit_invite_response (BARE send; a box to
    //          eph_pub_inviter) — cleartext envelope:
    //            { $invite_id -> global_id, $epk -> publickey_encrypt /*responder eph pub*/,
    //              $v -> int /*scheme*/, $data -> crypto_message }
    //   leg 3  inviter ─► responder : complete_invite (ALSO a BARE send; a box to the
    //          RESPONDER's eph pub from leg 1 — it cannot ride encrypted_channel because
    //          the responder has not registered the inviter yet, and the stdlib exposes
    //          no raw long-term privkey to box against instead). Same envelope shape:
    //            { $invite_id -> global_id, $epk -> publickey_encrypt /*inviter eph pub*/,
    //              $v -> int /*scheme*/, $data -> crypto_message }
    //   Both boxes' `data` decrypt to the SAME identity bundle:
    //            { $ad -> t_address_document, $cert -> bin+, $root_profile -> bin+,
    //              $cp_binding -> bin+, $invite_id -> global_id }
    //   After leg 3, both sides hold the other's verified AD and encrypted_channel
    //   resumes for all subsequent send_message traffic.
    //   $d invite_id (correlates leg-1 to the stored eph privkey; single-use)
    //   $c inviter container_id (routing target + identity pin)
    //   $n inviter display name (metadata only)   $k eph_pub_inviter   $v scheme id
    //   $iv invite-format version (NULLABLE). The version of the invite/handshake
    //     contract the inviter speaks. A redeemer that reads it as NIL treats the
    //     inviter as a pre-versioning node (one that predates this field) and
    //     down-levels its own address document to v1 (omits $e2e_bundle, sets
    //     $version->1) so that older peer accepts it; a present value means the
    //     inviter understands this contract. The field is wire-safe in BOTH
    //     directions: an older decoder ignores the extra member and a newer decoder
    //     reads a missing one as NIL, because mufl metadefs are name-keyed and this
    //     field is nullable. Bump it ONLY for a change that breaks cross-version
    //     invite/handshake compatibility — one that forces the sender to know the
    //     peer's version to interoperate. The confirmed cases are:
    //       - invite_eph_t changing shape such that an older decoder cannot consume it;
    //       - the address-document format moving to an incompatible version (the
    //         v1->v2 $e2e_bundle bump) so a v1 peer would reject a v2 AD.
    //   $m invite MODE (NULLABLE, core 0.13). One of invite_mode_* below. NIL means
    //     the inviter predates explicit modes ⇒ the redeemer treats it as ONE-TIME,
    //     which is what every pre-0.13 invite actually was. Class-A addition: an
    //     older decoder ignores the extra member and a newer decoder reads a missing
    //     one as NIL (name-keyed metadefs + nullable), exactly as $iv documents — so
    //     this does NOT bump $iv, because neither direction needs to know the peer's
    //     version to interoperate.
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
        $n -> str,
        $k -> publickey_encrypt,
        $v -> int,
        $iv -> int+,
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
