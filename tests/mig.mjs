#!/usr/bin/env node
// Current-protocol e2e recovery gate (C5b: the migration FSM cells are removed;
// see impl/evidence/C5b-removed-mig-cells.txt). Retained:
//  - the format boundary refuses a pre-principal blob;
//  - the adapt staged-rotation API used by re-key (rotate-once) and the decode
//    seam's first-contact install and live-session self-heal;
//  - cross-library atomicity and self-heal fault injection;
//  - the authenticated decode guard matrix (forgery aborts, replay rejects);
//  - generic capability advertise/ack reconciliation;
//  - DR session survival across packet reload, and remove_contact's key wipe.
// Runs mig_actor.mu (loads a2a_messaging + e2e, NOT a2a_notifications, so it stays
// under the per-unit meta-reduction fuel budget). Run via tests/run_mig.sh.
import { resolve } from 'node:path';
import * as fs from 'node:fs';
import { adapt_wrapper } from '@adapt-toolkit/sdk/executables';
import { PacketWrapperConfigurator } from '@adapt-toolkit/sdk/wrappers';
import { object_to_adapt_value } from '@adapt-toolkit/sdk/wrapper';

const BROKER_URL = process.env.BROKER_URL || 'ws://127.0.0.1:9790';
const UNIT_DIR = resolve('.');
const unitHash = fs.readdirSync(UNIT_DIR).find((f) => f.endsWith('.muflo')).slice(0, -'.muflo'.length);
const UNIT = new Uint8Array(fs.readFileSync(resolve(UNIT_DIR, `${unitHash}.muflo`)));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const log = (...a) => process.stderr.write(`[mig] ${a.join(' ')}\n`);
const scorecard = [];
const ok = (c, m) => { if (!c) { scorecard.push(`✗ ${m}`); console.log(`  ✗ FAIL: ${m}`); } else { console.log(`  ✓ ${m}`); } };
const T = (s) => /true/i.test(String(s));

let wrapper;
function mk(name) { return { name, pw: null, cid: '', pending: [], notifies: [] }; }
function wire(id) {
  id.pw.on_return_data = (d) => {
    const kind = d.Reduce('kind').Visualize();
    if (kind === 'notify_agent') { try { const pl=d.Reduce('payload'); const ev=pl.Reduce('event').Visualize(); id.notifies.push({ event: ev, payload: pl.Visualize(), wire: pl.Reduce('wire_id').Visualize(), text: pl.Reduce('text').Visualize(), messageKind: pl.Reduce('message_kind').Visualize(), reply: pl.Reduce('reply_to').Visualize() }); if(/migration|protocol_error/.test(ev)) process.stderr.write(`[notify ${id.name}] ${ev} reason=${pl.Reduce('reason').Visualize()} cid=${pl.Reduce('cid').Visualize().slice(0,10)}\n`); } catch {} return; }
    if (kind === 'save_state') return;
    const p = id.pending.shift(); if (!p) return;
    clearTimeout(p.timer); p.resolve(d.Reduce('payload'));
  };
  id.pw.on_transaction_failure = (msg) => {
    const p = id.pending.shift();
    if (p) { clearTimeout(p.timer); p.reject(new Error(msg)); }
  };
}
async function mkNode(seed, name) {
  const id = mk(name);
  const cfg = new PacketWrapperConfigurator();
  cfg.process_arguments(['--unit_hash', unitHash, '--seed_phrase', seed, '--unit_dir_path', UNIT_DIR]);
  await new Promise((res, rej) => {
    const t = setTimeout(() => rej(new Error(`${name} create timeout`)), 30000);
    wrapper.packet_manager.create_packet(cfg, (pw) => {
      clearTimeout(t); id.pw = pw; id.cid = pw.packet.GetContainerID().Visualize(); wire(id); res();
    }, UNIT);
  });
  // Every node exposes one identity ('self', actor type 'agent') so the invite
  // transactions, which act as an exposed identity, have one to use.
  await mutate(id, '::a2a_messaging::expose_identity', { name: 'self', type: 'agent' });
  return id;
}
const mutate = (id, name, targ) => new Promise((res, rej) => {
  const timer = setTimeout(() => rej(new Error(`${id.name}.${name} timed out`)), 20000);
  id.pending.push({ resolve: res, reject: rej, timer });
  id.pw.add_client_message(object_to_adapt_value({ name, targ }));
});
const binv = (id, buf) => id.pw.packet.NewBinaryFromBuffer(Buffer.from(buf));
const ro = (id, name, targ) => id.pw.packet.ExecuteTransaction(object_to_adapt_value({ name, targ }));
const getBin = (p, k) => { try { return Buffer.from(p.Reduce(k).GetBinary()); } catch { return Buffer.alloc(0); } };
const hex = (buf) => Buffer.from(buf).toString('hex');

