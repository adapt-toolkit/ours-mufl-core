#!/usr/bin/env node
// App-e2e RECEIVE-path recovery cells (C5b: the migration FSM / implicit-confirm cells are
// removed; see impl/evidence/C5b-removed-mig-cells.txt). Retained: bounded wire IDs and the
// authenticated message/file duplicate semantics on the real e2e receive handlers, including
// ratchet persistence after an authenticated rejection.
// Runs migapp_actor.mu (loads a2a_messaging + e2e, fresh meta-fuel budget). Via run_migapp.sh.
import { resolve } from 'node:path';
import * as fs from 'node:fs';
import { adapt_wrapper } from '@adapt-toolkit/sdk/executables';
import { PacketWrapperConfigurator } from '@adapt-toolkit/sdk/wrappers';
import { object_to_adapt_value } from '@adapt-toolkit/sdk/wrapper';
import { toCore } from './agents.mjs';

const BROKER_URL = process.env.BROKER_URL || 'ws://127.0.0.1:9790';
const UNIT_DIR = resolve('.');
const unitHash = fs.readdirSync(UNIT_DIR).find((f) => f.endsWith('.muflo')).slice(0, -'.muflo'.length);
const UNIT = new Uint8Array(fs.readFileSync(resolve(UNIT_DIR, `${unitHash}.muflo`)));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const log = (...a) => process.stderr.write(`[migapp] ${a.join(' ')}\n`);
const scorecard = [];
const ok = (c, m) => { if (!c) { scorecard.push(`✗ ${m}`); console.log(`  ✗ FAIL: ${m}`); } else { console.log(`  ✓ ${m}`); } };
const T = (s) => /true/i.test(String(s));

let wrapper;
function mk(name) { return { name, pw: null, cid: '', pending: [], notifies: [] }; }
function wire(id) {
  id.pw.on_return_data = (d) => {
    const kind = d.Reduce('kind').Visualize();
    if (kind === 'notify_agent') { try { const pl=d.Reduce('payload'); const ev=pl.Reduce('event').Visualize(); id.notifies.push({ event: ev, wire: pl.Reduce('wire_id').Visualize(), text: pl.Reduce('text').Visualize(), messageKind: pl.Reduce('message_kind').Visualize(), reply: pl.Reduce('reply_to').Visualize() }); if(/migration|protocol_error/.test(ev)) process.stderr.write(`[notify ${id.name}] ${ev} cid=${pl.Reduce('cid').Visualize().slice(0,10)}\n`); } catch {} return; }
    if (kind === 'save_state') return;
    const p = id.pending.shift(); if (!p) return;
    clearTimeout(p.timer); p.resolve(d.Reduce('payload'));
  };
  id.pw.on_transaction_failure = (msg) => { const p = id.pending.shift(); if (p) { clearTimeout(p.timer); p.reject(new Error(msg)); } };
}
async function mkNode(seed, name) {
  const id = mk(name);
  const cfg = new PacketWrapperConfigurator();
  cfg.process_arguments(['--unit_hash', unitHash, '--seed_phrase', seed, '--unit_dir_path', UNIT_DIR]);
  await new Promise((res, rej) => {
    const t = setTimeout(() => rej(new Error(`${name} create timeout`)), 30000);
    wrapper.packet_manager.create_packet(cfg, (pw) => { clearTimeout(t); id.pw = pw; id.cid = pw.packet.GetContainerID().Visualize(); wire(id); res(); }, UNIT);
  });
  // Every node exposes one identity ('self', actor type 'agent') so the invite
  // transactions, which act as an exposed identity, have one to use.
  await mutate(id, '::a2a_messaging::expose_identity', { name: 'self', type: 'agent' });
  return id;
}
const mutate = (id, name, targ) => new Promise((res, rej) => {
  const timer = setTimeout(() => rej(new Error(`${id.name}.${name} timed out`)), 20000);
  id.pending.push({ resolve: res, reject: rej, timer });
  id.pw.add_client_message(object_to_adapt_value({ name, targ: toCore(name, targ) }));
});
const binv = (id, buf) => id.pw.packet.NewBinaryFromBuffer(Buffer.from(buf));
const ro = (id, name, targ) => id.pw.packet.ExecuteTransaction(object_to_adapt_value({ name, targ: toCore(name, targ) }));
const getBin = (p, k) => { try { return Buffer.from(p.Reduce(k).GetBinary()); } catch { return Buffer.alloc(0); } };
const hex = (buf) => Buffer.from(buf).toString('hex');
const seq = (() => { let n = 0; return () => n++; })();

