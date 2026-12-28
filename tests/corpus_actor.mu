// Corpus actor for the golden-wire registry gate (tests/corpus.mjs).
//
// SPLIT from test_actor.mu deliberately: the compiler bounds meta-stage
// type-level reduction PER COMPILED UNIT (adapt src/eval/meta_reduction_fuel.h,
// 1M steps — a consensus-deterministic compile-time DoS guard). AD-v2 embeds
// t_e2e_bundle inside t_container_identity, which deepens every type reduction
// that touches t_address_document; test_actor plus the corpus fixtures no
// longer fits a single unit's budget (and Phase-A adds mgb/mgc fixtures here).
// Two units = two budgets; the corpus unit stays small and cheap by loading
// only what try_narrow_* dispatch needs (no a2a_messaging/a2a_protocol).
application actor loads libraries
    address_document,
    address_document_types,
    key_utils,
    key_storage,
    a2a_versions,
    current_transaction_info,
    protocol_container,
    version
    uses transactions
{
    hidden
    {
        fn _return_data (payload: any) = (transaction::action::return_data ($kind -> $data, $payload -> payload)).
    }

    // ---- wire corpus probes ----
    // PREBREAK fixtures copy the exact field sets of the main@484a18a producers
    // (cited per fixture); SYNTHETIC fixtures are labelled as such.
    // One fixture per REGISTERED version per registry, built as the EXACT wire
    // shape that version's sender emits (fixtures-as-code: the payloads carry
    // real global_ids + a real AD, which JSON fixtures cannot encode), replayed
    // through the registry try_narrow_* dispatch. The driver asserts the branch
    // taken for every registered version — a release is green only if all pass.
    trn qa_corpus_narrow _
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        // Upcast once: AD-v2 embeds t_e2e_bundle; fixtures only ever feed
        // try_narrow_* as `any`, so binding my_ad as any keeps every literal flat.
        my_ad = (address_document::get_my_address_document()) as any.
        iid = _new_id "qa corpus invite".
        agent_a = "244b8435061420f6b2887681bbe2d24b".
        agent_b = "050f993ea2322d4b6940f8560a253a11".
        catalog = "{\"commands\":[{\"name\":\"ping\",\"input_schema\":{}}]}".

        // registry "sir" — leg-1 boxed bundle. v13 is the only registered shape.
        sir_v13 = ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> "Twelve", $principal_name -> "tester@host", $type -> "printer", $bio -> "b", $pv -> 13, $caps -> [], $command_catalog -> catalog).
        sir_notype = ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> "Twelve", $principal_name -> "tester@host", $pv -> 13, $caps -> []).
        sir_etype = ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> "Twelve", $principal_name -> "tester@host", $type -> "", $bio -> "b", $pv -> 13, $caps -> []).
        sir_ename = ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> "", $principal_name -> "tester@host", $type -> "agent", $bio -> "b", $pv -> 13, $caps -> []).
        sir_unstamped = ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> "Twelve", $principal_name -> "tester@host", $type -> "agent", $bio -> "b", $caps -> []).
        // PREBREAK v11 — EXACT field set of the main@484a18a producer
        // (a2a_messaging.mm add_contact leg-1 payload, lines 1863-1873:
        // $ad,$cert,$root_profile,$cp_binding,$invite_id,$name,$pv=11,$caps,
        // $command_catalog; hierarchy slots NIL for a root agent as in main's
        // own corpus, tests/corpus_actor.mu line 54). No $type. Refused.
        sir_v11 = ($ad -> my_ad, $cert -> NIL, $root_profile -> NIL, $cp_binding -> NIL, $invite_id -> iid, $name -> "Dee", $pv -> 11, $caps -> ["core.notifications"], $command_catalog -> catalog).
        // SYNTHETIC: a principal-shaped body stamped 11 (not an old producer's
        // output) — proves the floor alone refuses, independent of shape.
        sir_syn11 = ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> "Dee", $principal_name -> "tester@host", $type -> "agent", $bio -> "b", $pv -> 11, $caps -> [], $command_catalog -> catalog).
        // main@484a18a corpus v5 fixture (tests/corpus_actor.mu line 49).
        sir_v5 = ($ad -> my_ad, $cert -> NIL, $root_profile -> NIL, $cp_binding -> NIL, $invite_id -> iid, $name -> "Carol", $pv -> 5, $caps -> []).
        sir_bad = ($nope -> 1).
        sir_fut = ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> "Fut", $principal_name -> "tester@host", $type -> "agent", $bio -> "b", $pv -> 14, $caps -> [], $future_field -> "F").
        sir_wid = ($ad -> my_ad, $invite_id -> 42, $agent_id -> agent_a, $agent_name -> "W", $principal_name -> "tester@host", $type -> "agent", $bio -> "b", $pv -> 13).
        sir_wnm = ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> 42, $principal_name -> "tester@host", $type -> "agent", $bio -> "b", $pv -> 13).
        sir_wpv = ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> "W", $principal_name -> "tester@host", $type -> "agent", $bio -> "b", $pv -> "thirteen").

        sir_badid = ($ad -> my_ad, $invite_id -> iid, $agent_id -> "planner", $agent_name -> "P", $principal_name -> "tester@host", $type -> "agent", $bio -> "", $pv -> 13, $caps -> []).
        sir_nopr = ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> "P", $type -> "agent", $bio -> "", $pv -> 13, $caps -> []).
        sir_nobio = ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> "P", $principal_name -> "tester@host", $type -> "agent", $pv -> 13, $caps -> []).
        big is str = "0123456789abcdef".
        sc [1,2,3,4,5,6,7,8,9] -- ( -> ) { big -> big + big. }
        sir_bigbio = ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> "P", $principal_name -> "tester@host", $type -> "agent", $bio -> big, $pv -> 13, $caps -> []).
        // EXACT wire-12 producer body (core 1.0 add_contact): one name, no agent id.
        sir_w12 = ($ad -> my_ad, $invite_id -> iid, $name -> "Old", $type -> "agent", $pv -> 12, $caps -> [], $command_catalog -> catalog).
        rbid = a2a_versions::try_narrow_sir (sir_badid as any).
        rnpr = a2a_versions::try_narrow_sir (sir_nopr as any).
        rnbio = a2a_versions::try_narrow_sir (sir_nobio as any).
        rbbio = a2a_versions::try_narrow_sir (sir_bigbio as any).
        rw12 = a2a_versions::try_narrow_sir (sir_w12 as any).
        r12 = a2a_versions::try_narrow_sir (sir_v13 as any).
        rnt = a2a_versions::try_narrow_sir (sir_notype as any).
        ret = a2a_versions::try_narrow_sir (sir_etype as any).
        ren = a2a_versions::try_narrow_sir (sir_ename as any).
        runs = a2a_versions::try_narrow_sir (sir_unstamped as any).
        r11 = a2a_versions::try_narrow_sir (sir_v11 as any).
        rs11 = a2a_versions::try_narrow_sir (sir_syn11 as any).
        r5 = a2a_versions::try_narrow_sir (sir_v5 as any).
        rb = a2a_versions::try_narrow_sir (sir_bad as any).
        rf = a2a_versions::try_narrow_sir (sir_fut as any).
        rwid = a2a_versions::try_narrow_sir (sir_wid as any).
        rwnm = a2a_versions::try_narrow_sir (sir_wnm as any).
        rwpv = a2a_versions::try_narrow_sir (sir_wpv as any).

        // registry "cin" — leg-3 boxed bundle.
        c12 = a2a_versions::try_narrow_cin ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> "Inviter", $principal_name -> "tester@host", $type -> "application", $bio -> "b", $pv -> 13, $caps -> [], $command_catalog -> catalog).
        cnn = a2a_versions::try_narrow_cin ($ad -> my_ad, $invite_id -> iid, $type -> "application", $bio -> "b", $pv -> 13, $caps -> []).
        cen = a2a_versions::try_narrow_cin ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> "", $principal_name -> "tester@host", $type -> "application", $bio -> "b", $pv -> 13, $caps -> []).
        cet = a2a_versions::try_narrow_cin ($ad -> my_ad, $invite_id -> iid, $agent_id -> agent_a, $agent_name -> "Inviter", $principal_name -> "tester@host", $type -> "", $bio -> "b", $pv -> 13, $caps -> []).
        // PREBREAK v11 — EXACT field set of the main@484a18a leg-3 producer
        // (a2a_messaging.mm complete leg-3 payload, lines 3281-3290; no names).
        c11 = a2a_versions::try_narrow_cin ($ad -> my_ad, $cert -> NIL, $root_profile -> NIL, $cp_binding -> NIL, $invite_id -> iid, $pv -> 11, $caps -> [], $command_catalog -> catalog).
        c5 = a2a_versions::try_narrow_cin ($ad -> my_ad, $cert -> NIL, $root_profile -> NIL, $cp_binding -> NIL, $invite_id -> iid, $pv -> 5, $caps -> []).

        // application message body.
        m12 = a2a_versions::try_narrow_msg ($text -> "{}", $wire_id -> "w12", $reply_to -> NIL, $pv -> 13, $message_kind -> "command", $from_agent -> agent_a, $to_agent -> agent_b).
        // PREBREAK v11 — EXACT field set of the main@484a18a e2e message producer
        // (a2a_messaging.mm send_message einner, lines 2000-2001: no names).
        m11 = a2a_versions::try_narrow_msg ($text -> "hi", $wire_id -> "w11", $reply_to -> NIL, $pv -> 11, $message_kind -> "text").
        // SYNTHETIC: a named body stamped 11 — the floor alone refuses it.
        m_syn11 = a2a_versions::try_narrow_msg ($text -> "hi", $wire_id -> "w11", $reply_to -> NIL, $pv -> 11, $message_kind -> "text", $from_agent -> agent_a, $to_agent -> agent_b).
        // main@484a18a corpus v10 fixture (tests/corpus_actor.mu, m10).
        m10 = a2a_versions::try_narrow_msg ($text -> "{}", $wire_id -> "w10", $reply_to -> NIL, $pv -> 10, $message_kind -> "command").
        // EXACT wire-12 message body (core 1.0 send_message): both ends by name.
        m_w12 = a2a_versions::try_narrow_msg ($text -> "hi", $wire_id -> "w12", $reply_to -> NIL, $pv -> 12, $message_kind -> "text", $from_name -> "planner", $to_name -> "messenger").
        m_noname = a2a_versions::try_narrow_msg ($text -> "x", $wire_id -> "w", $reply_to -> NIL, $pv -> 13, $message_kind -> "text").
        m_nokind = a2a_versions::try_narrow_msg ($text -> "x", $wire_id -> "w", $reply_to -> NIL, $pv -> 13, $from_agent -> agent_a, $to_agent -> agent_b).
        m_unknown_kind = a2a_versions::try_narrow_msg ($text -> "x", $wire_id -> "w", $reply_to -> NIL, $pv -> 13, $message_kind -> "future_kind", $from_agent -> agent_a, $to_agent -> agent_b).
        m_bad_kind_type = a2a_versions::try_narrow_msg ($text -> "x", $wire_id -> "w", $reply_to -> NIL, $pv -> 13, $message_kind -> 42, $from_agent -> agent_a, $to_agent -> agent_b).
        m_missing_wire = a2a_versions::try_narrow_msg ($text -> "x", $reply_to -> NIL, $pv -> 13, $message_kind -> "text", $from_agent -> agent_a, $to_agent -> agent_b).
        m_bad_wire = a2a_versions::try_narrow_msg ($text -> "x", $wire_id -> 42, $reply_to -> NIL, $pv -> 13, $message_kind -> "text", $from_agent -> agent_a, $to_agent -> agent_b).
        m_bad_reply_wire = a2a_versions::try_narrow_msg ($text -> "x", $wire_id -> "w", $reply_to -> ($wire_id -> 42, $sentence -> NIL), $pv -> 13, $message_kind -> "command_result", $from_agent -> agent_a, $to_agent -> agent_b).
        m_bad_reply_sentence = a2a_versions::try_narrow_msg ($text -> "x", $wire_id -> "w", $reply_to -> ($wire_id -> "o", $sentence -> "two"), $pv -> 13, $message_kind -> "command_result", $from_agent -> agent_a, $to_agent -> agent_b).
        m_fut = a2a_versions::try_narrow_msg ($text -> "x", $wire_id -> "w", $reply_to -> NIL, $pv -> 14, $message_kind -> "text", $from_agent -> agent_a, $to_agent -> agent_b, $future_field -> 1).

        return transaction::success [ _return_data (
            $sir -> (
                $v13 -> ($ok -> (r12 $ok), $catalog -> (((r12 $payload)?) $command_catalog), $name -> (((r12 $payload)?) $agent_name), $agent -> (((r12 $payload)?) $agent_id), $principal -> (((r12 $payload)?) $principal_name), $bio -> (((r12 $payload)?) $bio), $type -> (((r12 $payload)?) $type)),
                $notype -> ($ok -> (rnt $ok), $code -> (((rnt $err)?) $code)),
                $etype -> ($ok -> (ret $ok), $code -> (((ret $err)?) $code)),
                $ename -> ($ok -> (ren $ok), $code -> (((ren $err)?) $code)),
                $badid -> ($ok -> (rbid $ok), $code -> (((rbid $err)?) $code)),
                $nopr -> ($ok -> (rnpr $ok), $code -> (((rnpr $err)?) $code)),
                $nobio -> ($ok -> (rnbio $ok), $code -> (((rnbio $err)?) $code)),
                $bigbio -> ($ok -> (rbbio $ok), $code -> (((rbbio $err)?) $code)),
                $w12 -> ($ok -> (rw12 $ok), $code -> (((rw12 $err)?) $code), $peer_v -> (((rw12 $err)?) $peer_version)),
                $unstamped -> ($ok -> (runs $ok), $code -> (((runs $err)?) $code), $peer_v -> (((runs $err)?) $peer_version)),
                $v11 -> ($ok -> (r11 $ok), $code -> (((r11 $err)?) $code), $msg -> (((r11 $err)?) $message), $peer_v -> (((r11 $err)?) $peer_version), $min -> (((r11 $err)?) $min_supported)),
                $syn11 -> ($ok -> (rs11 $ok), $code -> (((rs11 $err)?) $code)),
                $v5 -> ($ok -> (r5 $ok), $code -> (((r5 $err)?) $code)),
                $bad -> ($ok -> (rb $ok), $code -> (((rb $err)?) $code), $msg -> (((rb $err)?) $message)),
                $fut -> ($ok -> (rf $ok), $name -> (((rf $payload)?) $agent_name), $agent -> (((rf $payload)?) $agent_id), $principal -> (((rf $payload)?) $principal_name), $bio -> (((rf $payload)?) $bio), $stripped_future -> ((((rf $payload)?) as any) $future_field == NIL)),
                $wid -> ($ok -> (rwid $ok), $code -> (((rwid $err)?) $code)),
                $wnm -> ($ok -> (rwnm $ok), $code -> (((rwnm $err)?) $code)),
                $wpv -> ($ok -> (rwpv $ok), $code -> (((rwpv $err)?) $code))
            ),
            $cin -> (
                $v13 -> ($ok -> (c12 $ok), $catalog -> (((c12 $payload)?) $command_catalog), $name -> (((c12 $payload)?) $agent_name), $agent -> (((c12 $payload)?) $agent_id), $principal -> (((c12 $payload)?) $principal_name), $bio -> (((c12 $payload)?) $bio), $type -> (((c12 $payload)?) $type)),
                $nn -> ($ok -> (cnn $ok), $code -> (((cnn $err)?) $code)),
                $en -> ($ok -> (cen $ok), $code -> (((cen $err)?) $code)),
                $et -> ($ok -> (cet $ok), $code -> (((cet $err)?) $code)),
                $v11 -> ($ok -> (c11 $ok), $code -> (((c11 $err)?) $code)),
                $v5 -> ($ok -> (c5 $ok), $code -> (((c5 $err)?) $code))
            ),
            $msg -> (
                $v13 -> ($ok -> (m12 $ok), $kind -> (((m12 $payload)?) $message_kind), $from -> (((m12 $payload)?) $from_agent), $to -> (((m12 $payload)?) $to_agent)),
                $v11 -> ($ok -> (m11 $ok), $code -> (((m11 $err)?) $code), $peer_v -> (((m11 $err)?) $peer_version)),
                $syn11 -> ($ok -> (m_syn11 $ok), $code -> (((m_syn11 $err)?) $code)),
                $v10 -> ($ok -> (m10 $ok), $code -> (((m10 $err)?) $code)),
                $w12 -> ($ok -> (m_w12 $ok), $code -> (((m_w12 $err)?) $code)),
                $noname -> ($ok -> (m_noname $ok), $code -> (((m_noname $err)?) $code)),
                $nokind -> ($ok -> (m_nokind $ok), $code -> (((m_nokind $err)?) $code)),
                $unknown_kind -> ($ok -> (m_unknown_kind $ok), $code -> (((m_unknown_kind $err)?) $code)),
                $bad_kind_type -> ($ok -> (m_bad_kind_type $ok), $code -> (((m_bad_kind_type $err)?) $code)),
                $missing_wire -> ($ok -> (m_missing_wire $ok), $code -> (((m_missing_wire $err)?) $code)),
                $bad_wire -> ($ok -> (m_bad_wire $ok), $code -> (((m_bad_wire $err)?) $code)),
                $bad_reply_wire -> ($ok -> (m_bad_reply_wire $ok), $code -> (((m_bad_reply_wire $err)?) $code)),
                $bad_reply_sentence -> ($ok -> (m_bad_reply_sentence $ok), $code -> (((m_bad_reply_sentence $err)?) $code)),
                $fut -> ($ok -> (m_fut $ok), $stripped_future -> ((((m_fut $payload)?) as any) $future_field == NIL))
            ),
            $versions -> ($wire -> a2a_versions::wire_version, $min -> a2a_versions::min_wire_version)
        ) ].
    }
}