async function main() {
  wrapper = await adapt_wrapper.start(['--broker_address', BROKER_URL, '--test_mode',
    '--logger_config', '--level', 'WARNING', '--stdout', 'stderr', '--logger_config_end']);
  wrapper.start();
  await sleep(1500);
  const A = await mkNode('mig-gate-A', 'A');
  await sleep(800);

  // ---- A3: a v0 (unstamped, pre-principal) blob is refused at the format boundary ----
  console.log('=== mig: v0 blob import → refused (no pre-principal state migration) ===');
  {
    const err = await mutate(A, '::actor::qa_mig_import_pre_dr', {}).then(() => '', (e) => String(e.message || e));
    ok(/predates principal identities/.test(err), `v0 blob import is refused with the format-boundary error (${err.split('\n')[0].slice(0, 120)})`);
  }

  console.log('=== mig: rotate-once (two peers stage a fresh session, commit, converge) ===');
  const B = await mkNode('mig-gate-B', 'B'); await sleep(800);
  const aCid = A.cid, bCid = B.cid;
  const aBundle = getBin(ro(A, '::actor::qa_e2e_bundle', {}), 'bundle');
  const bBundle = getBin(ro(B, '::actor::qa_e2e_bundle', {}), 'bundle');
  const aIk = getBin(ro(A, '::actor::qa_e2e_ik', {}), 'ik');
  const bIk = getBin(ro(B, '::actor::qa_e2e_ik', {}), 'ik');

  // 1) first contact: A -> B establishes the LIVE session
  const pt1 = Buffer.from('rotate-once-live-1');
  const env1 = await mutate(A, '::actor::qa_e2e_first_send', { cid: bCid, pt: binv(A, pt1), peer: binv(A, bBundle) });
  const rec1 = await mutate(B, '::actor::qa_e2e_recv', { from: aCid, ik: binv(B, aIk),
    olm_type: +env1.Reduce('olm_type').Visualize(), ciphertext: binv(B, getBin(env1, 'ciphertext')) });
  ok(T(rec1.Reduce('ok').Visualize()) && getBin(rec1, 'plaintext').equals(pt1), 'live session established: B decrypts A\'s first message');
  const liveSidA = getBin(ro(A, '::actor::qa_e2e_active', { cid: bCid }), 'sid');
  const liveSidB = getBin(ro(B, '::actor::qa_e2e_active', { cid: aCid }), 'sid');
  ok(liveSidA.length > 0 && hex(liveSidA) === hex(liveSidB), 'live session_id converges A==B');

  // 2) A stages a FRESH rotation (live session untouched) and encrypts the commit body on it
  const stagedSid = getBin(await mutate(A, '::actor::qa_e2e_stage_out', { cid: bCid, peer: binv(A, bBundle) }), 'sid');
  ok(hex(stagedSid) !== hex(liveSidA), 'staged session_id differs from live (a FRESH key)');
  const liveSidA2 = getBin(ro(A, '::actor::qa_e2e_active', { cid: bCid }), 'sid');
  ok(hex(liveSidA2) === hex(liveSidA), 'staging does NOT disturb A\'s live session (unilateral-reset regression, send side)');
  const pt2 = Buffer.from('rotate-once-commit-body');
  const envC = await mutate(A, '::actor::qa_e2e_enc_staged', { cid: bCid, pt: binv(A, pt2) });

  // 3) B stages the inbound rotation from the pre-key; B's live session untouched
  const recC = await mutate(B, '::actor::qa_e2e_stage_in', { from: aCid, ik: binv(B, aIk), ciphertext: binv(B, getBin(envC, 'ciphertext')) });
  ok(T(recC.Reduce('ok').Visualize()) && getBin(recC, 'plaintext').equals(pt2), 'B stages inbound rotation + decrypts the commit body');
  const liveSidB2 = getBin(ro(B, '::actor::qa_e2e_active', { cid: aCid }), 'sid');
  ok(hex(liveSidB2) === hex(liveSidB), 'inbound staging does NOT disturb B\'s live session (unilateral-reset regression, recv side)');
  const stagedSidB = getBin(ro(B, '::actor::qa_e2e_staged', { cid: aCid }), 'sid');
  ok(hex(stagedSidB) === hex(stagedSid), 'B staged session_id == A staged session_id (converged fresh session)');

  // 4) commit both -> promote
  const cA = await mutate(A, '::actor::qa_e2e_commit', { cid: bCid });
  const cB = await mutate(B, '::actor::qa_e2e_commit', { cid: aCid });
  ok(T(cA.Reduce('committed').Visualize()) && T(cB.Reduce('committed').Visualize()), 'both sides commit the rotation');
  const newSidA = getBin(ro(A, '::actor::qa_e2e_active', { cid: bCid }), 'sid');
  const newSidB = getBin(ro(B, '::actor::qa_e2e_active', { cid: aCid }), 'sid');
  ok(hex(newSidA) === hex(stagedSid) && hex(newSidB) === hex(stagedSid), 'after commit: active session_id == the rotation on BOTH sides');
  const cA2 = await mutate(A, '::actor::qa_e2e_commit', { cid: bCid });
  ok(!T(cA2.Reduce('committed').Visualize()), 'commit is idempotent: a second commit is a no-op (staged slot already cleared)');
  ok(hex(newSidA) !== hex(liveSidA), 'the OLD live session is superseded (new session_id != old)');

  // 5) new session works BOTH ways: B->A first (confirm direction), then A->B
  const pt4 = Buffer.from('post-rotation-confirm-B-to-A');
  const env4 = await mutate(B, '::actor::qa_e2e_first_send', { cid: aCid, pt: binv(B, pt4), peer: binv(B, aBundle) });
  const rec4 = await mutate(A, '::actor::qa_e2e_recv', { from: bCid, ik: binv(A, bIk),
    olm_type: +env4.Reduce('olm_type').Visualize(), ciphertext: binv(A, getBin(env4, 'ciphertext')) });
  ok(T(rec4.Reduce('ok').Visualize()) && getBin(rec4, 'plaintext').equals(pt4), 'post-rotation: B->A works on the NEW session');
  const pt5 = Buffer.from('post-rotation-A-to-B');
  const env5 = await mutate(A, '::actor::qa_e2e_first_send', { cid: bCid, pt: binv(A, pt5), peer: binv(A, bBundle) });
  const rec5 = await mutate(B, '::actor::qa_e2e_recv', { from: aCid, ik: binv(B, aIk),
    olm_type: +env5.Reduce('olm_type').Visualize(), ciphertext: binv(B, getBin(env5, 'ciphertext')) });
  ok(T(rec5.Reduce('ok').Visualize()) && getBin(rec5, 'plaintext').equals(pt5), 'post-rotation: A->B works on the NEW session (bidirectional)');

  console.log('=== mig: decode-seam (REAL decrypt_and_commit: install vs stage vs self-heal) ===');
  const C = await mkNode('mig-gate-C', 'C');
  const D = await mkNode('mig-gate-D', 'D'); await sleep(800);
  const cCid = C.cid, dCid = D.cid;
  const dBundle = getBin(ro(D, '::actor::qa_e2e_bundle', {}), 'bundle');
  const cIk = getBin(ro(C, '::actor::qa_e2e_ik', {}), 'ik');
  await mutate(D, '::actor::qa_e2e_install_mig_hook', {});   // hook reads the togglable flag (default FALSE)

  // (i) FIRST-CONTACT through the seam: no live session -> installs directly (0.8.0 preserved)
  const dp1 = Buffer.from('seam-first-contact');
  const denv1 = await mutate(C, '::actor::qa_e2e_first_send', { cid: dCid, pt: binv(C, dp1), peer: binv(C, dBundle) });
  const drec1 = await mutate(D, '::actor::qa_e2e_recv', { from: cCid, ik: binv(D, cIk),
    olm_type: +denv1.Reduce('olm_type').Visualize(), ciphertext: binv(D, getBin(denv1, 'ciphertext')) });
  ok(T(drec1.Reduce('ok').Visualize()) && getBin(drec1, 'plaintext').equals(dp1), 'seam: first-contact PRE_KEY installs + decrypts (no live session)');
  const dLive1 = getBin(ro(D, '::actor::qa_e2e_active', { cid: cCid }), 'sid');
  ok(dLive1.length > 0, 'seam: first-contact installed the live session');

  // (iii) LIVE SESSION + fresh PRE_KEY -> SELF-HEAL (replace)
  await mutate(D, '::actor::qa_e2e_set_mig_pending', { pending: false });
  const stagedC2 = getBin(await mutate(C, '::actor::qa_e2e_stage_out', { cid: dCid, peer: binv(C, dBundle) }), 'sid');
  const cenvH = await mutate(C, '::actor::qa_e2e_enc_staged', { cid: dCid, pt: binv(C, Buffer.from('seam-self-heal')) });
  const drecH = await mutate(D, '::actor::qa_e2e_recv', { from: cCid, ik: binv(D, cIk),
    olm_type: +cenvH.Reduce('olm_type').Visualize(), ciphertext: binv(D, getBin(cenvH, 'ciphertext')) });
  ok(T(drecH.Reduce('ok').Visualize()), 'seam: self-heal PRE_KEY on a live session decrypts');
  const dLive3 = getBin(ro(D, '::actor::qa_e2e_active', { cid: cCid }), 'sid');
  ok(hex(dLive3) === hex(stagedC2) && hex(dLive3) !== hex(dLive1), 'seam: SELF-HEAL — a fresh pre-key on a live session REPLACES it');

  console.log('=== mig: cross-lib atomicity gate (abort after adapt-write + core-write + action) ===');
  const E = await mkNode('mig-gate-E', 'E'); await sleep(600);
  let aborted = false;
  await mutate(E, '::actor::qa_atomicity_abort', { cid: dCid, peer: binv(E, dBundle) }).catch(() => { aborted = true; });
  ok(aborted, 'atomicity: the probe tx aborted as designed (adapt-write + core-write + queued action, then abort)');
  const ck = ro(E, '::actor::qa_atomicity_check', { cid: dCid });
  ok(!T(ck.Reduce('core_present').Visualize()), 'atomicity: CORE-library write (a2a_messaging contact_pv) rolled back on abort');
  ok(!T(ck.Reduce('adapt_present').Visualize()), 'atomicity: ADAPT-library write (e2e staged session) rolled back on abort');

  console.log('=== mig: fault-injection — self-heal replace whose inner dispatch ABORTS → live unchanged ===');
  const F = await mkNode('mig-gate-F', 'F');
  const G = await mkNode('mig-gate-G', 'G'); await sleep(800);
  const fCid = F.cid, gCid = G.cid;
  const gBundle = getBin(ro(G, '::actor::qa_e2e_bundle', {}), 'bundle');
  const fIk = getBin(ro(F, '::actor::qa_e2e_ik', {}), 'ik');
  await mutate(G, '::actor::qa_e2e_install_mig_hook', {});   // default FALSE → self-heal path
  const fenv1 = await mutate(F, '::actor::qa_e2e_first_send', { cid: gCid, pt: binv(F, Buffer.from('fi-live')), peer: binv(F, gBundle) });
  await mutate(G, '::actor::qa_e2e_recv', { from: fCid, ik: binv(G, fIk),
    olm_type: +fenv1.Reduce('olm_type').Visualize(), ciphertext: binv(G, getBin(fenv1, 'ciphertext')) });
  const gLive = getBin(ro(G, '::actor::qa_e2e_active', { cid: fCid }), 'sid');
  ok(gLive.length > 0, 'fault-injection: G established a live session with F');
  await mutate(F, '::actor::qa_e2e_stage_out', { cid: gCid, peer: binv(F, gBundle) });
  const fenvH = await mutate(F, '::actor::qa_e2e_enc_staged', { cid: gCid, pt: binv(F, Buffer.from('fi-selfheal')) });
  let fiAborted = false;
  await mutate(G, '::actor::qa_e2e_recv_abort', { from: fCid, ik: binv(G, fIk),
    olm_type: +fenvH.Reduce('olm_type').Visualize(), ciphertext: binv(G, getBin(fenvH, 'ciphertext')) }).catch(() => { fiAborted = true; });
  ok(fiAborted, 'fault-injection: the self-heal recv tx aborted (inner-dispatch failure modelled)');
  const gLive2 = getBin(ro(G, '::actor::qa_e2e_active', { cid: fCid }), 'sid');
  ok(hex(gLive2) === hex(gLive), 'fault-injection: live session UNCHANGED after the aborted self-heal (atomicity protects the immediate-replace)');

  // decode_migration_envelope guard matrix — the point-1 divergence guard (recv_authenticated's
  // S1/S2 is REAL) + decode_migration_envelope binding gates + the forgery-abort vs replay-reject
  // split. P (sender) stages a rotation to M (receiver) and encrypts a known plaintext; M then
  // decodes it (happy) and rejects tampered variants.
  console.log('=== mig: decode_migration_envelope GUARD (divergence + binding + forgery/replay split) ===');
  const P = await mkNode('mig-guard-P', 'P');
  const M = await mkNode('mig-guard-M', 'M'); await sleep(800);
  const pAd = getBin(ro(P, '::actor::qa_produce_ad', {}), 'ad');
  const mBundle = getBin(ro(M, '::actor::qa_e2e_bundle', {}), 'bundle');
  await mutate(P, '::actor::qa_e2e_stage_out', { cid: M.cid, peer: binv(P, mBundle) });
  const marker = Buffer.from('guard-roundtrip-marker');
  const enc1 = await mutate(P, '::actor::qa_mig_enc_full', { cid: M.cid, pt: binv(P, marker) });
  const gEnv1 = getBin(enc1, 'env'), emsig1 = getBin(enc1, 'emsig');
  const enc2 = await mutate(P, '::actor::qa_mig_enc_full', { cid: M.cid, pt: binv(P, Buffer.from('guard-second')) });
  const emsig2 = getBin(enc2, 'emsig');   // a VALID emsig over a DIFFERENT envelope (foreign-emsig case)
  const dec = (t) => mutate(M, '::actor::qa_mig_decode', {
    from: t.from ?? P.cid, to: t.to ?? M.cid, ad: binv(M, t.ad ?? pAd),
    env: binv(M, t.env ?? gEnv1), emsig: binv(M, t.emsig ?? emsig1), pv_override: t.pv_override ?? -1 });
  const expectAbort = async (label, targ) => { try { await dec(targ); ok(false, label + ' (expected ABORT, got success)'); } catch { ok(true, label); } };
  // Forgery → ABORT (these never mutate M's session — atomicity), run before the happy establish.
  await expectAbort('guard: bad wire_pv (S2) → abort', { pv_override: 99 });
  await expectAbort('guard: foreign/tampered emsig (S1) → abort', { emsig: emsig2 });
  await expectAbort('guard: wrong $to recipient (S1) → abort', { to: P.cid });
  await expectAbort('guard: AD.cid ≠ box sender (relay re-box, binding) → abort', { from: M.cid });
  // Happy round-trip → establishes M's inbound session + returns the RIGHT plaintext.
  const hap = await dec({});
  ok(T(hap.Reduce('ok').Visualize()) && hex(getBin(hap, 'plaintext')) === hex(marker), 'guard: happy path decodes to the RIGHT plaintext (round-trip)');
  // Replay the SAME pre-key → session_matches → replayed() → !ok (reject, NOT abort): the split.
  const rep = await dec({});
  ok(!T(rep.Reduce('ok').Visualize()) && rep.Reduce('code').Visualize() === 'replayed_handshake', 'guard: replay (valid emsig, replayed ciphertext) → !ok reject NOT abort (forgery/replay split)');

  // ═══ 2b GENERIC CAPABILITY RE-ADVERTISEMENT — persisted per-contact ACK state ═══
  console.log('=== mig: 2b generic capability advertise/ack reconciliation ===');
  {
    let CA = await mkNode('mig-adv-A', 'CAA');
    const CB = await mkNode('mig-adv-B', 'CBB'); await sleep(1000);
    const cinv = await mutate(CA, '::a2a_messaging::generate_invite', { identity: 'self', name: 'CBB' });
    await mutate(CB, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(CB, Buffer.from(cinv.Reduce('invite').GetBinary())), name: 'CAA' });
    await sleep(6000);   // invite redeem round-trips (CA gains a contact)

    // Stable-era baseline: both packets are already connected and ACK the old cap
    // lists. Persist A, destroy the live packet, and restore the same identity.
    await mutate(CA, '::actor::qa_init_caps', { advertise: ['core.e2e'] });
    await mutate(CB, '::actor::qa_init_caps', { advertise: ['core.e2e', 'core.receipts.receive'] });
    await mutate(CA, '::a2a_messaging::reconcile_advertise', {});
    await mutate(CB, '::a2a_messaging::reconcile_advertise', {});
    await sleep(2500);
    const persistedA = Buffer.from(ro(CA, '::actor::export_state', {}).Serialize());
    wrapper.packet_manager.remove_packet(CA.cid);
    await sleep(300);
    CA = await mkNode('mig-adv-A', 'CAA');
    await mutate(CA, '::actor::import_state', CA.pw.packet.ParseValue(new Uint8Array(persistedA)));
    await mutate(CA, '::a2a_messaging::commit_e2e_restore', {});
    // "Upgraded code" defines A+notifications+receipts at one-time init.
    await mutate(CA, '::actor::qa_init_caps', { advertise: ['core.e2e', 'core.notifications', 'core.receipts.emit'] });

    // First reconcile sends a generic capability snapshot. The receiver replaces its
    // cached list, ACKs the fingerprint, and the sender persists that per-contact ACK.
    const r1 = await mutate(CA, '::a2a_messaging::reconcile_advertise', {});
    ok(T(r1.Reduce('changed').Visualize()), '2b: persisted global fingerprint notices the code-defined capability list');
    ok(+r1.Reduce('capability_advertised').Visualize() === 1, '2b: first reconcile sends one generic capability snapshot');
    await sleep(2500);
    const learned1 = ro(CB, '::actor::qa_cap_state', { cid: CA.cid });
    ok(learned1.Reduce('caps').Visualize().includes('core.receipts.emit'), '2b: existing peer learns newly-added receipts capability without app traffic');
    ok(learned1.Reduce('caps').Visualize().includes('core.notifications'), '2b: existing peer learns newly-added notifications capability without app traffic');
    ok(T(ro(CA, '::actor::qa_receipt_gate', { cid: CB.cid }).Reduce('enabled').Visualize()), '2b: restored upgraded sender has its receipt gate enabled from reconciled peer capabilities');
    const acked1 = ro(CA, '::actor::qa_cap_state', { cid: CB.cid });
    ok(acked1.Reduce('confirmed').Visualize() === acked1.Reduce('current').Visualize(), '2b: ACK persists the peer-confirmed current fingerprint');
    ok(T(acked1.Reduce('confirmed_persisted').Visualize()), '2b: per-contact ACK fingerprint is present in export_core_state');

    // ACK-confirmed peers are not spammed on the next boot/cadence reconciliation.
    const r2 = await mutate(CA, '::a2a_messaging::reconcile_advertise', {});
    ok(!T(r2.Reduce('changed').Visualize()), '2b: second reconcile is idempotent (unchanged pv+caps → not changed)');
    ok(+r2.Reduce('capability_advertised').Visualize() === 0, '2b: ACK-confirmed contact is not re-spammed');

    // Model a lost ACK/offline attempt by removing only the confirmed ledger entry:
    // global previous-list state is still unchanged, but the per-contact retry must fire.
    await mutate(CA, '::actor::qa_clear_cap_ack', { cid: CB.cid });
    const retry = await mutate(CA, '::a2a_messaging::reconcile_advertise', {});
    ok(!T(retry.Reduce('changed').Visualize()) && +retry.Reduce('capability_advertised').Visualize() === 1, '2b: missing per-contact ACK retries even when global fingerprint is unchanged');
    await sleep(2500);
    const retryDone = await mutate(CA, '::a2a_messaging::reconcile_advertise', {});
    ok(+retryDone.Reduce('capability_advertised').Visualize() === 0, '2b: retry converges after ACK and does not re-spam');

    // Removal is an exact replacement, not the old non-empty-only merge behavior.
    // The monotonic E2E pin must survive even if a later snapshot removes core.e2e.
    await mutate(CA, '::actor::qa_init_caps', { advertise: ['core.notifications'] });
    const r3 = await mutate(CA, '::a2a_messaging::reconcile_advertise', {});
    ok(T(r3.Reduce('changed').Visualize()) && +r3.Reduce('capability_advertised').Visualize() === 1, '2b: changed capability set re-advertises exactly once');
    await sleep(2500);
    const learned2 = ro(CB, '::actor::qa_cap_state', { cid: CA.cid });
    const caps2 = learned2.Reduce('caps').Visualize();
    ok(caps2.includes('core.notifications') && !caps2.includes('core.receipts.emit') && !caps2.includes('core.e2e'), '2b: receiver exact-replaces additions and removals');
  }

  // ═══ RELOAD PORT (design §3 acceptance) — page-reload DR message-loss, now GREEN ═══
  // Ports ours-control-plane test/dr-reload-session-loss (commit 86c0c93) onto the core:
  // two born-DR peers hold a LIVE e2e session; A is RELOADED — export the whole $core →
  // remove the packet → recreate from the SAME seed → import_state → commit_e2e_restore —
  // then B, still on the pre-reload session, sends in the GAP (before A sends anything).
  // Pre-b608 the session was NOT in the export, so the recreated packet started a fresh
  // ratchet and B's in-gap message was LOST (RED). Persist-primary restores the SAME
  // session, so it decrypts (GREEN). Non-vacuous: we assert the freshly-recreated packet
  // has NO session, and that commit restores the SAME session id (not a fresh ratchet).
  console.log('\n=== mig: RELOAD port — DR session survives packet recreate, in-gap message decrypts ===');
  {
    const RA = await mkNode('mig-reload-A', 'RLA');
    const RB = await mkNode('mig-reload-B', 'RLB'); await sleep(1000);
    const rinv = await mutate(RA, '::a2a_messaging::generate_invite', { identity: 'self', name: 'RLB' });
    await mutate(RB, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(RB, Buffer.from(rinv.Reduce('invite').GetBinary())), name: 'RLA' });
    await sleep(6000);   // invite redeem round-trips (contacts + peer_ads incl. e2e bundle)
    await mutate(RA, '::actor::qa_learn_peer', { cid: RB.cid, pv: 9, caps: ['core.e2e'] });
    await mutate(RB, '::actor::qa_learn_peer', { cid: RA.cid, pv: 9, caps: ['core.e2e'] });
    ok(ro(RA, '::actor::qa_e2e_route', { cid: RB.cid }).Reduce('route').Visualize() === 'e2e', 'reload: the pair is on the e2e route (double ratchet)');

    // Establish + advance the live session BOTH ways.
    await mutate(RB, '::actor::qa_recv_reset', {});
    await mutate(RA, '::a2a_messaging::send_message', { identity: 'self', contact: 'RLB', text: 'reload-a1' });
    await sleep(3000);
    ok(ro(RB, '::actor::qa_recv_last', {}).Reduce('text').Visualize() === 'reload-a1', 'reload: pre-reload A→B delivered (live e2e session established)');
    await mutate(RA, '::actor::qa_recv_reset', {});
    await mutate(RB, '::a2a_messaging::send_message', { identity: 'self', contact: 'RLA', text: 'reload-b1' });
    await sleep(3000);
    ok(ro(RA, '::actor::qa_recv_last', {}).Reduce('text').Visualize() === 'reload-b1', 'reload: pre-reload B→A delivered (ratchet advanced both ways)');

    const sidBefore = hex(getBin(ro(RA, '::actor::qa_e2e_active', { cid: RB.cid }), 'sid'));
    ok(sidBefore.length > 0, 'reload: A holds a live e2e session id before the reload');

    // Persist the WHOLE $core (includes $e2e_sessions), exactly as a host does.
    const savedCore = Buffer.from(ro(RA, '::actor::export_state', {}).Serialize());

    // PAGE RELOAD: the old packet (+ its in-memory session) is gone; recreate from the SAME seed.
    wrapper.packet_manager.remove_packet(RA.cid);
    await sleep(800);
    const RA2 = await mkNode('mig-reload-A', 'RLA'); await sleep(500);
    ok(RA2.cid === RA.cid, 'reload: recreated packet keeps the same identity (same container id, so the broker routes here)');

    // Non-vacuity: the freshly recreated packet has NO session — the reload really lost it.
    const sidFresh = hex(getBin(ro(RA2, '::actor::qa_e2e_active', { cid: RB.cid }), 'sid'));
    ok(sidFresh.length === 0, 'reload: the freshly recreated packet has NO e2e session (confirms the reload discards it)');

    // Restore: import_state stages the persisted sessions, commit_e2e_restore installs them.
    await mutate(RA2, '::actor::import_state', RA2.pw.packet.ParseValue(new Uint8Array(savedCore)));
    const cr = await mutate(RA2, '::a2a_messaging::commit_e2e_restore', {});
    ok(cr.Reduce('status').Visualize() === 'ok', 'reload: commit_e2e_restore installed the persisted sessions');
    const sidAfter = hex(getBin(ro(RA2, '::actor::qa_e2e_active', { cid: RB.cid }), 'sid'));
    ok(sidAfter === sidBefore, 'reload: the SAME e2e session id is restored (not a fresh ratchet)');

    // THE GAP: B — still on the pre-reload session — sends BEFORE A2 sends anything.
    await mutate(RA2, '::actor::qa_recv_reset', {});
    await mutate(RB, '::a2a_messaging::send_message', { identity: 'self', contact: 'RLA', text: 'reload-in-gap' });
    await sleep(4000);
    ok(ro(RA2, '::actor::qa_recv_last', {}).Reduce('text').Visualize() === 'reload-in-gap',
       'reload: the reloaded packet DECRYPTS B\'s in-gap message on the restored session (page-reload message-loss FIXED)');
  }

  // ═══ REMOVE_CONTACT → e2e::forget_peer — contact deletion and session lifecycle are ATOMIC ═══
  // The former "known residual" (a removed contact's live Olm ratchet surviving in packet state
  // and every $e2e_sessions export) is closed: purge_contact_state calls e2e::forget_peer in the
  // same transaction. Asserts: live + staged deletion, unrelated-peer preservation, honest
  // $key_material_retained=FALSE, absence surviving an export/import round trip, and remove/re-add
  // starting a FRESH session.
  console.log('\n=== mig: remove_contact wipes the peer\'s e2e state (forget_peer, atomic) ===');
  {
    const XA = await mkNode('mig-rmv-A', 'RMA');
    const XB = await mkNode('mig-rmv-B', 'RMB');
    const XC = await mkNode('mig-rmv-C', 'RMC'); await sleep(1000);
    const invB = await mutate(XA, '::a2a_messaging::generate_invite', { identity: 'self', name: 'RMB' });
    await mutate(XB, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(XB, Buffer.from(invB.Reduce('invite').GetBinary())), name: 'RMA' });
    const invC = await mutate(XA, '::a2a_messaging::generate_invite', { identity: 'self', name: 'RMC' });
    await mutate(XC, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(XC, Buffer.from(invC.Reduce('invite').GetBinary())), name: 'RMA' });
    await sleep(6000);   // invite redeem round-trips (contacts + peer_ads incl. e2e bundle)
    await mutate(XA, '::actor::qa_learn_peer', { cid: XB.cid, pv: 9, caps: ['core.e2e'] });
    await mutate(XB, '::actor::qa_learn_peer', { cid: XA.cid, pv: 9, caps: ['core.e2e'] });
    await mutate(XA, '::actor::qa_learn_peer', { cid: XC.cid, pv: 9, caps: ['core.e2e'] });
    await mutate(XC, '::actor::qa_learn_peer', { cid: XA.cid, pv: 9, caps: ['core.e2e'] });

    // Live e2e sessions to BOTH peers (send establishes + advances the ratchet).
    await mutate(XB, '::actor::qa_recv_reset', {});
    await mutate(XA, '::a2a_messaging::send_message', { identity: 'self', contact: 'RMB', text: 'rmv-to-b' });
    await mutate(XA, '::a2a_messaging::send_message', { identity: 'self', contact: 'RMC', text: 'rmv-to-c' });
    await sleep(4000);
    ok(ro(XB, '::actor::qa_recv_last', {}).Reduce('text').Visualize() === 'rmv-to-b', 'rmv: pre-removal A→B delivered over e2e (live session established)');
    const sidB = hex(getBin(ro(XA, '::actor::qa_e2e_active', { cid: XB.cid }), 'sid'));
    const sidC = hex(getBin(ro(XA, '::actor::qa_e2e_active', { cid: XC.cid }), 'sid'));
    ok(sidB.length > 0, 'rmv: A holds a live e2e session for B before removal');
    ok(sidC.length > 0, 'rmv: A holds a live e2e session for C before removal');

    // Populate the STAGED slot for B too — forget_peer must clear BOTH.
    const bBundle = getBin(ro(XB, '::actor::qa_e2e_bundle', {}), 'bundle');
    await mutate(XA, '::actor::qa_e2e_stage_out', { cid: XB.cid, peer: binv(XA, bBundle) });
    ok(hex(getBin(ro(XA, '::actor::qa_e2e_staged', { cid: XB.cid }), 'sid')).length > 0, 'rmv: A holds a staged rotation for B before removal');

    // REMOVE B. The purge and e2e::forget_peer commit in the SAME transaction.
    const rm = await mutate(XA, '::a2a_messaging::remove_contact', { identity: 'self', contact: 'RMB' });
    ok(!T(rm.Reduce('key_material_retained').Visualize()), 'rmv: result reports $key_material_retained=FALSE (the removal IS a key wipe now)');
    ok(hex(getBin(ro(XA, '::actor::qa_e2e_active', { cid: XB.cid }), 'sid')).length === 0, 'rmv: B\'s LIVE session deleted (m_sessions[cid])');
    ok(hex(getBin(ro(XA, '::actor::qa_e2e_staged', { cid: XB.cid }), 'sid')).length === 0, 'rmv: B\'s STAGED rotation deleted (m_staged[cid])');
    ok(hex(getBin(ro(XA, '::actor::qa_e2e_active', { cid: XC.cid }), 'sid')) === sidC, 'rmv: unrelated peer C\'s session is UNTOUCHED');

    // Export/import round trip: the removed cid stays absent, the retained peer survives.
    const savedCore = Buffer.from(ro(XA, '::actor::export_state', {}).Serialize());
    wrapper.packet_manager.remove_packet(XA.cid);
    await sleep(800);
    const XA2 = await mkNode('mig-rmv-A', 'RMA'); await sleep(500);
    await mutate(XA2, '::actor::import_state', XA2.pw.packet.ParseValue(new Uint8Array(savedCore)));
    const rcr = await mutate(XA2, '::a2a_messaging::commit_e2e_restore', {});
    ok(rcr.Reduce('status').Visualize() === 'ok', 'rmv: commit_e2e_restore installs the persisted sessions');
    ok(hex(getBin(ro(XA2, '::actor::qa_e2e_active', { cid: XB.cid }), 'sid')).length === 0, 'rmv: removed peer is ABSENT after the export/import round trip');
    ok(hex(getBin(ro(XA2, '::actor::qa_e2e_active', { cid: XC.cid }), 'sid')) === sidC, 'rmv: retained peer\'s session SURVIVES the round trip (same id)');

    // Remove/re-add freshness: a NEW invite handshake starts a FRESH ratchet, not the old one.
    const invB2 = await mutate(XA2, '::a2a_messaging::generate_invite', { identity: 'self', name: 'RMB' });
    await mutate(XB, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(XB, Buffer.from(invB2.Reduce('invite').GetBinary())), name: 'RMA' });
    await sleep(6000);
    await mutate(XA2, '::actor::qa_learn_peer', { cid: XB.cid, pv: 9, caps: ['core.e2e'] });
    await mutate(XB, '::actor::qa_learn_peer', { cid: XA2.cid, pv: 9, caps: ['core.e2e'] });
    await mutate(XB, '::actor::qa_recv_reset', {});
    await mutate(XA2, '::a2a_messaging::send_message', { identity: 'self', contact: 'RMB', text: 'rmv-fresh' });
    await sleep(4000);
    ok(ro(XB, '::actor::qa_recv_last', {}).Reduce('text').Visualize() === 'rmv-fresh', 'rmv: post-re-add A→B delivered over e2e');
    const sidB2 = hex(getBin(ro(XA2, '::actor::qa_e2e_active', { cid: XB.cid }), 'sid'));
    ok(sidB2.length > 0 && sidB2 !== sidB, 'rmv: the re-added pair runs a FRESH session (new id, old ratchet not resurrected)');
  }

  console.log('\n================ MIG ================');
  if (scorecard.length === 0) console.log('MIG: ALL GREEN');
  else { console.log(`${scorecard.length} FAILURE(S):`); scorecard.forEach((s) => console.log('  ' + s)); }
  await sleep(300);
  process.exit(scorecard.length === 0 ? 0 : 1);
}
main().catch((e) => { log('DRIVER ERR:', e.stack ?? e.message); process.exit(1); });