// Build a box-only (or with-live-session, when opts.live) COMMITTED-INITIATOR I over a real staged
// rotation shared with responder R. Returns { I, R, sid, ic1Ik } where R has PROMOTED the rotation
// (its m_sessions == the shared session) and I is committed+seen (production-like). No live handshake.
// Bring up two fresh nodes I,R and connect them (invite → add_contact → both learn each other's
// AD, so peer_ads is populated BOTH ways). Returns the nodes + their e2e bundles + I's ik.
async function connect(tag) {
  const n = seq();
  const I = await mkNode(`migapp-${tag}-I${n}`, `I_${tag}`);
  const R = await mkNode(`migapp-${tag}-R${n}`, `R_${tag}`); await sleep(1000);
  const inv = await mutate(I, '::a2a_messaging::generate_invite', { identity: 'self', name: R.name });
  await mutate(R, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(R, Buffer.from(inv.Reduce('invite').GetBinary())), name: I.name });
  await sleep(6000);
  const iBundle = getBin(ro(I, '::actor::qa_e2e_bundle', {}), 'bundle');
  const rBundle = getBin(ro(R, '::actor::qa_e2e_bundle', {}), 'bundle');
  const iIk = getBin(ro(I, '::actor::qa_e2e_ik', {}), 'ik');
  return { I, R, iBundle, rBundle, iIk };
}

async function main() {
  wrapper = await adapt_wrapper.start(['--broker_address', BROKER_URL, '--test_mode',
    '--logger_config', '--level', 'WARNING', '--stdout', 'stderr', '--logger_config_end']);
  wrapper.start();
  await sleep(1500);

  console.log('=== migapp: bounded wire IDs + authenticated message/file duplicate semantics ===');
  { const { I, R } = await connect('dedup-wire');
    const [RCV, SND] = I.cid < R.cid ? [I, R] : [R, I];
    const rcvIk = getBin(ro(RCV, '::actor::qa_e2e_ik', {}), 'ik');
    const sndBundle = getBin(ro(SND, '::actor::qa_e2e_bundle', {}), 'bundle');
    const first = await mutate(RCV, '::actor::qa_e2e_first_send',
      { cid: SND.cid, pt: binv(RCV, Buffer.from('dedup-live')), peer: binv(RCV, sndBundle) });
    await mutate(SND, '::actor::qa_e2e_recv', { from: RCV.cid, ik: binv(SND, rcvIk),
      olm_type: +first.Reduce('olm_type').Visualize(), ciphertext: binv(SND, getBin(first, 'ciphertext')) });
    await mutate(RCV, '::actor::qa_init_caps', { advertise: ['core.receipts.emit', 'core.receipts.receive'] });
    await mutate(SND, '::actor::qa_init_caps', { advertise: ['core.receipts.emit', 'core.receipts.receive'] });
    await mutate(RCV, '::actor::qa_learn_peer', { cid: SND.cid, pv: 12, caps: ['core.e2e', 'core.receipts.receive'] });
    await mutate(SND, '::actor::qa_learn_peer', { cid: RCV.cid, pv: 12, caps: ['core.e2e', 'core.receipts.emit'] });
    await mutate(RCV, '::actor::qa_recv_reset', {});

    const w128 = 'm'.repeat(128), w129 = 'm'.repeat(129);
    await mutate(RCV, '::actor::qa_seed_dedup', { cid: SND.cid, expired_wire: w128,
      fresh_wires: Array.from({ length: 51 }, (_, i) => `pre-${i + 1}`) });
    await mutate(SND, '::actor::qa_send_custom_message', { cid: RCV.cid, text: 'boundary-128', wire_id: w128 });
    await sleep(2200);
    let recv = ro(RCV, '::actor::qa_recv_last', {});
    const receipt1 = +ro(SND, '::actor::qa_receipt_count', {}).Reduce('count').Visualize();
    ok(+recv.Reduce('count').Visualize() === 1 && recv.Reduce('text').Visualize() === 'boundary-128' &&
       +ro(RCV, '::actor::qa_dedup_count', { cid: SND.cid }).Reduce('count').Visualize() === 50,
      'wire boundary: expired same-ID is unseen; 128-character message deposits and bounded append leaves 50');
    await mutate(RCV, '::actor::qa_seed_dedup', { cid: SND.cid, expired_wire: 'expired-sibling',
      fresh_wires: [...Array.from({ length: 50 }, (_, i) => `dup-pre-${i + 1}`), w128] });
    await mutate(SND, '::actor::qa_send_custom_message', { cid: RCV.cid, text: 'must-not-redeposit', wire_id: w128 });
    await sleep(2200);
    recv = ro(RCV, '::actor::qa_recv_last', {});
    const receipt2 = +ro(SND, '::actor::qa_receipt_count', {}).Reduce('count').Visualize();
    ok(+recv.Reduce('count').Visualize() === 1 && receipt2 === receipt1 + 1 &&
       +ro(RCV, '::actor::qa_dedup_count', { cid: SND.cid }).Reduce('count').Visualize() === 50,
      'message duplicate re-acks without deposit and normalizes expired/oversized siblings');
    await mutate(SND, '::actor::qa_send_custom_file', { cid: RCV.cid, filename: 'cross-kind-duplicate', wire_id: w128 });
    await sleep(2200);
    const crossReceipt = +ro(SND, '::actor::qa_receipt_count', {}).Reduce('count').Visualize();
    ok(+ro(RCV, '::actor::qa_recv_last', {}).Reduce('count').Visualize() === 1 && crossReceipt === receipt2 + 1,
      'message and file IDs share one namespace: cross-kind duplicate re-acks without file deposit');

    await mutate(SND, '::actor::qa_send_custom_message', { cid: RCV.cid, text: 'oversized-129', wire_id: w129 });
    await sleep(2200);
    ok(+ro(RCV, '::actor::qa_recv_last', {}).Reduce('count').Visualize() === 1 &&
       +ro(RCV, '::actor::qa_dedup_count', { cid: SND.cid }).Reduce('count').Visualize() === 50 &&
       +ro(SND, '::actor::qa_receipt_count', {}).Reduce('count').Visualize() === crossReceipt,
      'wire boundary: 129-character message ID emits no receipt, deposit, or dedup mutation');
    await mutate(SND, '::actor::qa_send_custom_message', { cid: RCV.cid, text: 'after-invalid', wire_id: 'after-invalid-message' });
    await sleep(2200);
    ok(ro(RCV, '::actor::qa_recv_last', {}).Reduce('text').Visualize() === 'after-invalid',
      'oversized-message rejection saves the ratchet: the next valid item decrypts');

    const fw128 = 'f'.repeat(128), fw129 = 'f'.repeat(129);
    await mutate(SND, '::actor::qa_send_custom_file', { cid: RCV.cid, filename: 'boundary-file', wire_id: fw128 });
    await sleep(2200);
    const fileCount = +ro(RCV, '::actor::qa_recv_last', {}).Reduce('count').Visualize();
    const fileReceipt1 = +ro(SND, '::actor::qa_receipt_count', {}).Reduce('count').Visualize();
    ok(ro(RCV, '::actor::qa_recv_last', {}).Reduce('filename').Visualize() === 'boundary-file',
      'wire boundary: 128-character authenticated file ID is accepted');
    await mutate(SND, '::actor::qa_send_custom_file', { cid: RCV.cid, filename: 'duplicate-file', wire_id: fw128 });
    await sleep(2200);
    const fileReceipt2 = +ro(SND, '::actor::qa_receipt_count', {}).Reduce('count').Visualize();
    ok(+ro(RCV, '::actor::qa_recv_last', {}).Reduce('count').Visualize() === fileCount && fileReceipt2 === fileReceipt1 + 1,
      'file duplicate shares the window: re-acknowledged but not re-deposited');
    await mutate(SND, '::actor::qa_send_custom_file', { cid: RCV.cid, filename: 'oversized-file', wire_id: fw129 });
    await sleep(2200);
    ok(+ro(RCV, '::actor::qa_recv_last', {}).Reduce('count').Visualize() === fileCount &&
       +ro(SND, '::actor::qa_receipt_count', {}).Reduce('count').Visualize() === fileReceipt2,
      'wire boundary: 129-character file ID emits no receipt or deposit');
    await mutate(SND, '::actor::qa_send_custom_file', { cid: RCV.cid, filename: 'after-invalid-file', wire_id: 'after-invalid-file' });
    await sleep(2200);
    ok(ro(RCV, '::actor::qa_recv_last', {}).Reduce('filename').Visualize() === 'after-invalid-file',
      'oversized-file rejection saves the ratchet: the next valid file decrypts'); }

  console.log('\n================ MIGAPP ================');
  if (scorecard.length === 0) console.log('MIGAPP: ALL GREEN');
  else { console.log(`${scorecard.length} FAILURE(S):`); scorecard.forEach((s) => console.log('  ' + s)); }
  await sleep(300);
  process.exit(scorecard.length === 0 ? 0 : 1);
}
main().catch((e) => { log('DRIVER ERR:', e.stack ?? e.message); process.exit(1); });
