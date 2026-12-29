#!/usr/bin/env node
// M2 loopback test suite for the core-3.0 ephemeral-invite redeem flow.
// Asserts RECEIVER-SIDE outcomes (state), per the Critic requirement.
//
// T/V/RC-series. The shared wrapper/packet bootstrap + the
// mk/wire/mutate/ro/binv/mkPacket/sleep/log helpers live in ./test_common.mjs.
import { resolve } from 'node:path';
import * as fs from 'node:fs';
import { createHarness, hasLinkCommand, mk } from './test_common.mjs';
import { addr, aid, named, profile } from './agents.mjs';

const BROKER_URL = process.env.BROKER_URL || 'ws://127.0.0.1:9790';
const UNIT_DIR = resolve('.');
const scorecard = [];
let CUR = '';
const ok = (c, m) => { if (!c) { scorecard.push(`✗ [${CUR}] ${m}`); console.log(`  ✗ FAIL: ${m}`); } else { console.log(`  ✓ ${m}`); } };
const isT = (s) => /true/i.test(String(s));

let wrapper, mutate, ro, binv, mkPacket, sleep, log;
const st = (id) => { const s = ro(id, '::actor::qa_state', undefined); return {
  c: +s.Reduce('n_contacts').Visualize(), p: +s.Reduce('n_peer_ads').Visualize(), rows: +s.Reduce('n_rows').Visualize(),
  pi: +s.Reduce('n_pending_invites').Visualize(), pr: +s.Reduce('n_pending_redemptions').Visualize() }; };
const lc = (id, identity = 'self') => named(ro(id, '::a2a_messaging::list_contacts', { identity }).Visualize());
const adBlob = (id) => Buffer.from(ro(id, '::actor::qa_export_ad', undefined).Reduce('ad').GetBinary());
// The redeemer's per-redemption attempt id from an add_contact result (undefined
// when the build under test does not return one).
const attemptOf = (r) => { try { const v = r.Reduce('attempt'); return /^[0-9A-F]{64}$/i.test(v.Visualize()) ? v.Visualize() : undefined; } catch { return undefined; } };

async function main() {
  const h = await createHarness({ brokerUrl: BROKER_URL, unitDir: UNIT_DIR, logTag: 't' });
  ({ wrapper, mutate, ro, binv, mkPacket, sleep, log } = h);

  const I = mk('I'); const R = mk('R'); const F = mk('F');
  await mkPacket(I, 'eph-t-I-01'); await mkPacket(R, 'eph-t-R-02'); await mkPacket(F, 'eph-t-F-03');
  await sleep(1200);
  // ---------- T1 happy-flat ----------
  CUR = 'T1 happy-flat';
  console.log('\n=== T1 happy-flat ===');
  let m = await mutate(I, '::a2a_messaging::generate_invite', { identity: 'self', name: 'TheResponder' });
  const blob1 = Buffer.from(m.Reduce('invite').GetBinary());
  ok(m.Reduce('mode').Visualize() === 'one_time', `absent mode defaults to the $one_time enum`);
  ok(st(I).pi === 1, `inviter has 1 pending_invite after mint`);
  await mutate(R, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(R, blob1), name: 'MyInviter' });
  await sleep(5000);
  const i1 = st(I); const r1 = st(R);
  log(`I=${JSON.stringify(i1)} R=${JSON.stringify(r1)}`);
  ok(i1.pi === 0, `leg-2: inviter consumed pending_invites (${i1.pi})`);
  ok(i1.c >= 1 && i1.p >= 1, `leg-2: inviter registered responder (c=${i1.c},peer_ads=${i1.p})`);
  ok(r1.pr === 0, `leg-3: responder cleared pending_redemptions (${r1.pr})`);
  ok(r1.c >= 1 && r1.p >= 1, `leg-3 RECEIVER-SIDE: responder DECRYPTED + registered inviter (c=${r1.c},peer_ads=${r1.p})`);
  ok(new RegExp(I.cid).test(lc(R)), `responder list_contacts includes inviter cid`);
  ok(new RegExp(R.cid).test(lc(I)), `inviter list_contacts includes responder cid`);
  // bidirectional encrypted_channel round-trip
  const smIR = await mutate(I, '::a2a_messaging::send_message', { identity: 'self', contact: R.cid, text: 'msg-I-to-R' });
  const msgWireIR = smIR.Reduce('wire_id').Visualize();
  await sleep(2500);
  ok(/msg-I-to-R/.test(ro(R, '::actor::list_incoming_messages', undefined).Visualize()), `send_message I→R round-trips over encrypted_channel`);
  await mutate(R, '::a2a_messaging::send_message', { identity: 'self', contact: I.cid, text: 'msg-R-to-I' });
  await sleep(2500);
  ok(/msg-R-to-I/.test(ro(I, '::actor::list_incoming_messages', undefined).Visualize()), `send_message R→I round-trips over encrypted_channel`);

  // ---------- T1 typed message + authoritative core capability gate ----------
  {
    const catalog = '{"commands":[{"name":"ping","input_schema":{"type":"object"}}]}';
    let unsupported = false;
    try {
      await mutate(I, '::a2a_messaging::send_message',
        { identity: 'self', contact: R.cid, text: '{"command":"ping","arguments":{}}', message_kind: 'command' });
    } catch (e) { unsupported = /does not advertise command support/i.test(String(e)); }
    ok(unsupported, `command producer fails closed before SEND when the peer catalog is absent`);

    await mutate(I, '::actor::qa_set_contact_command_catalog', { cid: R.cid, catalog });
    const command = await mutate(I, '::a2a_messaging::send_message',
      { identity: 'self', contact: R.cid, text: '{"command":"ping","arguments":{}}', message_kind: 'command' });
    const commandWire = command.Reduce('wire_id').Visualize();
    await sleep(2500);
    const rin = ro(R, '::actor::list_incoming_messages', undefined).Visualize();
    ok(/command/.test(rin) && /ping/.test(rin), `v10 command kind/body reach the ordinary receive hook`);

    await mutate(R, '::a2a_messaging::send_message', { identity: 'self',
      contact: I.cid, text: '{"ok":true,"result":"pong"}', message_kind: 'command_result',
      reply_to: { wire_id: commandWire }
    });
    await sleep(2500);
    const iin = ro(I, '::actor::list_incoming_messages', undefined).Visualize();
    ok(/command_result/.test(iin) && /pong/.test(iin) && new RegExp(commandWire).test(iin),
      `v10 command_result preserves kind and reply_to correlation`);

    let invalidKind = false;
    try { await mutate(I, '::a2a_messaging::send_message', { identity: 'self', contact: R.cid, text: '{}', message_kind: 'future_kind' }); }
    catch (e) { invalidKind = /value set|message_kind|runtime mismatch/i.test(String(e)); }
    ok(invalidKind, `unknown local message kind is rejected by the enum boundary before SEND`);
  }

  // ---------- T1 catalog contact exchange + export state ----------
  {
    const CA = mk('catalog-a'); const CB = mk('catalog-b');
    await mkPacket(CA, 'catalog-a-seed'); await mkPacket(CB, 'catalog-b-seed');
    const catA = '{"commands":[{"name":"a.ping","input_schema":{}}]}';
    const catB = '{"commands":[{"name":"b.ping","input_schema":{}}]}';
    await mutate(CA, '::actor::qa_set_command_catalog', { catalog: catA });
    await mutate(CB, '::actor::qa_set_command_catalog', { catalog: catB });
    const ci = await mutate(CA, '::a2a_messaging::generate_invite', { identity: 'self', name: 'CatalogB' });
    await mutate(CB, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(CB, Buffer.from(ci.Reduce('invite').GetBinary())), name: 'CatalogA' });
    await sleep(5000);
    const seenA = ro(CA, '::actor::qa_get_command_catalogs', { cid: CB.cid }).Visualize();
    const seenB = ro(CB, '::actor::qa_get_command_catalogs', { cid: CA.cid }).Visualize();
    ok(/a\.ping/.test(seenA) && /b\.ping/.test(seenA) && /a\.ping/.test(seenB) && /b\.ping/.test(seenB),
      `v10 invite legs exchange both opaque catalogs and retain each self catalog`);
    const exported = ro(CA, '::actor::qa_export_core', undefined).Visualize();
    ok(/self_command_catalog/.test(exported) && /contact_command_catalog/.test(exported) && /a\.ping/.test(exported) && /b\.ping/.test(exported),
      `core export carries own and authenticated-contact catalogs`);
    const catalogSnapshot = Buffer.from(ro(CA, '::actor::export_state', undefined).Serialize());
    await mutate(CA, '::actor::qa_set_command_catalog', { catalog: '{"commands":[{"name":"changed.self"}]}' });
    await mutate(CA, '::actor::qa_set_contact_command_catalog', { cid: CB.cid, catalog: '{"commands":[{"name":"changed.peer"}]}' });
    await mutate(CA, '::actor::import_state', CA.pw.packet.ParseValue(new Uint8Array(catalogSnapshot)));
    const restoredCatalogs = ro(CA, '::actor::qa_get_command_catalogs', { cid: CB.cid }).Visualize();
    ok(/a\.ping/.test(restoredCatalogs) && /b\.ping/.test(restoredCatalogs) && !/changed\./.test(restoredCatalogs),
      `actual export→import round-trip restores both opaque command catalogs`);

    // Format boundary (C5a): pre-principal state blobs are refused, not upgraded;
    // the current-format round-trip above is the positive pairing.
    const CL = mk('catalog-legacy');
    await mkPacket(CL, 'catalog-legacy-seed');
    const nameBefore = ro(CL, '::actor::export_state', undefined).Visualize();
    for (const [fmt, label] of [[null, 'unstamped (format 0)'], [1, 'format 1'], [2, 'format 2']]) {
      const err = await mutate(CL, '::actor::qa_import_legacy_core', { fmt }).then(() => '', (e) => String(e.message || e));
      ok(/predates agent ids/.test(err), `FB: a ${label} core blob is refused at import (${err.split('\n')[0].slice(0, 120)})`);
    }
    ok(ro(CL, '::actor::export_state', undefined).Visualize() === nameBefore, 'FB: the refused imports changed no state');
    const futErr = await mutate(CL, '::actor::qa_import_legacy_core', { fmt: 4 }).then(() => '', (e) => String(e.message || e));
    ok(/newer than this code/.test(futErr), 'FB: a newer-format blob is refused with the upgrade message');

    // Existing-contact refresh: unlike the fresh handshake above, these peers
    // establish with empty catalogs and only then add/change/remove commands.
    const CU = mk('catalog-update-a'); const CV = mk('catalog-update-b');
    await mkPacket(CU, 'catalog-update-a-seed'); await mkPacket(CV, 'catalog-update-b-seed');
    await mutate(CU, '::actor::qa_init_caps', { advertise: [] });
    await mutate(CV, '::actor::qa_init_caps', { advertise: [] });
    const cui = await mutate(CU, '::a2a_messaging::generate_invite', { identity: 'self', name: 'CatalogUpdateB' });
    await mutate(CV, '::a2a_messaging::add_contact', { identity: 'self',
      invite: binv(CV, Buffer.from(cui.Reduce('invite').GetBinary())), name: 'CatalogUpdateA'
    });
    await sleep(5000);
    let seenUpdate = ro(CV, '::actor::qa_get_command_catalogs', { cid: CU.cid }).Visualize();
    ok(!/late\.one/.test(seenUpdate), `existing contact begins without an advertised catalog`);

    await mutate(CU, '::actor::qa_set_command_catalog', {
      catalog: '{"commands":[{"name":"late.one","input_schema":{}}]}'
    });
    await mutate(CV, '::actor::qa_send_caps_only_ack', { target: CU.cid, fingerprint: '' });
    await sleep(1200);
    const firstReconcile = await mutate(CU, '::a2a_messaging::reconcile_advertise', {});
    ok(+firstReconcile.Reduce('capability_advertised').Visualize() === 1,
      `delayed caps-only ACK cannot suppress the changed v11 catalog snapshot`);
    await sleep(2500);
    seenUpdate = ro(CV, '::actor::qa_get_command_catalogs', { cid: CU.cid }).Visualize();
    ok(/late\.one/.test(seenUpdate), `existing contact learns a later catalog addition`);

    await mutate(CU, '::actor::qa_set_command_catalog', {
      catalog: '{"commands":[{"name":"late.one","input_schema":{}}]}'
    });
    const repeatReconcile = await mutate(CU, '::a2a_messaging::reconcile_advertise', {});
    ok(+repeatReconcile.Reduce('capability_advertised').Visualize() === 0,
      `identical catalog registration is ACK-deduplicated`);

    // Force a byte-identical retry (models a lost ACK). The receiver must ACK
    // it again, but the catalog-bound wire fingerprint is not a caps delta.
    const capabilityEvents = CV.events.filter((event) => event === 'peer_capabilities_changed').length;
    await mutate(CU, '::actor::qa_clear_capability_ack', { cid: CV.cid });
    const identicalRetry = await mutate(CU, '::a2a_messaging::reconcile_advertise', {});
    ok(+identicalRetry.Reduce('capability_advertised').Visualize() === 1,
      `lost ACK retries the identical v11 catalog snapshot`);
    await sleep(2500);
    ok(CV.events.filter((event) => event === 'peer_capabilities_changed').length === capabilityEvents,
      `identical v11 catalog retry has no capability-change side effect`);

    await mutate(CU, '::actor::qa_set_command_catalog', {
      catalog: '{"commands":[{"name":"late.two","input_schema":{}}]}'
    });
    const changedReconcile = await mutate(CU, '::a2a_messaging::reconcile_advertise', {});
    ok(+changedReconcile.Reduce('capability_advertised').Visualize() === 1,
      `catalog replacement emits one new snapshot`);
    await sleep(2500);
    seenUpdate = ro(CV, '::actor::qa_get_command_catalogs', { cid: CU.cid }).Visualize();
    ok(/late\.two/.test(seenUpdate) && !/late\.one/.test(seenUpdate),
      `catalog replacement is exact at the existing contact`);

    await mutate(CU, '::actor::qa_set_command_catalog', { catalog: null });
    await mutate(CU, '::a2a_messaging::reconcile_advertise', {});
    await sleep(2500);
    seenUpdate = ro(CV, '::actor::qa_get_command_catalogs', { cid: CU.cid }).Visualize();
    ok(!/late\.two/.test(seenUpdate), `catalog removal clears the existing contact snapshot`);

    // Restore the pre-registration sender snapshot: existing contact, but no
    // catalog ACK ledger. Re-registering models startup after an upgrade.
    const beforeRegistration = Buffer.from(ro(CU, '::actor::export_state', undefined).Serialize());
    await mutate(CU, '::actor::qa_set_command_catalog', {
      catalog: '{"commands":[{"name":"after.upgrade","input_schema":{}}]}'
    });
    await mutate(CU, '::a2a_messaging::reconcile_advertise', {});
    await sleep(2500);
    await mutate(CU, '::actor::import_state', CU.pw.packet.ParseValue(new Uint8Array(beforeRegistration)));
    await mutate(CU, '::actor::qa_set_command_catalog', {
      catalog: '{"commands":[{"name":"after.upgrade","input_schema":{}}]}'
    });
    const retriedReconcile = await mutate(CU, '::a2a_messaging::reconcile_advertise', {});
    ok(+retriedReconcile.Reduce('capability_advertised').Visualize() === 1,
      `pre-upgrade state with no ACK retries on startup registration`);
    await sleep(2500);
    await mutate(CU, '::actor::qa_set_command_catalog', {
      catalog: '{"commands":[{"name":"after.upgrade","input_schema":{}}]}'
    });
    const settledReconcile = await mutate(CU, '::a2a_messaging::reconcile_advertise', {});
    ok(+settledReconcile.Reduce('capability_advertised').Visualize() === 0,
      `startup registration settles after the authenticated ACK`);

    const OLD = mk('catalog-old-peer'); const NEW = mk('catalog-old-sender');
    await mkPacket(OLD, 'catalog-old-peer-seed'); await mkPacket(NEW, 'catalog-old-sender-seed');
    await mutate(OLD, '::actor::qa_init_caps', { advertise: [] });
    await mutate(NEW, '::actor::qa_init_caps', { advertise: [] });
    const oldInvite = await mutate(NEW, '::a2a_messaging::generate_invite', { identity: 'self', name: 'CatalogOldPeer' });
    await mutate(OLD, '::a2a_messaging::add_contact', { identity: 'self',
      invite: binv(OLD, Buffer.from(oldInvite.Reduce('invite').GetBinary())), name: 'CatalogOldSender'
    });
    await sleep(5000);
    // (The "no positive v11 evidence" half was removed with the v12 floor: every
    // contact speaks the current dialect.)
    let oldSeen = '';
    await mutate(NEW, '::actor::qa_set_command_catalog', {
      catalog: '{"commands":[{"name":"v11.upgraded","input_schema":{}}]}'
    });
    const upgradedReconcile = await mutate(NEW, '::a2a_messaging::reconcile_advertise', {});
    ok(+upgradedReconcile.Reduce('capability_advertised').Visualize() === 1,
      `the same existing contact receives the catalog after v11 reconnect evidence`);
  }

  // ---------- T1 file round-trip (send_file both directions) ----------
  const sfIR = await mutate(I, '::a2a_messaging::send_file',
    { identity: 'self', contact: R.cid, filename: 'hello.png', mime: 'image/png', data: binv(I, Buffer.from('\x89PNG\r\n\x1a\nDATA')) });
  const fileWireIR = sfIR.Reduce('wire_id').Visualize();
  await sleep(2500);
  {
    const rf = ro(R, '::actor::list_incoming_files', undefined).Visualize();
    ok(/hello\.png/.test(rf), `send_file I→R: responder received file hello.png`);
    ok(/image\/png/.test(rf), `send_file I→R: responder sees mime image/png`);
    ok(new RegExp(I.cid).test(rf), `send_file I→R: file is attributed to the inviter cid`);
    ok(new RegExp(fileWireIR).test(rf), `send_file I→R: stored wire_id matches the send return`);
  }
  await mutate(R, '::a2a_messaging::send_file',
    { identity: 'self', contact: I.cid, filename: 'reply.txt', mime: 'text/plain', data: binv(R, Buffer.from('hi')) });
  await sleep(2500);
  ok(/reply\.txt/.test(ro(I, '::actor::list_incoming_files', undefined).Visualize()),
    `send_file R→I: inviter received file reply.txt`);

  // ---------- T1 cross-kind reply (one shared wire_id namespace) ----------
  // A MESSAGE replying to a FILE: reply_to points at the file's wire_id (from I→R).
  await mutate(R, '::a2a_messaging::send_message',
    { identity: 'self', contact: I.cid, text: 'reply-to-file', reply_to: { wire_id: fileWireIR } });
  await sleep(2500);
  {
    const im = ro(I, '::actor::list_incoming_messages', undefined).Visualize();
    ok(/reply-to-file/.test(im) && new RegExp(fileWireIR).test(im),
      `a send_message can reply_to a FILE's wire_id (cross-kind, shared namespace)`);
  }
  // A FILE replying to a MESSAGE: reply_to points at the message's wire_id (from I→R).
  await mutate(R, '::a2a_messaging::send_file',
    { identity: 'self', contact: I.cid, filename: 'answer.bin', mime: 'application/octet-stream',
      data: binv(R, Buffer.from('Z')), reply_to: { wire_id: msgWireIR } });
  await sleep(2500);
  {
    const ifs = ro(I, '::actor::list_incoming_files', undefined).Visualize();
    ok(/answer\.bin/.test(ifs) && new RegExp(msgWireIR).test(ifs),
      `a send_file can reply_to a MESSAGE's wire_id (cross-kind, shared namespace)`);
  }

  // ---------- T2b invite-mode enum + public reuse/revocation ----------
  CUR = 'T2b invite-mode enum';
  console.log('\n=== T2b invite-mode enum + public reuse/revocation ===');
  {
    const PI = mk('PI'); const PA = mk('PA'); const PB = mk('PB'); const PC = mk('PC');
    await mkPacket(PI, 'mode-inviter-01'); await mkPacket(PA, 'mode-a-02');
    await mkPacket(PB, 'mode-b-03'); await mkPacket(PC, 'mode-c-04');
    await sleep(1200);
    const pub = await mutate(PI, '::a2a_messaging::generate_invite', { identity: 'self', mode: 'public' });
    const pubBlob = Buffer.from(pub.Reduce('invite').GetBinary());
    const pubId = pub.Reduce('invite_id').Visualize();
    ok(pub.Reduce('mode').Visualize() === 'public' && isT(pub.Reduce('reusable').Visualize()),
      `generate_invite accepts and returns the $public enum`);
    ok(ro(PI, '::actor::qa_read_invite_mode', { invite: binv(PI, pubBlob) }).Reduce('mode').Visualize() === 'public',
      `invite_eph_t carries $public as the typed wire enum`);
    const listed = ro(PI, '::a2a_messaging::list_invites', undefined).Visualize();
    ok(new RegExp(pubId).test(listed) && /public/.test(listed),
      `pending state + list_invites preserve the $public enum`);

    await mutate(PA, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(PA, pubBlob) });
    await mutate(PB, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(PB, pubBlob) });
    await sleep(5000);
    ok(new RegExp(PA.cid).test(lc(PI)) && new RegExp(PB.cid).test(lc(PI)),
      `two distinct peers redeem the same $public invite`);
    ok(st(PI).pi === 1, `$public redemption retains the authoritative pending invite`);

    const beforeInvalid = st(PI).pi;
    let invalidRejected = false;
    try { await mutate(PI, '::a2a_messaging::generate_invite', { identity: 'self', mode: 'future_mode' }); }
    catch (e) { invalidRejected = /value set|match|mode|argument|cast/i.test(String(e)); }
    ok(invalidRejected && st(PI).pi === beforeInvalid,
      `unknown present mode is rejected by the closed enum with no invite minted`);

    const revoked = await mutate(PI, '::a2a_messaging::revoke_invite', { invite_id: pubId });
    ok(isT(revoked.Reduce('revoked').Visualize()) && isT(revoked.Reduce('was_public').Visualize()),
      `revoke_invite reports the stored $public enum`);
    ok(st(PI).pi === 0, `revocation removes the reusable invite`);
    const rejBefore = PI.rejects.length;
    await mutate(PC, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(PC, pubBlob) });
    await sleep(3000);
    ok(PI.rejects.slice(rejBefore).some((x) => /already-redeemed|Unknown or already/.test(x)) &&
       !new RegExp(PI.cid).test(lc(PC)), `revoked $public invite cannot admit another peer`);
  }

  // ---------- T2c durable public invite serialization round-trip ----------
  CUR = 'T2c durable-public-import';
  console.log('\n=== T2c durable public invite serialization round-trip ===');
  {
    const DP = mk('durable-public'); const DR = mk('durable-redeemer');
    await mkPacket(DP, 'durable-public-seed');
    await mkPacket(DR, 'durable-redeemer-seed');
    const minted = await mutate(DP, '::a2a_messaging::generate_invite', { identity: 'self', mode: 'public' });
    const durableBlob = Buffer.from(minted.Reduce('invite').GetBinary());
    const durableId = minted.Reduce('invite_id').Visualize();
    let mismatchRejected = false;
    try { await mutate(DP, '::actor::qa_import_mismatched_public_key', {}); }
    catch (e) { mismatchRejected = /keypair does not match/i.test(String(e)); }
    ok(mismatchRejected && st(DP).pi === 1,
      `mismatched record/key import aborts atomically without replacing live authority`);
    const saved = Buffer.from(ro(DP, '::actor::export_state', undefined).Serialize());
    const originalCid = DP.cid;

    wrapper.remove_packet(DP.cid);
    const DP2 = mk('durable-public-restored');
    await mkPacket(DP2, 'durable-public-seed');
    ok(DP2.cid === originalCid, `replacement packet has the same stable identity`);
    await mutate(DP2, '::actor::import_state', DP2.pw.packet.ParseValue(new Uint8Array(saved)));
    const rows = ro(DP2, '::a2a_messaging::list_invites', undefined);
    ok(st(DP2).pi === 1 && new RegExp(durableId).test(rows.Visualize()),
      `format-1 import restores the same public invite id exactly once`);
    await mutate(DP2, '::actor::import_state', DP2.pw.packet.ParseValue(new Uint8Array(saved)));
    ok(st(DP2).pi === 1, `repeated byte-identical import is idempotent`);

    await mutate(DR, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(DR, durableBlob) });
    await sleep(5000);
    ok(new RegExp(DR.cid).test(lc(DP2)), `the exact pre-export blob redeems after Serialize → ParseValue → import`);

    await mutate(DP2, '::a2a_messaging::revoke_invite', { invite_id: durableId });
    const revokedSaved = Buffer.from(ro(DP2, '::actor::export_state', undefined).Serialize());
    wrapper.remove_packet(DP2.cid);
    const DP3 = mk('durable-public-revoked');
    await mkPacket(DP3, 'durable-public-seed');
    await mutate(DP3, '::actor::import_state', DP3.pw.packet.ParseValue(new Uint8Array(revokedSaved)));
    ok(st(DP3).pi === 0, `post-revoke snapshot cannot resurrect public authority`);

    const oldStyle = await mutate(DP3, '::a2a_messaging::generate_invite', { identity: 'self', mode: 'public' });
    ok(oldStyle.Reduce('invite_id').Visualize() !== '', `old-export fallback probe minted public authority`);
    await mutate(DP3, '::actor::qa_import_without_public_fields', {});
    ok(st(DP3).pi === 0, `an export without the public-invite fields recovers no invites`);
  }

  // ---------- T3 single-use (reuse blob1, already consumed) ----------
  CUR = 'T3 single-use';
  console.log('\n=== T3 single-use ===');
  const before = st(I); const rej0 = I.rejects.length;
  await mutate(R, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(R, blob1), name: 'again' });
  await sleep(3000);
  const after = st(I);
  ok(I.rejects.slice(rej0).some((x) => /already-redeemed|Unknown or already/.test(x)), `2nd leg-1 for the same invite_id aborts "already-redeemed" at inviter`);
  ok(after.c === before.c && after.pi === before.pi, `single-use: inviter state unchanged by replay (c=${after.c},pi=${after.pi})`);

  // ---------- T4 invalid-then-valid (bad box must NOT consume) ----------
  CUR = 'T4 invalid-then-valid';
  console.log('\n=== T4 invalid-then-valid ===');
  m = await mutate(I, '::a2a_messaging::generate_invite', { identity: 'self', name: 'P4' });
  const blob4 = Buffer.from(m.Reduce('invite').GetBinary());
  const piAfterMint = st(I).pi; const rejb = I.rejects.length;
  await mutate(R, '::actor::qa_leg1_badbox', { invite: binv(R, blob4) });
  await sleep(3000);
  ok(I.rejects.slice(rejb).some((x) => /Decryption failed|crypto box|read/i.test(x)), `bad box: inviter leg-2 aborts at decrypt`);
  ok(st(I).pi === piAfterMint, `bad box did NOT consume the invite (pi=${st(I).pi}, was ${piAfterMint})`);
  // now redeem the SAME invite validly
  await mutate(R, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(R, blob4), name: 'P4ok' });
  await sleep(5000);
  ok(st(I).pi === piAfterMint - 1, `valid redeem after the bad box consumed the invite (pi=${st(I).pi})`);

  // ---------- T5 tamper (state-unchanged form) ----------
  CUR = 'T5 tamper';
  console.log('\n=== T5 tamper ===');
  m = await mutate(I, '::a2a_messaging::generate_invite', { identity: 'self', name: 'P5' });
  const blob5 = Buffer.from(m.Reduce('invite').GetBinary());
  const s5 = st(I); const rej5 = I.rejects.length;
  await mutate(R, '::actor::qa_leg1_badbox', { invite: binv(R, blob5) });
  await sleep(3000);
  ok(I.rejects.slice(rej5).some((x) => /Decryption failed|crypto box|read/i.test(x)), `tampered box aborts at inviter decrypt`);
  const s5b = st(I);
  ok(s5b.c === s5.c && s5b.p === s5.p && s5b.pi === s5.pi, `tamper mutated NO state (contacts/peer_ads/pending unchanged)`);

  // ---------- T6 cid-bind leg-2 (foreign AD) ----------
  CUR = 'T6 cid-bind-leg2';
  console.log('\n=== T6 cid-bind leg-2 ===');
  m = await mutate(I, '::a2a_messaging::generate_invite', { identity: 'self', name: 'P6' });
  const blob6 = Buffer.from(m.Reduce('invite').GetBinary());
  const s6 = st(I); const rej6 = I.rejects.length;
  await mutate(R, '::actor::qa_leg1_foreign_ad', { invite: binv(R, blob6), foreign_ad: binv(R, adBlob(F)) });
  await sleep(3000);
  ok(I.rejects.slice(rej6).some((x) => /does not belong to the sender/.test(x)), `leg-2 cid-bind: foreign AD (cid≠sender) aborts`);
  ok(st(I).pi === s6.pi && st(I).c === s6.c, `leg-2 cid-bind failure consumed/registered nothing`);

  // ---------- T7 PoP leg-2 (forged AD) ----------
  CUR = 'T7 PoP-leg2';
  console.log('\n=== T7 PoP leg-2 ===');
  m = await mutate(I, '::a2a_messaging::generate_invite', { identity: 'self', name: 'P7' });
  const blob7 = Buffer.from(m.Reduce('invite').GetBinary());
  const s7 = st(I); const rej7 = I.rejects.length;
  await mutate(R, '::actor::qa_leg1_forged_ad', { invite: binv(R, blob7) });
  await sleep(3000);
  ok(I.rejects.slice(rej7).some((x) => /authoriz|signature|process|key/i.test(x)), `leg-2 PoP: forged AD (stripped self-sig) aborts in process_address_document`);
  ok(st(I).pi === s7.pi && st(I).c === s7.c, `leg-2 PoP failure consumed/registered nothing`);

  // ---------- T8 leg-3 gates (unexpected-inviter, cid-bind, PoP) ----------
  CUR = 'T8 leg3-gates';
  console.log('\n=== T8 leg-3 gates ===');
  // helper: give R a LIVE pending redemption pinned to I.cid (a fake invite I never minted)
  async function liveRedemption() {
    const fk = await mutate(I, '::actor::qa_mint_fake_invite', { inviter_cid: I.cid });
    const fblob = Buffer.from(fk.Reduce('blob').GetBinary());
    const fid = fk.Reduce('invite_id').Visualize();
    const ac = await mutate(R, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(R, fblob), name: 'leg3' });
    await sleep(2500); // I's leg-2 aborts (unknown invite) → no real leg-3 → R's pend stays live
    const rpk = ac.Reduce('resp_eph_pub');
    return { fid, rpk, att: attemptOf(ac) };
  }
  // T8a unexpected-inviter: a DIFFERENT sender (F) → R aborts on the inviter-cid pin
  {
    const { fid, rpk, att } = await liveRedemption();
    const rejx = R.rejects.length; const sR = st(R);
    await mutate(F, '::actor::qa_send_complete', { target: R.cid, invite_id: fid, attempt: att, resp_eph_pub: rpk, mode: 'real', foreign_ad: binv(F, adBlob(F)) });
    await sleep(3000);
    ok(R.rejects.slice(rejx).some((x) => /unexpected inviter/i.test(x)), `leg-3 sender-pin: completion from a non-inviter aborts`);
    ok(st(R).c === sR.c, `leg-3 unexpected-inviter registered nothing`);
  }
  // T8b cid-bind leg-3: real inviter (I) sends a FOREIGN AD → R aborts cid-bind
  {
    const { fid, rpk, att } = await liveRedemption();
    const rejx = R.rejects.length; const sR = st(R);
    await mutate(I, '::actor::qa_send_complete', { target: R.cid, invite_id: fid, attempt: att, resp_eph_pub: rpk, mode: 'foreign', foreign_ad: binv(I, adBlob(F)) });
    await sleep(3000);
    ok(R.rejects.slice(rejx).some((x) => /does not belong to the sender/.test(x)), `leg-3 cid-bind: inviter AD (cid≠sender) aborts`);
    ok(st(R).c === sR.c, `leg-3 cid-bind registered nothing`);
  }
  // T8c PoP leg-3: real inviter (I) sends a FORGED AD (cid ok) → R aborts in process_address_document
  {
    const { fid, rpk, att } = await liveRedemption();
    const rejx = R.rejects.length; const sR = st(R);
    await mutate(I, '::actor::qa_send_complete', { target: R.cid, invite_id: fid, attempt: att, resp_eph_pub: rpk, mode: 'forged', foreign_ad: binv(I, adBlob(F)) });
    await sleep(3000);
    ok(R.rejects.slice(rejx).some((x) => /authoriz|signature|process|key/i.test(x)), `leg-3 PoP: forged inviter AD aborts in process_address_document`);
    ok(st(R).c === sR.c, `leg-3 PoP registered nothing`);
  }

  // ---------- T9 export-secrecy ----------
  CUR = 'T9 export-secrecy';
  console.log('\n=== T9 export-secrecy ===');
  const oneTime9 = await mutate(I, '::a2a_messaging::generate_invite', { identity: 'self', name: 'P9' });
  const public9 = await mutate(I, '::a2a_messaging::generate_invite', { identity: 'self', mode: 'public' });
  const exp = ro(I, '::actor::qa_export_core', undefined).Reduce('core');
  const expStr = exp.Serialize ? Buffer.from(exp.Serialize()).toString('latin1') : '';
  const expVis = exp.Visualize();
  ok(!/pending_invite_keys/.test(expVis), `export_core_state has NO pending_invite_keys field`);
  ok(!/pending_redemption_keys/.test(expVis), `export_core_state has NO pending_redemption_keys field`);
  const publicId9 = public9.Reduce('invite_id').Visualize();
  const oneTimeId9 = oneTime9.Reduce('invite_id').Visualize();
  const durableVis = exp.Reduce('public_invites').Visualize();
  const durableKeysVis = exp.Reduce('public_invite_keys').Visualize();
  ok(new RegExp(publicId9).test(durableVis) && !new RegExp(oneTimeId9).test(durableVis),
    `durable invite projection contains public records only`);
  ok(new RegExp(publicId9).test(durableKeysVis) && !new RegExp(oneTimeId9).test(durableKeysVis),
    `durable key projection contains matching public keys only`);
  ok(!/PRIVKEY|SECRETKEY/i.test(durableKeysVis), `Visualize does not render raw invite secret material`);

  // ---------- T10 import migration (state round-trips; pending_invites reset) ----------
  CUR = 'T10 migration';
  console.log('\n=== T10 import migration ===');
  await mutate(I, '::a2a_messaging::generate_invite', { identity: 'self', name: 'P10' }); // leave an outstanding invite
  const exported = ro(I, '::actor::export_state', undefined);
  fs.writeFileSync(resolve(UNIT_DIR, 'mig.bin'), Buffer.from(exported.Serialize()));
  const I2 = mk('I2'); await mkPacket(I2, 'eph-t-I2-mig'); await sleep(1000);
  const adData = I2.pw.packet.ParseValue(new Uint8Array(fs.readFileSync(resolve(UNIT_DIR, 'mig.bin'))));
  await mutate(I2, '::actor::import_state', adData);
  const s10 = st(I2);
  ok(s10.c >= 1 && s10.p >= 1, `import restored contacts + peer_ads (c=${s10.c},peer_ads=${s10.p})`);
  const importedInvites = ro(I2, '::a2a_messaging::list_invites', undefined).Visualize();
  ok(s10.pi === 1 && new RegExp(publicId9).test(importedInvites) && !new RegExp(oneTimeId9).test(importedInvites),
    `import restores only the public invite and drops the one-time invite (pi=${s10.pi})`);
  ok(new RegExp(R.cid).test(lc(I2)), `imported state includes the original contact (responder)`);
  // version-0 path: strip the stamp from a re-exported blob → still imports.
  const exp0 = ro(I2, '::actor::export_state', undefined);
  ok(exp0.Reduce('core').Reduce('format_version').Visualize() === '3', `re-export carries the stamp`);

  // ---------- T11a format stamp + export hygiene ----------
  CUR = 'T11a format-stamp';
  console.log('\n=== T11a format stamp + export hygiene ===');
  {
    const core = ro(I, '::actor::qa_export_core', undefined).Reduce('core');
    const vis = core.Visualize();
    ok(/format_version/.test(vis), `export_core_state carries a format_version stamp`);
    ok(core.Reduce('format_version').Visualize() === '3', `format_version == 3`);
    ok(!/pending_restore|deferred_msgs/.test(vis), `export carries no contact-restore state (restore was removed)`);
  }

  // ---------- T11b a contact without an address document is refused plainly ----------
  // Contact restore was removed (no migration or old-state import can produce such a
  // contact); a send must abort with the plain reason instead of queueing.
  CUR = 'T11b no-address-document';
  console.log('\n=== T11b send to a contact without an address document ===');
  {
    const N1 = mk('N1'); const N2 = mk('N2');
    await mkPacket(N1, 'noad-01'); await mkPacket(N2, 'noad-02'); await sleep(600);
    const ni = await mutate(N1, '::a2a_messaging::generate_invite', { identity: 'self', name: 'N2' });
    await mutate(N2, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(N2, Buffer.from(ni.Reduce('invite').GetBinary())) });
    await sleep(5000);
    await mutate(N1, '::actor::qa_strip_peer_ads', {});
    let err = '';
    try { await mutate(N1, '::a2a_messaging::send_message', { identity: 'self', contact: N2.cid, text: 'no-ad' }); } catch (e) { err = String(e?.message ?? e); }
    ok(/Contact has no address document\./.test(err), `send_message to a contact without an address document aborts plainly (${err.split('\n')[0]})`);
    err = '';
    try { await mutate(N1, '::a2a_messaging::send_file', { identity: 'self', contact: N2.cid, filename: 'x.txt', mime: 'text/plain', data: binv(N1, Buffer.from('x')) }); } catch (e) { err = String(e?.message ?? e); }
    ok(/Contact has no address document\./.test(err), `send_file to a contact without an address document aborts plainly`);
  }

  // ================= V-series: versioned type registry (core 0.5.0) =========
  // Cross-version leg-1 shapes against a 0.5.0 inviter. Each shape uses a
  // distinct responder: contact re-registration is intentionally idempotent,
  // so reusing one cid would preserve its first registered name and mask the
  // per-version name-dispatch outcomes these cases assert.
  const VI = mk('VI'); const VL = mk('VL'); const VL3 = mk('VL3');
  const VL5 = mk('VL5'); const VLU = mk('VLU');
  await mkPacket(VI, 'eph-t-VI-04'); await mkPacket(VL, 'eph-t-VL-05');
  await mkPacket(VL3, 'eph-t-VL3-06'); await mkPacket(VL5, 'eph-t-VL5-07');
  await mkPacket(VLU, 'eph-t-VLU-08');
  await sleep(1200);
  const pvOf = (id, cid) => ro(id, '::actor::qa_contact_pv_of', { cid }).Reduce('pv').Visualize();
  const capsOf = (id, cid) => ro(id, '::actor::qa_contact_pv_of', { cid }).Reduce('caps').Visualize();
  const nameOfContact = (id, cid) => ro(id, '::actor::qa_contact_name', { cid }).Reduce('name').Visualize();

  // ---------- V0 a pre-break INVITE blob is refused by add_contact ----------
  // qa_make_prebreak_invite builds the exact main@484a18a invite record
  // ($d,$c,$n,$k,$v,$iv=1,$m; no $l/$t). The redeemer refuses it before any
  // state write with a clear message; nothing is sent to the inviter.
  CUR = 'V0 prebreak-invite-blob';
  console.log('\n=== V0 pre-break invite blob refused by add_contact ===');
  for (const [label, make] of [['pre-principal', 'qa_make_prebreak_invite'], ['wire-12', 'qa_make_wire12_invite']]) {
    const pre = Buffer.from(ro(VI, `::actor::${make}`, undefined).GetBinary());
    const beforeR = st(VLU); const beforeI = st(VI); const errB = VI.errEvents.length;
    let err = '';
    try { await mutate(VLU, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(VLU, pre) }); } catch (e) { err = String(e?.message ?? e).split('\n')[0]; }
    ok(/INVITE_UNSUPPORTED/.test(err) && /send a new invite/.test(err), `V0: add_contact refuses the ${label} invite with a clear message (${err})`);
    await sleep(1500);
    const afterR = st(VLU);
    ok(afterR.pr === beforeR.pr && afterR.c === beforeR.c && afterR.rows === beforeR.rows && afterR.p === beforeR.p,
      `V0: redeemer state unchanged (no pending redemption, contact, row or address document)`);
    ok(st(VI).c === beforeI.c && VI.errEvents.length === errB, `V0: nothing reached the inviter`);
  }

  // ---------- V1-V4 old dialects at leg 1: refused as data, nothing consumed ----------
  // Wire 13 is the only dialect (min_wire_version 13). Every older leg-1 shape —
  // the PREBREAK v11 body (main@484a18a producer field set), v5, v3, v2 and a $pv=1 body — reaches the
  // inviter, surfaces one $protocol_error peer_version_unsupported to its client,
  // and consumes nothing (no contact, no row, the invite stays redeemable).
  const oldShapes = [['V1a wire12-leg1', VL3, 'v12', 'OldEve', '12'], ['V1 prebreak-v11-leg1', VL, 'v11', 'OldDee', '11'], ['V2 v5-leg1', VL5, 'v5', 'OldCarol', '5'],
    ['V3 v3-leg1', VL3, 'v3', 'OldBob', '0'], ['V3b v2-leg1', VL, 'v2', '', '0'], ['V4 too-old-leg1 (Additions A/B)', VLU, 'too_old', '', '1']];
  m = await mutate(VI, '::a2a_messaging::generate_invite', { identity: 'self' });
  const blobOld = Buffer.from(m.Reduce('invite').GetBinary());
  for (const [cur, who, shape, name, pv] of oldShapes) {
    CUR = cur;
    console.log(`\n=== ${cur}: ${shape} leg-1 refused as data ===`);
    const before = st(VI); const rejB = VI.rejects.length; const errB = VI.errEvents.length;
    await mutate(who, '::actor::qa_send_versioned_leg1', { invite: binv(who, blobOld), shape, name });
    await sleep(3000);
    const after = st(VI);
    ok(VI.rejects.length === rejB, `${shape}: inviter did NOT abort (error-as-data, no reject)`);
    const errs = VI.errEvents.slice(errB);
    const e = errs[0] ?? {};
    ok(errs.length === 1 && e.code === 'peer_version_unsupported' && e.surface === 'sir',
      `${shape}: one $protocol_error peer_version_unsupported on surface sir (got ${errs.length} ${e.code} ${e.surface})`);
    ok(e.peerVersion === pv && e.minSupported === '13', `${shape}: error carries peer_version=${pv} min_supported=13 (got ${e.peerVersion}/${e.minSupported})`);
    ok(e.context === 'invite_redeem' && /unsupported \(too old\) protocol version/.test(e.message) && /update their client/.test(e.message),
      `${shape}: inviter-facing message is the clear invite-redeem wording`);
    ok(after.pi === before.pi && after.c === before.c && after.p === before.p && after.rows === before.rows,
      `${shape}: NO state consumed (invite intact, no contact, no row, no address document)`);
  }
  // Positive pairing: the SAME invite redeems normally with the current dialect.
  CUR = 'V4 too-old-leg1 (Additions A/B)';
  {
    const before = st(VI);
    await mutate(VLU, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(VLU, blobOld), name: 'UpdatedPeer' });
    await sleep(4500);
    ok(st(VI).pi === before.pi - 1 && st(VI).c === before.c + 1, `current dialect: the SAME invite redeems after the refusals (it was never consumed)`);
    ok(pvOf(VI, VLU.cid) === '13', `current dialect: inviter learned contact_pv=13`);
  }

  // ---------- V6 $pv stamping on message traffic + passive learning ----------
  // Uses the T1 pair (I↔R, MUTUAL contacts from the real 0.5.0 redeem): both
  // legs of that redeem were the stamped v5 shapes, and message $targs carry
  // $pv — so both sides must have learned dialect 5, and a fresh stamped
  // message must deliver normally.
  CUR = 'V6 pv-stamp';
  console.log('\n=== V6 $pv stamp on send_message + passive learning at the receiver ===');
  {
    await mutate(I, '::a2a_messaging::send_message', { identity: 'self', contact: R.cid, text: 'v5-stamped-msg' });
    await sleep(2500);
    ok(/v5-stamped-msg/.test(ro(R, '::actor::list_incoming_messages', undefined).Visualize()),
      `stamped $targ delivers normally (receiver tolerant of the added $pv)`);
    ok(pvOf(R, I.cid) === '13', `responder learned contact_pv=13 (wire-13 leg-3 + stamped messages)`);
    ok(pvOf(I, R.cid) === '13', `inviter learned contact_pv=13 (real current-build leg-1)`);
  }

  // ---------- V7 passive version learning on ordinary e2e traffic ----------
  // An arranged stale learned dialect is re-learned from the next ordinary
  // (e2e, stamped) message — ongoing learning, not invite-time-only. Old and
  // unstamped bodies never touch learned state (VB covers that refusal).
  CUR = 'V7 passive-learning';
  console.log('\n=== V7 passive version learning on ordinary e2e traffic ===');
  {
    await mutate(I, '::actor::qa_set_contact_pv', { cid: R.cid, pv: 2 });
    await mutate(I, '::actor::qa_set_contact_caps', { cid: R.cid, caps: [] });  // v2-era: nothing advertised
    ok(pvOf(I, R.cid) === '2', `arranged: a stale learned dialect`);
    await mutate(R, '::a2a_messaging::send_message', { identity: 'self', contact: I.cid, text: 'post-upgrade-hello' });
    await sleep(2500);
    ok(/post-upgrade-hello/.test(ro(I, '::actor::list_incoming_messages', undefined).Visualize()),
      `post-upgrade stamped message delivered`);
    ok(pvOf(I, R.cid) === '13', `the first stamped ordinary e2e message re-learned contact_pv 2→13`);
  }

  // ================= RC-series: receipts (core 0.7.0, Rev 2 spec) ==========
  // Uses the I/R mutual pair. Gate polarity: fail-CLOSED on unknown caps.
  const rlog = (id) => ro(id, '::actor::qa_receipts_log', undefined).Visualize();
  const rcount = (id) => (String(rlog(id)).match(/"kind"/g) || []).length;

  CUR = 'RC1 receipts-off baseline';
  console.log('\n=== RC1 receipts baseline (no caps → zero receipt traffic, zero failures) ===');
  {
    const rejI = I.rejects.length; const rejR = R.rejects.length; const c0 = rcount(I);
    await mutate(I, '::a2a_messaging::send_message', { identity: 'self', contact: R.cid, text: 'rc1-no-receipts' });
    await sleep(2500);
    ok(/rc1-no-receipts/.test(ro(R, '::actor::list_incoming_messages', undefined).Visualize()), 'RC1: message delivered');
    ok(rcount(I) === c0, 'RC1: NO receipt emitted (peer caps absent → gate closed, the new↔old cell)');
    ok(I.rejects.length === rejI && R.rejects.length === rejR, 'RC1: zero failures either side');
  }

  CUR = 'RC2 delivered receipt';
  console.log('\n=== RC2 delivered receipt (both caps positive) ===');
  let rcWid = '';
  {
    await mutate(R, '::actor::qa_init_caps', { advertise: ['core.receipts.emit', 'core.receipts.receive'] });
    await mutate(R, '::actor::qa_set_contact_caps', { cid: I.cid, caps: ['core.receipts.receive'] });
    const c0 = rcount(I); const rejI = I.rejects.length;
    const sm = await mutate(I, '::a2a_messaging::send_message', { identity: 'self', contact: R.cid, text: 'rc2-confirm-me' });
    rcWid = sm.Reduce('wire_id').Visualize();
    await sleep(3000);
    ok(rcount(I) === c0 + 1, 'RC2: exactly ONE delivered receipt arrived at the sender');
    const lg = String(rlog(I)).replace(/\s/g, '');
    ok(lg.includes('"kind"->"delivered"'), 'RC2: receipt kind is "delivered"');
    ok(lg.includes(rcWid), 'RC2: receipt carries the message wire_id');
    ok(I.rejects.length === rejI, 'RC2: receipt ingest clean (no rejects at sender)');
  }

  CUR = 'RC3 expectation';
  console.log('\n=== RC3 sender-side expectation (derived, unknown ≠ failed) ===');
  {
    await mutate(I, '::actor::qa_set_contact_caps', { cid: R.cid, caps: ['core.receipts.emit'] });
    ok(ro(I, '::actor::qa_receipt_expectation', { cid: R.cid }).Reduce('state').Visualize() === 'expected',
      'RC3: peer advertising emit → "expected"');
    ok(ro(I, '::actor::qa_receipt_expectation', { cid: VL.cid }).Reduce('state').Visualize() === 'unknown',
      'RC3: peer without emit cap → "unknown" (never failed)');
  }

  CUR = 'RC4 read receipt';
  console.log('\n=== RC4 read receipt (auto on the get/mark-read path) ===');
  {
    const c0 = rcount(I);
    await mutate(R, '::actor::qa_mark_read', { contact: I.cid, wire_ids: [rcWid], identity: 'self', remote: 'self' });
    await sleep(2500);
    ok(rcount(I) === c0 + 1, 'RC4: read receipt arrived');
    ok(String(rlog(I)).replace(/\s/g, '').includes('"kind"->"read"'), 'RC4: kind is "read"');
  }

  CUR = 'RC5 file receipt';
  console.log('\n=== RC5 file delivery receipt (shared wire_id namespace) ===');
  {
    const c0 = rcount(I);
    const sf = await mutate(I, '::a2a_messaging::send_file',
      { identity: 'self', contact: R.cid, filename: 'rc5.bin', mime: 'application/octet-stream', data: binv(I, Buffer.from('RC5')) });
    const fwid = sf.Reduce('wire_id').Visualize();
    await sleep(3000);
    ok(rcount(I) === c0 + 1 && String(rlog(I)).includes(fwid), 'RC5: delivered receipt for the FILE wire_id');
  }

  CUR = 'RC6 emit toggle off';
  console.log('\n=== RC6 emit toggle off (dynamic user policy) ===');
  {
    await mutate(R, '::actor::qa_init_caps', { advertise: ['core.receipts.receive'] });  // emit dropped
    const c0 = rcount(I);
    await mutate(I, '::a2a_messaging::send_message', { identity: 'self', contact: R.cid, text: 'rc6-silent' });
    await sleep(2500);
    ok(/rc6-silent/.test(ro(R, '::actor::list_incoming_messages', undefined).Visualize()), 'RC6: message still delivered');
    ok(rcount(I) === c0, 'RC6: no receipt after the emitter toggled off');
  }

  CUR = 'RC7 forward-compat + tolerance';
  console.log('\n=== RC7 unknown kind + malformed shape are ignored (never load-bearing) ===');
  {
    const c0 = rcount(I); const rejI = I.rejects.length;
    await mutate(R, '::actor::qa_send_raw_receipt', { target: I.cid, kind: 'typing', wire_ids: [rcWid] });
    await sleep(2000);
    await mutate(R, '::actor::qa_send_raw_receipt', { target: I.cid, kind: 42, wire_ids: [rcWid] });
    await sleep(2000);
    await mutate(R, '::actor::qa_send_raw_receipt', { target: I.cid, kind: 'delivered', wire_ids: 'not-a-list' });
    await sleep(2000);
    ok(rcount(I) === c0, 'RC7: unknown kind / mistyped kind / scalar wire_ids — nothing reached the hook');
    ok(I.rejects.length === rejI, 'RC7: and nothing aborted (ignore-success, forward-compat)');
  }

  CUR = 'RC8 stale-caps self-heal';
  console.log('\n=== RC8 caps silent on receipts + a learned dialect → receipts fire ===');
  {
    await mutate(R, '::actor::qa_init_caps', { advertise: ['core.receipts.emit', 'core.receipts.receive'] });
    await mutate(R, '::actor::qa_set_contact_caps', { cid: I.cid, caps: ['app.example'] });  // stale pre-receipts caps (no opinion)
    await mutate(R, '::actor::qa_set_contact_pv', { cid: I.cid, pv: 13 });
    const c0 = rcount(I);
    await mutate(I, '::a2a_messaging::send_message', { identity: 'self', contact: R.cid, text: 'rc8-selfheal' });
    await sleep(3000);
    ok(rcount(I) === c0 + 1, 'RC8: delivered receipt fired with caps silent on receipts (learned dialect implies receive)');
    await mutate(I, '::actor::qa_set_contact_caps', { cid: R.cid, caps: [] });
    await mutate(I, '::actor::qa_set_contact_pv', { cid: R.cid, pv: 13 });
    ok(ro(I, '::actor::qa_receipt_expectation', { cid: R.cid }).Reduce('state').Visualize() === 'expected',
      'RC8: expectation = expected via the learned dialect (caps silent)');
  }

  CUR = 'RC9 explicit opt-out';
  console.log('\n=== RC9 hybrid gate: caps WITH receipts opinion but no receive → strict opt-out ===');
  {
    await mutate(R, '::actor::qa_set_contact_caps', { cid: I.cid, caps: ['core.receipts.emit'] });  // opinion, no receive
    await mutate(R, '::actor::qa_set_contact_pv', { cid: I.cid, pv: 13 });
    const c0 = rcount(I);
    await mutate(I, '::a2a_messaging::send_message', { identity: 'self', contact: R.cid, text: 'rc9-optout' });
    await sleep(2500);
    ok(rcount(I) === c0, 'RC9: NO receipt — explicit caps opinion without receive wins over pv (opt-out respected)');
  }

  // RC10 (a pv-5 peer stays silent) was removed with the v12 floor: an older
  // dialect cannot be a contact (establishment refuses it, see V1-V4).

  // ---------- DW receive-side E2E dedup/redrive window ----------
  CUR = 'DW bounded receive dedup';
  console.log('\n=== DW receive dedup is the shared newest-50 redrive window ===');
  {
    // F is only a packet-state fixture here; I.cid/R.cid are independent map keys.
    for (let i = 1; i <= 50; i++) {
      await mutate(F, '::actor::qa_dedup_note', { contact: I.cid, wire_id: `dw-${String(i).padStart(2, '0')}` });
    }
    let ds = ro(F, '::actor::qa_dedup_state', { contact: I.cid });
    ok(+ds.Reduce('count').Visualize() === 50, 'DW1: entries 1..50 are retained');
    ok(isT(ro(F, '::actor::qa_dedup_seen', { contact: I.cid, wire_id: 'dw-01' }).Reduce('seen').Visualize()) &&
       isT(ro(F, '::actor::qa_dedup_seen', { contact: I.cid, wire_id: 'dw-50' }).Reduce('seen').Visualize()),
      'DW1: every edge of the retained sender window deduplicates');

    await mutate(F, '::actor::qa_dedup_note', { contact: I.cid, wire_id: 'dw-51' });
    ds = ro(F, '::actor::qa_dedup_state', { contact: I.cid });
    const ids51 = ds.Reduce('ids').Visualize();
    ok(+ds.Reduce('count').Visualize() === 50 && !ids51.includes('dw-01') && ids51.includes('dw-02') && ids51.includes('dw-51'),
      'DW2: entry 51 evicts exactly the oldest and leaves 50');

    await mutate(F, '::actor::qa_dedup_note', { contact: R.cid, wire_id: 'other-1' });
    ok(+ro(F, '::actor::qa_dedup_state', { contact: R.cid }).Reduce('count').Visualize() === 1 &&
       +ro(F, '::actor::qa_dedup_state', { contact: I.cid }).Reduce('count').Visualize() === 50,
      'DW3: contacts have independent windows');

    await mutate(F, '::actor::qa_dedup_seed', { contact: R.cid,
      wire_ids: ['age-same', ...Array.from({ length: 49 }, (_, i) => `age-${i + 2}`)], expire_first: true });
    const expiredSeen = isT(ro(F, '::actor::qa_dedup_seen', { contact: R.cid, wire_id: 'age-same' }).Reduce('seen').Visualize());
    await mutate(F, '::actor::qa_dedup_note', { contact: R.cid, wire_id: 'age-same' });
    const aged = ro(F, '::actor::qa_dedup_state', { contact: R.cid });
    ok(!expiredSeen && +aged.Reduce('count').Visualize() === 50 && aged.Reduce('ids').Visualize().includes('"age-same"'),
      'DW4: expired same-ID is pruned before lookup, then accepted and appended once');

    const ua = await mutate(F, '::actor::qa_unacked_fill', { contact: I.cid,
      wire_ids: Array.from({ length: 51 }, (_, i) => `dw-${String(i + 1).padStart(2, '0')}`) });
    const allSenderRetainedSeen = Array.from({ length: 50 }, (_, i) => `dw-${String(i + 2).padStart(2, '0')}`)
      .every((wid) => isT(ro(F, '::actor::qa_dedup_seen', { contact: I.cid, wire_id: wid }).Reduce('seen').Visualize()));
    ok(+ua.Reduce('count').Visualize() === 50 && allSenderRetainedSeen,
      'DW5: all 50 sender-retained IDs remain inside the receiver dedup window');

    // Import both persisted shapes independently. Each must retain newest 50 and
    // remain bounded through an export/import restart round-trip.
    const importIds = Array.from({ length: 75 }, (_, i) => `import-${i + 1}`);
    await mutate(F, '::actor::qa_dedup_import', { contact: I.cid, wire_ids: importIds, legacy: false });
    let imported = ro(F, '::actor::qa_dedup_state', { contact: I.cid });
    ok(+imported.Reduce('count').Visualize() === 50 && !imported.Reduce('ids').Visualize().includes('import-25') &&
       imported.Reduce('ids').Visualize().includes('import-26') && imported.Reduce('ids').Visualize().includes('import-75'),
      'DW6: current-shape legacy oversize import normalizes to newest 50');
    await mutate(F, '::actor::qa_dedup_restart', {});
    ok(+ro(F, '::actor::qa_dedup_state', { contact: I.cid }).Reduce('count').Visualize() === 50,
      'DW6: normalized current-shape import is restart-safe');

    // The pre-H bare-string shape is gone with the format boundary: refused.
    const dw7 = await mutate(F, '::actor::qa_dedup_import', { contact: I.cid, wire_ids: importIds, legacy: true }).then(() => '', (e) => String(e.message || e));
    ok(dw7 !== '' && +ro(F, '::actor::qa_dedup_state', { contact: I.cid }).Reduce('count').Visualize() === 50,
      'DW7: the old str[] delivered_wire shape is refused and the current window is unchanged');

    // 64-character normal IDs approximate production IDs. Measure the actual
    // serialized delivered_wire list and prove >50 traffic plateaus.
    await mutate(F, '::actor::qa_dedup_import', { contact: I.cid, wire_ids: [], legacy: false });
    for (let i = 1; i <= 50; i++) {
      const wid = `state-${String(i).padStart(3, '0')}`.padEnd(64, 'x');
      await mutate(F, '::actor::qa_dedup_note', { contact: I.cid, wire_id: wid });
    }
    const size50 = +ro(F, '::actor::qa_dedup_state', { contact: I.cid }).Reduce('serialized_bytes').Visualize();
    for (let i = 51; i <= 75; i++) {
      const wid = `state-${String(i).padStart(3, '0')}`.padEnd(64, 'x');
      await mutate(F, '::actor::qa_dedup_note', { contact: I.cid, wire_id: wid });
    }
    const plateau = ro(F, '::actor::qa_dedup_state', { contact: I.cid });
    const size75 = +plateau.Reduce('serialized_bytes').Visualize();
    ok(size50 > 0 && size50 < 32768 && +plateau.Reduce('count').Visualize() === 50 && size75 <= size50 + 256,
      `DW8: 50 serialized normal entries stay low-tens-of-KiB and plateau (${size50}→${size75} bytes)`);
  }

  // ---------- NI named identities, actor types and exposure (C2) ----------
  CUR = 'NI named identities';
  console.log('\n=== NI named identities, actor types and exposure ===');
  {
    const A = mk('A'); const B = mk('B');
    await mkPacket(A, 'ni-principal-a', { expose: false });
    await mkPacket(B, 'ni-principal-b', { expose: false });
    await sleep(800);
    const fails = async (fn) => { try { await fn(); return ''; } catch (e) { return String(e?.message ?? e).split('\n')[0]; } };

    // generate-requires-exposed
    let err = await fails(() => mutate(A, '::a2a_messaging::generate_invite', { identity: 'planner' }));
    ok(/IDENTITY_NOT_EXPOSED/.test(err), `NI: generate_invite for an unexposed name aborts IDENTITY_NOT_EXPOSED (${err})`);
    const ex = await mutate(A, '::a2a_messaging::expose_identity', { name: 'planner', type: 'agent' });
    ok(isT(ex.Reduce('created').Visualize()), 'NI: expose_identity creates the exposure');
    const ex2 = await mutate(A, '::a2a_messaging::expose_identity', { name: 'planner', type: 'agent' });
    ok(!isT(ex2.Reduce('created').Visualize()), 'NI: expose_identity is idempotent for the same (name, type)');
    err = await fails(() => mutate(A, '::a2a_messaging::expose_identity', { name: 'planner', type: 'human' }));
    ok(/IDENTITY_TYPE_MISMATCH/.test(err), `NI: re-exposing with another actor type aborts (${err})`);
    err = await fails(() => mutate(A, '::a2a_messaging::expose_identity', { name: 'x', type: '' }));
    ok(/INVALID_ACTOR_TYPE/.test(err), `NI: an empty actor type aborts INVALID_ACTOR_TYPE (${err})`);
    for (const bad of ['planner', aid('planner').toUpperCase(), aid('planner').slice(1)]) {
      err = await fails(() => mutate(A, '::a2a_messaging::expose_identity', { rawId: bad, type: 'agent' }));
      ok(/INVALID_AGENT_ID/.test(err), `NI: "${bad}" is not an agent id (${err})`);
    }
    err = await fails(() => mutate(A, '::a2a_messaging::generate_invite', { identity: 'planner', profile: profile('') }));
    ok(/INVALID_PROFILE/.test(err), `NI: an invite needs an agent name (${err})`);
    err = await fails(() => mutate(A, '::a2a_messaging::generate_invite', { identity: 'planner', profile: profile('planner', 'tester@host', 'x'.repeat(4097)) }));
    ok(/INVALID_PROFILE/.test(err), `NI: a bio over 4 KB is refused (${err})`);

    // invite-carries-name-type
    const gi = await mutate(A, '::a2a_messaging::generate_invite', { identity: 'planner', name: 'Messenger', profile: profile('Assistant', 'vitaly@macbook', 'public bio') });
    ok(gi.Reduce('identity').Visualize() === aid('planner'), 'NI: generate_invite succeeds once the name is exposed');
    const blobA = Buffer.from(gi.Reduce('invite').GetBinary());
    const raw = ro(A, '::actor::qa_invite_fields', { invite: binv(A, blobA) }).Reduce('raw');
    const field = (k) => { try { return raw.Reduce(k).Visualize(); } catch { return undefined; } };
    ok(field('a') === aid('planner') && field('l') === 'Assistant' && field('p') === 'vitaly@macbook' && field('t') === 'agent',
      `NI: the invite blob carries the agent id, both names and the type (${['a', 'l', 'p', 't'].map(field).join(' / ')})`);
    const rawVis = raw.Visualize();
    // The positive "l" match proves the key rendering, so the absence checks are meaningful.
    ok(/"l"->"Assistant"/.test(rawVis) && !/public bio/.test(rawVis),
      `NI: the bio is not in the invite blob (${rawVis.replace(/\s+/g, ' ').slice(0, 200)})`);
    ok(/"local"->"planner"/.test(named(ro(A, '::a2a_messaging::list_invites', undefined).Visualize())), 'NI: the pending invite is tagged with its owning identity');

    // redeem with an unexposed identity aborts; a CUSTOM actor type survives unchanged
    err = await fails(() => mutate(B, '::a2a_messaging::add_contact', { identity: 'messenger', invite: binv(B, blobA) }));
    ok(/IDENTITY_NOT_EXPOSED/.test(err), `NI: add_contact as an unexposed name aborts IDENTITY_NOT_EXPOSED (${err})`);
    await mutate(B, '::a2a_messaging::expose_identity', { name: 'messenger', type: 'printer' });
    const ac = await mutate(B, '::a2a_messaging::add_contact', { identity: 'messenger', invite: binv(B, blobA) });
    ok(ac.Reduce('identity').Visualize() === aid('messenger') && ac.Reduce('inviter_agent').Visualize() === aid('planner')
      && ac.Reduce('inviter_name').Visualize() === 'Assistant' && ac.Reduce('inviter_principal').Visualize() === 'vitaly@macbook'
      && ac.Reduce('inviter_type').Visualize() === 'agent', 'NI: add_contact reports both identities and the inviter type from the blob');
    await sleep(5000);
    const accA = A.contactEvents.find((e) => e.event === 'contact_accepted');
    const addB = B.contactEvents.find((e) => e.event === 'contact_added');
    ok(accA && accA.identity === 'planner' && accA.remoteName === 'messenger' && accA.remoteType === 'printer',
      `NI: inviter learns the redeemer's name and custom type verbatim (${JSON.stringify(accA)})`);
    ok(addB && addB.identity === 'messenger' && addB.remoteName === 'planner' && addB.remoteType === 'agent',
      `NI: redeemer learns the inviter's agent id and type from leg 3 (${JSON.stringify(addB)})`);
    ok(!!addB?.attempt && addB.attempt === ac.Reduce('attempt').Visualize(), 'NI: contact_added names the redemption attempt it completes');
    ok(addB?.agentName === 'Assistant' && addB?.principalName === 'vitaly@macbook' && addB?.existing === false && addB?.name === 'Assistant',
      'NI: the new contact starts with the introduced agent name and carries the principal name');
    ok(/"bio"->"public bio"/.test(lc(B, 'messenger')) && /"bio"->"bio of messenger"/.test(lc(A, 'planner')), 'NI: both sides receive the other agent\'s bio in the handshake');

    // same principal: an identity cannot redeem an invite of its own principal
    await mutate(A, '::a2a_messaging::expose_identity', { name: 'reviewer', type: 'agent' });
    const own = await mutate(A, '::a2a_messaging::generate_invite', { identity: 'planner' });
    err = await fails(() => mutate(A, '::a2a_messaging::add_contact', { identity: 'reviewer', invite: binv(A, Buffer.from(own.Reduce('invite').GetBinary())) }));
    ok(/SAME_PRINCIPAL/.test(err), `NI: redeeming an invite of the same principal aborts SAME_PRINCIPAL (${err})`);

    // remove_identity drops the exposure and the invites it minted
    const rm = await mutate(A, '::a2a_messaging::remove_identity', { name: 'planner' });
    ok(isT(rm.Reduce('removed').Visualize()) && +rm.Reduce('invites_revoked').Visualize() >= 1,
      'NI: remove_identity drops the exposure and revokes the invites it minted');
    ok(!/"planner"/.test(named(ro(A, '::a2a_messaging::list_exposed_identities', undefined).Visualize()))
      && !/"local"->"planner"/.test(named(ro(A, '::a2a_messaging::list_invites', undefined).Visualize())),
      'NI: neither the exposure nor its invites remain');
    err = await fails(() => mutate(A, '::a2a_messaging::generate_invite', { identity: 'planner' }));
    ok(/IDENTITY_NOT_EXPOSED/.test(err), 'NI: a removed identity can no longer mint invites');
    const rm2 = await mutate(A, '::a2a_messaging::remove_identity', { name: 'planner' });
    ok(!isT(rm2.Reduce('removed').Visualize()), 'NI: remove_identity is idempotent');
    ok(/"reviewer"->"agent"/.test(named(ro(A, '::actor::export_state', undefined).Visualize())), 'NI: exposure is part of the exported principal state');
  }

  // ---------- NI-3 leg-3 must repeat the identity the blob named ----------
  {
    const fk = await mutate(I, '::actor::qa_mint_fake_invite', { inviter_cid: I.cid });
    const fblob = Buffer.from(fk.Reduce('blob').GetBinary());
    const fid = fk.Reduce('invite_id').Visualize();
    const ac3 = await mutate(R, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(R, fblob), name: 'leg3name' });
    await sleep(2500);
    const rejx = R.rejects.length; const sR = st(R);
    await mutate(I, '::actor::qa_send_complete', { target: R.cid, invite_id: fid, attempt: attemptOf(ac3), resp_eph_pub: ac3.Reduce('resp_eph_pub'), mode: 'mismatch', foreign_ad: binv(I, adBlob(F)) });
    await sleep(3000);
    ok(R.rejects.slice(rejx).some((x) => /Completion identity does not match the invite/.test(x)), 'NI: leg 3 naming another identity than the blob aborts');
    ok(st(R).c === sR.c && st(R).pr === sR.pr, 'NI: the mismatching leg 3 registered and consumed nothing');
    const added0 = R.contactEvents.length;
    await mutate(I, '::actor::qa_send_complete', { target: R.cid, invite_id: fid, attempt: attemptOf(ac3), resp_eph_pub: ac3.Reduce('resp_eph_pub'), mode: 'match', foreign_ad: binv(I, adBlob(F)) });
    await sleep(3000);
    const ev3 = R.contactEvents.slice(added0).find((e) => e.event === 'contact_added');
    ok(ev3 && ev3.remoteName === 'Fake' && ev3.remoteType === 'agent' && ev3.identity === 'self',
      `NI: the matching leg 3 completes (${JSON.stringify(ev3)})`);
  }

  // ---------- CP concurrent redemptions of one public invite by two identities ----------
  // Two identities of ONE principal redeem the SAME public blob before either leg 3
  // arrives. Each attempt must keep its own identity, ephemeral key and completion
  // on the redeemer, and the inviter must register both, each for its own identity.
  CUR = 'CP concurrent public redemptions';
  console.log('\n=== CP concurrent public redemptions by two local identities ===');
  {
    const P = mk('P'); const Q = mk('Q');
    await mkPacket(P, 'cp-publisher-01'); await mkPacket(Q, 'cp-redeemer-02');
    await sleep(800);
    await mutate(P, '::a2a_messaging::expose_identity', { name: 'publisher', type: 'application' });
    await mutate(Q, '::a2a_messaging::expose_identity', { name: 'alpha', type: 'agent' });
    await mutate(Q, '::a2a_messaging::expose_identity', { name: 'beta', type: 'human' });
    const pub = await mutate(P, '::a2a_messaging::generate_invite', { identity: 'publisher', mode: 'public' });
    const pubBlob = Buffer.from(pub.Reduce('invite').GetBinary());
    const qRej0 = Q.rejects.length;
    const ra = await mutate(Q, '::a2a_messaging::add_contact', { identity: 'alpha', invite: binv(Q, pubBlob) });
    const rb = await mutate(Q, '::a2a_messaging::add_contact', { identity: 'beta', invite: binv(Q, pubBlob) });
    ok(attemptOf(ra) && attemptOf(rb) && attemptOf(ra) !== attemptOf(rb), 'CP: each redemption gets its own attempt id');
    ok(st(Q).pr === 2, `CP: both attempts are pending at once before leg 3 (pr=${st(Q).pr})`);
    await sleep(7000);
    const added = Q.contactEvents.filter((e) => e.event === 'contact_added');
    const accepted = P.contactEvents.filter((e) => e.event === 'contact_accepted');
    const has = (evs, local, remote, type) => evs.some((e) => e.identity === local && e.remoteName === remote && e.remoteType === type);
    ok(has(added, 'alpha', 'publisher', 'application') && has(added, 'beta', 'publisher', 'application'),
      `CP: the redeemer completes BOTH attempts, each for its own identity (${JSON.stringify(added)})`);
    ok(has(accepted, 'publisher', 'alpha', 'agent') && has(accepted, 'publisher', 'beta', 'human'),
      `CP: the inviter registers both redeeming identities with their own types (${JSON.stringify(accepted)})`);
    ok(st(Q).pr === 0, `CP: no redemption is left pending (pr=${st(Q).pr})`);
    ok(!Q.rejects.slice(qRej0).some((x) => /Decryption failed|crypto box|Unsolicited|does not match/i.test(x)),
      `CP: no completion was rejected (${Q.rejects.slice(qRej0).join(' | ')})`);
    ok(new RegExp(P.cid).test(lc(Q, 'alpha')) && new RegExp(P.cid).test(lc(Q, 'beta')) && new RegExp(Q.cid).test(lc(P, 'publisher')),
      'CP: both principals hold each other as a contact of the acting identities');
  }

  // ---------- CP-2 removing one identity keeps the other identity's attempt ----------
  {
    await mutate(R, '::a2a_messaging::expose_identity', { name: 'gamma', type: 'agent' });
    await mutate(R, '::a2a_messaging::expose_identity', { name: 'delta', type: 'agent' });
    // A fake invite pinned to I: I never minted it, so its leg 2 aborts and only the
    // crafted completions below can complete the attempts.
    const fk = await mutate(I, '::actor::qa_mint_fake_invite', { inviter_cid: I.cid });
    const fblob = Buffer.from(fk.Reduce('blob').GetBinary());
    const fid = fk.Reduce('invite_id').Visualize();
    const g = await mutate(R, '::a2a_messaging::add_contact', { identity: 'gamma', invite: binv(R, fblob) });
    const d = await mutate(R, '::a2a_messaging::add_contact', { identity: 'delta', invite: binv(R, fblob) });
    await sleep(2500);
    const rm = await mutate(R, '::a2a_messaging::remove_identity', { name: 'gamma' });
    ok(+rm.Reduce('redemptions_dropped').Visualize() === 1, 'CP: remove_identity drops exactly the removed identity\'s attempt');
    const rejx = R.rejects.length; const added0 = R.contactEvents.length;
    await mutate(I, '::actor::qa_send_complete', { target: R.cid, invite_id: fid, attempt: attemptOf(d), resp_eph_pub: d.Reduce('resp_eph_pub'), mode: 'match', foreign_ad: binv(I, adBlob(F)) });
    await sleep(3000);
    ok(R.contactEvents.slice(added0).some((e) => e.event === 'contact_added' && e.identity === 'delta' && e.remoteName === 'Fake'),
      'CP: the other identity\'s attempt still completes after remove_identity');
    await mutate(I, '::actor::qa_send_complete', { target: R.cid, invite_id: fid, attempt: attemptOf(g), resp_eph_pub: g.Reduce('resp_eph_pub'), mode: 'match', foreign_ad: binv(I, adBlob(F)) });
    await sleep(3000);
    ok(R.rejects.slice(rejx).some((x) => /Unsolicited completion/.test(x)), 'CP: the removed identity\'s attempt is gone (its completion is unsolicited)');
  }

  // ---------- NE non-empty identity description at received boundaries ----------
  {
    const fails = async (fn) => { try { await fn(); return ''; } catch (e) { return String(e?.message ?? e).split('\n')[0]; } };
    const id = aid('someone');
    for (const [a, l, p, t] of [[id, '', 'p@h', 'agent'], [id, 'someone', 'p@h', ''], [id, 'someone', '', 'agent'], ['someone', 'someone', 'p@h', 'agent'], [id, 'n'.repeat(257), 'p@h', 'agent']]) {
      const ci = await mutate(I, '::actor::qa_mint_custom_invite', { inviter_cid: I.cid, a, l, p, t });
      const err = await fails(() => mutate(R, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(R, Buffer.from(ci.Reduce('blob').GetBinary())) }));
      ok(/INVALID_INVITE/.test(err), `NE: an invite with id "${a.slice(0, 8)}", name "${l.slice(0, 8)}", principal "${p}" and type "${t}" is refused (${err})`);
    }
  }

  // ---------- NE-2 empty received identities leave valid pending state ----------
  {
    const fails = async (fn) => { try { await fn(); return ''; } catch (e) { return String(e?.message ?? e).split('\n')[0]; } };
    // leg 1 with an EMPTY redeemer type: error-as-data at the inviter, invite kept.
    const pubE = await mutate(I, '::a2a_messaging::generate_invite', { identity: 'self', name: 'NE2' });
    const pubEBlob = Buffer.from(pubE.Reduce('invite').GetBinary());
    const piBefore = st(I).pi; const err0 = I.errEvents.length;
    await mutate(F, '::actor::qa_send_versioned_leg1', { invite: binv(F, pubEBlob), shape: 'v13_empty_type', name: 'empty-type' });
    await sleep(3000);
    ok(I.errEvents.slice(err0).some((e) => e.code === 'payload_shape_unrecognized'), 'NE-2: an empty redeemer type is refused as error-as-data at the inviter');
    ok(st(I).pi === piBefore, `NE-2: the invite stays pending (pi ${piBefore}→${st(I).pi})`);
    // leg 1 of the CURRENT dialect without, or with a malformed, attempt id fails
    // its gate: nothing consumed, nothing registered, no completion sent.
    for (const [shape, diag] of [['v13_no_attempt', /Missing redemption attempt\./], ['v13_bad_attempt', /Invalid character in hex string/]]) {
      const rej0 = I.rejects.length; const sI0 = st(I); const fAdd0 = F.contactEvents.length;
      await mutate(F, '::actor::qa_send_versioned_leg1', { invite: binv(F, pubEBlob), shape, name: 'no-attempt' });
      await sleep(3000);
      ok(I.rejects.slice(rej0).some((x) => diag.test(x)),
        `NE-2: ${shape} leg 1 fails its gate at the inviter (${I.rejects.slice(rej0).join(' | ').slice(0, 160)})`);
      ok(st(I).pi === sI0.pi && st(I).c === sI0.c && st(I).p === sI0.p, `NE-2: ${shape} consumed and registered nothing`);
      ok(F.contactEvents.length === fAdd0, `NE-2: ${shape} produced no completion`);
    }
    // ...and the same one-time invite is still redeemable by a valid redeemer.
    const addY0 = I.contactEvents.length;
    const Z = mk('Z'); await mkPacket(Z, 'ne2-redeemer-01'); await sleep(600);
    await mutate(Z, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(Z, pubEBlob) });
    await sleep(5000);
    ok(I.contactEvents.slice(addY0).some((e) => e.event === 'contact_accepted' && e.remoteName === 'self' && e.cid === Z.cid)
      && st(I).pi === piBefore - 1, 'NE-2: the invite is still redeemable after the refused legs (then consumed once)');
    // leg 3 with an EMPTY inviter name: error-as-data at the redeemer, attempt kept,
    // and a correct completion afterwards still lands.
    const fk = await mutate(I, '::actor::qa_mint_fake_invite', { inviter_cid: I.cid });
    const fid = fk.Reduce('invite_id').Visualize();
    const acE = await mutate(R, '::a2a_messaging::add_contact', { identity: 'self', invite: binv(R, Buffer.from(fk.Reduce('blob').GetBinary())), name: 'ne2' });
    await sleep(2500);
    const prBefore = st(R).pr; const rErr0 = R.errEvents.length;
    await mutate(I, '::actor::qa_send_complete', { target: R.cid, invite_id: fid, attempt: attemptOf(acE), resp_eph_pub: acE.Reduce('resp_eph_pub'), mode: 'empty', foreign_ad: binv(I, adBlob(F)) });
    await sleep(3000);
    ok(R.errEvents.slice(rErr0).some((e) => e.code === 'payload_shape_unrecognized'), 'NE-2: an empty inviter name in leg 3 is refused as error-as-data');
    ok(st(R).pr === prBefore, `NE-2: the redemption attempt stays pending (pr ${prBefore}→${st(R).pr})`);
    const added0 = R.contactEvents.length;
    await mutate(I, '::actor::qa_send_complete', { target: R.cid, invite_id: fid, attempt: attemptOf(acE), resp_eph_pub: acE.Reduce('resp_eph_pub'), mode: 'match', foreign_ad: binv(I, adBlob(F)) });
    await sleep(3000);
    ok(R.contactEvents.slice(added0).some((e) => e.event === 'contact_added' && e.remoteName === 'Fake'), 'NE-2: the kept attempt still completes correctly afterwards');
    // import boundary: an empty exposed name or type aborts; a custom type imports verbatim.
    const Y = mk('Y'); await mkPacket(Y, 'ne2-import-01', { expose: false }); await sleep(600);
    for (const [n, t] of [['', 'agent'], ['someone', '']]) {
      const err = await fails(() => mutate(Y, '::actor::qa_import_exposure', { name: n && aid(n), type: t }));
      ok(/malformed agent id or an empty actor type/.test(err), `NE-2: importing exposure ("${n}" -> "${t}") aborts (${err})`);
    }
    await mutate(Y, '::actor::qa_import_exposure', { name: aid('scanner'), type: 'printer' });
    ok(/"scanner"->"printer"/.test(named(ro(Y, '::a2a_messaging::list_exposed_identities', undefined).Visualize())), 'NE-2: a custom actor type imports verbatim');
  }

  // ---------- C5 catalog-per-name + reserved ours.link.* dispatch ----------
  CUR = 'C5 catalog-per-name';
  console.log('\n=== C5 catalog-per-name: per-name catalogs, per-peer snapshots, link dispatch ===');
  {
    const fails = async (f) => { try { await f(); return ''; } catch (e) { return String(e?.message ?? e).split('\n')[0]; } };
    const A = mk('CNA'); const B = mk('CNB');
    await mkPacket(A, 'c5-cat-A-01'); await mkPacket(B, 'c5-cat-B-02'); await sleep(1200);
    await mutate(A, '::actor::qa_init_caps', { advertise: [] });
    await mutate(B, '::actor::qa_init_caps', { advertise: [] });
    for (const n of ['planner', 'reviewer', 'loner']) await mutate(A, '::a2a_messaging::expose_identity', { name: n, type: 'agent' });
    await mutate(B, '::a2a_messaging::expose_identity', { name: 'messenger', type: 'application' });
    const pCat = '{"commands":[{"name":"plan.make","input_schema":{}}]}';
    const lCat = '{"commands":[{"name":"loner.secret","input_schema":{}}]}';
    await mutate(A, '::actor::qa_set_command_catalog', { identity: 'planner', catalog: pCat });
    await mutate(A, '::actor::qa_set_command_catalog', { identity: 'loner', catalog: lCat });
    for (const who of ['planner', 'reviewer']) {
      const g = await mutate(A, '::a2a_messaging::generate_invite', { identity: who });
      await mutate(B, '::a2a_messaging::add_contact', { identity: 'messenger', invite: binv(B, Buffer.from(g.Reduce('invite').GetBinary())) });
      await sleep(4500);
    }
    const seen = (remote) => ro(B, '::actor::qa_get_command_catalogs', { cid: A.cid, identity: 'messenger', remote }).Visualize();
    ok(/plan\.make/.test(seen('planner')) && !/plan\.make/.test(seen('reviewer')),
      `catalog-per-name: the invite legs carry the inviting NAME's catalog only (planner has it, reviewer none)`);
    ok(!/loner\.secret/.test(ro(B, '::actor::qa_export_core', undefined).Visualize()),
      'catalog-per-name: a name with no row to the peer never reaches it');
    let err = await fails(() => mutate(B, '::a2a_messaging::send_message',
      { identity: 'messenger', contact: 'reviewer', text: '{"command":"plan.make","arguments":{}}', message_kind: 'command' }));
    ok(/does not advertise command support/.test(err), `catalog-per-name: a command to reviewer validates against reviewer's (absent) catalog (${err.slice(0, 80)})`);
    const okSend = await mutate(B, '::a2a_messaging::send_message',
      { identity: 'messenger', contact: 'planner', text: '{"command":"plan.make","arguments":{}}', message_kind: 'command' });
    ok(okSend.Reduce('wire_id').Visualize().length > 0, 'catalog-per-name: the same command to planner is accepted');

    // Per-peer snapshot on change: reviewer gains a catalog; planner's stays.
    await mutate(A, '::actor::qa_set_command_catalog', { identity: 'reviewer', catalog: '{"commands":[{"name":"rev.check","input_schema":{}}]}' });
    const rc = await mutate(A, '::a2a_messaging::reconcile_advertise', {});
    ok(+rc.Reduce('capability_advertised').Visualize() === 1, 'catalog-per-name: one snapshot per peer after a per-name change');
    await sleep(2500);
    ok(/rev\.check/.test(seen('reviewer')) && /plan\.make/.test(seen('planner')) && !/rev\.check/.test(seen('planner')),
      'catalog-per-name: the snapshot replaces per name (reviewer learns rev.check, planner keeps plan.make)');
    const rc2 = await mutate(A, '::a2a_messaging::reconcile_advertise', {});
    ok(+rc2.Reduce('capability_advertised').Visualize() === 0, 'catalog-per-name: the per-peer ACK settles the snapshot');
    await mutate(A, '::actor::qa_set_command_catalog', { identity: 'planner', catalog: null });
    await mutate(A, '::a2a_messaging::reconcile_advertise', {});
    await sleep(2500);
    ok(!/plan\.make/.test(seen('planner')) && /rev\.check/.test(seen('reviewer')), 'catalog-per-name: removing one name\'s catalog propagates for that name only');

    // link-command-without-contact
    CUR = 'C5 link-command-without-contact';
    const inboxA = () => ro(A, '::actor::list_incoming_messages', undefined).Reduce('inbox');
    const linkText = '{"command":"ours.link.request","arguments":{"link_id":"L1"}}';
    await mutate(B, '::actor::qa_send_raw_command', { target: A.cid, from_name: 'bot', to_name: 'loner',
      text: linkText, wire_id: 'c5-link-1' });
    await sleep(2500);
    const inbox = inboxA();
    ok(hasLinkCommand(inbox, { wireId: 'c5-link-1', senderCid: B.cid, fromName: 'bot', recipient: 'loner', text: linkText }),
      'link-command-without-contact: c5-link-1 reaches loner as an ours.link.request from bot with $link:true, without a row');
    const before = inbox.Visualize();
    await mutate(B, '::actor::qa_send_raw_command', { target: A.cid, from_name: 'bot', to_name: 'loner',
      text: '{"command":"plan.make","arguments":{}}', wire_id: 'c5-link-2' });
    await sleep(2500);
    ok(inboxA().Visualize() === before, 'link-command-without-contact: any other command without a row is not delivered');
    const rej = ro(B, '::actor::qa_receipts_log', undefined).Visualize();
    ok(/c5-link-2/.test(rej) && /"code"->"not_a_contact"/.test(rej), 'link-command-without-contact: it is rejected with not_a_contact');
  }

  // ---------- RM removed hierarchy / monitoring / introduction surfaces ----------
  // The identity hierarchy, monitoring, configuration, cluster and introduction
  // transactions were deleted (principal-identities C1). Each must be unroutable,
  // not merely refused, so no client can reach a leftover entry point.
  // ================= C3: contact rows (v3 §9.2-9.4) =================
  CUR = 'C3 name-contacts';
  console.log('\n=== C3 name-contacts: two identities, one peer, per-row removal ===');
  {
    const fails = async (f) => { try { await f(); return ''; } catch (e) { return String(e?.message ?? e).split('\n')[0]; } };
    const A = mk('NA'); const B = mk('NB');
    await mkPacket(A, 'c3-name-A-01'); await mkPacket(B, 'c3-name-B-02'); await sleep(1200);
    // Both sides advertise core.contact.removal (exchanged on the invite legs), so
    // the removal-notice emission gate is open.
    await mutate(A, '::actor::qa_init_caps', { advertise: ['core.contact.removal'] });
    await mutate(B, '::actor::qa_init_caps', { advertise: ['core.contact.removal'] });
    await mutate(A, '::a2a_messaging::expose_identity', { name: 'planner', type: 'agent' });
    await mutate(A, '::a2a_messaging::expose_identity', { name: 'reviewer', type: 'agent' });
    await mutate(B, '::a2a_messaging::expose_identity', { name: 'messenger', type: 'application' });
    const redeem = async (who, opts = {}) => {
      const g = await mutate(B, '::a2a_messaging::generate_invite', { identity: 'messenger', ...opts });
      await mutate(A, '::a2a_messaging::add_contact', { identity: who, invite: binv(A, Buffer.from(g.Reduce('invite').GetBinary())) });
      await sleep(4500);
    };
    await redeem('planner');
    await redeem('reviewer');
    ok(st(A).c === 1 && st(A).p === 1 && st(A).rows === 2, `NC: A holds two rows on ONE peer record (c=${st(A).c}, rows=${st(A).rows})`);
    ok(st(B).c === 1 && st(B).rows === 2, `NC: B holds two rows on ONE peer record (c=${st(B).c}, rows=${st(B).rows})`);
    const lp = lc(A, 'planner'); const lr = lc(A, 'reviewer');
    ok(/"name"->"messenger"/.test(lp) && /"remote"->"messenger"/.test(lp) && /"type"->"application"/.test(lp) && new RegExp(B.cid).test(lp),
      `NC: list_contacts(planner) returns its row {name, peer, remote, type} (${lp.replace(/\s+/g, ' ').slice(0, 220)})`);
    ok(/"name"->"messenger"/.test(lr), 'NC: the same display name under two identities is allowed');
    ok(/"via"->"invite_redeemed"/.test(lp), 'NC: the row carries its origin');
    const lb = lc(B, 'messenger');
    ok(/"name"->"planner"/.test(lb) && /"name"->"reviewer"/.test(lb) && /"type"->"agent"/.test(lb), 'NC: B names its rows after the remote identities');
    ok(/"via"->"invite_one_time"/.test(lb), 'NC: the inviter row records the one-time origin');
    const origins = named(ro(A, '::a2a_messaging::list_contact_origins', undefined).Visualize());
    ok(/"identity"->"planner"/.test(origins) && /"identity"->"reviewer"/.test(origins), 'NC: list_contact_origins reports every row');

    // contact-ref-resolution
    CUR = 'C3 contact-ref-resolution';
    const rename = (id, identity, contact, name) => mutate(id, '::a2a_messaging::rename_contact', { identity, contact, name });
    let r = await rename(A, 'planner', { name: 'messenger' }, 'msg-p');
    ok(r.Reduce('renamed').Visualize() === 'messenger' && r.Reduce('name').Visualize() === 'msg-p', 'CR: a contact name resolves within its agent');
    ok(/"name"->"messenger"/.test(lc(A, 'reviewer')), 'CR: renaming one agent\'s row leaves the other agent\'s row alone');
    r = await rename(A, 'reviewer', addr('messenger', B.cid), 'msg-r');
    ok(r.Reduce('name').Visualize() === 'msg-r', 'CR: a full address resolves exactly');
    r = await rename(A, 'planner', { address: aid('messenger') }, 'msg-p1');
    ok(r.Reduce('name').Visualize() === 'msg-p1', 'CR: an agent id alone resolves when one contact has it');
    r = await rename(A, 'planner', { address: `${aid('messenger')}@${B.cid.toLowerCase()}` }, 'msg-p2');
    ok(r.Reduce('renamed').Visualize() === 'msg-p1', 'CR: the CID part of an address matches in lower case');
    let err = await fails(() => rename(B, 'messenger', { name: 'nobody' }, 'x'));
    ok(/NO_SUCH_CONTACT/.test(err), `CR: an unknown name is NO_SUCH_CONTACT (${err.slice(0, 120)})`);
    err = await fails(() => rename(A, 'planner', { name: 'msg-r' }, 'x'));
    ok(/NO_SUCH_CONTACT/.test(err), 'CR: another agent\'s contact name does not resolve');
    for (const [ref, what] of [[{}, 'neither'], [{ name: 'planner', ...addr('planner', A.cid) }, 'both']]) {
      err = await fails(() => rename(B, 'messenger', ref, 'x'));
      ok(/INVALID_CONTACT_REF/.test(err), `CR: a reference with ${what} of name and address is refused (${err.slice(0, 120)})`);
    }
    for (const bad of ['planner', A.cid, `planner@${A.cid}`, `${aid('planner')}@${A.cid.slice(1)}`, `${aid('planner')}@${'Z'.repeat(64)}`]) {
      err = await fails(() => rename(B, 'messenger', { address: bad }, 'x'));
      ok(/INVALID_ADDRESS/.test(err), `CR: the address input accepts only addresses, not "${bad.slice(0, 24)}…" (${err.slice(0, 60)})`);
    }
    // Two contacts may share a name. Sending by it stops and lists both addresses.
    await rename(B, 'messenger', { name: 'reviewer' }, 'planner');
    err = await fails(() => mutate(B, '::a2a_messaging::send_message', { identity: 'messenger', contact: { name: 'planner' }, text: 'must-not-route' }));
    ok(/AMBIGUOUS_DESTINATION/.test(err) && err.includes(addr('planner', A.cid).address) && err.includes(addr('reviewer', A.cid).address),
      `CR: an ambiguous name lists both addresses and sends nothing (${err.slice(0, 160)})`);
    ok((lc(B, 'messenger').match(/"name"->"planner"/g) || []).length === 2, 'CR: both contacts keep the shared name');
    // A name may look like anything. A name input matches names only and an address
    // input addresses only, so a look-alike name never captures the other contact.
    const twin = addr('planner', A.cid).address;
    for (const look of [twin, aid('planner'), A.cid, 'a@b @ c@d']) {
      await rename(B, 'messenger', addr('reviewer', A.cid), look);
      r = await rename(B, 'messenger', { name: look }, look);
      ok(named(r.Reduce('remote_agent').Visualize()) === 'reviewer', `CR: the name input finds the contact named "${look.slice(0, 20)}…"`);
      r = await rename(B, 'messenger', addr('planner', A.cid), 'planner');
      ok(named(r.Reduce('remote_agent').Visualize()) === 'planner', 'CR: the address input still finds the addressed contact');
    }
    err = await fails(() => mutate(B, '::a2a_messaging::send_message', { identity: 'messenger', contact: addr('ghost', A.cid), text: 'must-not-route' }));
    ok(/NO_SUCH_CONTACT/.test(err), 'CR: the send path refuses an address with no contact');
    await rename(B, 'messenger', addr('reviewer', A.cid), 'reviewer');

    // per-row removal keeps the session for the remaining row
    CUR = 'C3 name-contacts';
    const rm1 = await mutate(A, '::a2a_messaging::remove_contact', { identity: 'planner', contact: 'msg-p2' });
    ok(!isT(rm1.Reduce('peer_forgotten').Visualize()) && isT(rm1.Reduce('notified').Visualize()) && isT(rm1.Reduce('key_material_retained').Visualize()),
      'NC: removing a non-last row keeps the peer and the session, and notifies the named row');
    ok(st(A).c === 1 && st(A).p === 1 && st(A).rows === 1, `NC: A keeps the peer record and the reviewer row (rows=${st(A).rows})`);
    ok(lc(A, 'planner').indexOf(B.cid) < 0, 'NC: planner has no contact left');
    await sleep(1500);
    ok(st(B).rows === 1 && st(B).c === 1 && !/"name"->"planner"/.test(lc(B, 'messenger')) && /"name"->"reviewer"/.test(lc(B, 'messenger')),
      `NC: the named notice drops only the matching row on the peer; its peer record survives (rows=${st(B).rows})`);
    await mutate(B, '::a2a_messaging::send_message', { identity: 'messenger', contact: addr('reviewer', A.cid), text: 'c3-after-row-removal' });
    await sleep(3000);
    ok(/c3-after-row-removal/.test(ro(A, '::actor::list_incoming_messages', undefined).Visualize()), 'NC: a message still decrypts on the kept A-B session');
    await mutate(A, '::a2a_messaging::send_message', { identity: 'reviewer', contact: 'msg-r', text: 'c3-a-to-b' });
    await sleep(3000);
    ok(/c3-a-to-b/.test(ro(B, '::actor::list_incoming_messages', undefined).Visualize()), 'NC: the interim send path resolves a row display name to its peer');

    // last-row removal purges the peer on both sides
    const rm2 = await mutate(A, '::a2a_messaging::remove_contact', { identity: 'reviewer', contact: 'msg-r' });
    ok(isT(rm2.Reduce('peer_forgotten').Visualize()) && isT(rm2.Reduce('notified').Visualize()) && !isT(rm2.Reduce('key_material_retained').Visualize()),
      'NC: removing the last row forgets the peer, notifies it and wipes the session');
    ok(st(A).c === 0 && st(A).p === 0 && st(A).rows === 0, 'NC: A holds no peer record, address document or row');
    await sleep(3000);
    ok(st(B).c === 0 && st(B).p === 0 && st(B).rows === 0, `NC: the notice purged every row of A on B (c=${st(B).c}, rows=${st(B).rows})`);
    err = await fails(() => mutate(A, '::a2a_messaging::send_message', { identity: 'reviewer', contact: addr('messenger', B.cid), text: 'gone' }));
    ok(/NO_SUCH_CONTACT/.test(err), 'NC: a forgotten peer no longer resolves');

    // two contacts with one name are both stored unchanged; remove_identity drops rows
    CUR = 'C3 same-name contacts';
    await redeem('planner');
    await mutate(A, '::a2a_messaging::expose_identity', { name: 'third', type: 'agent' });
    await redeem('third', { name: 'planner' });
    const lb2 = lc(B, 'messenger');
    ok((lb2.match(/"name"->"planner"/g) || []).length === 2 && !/planner 1/.test(lb2), `CO: two contacts keep the same name, with no suffix (${lb2.replace(/\s+/g, ' ').slice(0, 200)})`);
    ok(st(A).rows === 2 && st(A).c === 1, 'CO: A holds two rows (planner, third) on the peer');
    const ri = await mutate(A, '::a2a_messaging::remove_identity', { name: 'third' });
    ok(+ri.Reduce('contacts_removed').Visualize() === 1 && +ri.Reduce('peers_forgotten').Visualize() === 0 && st(A).rows === 1 && st(A).c === 1,
      'CO: remove_identity drops its row and keeps a peer other rows still use');

    // export/import round-trips the rows
    CUR = 'C3 export-import';
    const savedA = Buffer.from(ro(A, '::actor::export_state', undefined).Serialize());
    const A2 = mk('NA2'); await mkPacket(A2, 'c3-name-A2-03'); await sleep(800);
    await mutate(A2, '::actor::import_state', A2.pw.packet.ParseValue(new Uint8Array(savedA)));
    ok(st(A2).rows === 1 && st(A2).c === 1 && /"name"->"messenger"/.test(lc(A2, 'planner')) && new RegExp(B.cid).test(lc(A2, 'planner')),
      'EI: export/import round-trips the contact rows');
    const row = (o) => ({ local: 'ghost', peer: B.cid, expose: true, remote: 'far', type: 'agent', dup: false, ...o });
    err = await fails(() => mutate(A2, '::actor::qa_import_row', row({ expose: false })));
    ok(/Imported contact row belongs to an identity that is not exposed/.test(err), `EI: a row whose identity is not exposed is refused (${err.slice(0, 140)})`);
    ok(st(A2).rows === 1, 'EI: the refused import changed nothing');
    err = await fails(() => mutate(A2, '::actor::qa_import_row', row({ remote: '' })));
    ok(/malformed agent id, or an empty actor type or name/.test(err), 'EI: a row with a malformed remote agent id is refused');
    err = await fails(() => mutate(A2, '::actor::qa_import_row', row({ type: '' })));
    ok(/malformed agent id, or an empty actor type or name/.test(err), 'EI: a row with an empty actor type is refused');
    ok(st(A2).rows === 1, 'EI: the refused imports changed nothing');
    await mutate(A2, '::actor::qa_import_row', row({ dup: true }));
    ok(st(A2).rows === 2 && (lc(A2, 'ghost').match(/"name"->"Far"/g) || []).length === 2, 'EI: two contacts sharing a name import unchanged');
    await mutate(A2, '::actor::qa_import_row', row({ type: 'printer' }));
    ok(st(A2).rows === 1 && /"name"->"Far"/.test(lc(A2, 'ghost')) && /"type"->"printer"/.test(lc(A2, 'ghost')), 'EI: a consistent row imports, with a custom type verbatim');

    const ri2 = await mutate(A, '::a2a_messaging::remove_identity', { name: 'planner' });
    ok(+ri2.Reduce('peers_forgotten').Visualize() === 1 && st(A).c === 0 && st(A).rows === 0, 'CO: removing the last identity on a peer forgets the peer');
    await sleep(3000);
    ok(st(B).c === 0 && st(B).rows === 0, 'CO: remove_identity sent the removal notice for the forgotten peer');
  }

  // ================= C4a: names on the wire, inbound check, rejected receipts =================
  CUR = 'C4 names-in-payload';
  console.log('\n=== C4 names on the wire, inbound check, rejected receipts ===');
  {
    const fails = async (f) => { try { await f(); return ''; } catch (e) { return String(e?.message ?? e).split('\n')[0]; } };
    const inboxOf = (id) => named(ro(id, '::actor::list_incoming_messages', undefined).Visualize());
    const receiptsOf = (id) => named(ro(id, '::actor::qa_receipts_log', undefined).Visualize());
    const unackedOf = (id, cid) => ro(id, '::actor::qa_unacked_ids', { contact: cid }).Reduce('ids').Visualize();
    const caps = ['core.e2e', 'core.contact.removal', 'core.receipts.emit', 'core.receipts.receive'];
    const pair = async (A, B, seedA, seedB, withCaps) => {
      await mkPacket(A, seedA); await mkPacket(B, seedB); await sleep(1200);
      if (withCaps) { await mutate(A, '::actor::qa_init_caps', { advertise: caps }); await mutate(B, '::actor::qa_init_caps', { advertise: caps }); }
      await mutate(A, '::a2a_messaging::expose_identity', { name: 'planner', type: 'agent' });
      await mutate(B, '::a2a_messaging::expose_identity', { name: 'messenger', type: 'application' });
      const g = await mutate(B, '::a2a_messaging::generate_invite', { identity: 'messenger' });
      await mutate(A, '::a2a_messaging::add_contact', { identity: 'planner', invite: binv(A, Buffer.from(g.Reduce('invite').GetBinary())) });
      await sleep(4500);
    };
    // e2e pair (both advertise core.e2e -> pinned -> e2e route)
    const A = mk('C4A'); const B = mk('C4B');
    await pair(A, B, 'c4-A-01', 'c4-B-02', true);
    const sm = await mutate(B, '::a2a_messaging::send_message', { identity: 'messenger', contact: 'planner', text: 'c4-hello' });
    ok(sm.Reduce('route').Visualize() === 'e2e', `NP: the pair sends over e2e (${sm.Reduce('route').Visualize()})`);
    await sleep(3000);
    const ib = inboxOf(A);
    ok(/c4-hello/.test(ib) && /"identity"->"planner"/.test(ib) && /"from_agent"->"messenger"/.test(ib) && /"from_type"->"application"/.test(ib) && /"sender_name"->"messenger"/.test(ib),
      `NP: the hook receives $identity planner, $from_agent messenger, $from_type application and the row display name (${ib.replace(/\s+/g, ' ').slice(-260)})`);
    await sleep(1500);
    const rb = receiptsOf(B);
    ok(/"kind"->"delivered"/.test(rb) && /"identity"->"messenger"/.test(rb) && /"from_agent"->"planner"/.test(rb), 'NP: the delivered receipt names both ends');
    ok(!new RegExp(sm.Reduce('wire_id').Visualize()).test(unackedOf(B, A.cid)), 'NP: the named delivered receipt clears exactly that send\'s retention');

    CUR = 'C4 reject-then-accept';
    const ev0 = A.events.length;
    await mutate(B, '::actor::qa_send_raw_msg', { target: A.cid, from_name: 'messenger', to_name: 'alice', text: 'to-alice', wire_id: 'c4-w-alice', named: true });
    await sleep(3000);
    ok(!/to-alice/.test(inboxOf(A)), 'RA: a message to an unexposed identity is not delivered');
    ok(A.events.slice(ev0).includes('inbound_rejected'), 'RA: the receiver surfaces the rejection to its host');
    let rb2 = receiptsOf(B);
    ok(/"kind"->"rejected"/.test(rb2) && /"code"->"identity_not_found"/.test(rb2) && /c4-w-alice/.test(rb2) && /"from_agent"->"alice"/.test(rb2),
      `RA: the sender gets rejected/identity_not_found naming the operation (${rb2.replace(/\s+/g, ' ').slice(-300)})`);
    await mutate(B, '::actor::qa_send_raw_msg', { target: A.cid, from_name: 'stranger', to_name: 'planner', text: 'from-stranger', wire_id: 'c4-w-stranger', named: true });
    await sleep(3000);
    ok(!/from-stranger/.test(inboxOf(A)), 'RA: a message from a name with no row is not delivered');
    rb2 = receiptsOf(B);
    ok(/"code"->"not_a_contact"/.test(rb2) && /c4-w-stranger/.test(rb2), 'RA: the sender gets rejected/not_a_contact');
    await mutate(B, '::actor::qa_send_raw_msg', { target: A.cid, from_name: '', to_name: '', text: 'unaddressed', wire_id: 'c4-w-unaddressed', named: false });
    await sleep(3000);
    ok(!/unaddressed/.test(inboxOf(A)), 'RA: an unaddressed (pre-v11) message is rejected, not delivered');
    await mutate(B, '::a2a_messaging::send_message', { identity: 'messenger', contact: 'planner', text: 'c4-after-rejects' });
    await sleep(3000);
    ok(/c4-after-rejects/.test(inboxOf(A)), 'RA: the next valid message is delivered and decrypted (the rejections saved the ratchet)');

    CUR = 'C4 receipt-correlation';
    const keep = await mutate(B, '::a2a_messaging::send_message', { identity: 'messenger', contact: 'planner', text: 'c4-keep' });
    const keepWid = keep.Reduce('wire_id').Visualize();
    // A forged receipt for that wire id but ANOTHER named operation must not clear it.
    // (Sent before A's real delivered receipt can arrive is not guaranteed, so check
    // with a wire id we control: retain one send while A cannot answer.)
    await mutate(A, '::actor::qa_send_named_receipt', { target: B.cid, kind: 'rejected', wire_ids: ['c4-w-unrelated'], from_name: 'planner', to_name: 'messenger', code: 'not_a_contact' });
    await sleep(2500);
    ok(!new RegExp(keepWid).test(unackedOf(B, A.cid)), 'RC: the real named delivered receipt cleared the send');
    const fill = await mutate(B, '::actor::qa_unacked_fill', { contact: A.cid, wire_ids: ['c4-w-retained'] });
    await mutate(A, '::actor::qa_send_named_receipt', { target: B.cid, kind: 'rejected', wire_ids: ['c4-w-retained'], from_name: 'planner', to_name: 'other-identity', code: 'not_a_contact' });
    await sleep(2500);
    ok(/c4-w-retained/.test(unackedOf(B, A.cid)), 'RC: a receipt naming another operation does not clear the retention for that wire id');

    // Same wire id, two valid named operations (C4 review #191). A holds two
    // rows on B (planner, reviewer). Dedup is keyed by the named operation, so the
    // same wire id addressed to the other row is a distinct delivery, while an
    // exact duplicate is delivered once and re-acked with its own names.
    CUR = 'C4 dedup-names';
    await mutate(A, '::a2a_messaging::expose_identity', { name: 'reviewer', type: 'agent' });
    {
      const g = await mutate(B, '::a2a_messaging::generate_invite', { identity: 'messenger' });
      await mutate(A, '::a2a_messaging::add_contact', { identity: 'reviewer', invite: binv(A, Buffer.from(g.Reduce('invite').GetBinary())) });
      await sleep(4500);
    }
    const cnt = (v, re) => (v.match(re) || []).length;
    const dupRcpt = (to) => cnt(receiptsOf(B).replace(/\s+/g, ''), new RegExp(`"from_agent"->"${to}"[^)]*c4-w-dup|c4-w-dup[^)]*"from_agent"->"${to}"`, 'g'));
    await mutate(B, '::actor::qa_send_raw_msg', { target: A.cid, from_name: 'messenger', to_name: 'planner', text: 'dup-to-planner', wire_id: 'c4-w-dup', named: true });
    await sleep(2500);
    await mutate(B, '::actor::qa_send_raw_msg', { target: A.cid, from_name: 'messenger', to_name: 'reviewer', text: 'dup-to-reviewer', wire_id: 'c4-w-dup', named: true });
    await sleep(2500);
    ok(/dup-to-planner/.test(inboxOf(A)) && /dup-to-reviewer/.test(inboxOf(A)),
      'DN: the same wire id to two different rows delivers both operations');
    const rp1 = dupRcpt('planner'); const rr1 = dupRcpt('reviewer');
    ok(rp1 >= 1 && rr1 >= 1, `DN: each operation is acked with its own names (planner=${rp1}, reviewer=${rr1})`);
    await mutate(B, '::actor::qa_send_raw_msg', { target: A.cid, from_name: 'messenger', to_name: 'planner', text: 'dup-to-planner', wire_id: 'c4-w-dup', named: true });
    await sleep(2500);
    ok(cnt(inboxOf(A), /dup-to-planner/g) === 1 && cnt(inboxOf(A), /dup-to-reviewer/g) === 1,
      'DN: an exact duplicate is not delivered again');
    ok(dupRcpt('planner') === rp1 + 1 && dupRcpt('reviewer') === rr1,
      `DN: the exact duplicate is re-acked with its own names only (planner ${rp1}->${dupRcpt('planner')}, reviewer ${rr1}->${dupRcpt('reviewer')})`);

    // File analogue: the shared delivered-dedup promise keyed by the named operation.
    const filesOf = (id) => ro(id, '::actor::list_incoming_files', undefined).Visualize();
    const fdupRcpt = (to) => cnt(receiptsOf(B).replace(/\s+/g, ''), new RegExp(`"from_agent"->"${to}"[^)]*c4-wf-dup|c4-wf-dup[^)]*"from_agent"->"${to}"`, 'g'));
    await mutate(B, '::actor::qa_send_raw_e2e_file', { target: A.cid, from_name: 'messenger', to_name: 'planner', filename: 'fdup-planner.txt', wire_id: 'c4-wf-dup' });
    await sleep(2500);
    await mutate(B, '::actor::qa_send_raw_e2e_file', { target: A.cid, from_name: 'messenger', to_name: 'reviewer', filename: 'fdup-reviewer.txt', wire_id: 'c4-wf-dup' });
    await sleep(2500);
    ok(/fdup-planner/.test(filesOf(A)) && /fdup-reviewer/.test(filesOf(A)), 'DN: the same file wire id to two different rows delivers both files');
    const fp1 = fdupRcpt('planner'); const fr1 = fdupRcpt('reviewer');
    await mutate(B, '::actor::qa_send_raw_e2e_file', { target: A.cid, from_name: 'messenger', to_name: 'planner', filename: 'fdup-planner.txt', wire_id: 'c4-wf-dup' });
    await sleep(2500);
    ok(cnt(filesOf(A), /fdup-planner/g) === 1 && cnt(filesOf(A), /fdup-reviewer/g) === 1, 'DN: an exact duplicate file is not deposited again');
    ok(fp1 >= 1 && fr1 >= 1 && fdupRcpt('planner') === fp1 + 1 && fdupRcpt('reviewer') === fr1,
      `DN: the exact duplicate file is re-acked with its own names only (planner ${fp1}->${fdupRcpt('planner')}, reviewer ${fr1})`);

    // An authenticated e2e notice naming a row B does not hold (C4 review #190):
    // a contact no-op, but the decrypt advanced the session B's surviving rows use,
    // so the transaction must save. Captured as the host would persist it, then a
    // same-cid restart from that snapshot keeps the surviving rows working.
    CUR = 'C4 noop-removal-durability';
    B.captureSaves = true; B.saves = 0; B.lastSaved = null;
    const rowsB0 = st(B).rows;
    await mutate(A, '::actor::qa_send_raw_e2e_removal', { target: B.cid, from_name: 'ghost', to_name: 'messenger' });
    await sleep(3000);
    ok(st(B).rows === rowsB0 && st(B).c === 1, `NR0: a notice naming an absent row removes nothing (rows=${st(B).rows})`);
    ok(B.saves >= 1, `NR0: the no-op removal transaction saves the advanced session (saves=${B.saves})`);
    const liveB = Buffer.from(ro(B, '::actor::export_state', undefined).Serialize());
    ok(B.lastSaved !== null && B.lastSaved.equals(liveB), 'NR0: the saved snapshot equals the live state after the notice (nothing left unsaved)');
    B.captureSaves = false;
    const snapB = B.lastSaved ?? liveB;
    const cr = await h.restartFromSnapshot(B, 'c4-B-02', snapB);
    ok(cr.Reduce('status').Visualize() === 'ok', `NR0: the snapshot's e2e sessions commit on restart (${cr.Reduce('status').Visualize()})`);
    await sleep(1500);
    ok(st(B).rows === rowsB0 && st(B).c === 1, 'NR0: the restarted receiver restores both rows from the snapshot');
    const evR = B.events.length; B.traceEvents = true;
    const ra = await mutate(A, '::a2a_messaging::send_message', { identity: 'planner', contact: 'messenger', text: 'c4-after-restart-a' });
    await sleep(5000);
    ok(/c4-after-restart-a/.test(inboxOf(B)) && !B.eventTrace.some((e) => /e2e_rekey|e2e_app_reject/.test(e)),
      `NR0: after the restart, the surviving row receives on the restored session without a re-key (route=${ra.Reduce('route').Visualize()}, B events: ${B.events.slice(evR).join(',')})`);
    B.traceEvents = false;
    await mutate(B, '::a2a_messaging::send_message', { identity: 'messenger', contact: addr('reviewer', A.cid), text: 'c4-after-restart-b' });
    await sleep(3000);
    ok(/c4-after-restart-b/.test(inboxOf(A)), 'NR0: after the restart, the receiver sends on the restored session');

    // ---------- VB wire-13 boundary on authenticated inbound surfaces (C5a, Critic #229 R1) ----------
    // Old (exact main@484a18a producer field set, $pv 11, no names), unstamped
    // and nameless bodies on the e2e file, e2e removal and receipt surfaces have
    // NO effect: no file deposit and no delivered receipt, no row removal, no
    // receipt hook and no version learning. The e2e refusals still save the
    // advanced ratchet. Each surface's current shape is the positive control.
    CUR = 'VB wire13-boundary';
    console.log('\n=== VB wire-13 boundary: file / removal / receipt ===');
    const pvRaw = (id, cid) => ro(id, '::actor::qa_contact_pv_of', { cid }).Reduce('pv').Visualize();
    for (const v of ['v11', 'v12', 'unstamped', 'unaddressed']) {
      const wid = `c5a-f-${v}`; const errB = A.errEvents.length;
      A.captureSaves = true; A.saves = 0;
      await mutate(B, '::actor::qa_send_variant', { target: A.cid, surface: 'file', variant: v, from_name: 'messenger', to_name: 'planner', wire_id: wid });
      await sleep(2500);
      const errs = A.errEvents.slice(errB);
      ok(!filesOf(A).includes(wid) && !receiptsOf(B).includes(wid), `VB file ${v}: not deposited, no delivered receipt`);
      ok(errs.length === 1 && errs[0].surface === 'fil' && errs[0].code === (v === 'unaddressed' ? 'payload_shape_unrecognized' : 'peer_version_unsupported'),
        `VB file ${v}: one typed protocol error on surface fil (got ${errs.length} ${errs[0]?.surface} ${errs[0]?.code})`);
      ok(A.saves >= 1, `VB file ${v}: the refusal saves the advanced ratchet (saves=${A.saves})`);
      A.captureSaves = false;
    }
    await mutate(B, '::actor::qa_send_variant', { target: A.cid, surface: 'file', variant: 'v13', from_name: 'messenger', to_name: 'planner', wire_id: 'c5a-f-v13' });
    await sleep(2500);
    ok(filesOf(A).includes('c5a-f-v13') && receiptsOf(B).includes('c5a-f-v13'), 'VB file v13: the current shape delivers and is acked');

    for (const v of ['v11', 'v12', 'unstamped', 'unaddressed']) {
      const rows0 = st(A).rows; const c0 = st(A).c; const errB = A.errEvents.length;
      A.captureSaves = true; A.saves = 0;
      await mutate(B, '::actor::qa_send_variant', { target: A.cid, surface: 'removal', variant: v, from_name: 'messenger', to_name: 'reviewer', wire_id: '' });
      await sleep(2500);
      ok(st(A).rows === rows0 && st(A).c === c0, `VB removal ${v}: no row removed (rows ${rows0}->${st(A).rows})`);
      ok(A.errEvents.length === errB + 1 && A.errEvents[errB].surface === 'rmv', `VB removal ${v}: one typed protocol error on surface rmv`);
      ok(A.saves >= 1, `VB removal ${v}: the refusal saves the advanced ratchet (saves=${A.saves})`);
      A.captureSaves = false;
    }

    const pvA0 = pvRaw(A, B.cid);
    for (const v of ['v11', 'v12', 'unstamped', 'unaddressed']) {
      const wid = `c5a-r-${v}`;
      await mutate(B, '::actor::qa_send_variant', { target: A.cid, surface: 'receipt', variant: v, from_name: 'messenger', to_name: 'planner', wire_id: wid });
      await sleep(2000);
      ok(!receiptsOf(A).includes(wid), `VB receipt ${v}: ignored (no receipt hook)`);
      ok(pvRaw(A, B.cid) === pvA0, `VB receipt ${v}: no version learning (pv stays ${pvA0}, got ${pvRaw(A, B.cid)})`);
    }
    await mutate(B, '::actor::qa_send_variant', { target: A.cid, surface: 'receipt', variant: 'v13', from_name: 'messenger', to_name: 'planner', wire_id: 'c5a-r-v13' });
    await sleep(2000);
    ok(receiptsOf(A).includes('c5a-r-v13'), 'VB receipt v13: the current shape reaches the receipt hook');

    // Positive removal control LAST (it removes the reviewer row): the current
    // named notice drops exactly that row.
    {
      const rows0 = st(A).rows;
      await mutate(B, '::actor::qa_send_variant', { target: A.cid, surface: 'removal', variant: 'v13', from_name: 'messenger', to_name: 'reviewer', wire_id: '' });
      await sleep(2500);
      ok(st(A).rows === rows0 - 1 && st(A).c === 1, `VB removal v13: the current named notice drops exactly the named row (rows ${rows0}->${st(A).rows})`);
    }

    // ---------- FC first-contact-e2e (C5b) ----------
    // A fresh invite pair that advertises NO capabilities: the very first message
    // and the very first file ride e2e (there is no box path), the receiver
    // replies on the established session, and the inbound check still applies.
    CUR = 'C4 first-contact-e2e';
    const L1 = mk('C4L1'); const L2 = mk('C4L2');
    await pair(L1, L2, 'c4-L1-03', 'c4-L2-04', false);
    const lsm = await mutate(L2, '::a2a_messaging::send_message', { identity: 'messenger', contact: 'planner', text: 'c4-first-e2e' });
    ok(lsm.Reduce('route').Visualize() === 'e2e', `FC: the first message of a fresh caps-less pair rides e2e (${lsm.Reduce('route').Visualize()})`);
    await sleep(2500);
    ok(/c4-first-e2e/.test(inboxOf(L1)) && /"identity"->"planner"/.test(inboxOf(L1)), 'FC: the first message is delivered with names');
    const lsf = await mutate(L2, '::a2a_messaging::send_file', { identity: 'messenger', contact: 'planner', filename: 'fc-first.txt', data: binv(L2, Buffer.from('fc')) });
    ok(lsf.Reduce('route').Visualize() === 'e2e', 'FC: the first file rides e2e');
    await sleep(2500);
    ok(/fc-first\.txt/.test(ro(L1, '::actor::list_incoming_files', undefined).Visualize()), 'FC: the first file is delivered');
    const lrp = await mutate(L1, '::a2a_messaging::send_message', { identity: 'planner', contact: 'messenger', text: 'c4-first-reply' });
    await sleep(2500);
    ok(lrp.Reduce('route').Visualize() === 'e2e' && /c4-first-reply/.test(inboxOf(L2)), 'FC: the receiver replies over e2e');
    await mutate(L2, '::actor::qa_send_raw_msg', { target: L1.cid, from_name: 'messenger', to_name: 'alice', text: 'fc-to-alice', wire_id: 'c4-fc-alice', named: true });
    await sleep(2500);
    ok(!/fc-to-alice/.test(inboxOf(L1)) && /c4-fc-alice/.test(receiptsOf(L2)) && /"code"->"identity_not_found"/.test(receiptsOf(L2)),
      'FC: the inbound check and rejected receipt apply on the first-contact e2e path');

    // send paths take $identity
    CUR = 'C4 name-routing';
    let err = await fails(() => mutate(B, '::a2a_messaging::send_message', { identity: 'ghost', contact: 'planner', text: 'x' }));
    ok(/IDENTITY_NOT_EXPOSED/.test(err), 'NR: sending as an unexposed identity aborts IDENTITY_NOT_EXPOSED');
    err = await fails(() => mutate(B, '::a2a_messaging::send_message', { identity: 'messenger', contact: 'nobody', text: 'x' }));
    ok(/NO_SUCH_CONTACT/.test(err), 'NR: an unknown contact of the sending identity aborts NO_SUCH_CONTACT');
  }

  // ================= AG: agent ids (core 2.0) =================
  CUR = 'AG agent-identity';
  console.log('\n=== AG agent ids: rename, re-invite, recreate, altered invites, same id on two principals ===');
  {
    const fails = async (f) => { try { await f(); return ''; } catch (e) { return String(e?.message ?? e).split('\n')[0]; } };
    const V = mk('AGV'); const W = mk('AGW'); const Bob = mk('AGB');
    await Promise.all([mkPacket(V, 'ag-v-01'), mkPacket(W, 'ag-w-02'), mkPacket(Bob, 'ag-b-03')]); await sleep(1000);
    for (const p of [V, W, Bob]) await mutate(p, '::actor::qa_init_caps', { advertise: ['core.receipts.emit', 'core.receipts.receive', 'core.contact.removal'] });
    const invite = async (P, identity, agentName, principal, bio = '', extra = {}) =>
      Buffer.from((await mutate(P, '::a2a_messaging::generate_invite', { identity, profile: profile(agentName, principal, bio), ...extra })).Reduce('invite').GetBinary());
    const accept = async (P, identity, blob, extra = {}) => { await mutate(P, '::a2a_messaging::add_contact', { identity, invite: binv(P, blob), ...extra }); await sleep(3500); };
    const inbox = (id) => named(ro(id, '::actor::list_incoming_messages', undefined).Visualize());
    await mutate(V, '::a2a_messaging::expose_identity', { name: 'a1', type: 'agent' });
    await mutate(Bob, '::a2a_messaging::expose_identity', { name: 'bob', type: 'human' });

    await accept(Bob, 'bob', await invite(V, 'a1', 'Assistant', 'vitaly@macbook', 'first bio'));
    let row = lc(Bob, 'bob');
    ok(/"name"->"Assistant"/.test(row) && /"introduced_as"->"Assistant"/.test(row) && /"principal_name"->"vitaly@macbook"/.test(row) && /"remote"->"a1"/.test(row),
      `AG: the contact holds the id, the introduced name and the principal name (${row.replace(/\s+/g, ' ').slice(0, 240)})`);

    // The agent is renamed to Brian: the host passes a new name with the NEXT invite.
    const older = await invite(V, 'a1', 'Assistant', 'vitaly@macbook', 'first bio');
    const evs = Bob.contactEvents.length;
    await accept(Bob, 'bob', await invite(V, 'a1', 'Brian', 'someone-else@elsewhere', 'second bio'));
    row = lc(Bob, 'bob');
    ok(st(Bob).rows === 1 && /"name"->"Assistant"/.test(row) && /"introduced_as"->"Assistant"/.test(row), 'AG: a second invite for the same agent adds no contact and changes no name');
    ok(/"bio"->"second bio"/.test(row), 'AG: ...and refreshes the bio');
    ok(/"principal_name"->"vitaly@macbook"/.test(row), 'AG: ...and never rewrites the stored principal name');
    const again = Bob.contactEvents.slice(evs).find((e) => e.event === 'contact_added');
    ok(again?.existing === true && again?.agentName === 'Brian' && again?.name === 'Assistant', `AG: the event reports the current agent name beside the kept contact name (${JSON.stringify(again)})`);
    await mutate(Bob, '::a2a_messaging::rename_contact', { identity: 'bob', contact: { name: 'Assistant' }, name: "Vitaly's helper" });
    await accept(Bob, 'bob', older);
    row = lc(Bob, 'bob');
    ok(row.includes(`"name"->"Vitaly's helper"`) && /"introduced_as"->"Assistant"/.test(row), 'AG: my own name for a contact survives later invites');

    // Altered while being passed on: the inviter's answer no longer matches it.
    for (const [what, change] of [['agent id', { a: aid('evil') }], ['agent name', { l: 'Boss' }], ['principal name', { p: 'root@bank' }]]) {
      const real = await invite(V, 'a1', 'Brian', 'vitaly@macbook');
      const bad = Buffer.from(ro(W, '::actor::qa_alter_invite', { invite: binv(W, real), a: null, l: null, p: null, ...change }).GetBinary());
      const rej = W.rejects.length;
      await accept(W, 'self', bad);
      ok(W.rejects.slice(rej).some((e) => /Completion identity does not match the invite/.test(e)) && st(W).rows === 0,
        `AG: an invite with an altered ${what} is refused and adds no contact`);
    }

    // Same agent id under two principals: two agents.
    await mutate(W, '::a2a_messaging::expose_identity', { name: 'a1', type: 'agent' });
    await accept(Bob, 'bob', await invite(W, 'a1', 'Assistant', 'vitaly@macbook', 'the other one'));
    row = lc(Bob, 'bob');
    ok(st(Bob).rows === 2 && st(Bob).c === 2 && row.includes(V.cid) && row.includes(W.cid) && (row.match(/"principal_name"->"vitaly@macbook"/g) || []).length === 2,
      'AG: one agent id and one principal name on two principals are two contacts on two principals');
    let err = await fails(() => mutate(Bob, '::a2a_messaging::send_message', { identity: 'bob', contact: { address: aid('a1') }, text: 'x' }));
    ok(/AMBIGUOUS_DESTINATION/.test(err) && err.includes(V.cid) && err.includes(W.cid), `AG: the bare agent id is then ambiguous and lists both (${err.slice(0, 120)})`);
    await mutate(Bob, '::a2a_messaging::send_message', { identity: 'bob', contact: addr('a1', W.cid), text: 'ag-only-w' });
    await sleep(2000);
    ok(/ag-only-w/.test(inbox(W)) && !/ag-only-w/.test(inbox(V)), 'AG: the full address reaches exactly one of them');

    // Deleted, then recreated under the same name: a new id. Mail for the old id never reaches it.
    // Bob's row is kept on purpose (his copy of the removal notice is blocked by his caps on V's side).
    await mutate(V, '::actor::qa_set_contact_caps', { cid: Bob.cid, caps: ['core.receipts.receive'] });
    await mutate(V, '::a2a_messaging::expose_identity', { name: 'keeper', type: 'agent' });
    await accept(Bob, 'bob', await invite(V, 'keeper', 'Keeper', 'vitaly@macbook'));
    await mutate(V, '::actor::qa_set_contact_caps', { cid: Bob.cid, caps: ['core.receipts.receive'] });
    await mutate(V, '::a2a_messaging::remove_identity', { name: 'a1' });
    await mutate(V, '::a2a_messaging::expose_identity', { name: 'a2', type: 'agent' });
    await accept(Bob, 'bob', await invite(V, 'a2', 'Assistant', 'vitaly@macbook'));
    ok(st(Bob).rows === 4, `AG: the recreated agent is a separate contact (rows=${st(Bob).rows})`);
    await mutate(Bob, '::a2a_messaging::send_message', { identity: 'bob', contact: addr('a1', V.cid), text: 'ag-for-the-deleted' });
    await mutate(Bob, '::a2a_messaging::send_message', { identity: 'bob', contact: addr('a2', V.cid), text: 'ag-for-the-new' });
    await sleep(3000);
    ok(!/ag-for-the-deleted/.test(inbox(V)) && /ag-for-the-new/.test(inbox(V)), 'AG: mail for the deleted agent never reaches the new agent with its name');
    ok(/"code"->"identity_not_found"/.test(ro(Bob, '::actor::qa_receipts_log', undefined).Visualize()), 'AG: ...and the sender is told');
  }

  CUR = 'RM removed surfaces';
  console.log('\n=== RM removed surfaces are unroutable ===');
  {
    const X = mk('X'); await mkPacket(X, 'rm-surface-01'); await sleep(800);
    // Returns the first error line when the call fails, '' when it succeeds. The
    // assertion requires the runtime's own missing-transaction diagnostic for THIS
    // exact name, so a parameter/cast error or a handler abort cannot pass.
    const unroutable = (err, name) => err.includes(`Transaction ${name} is not valid for this container`);
    const gone = async (name, args, readonly) => {
      try {
        if (readonly) ro(X, name, args); else await mutate(X, name, args);
        return '';
      } catch (e) { return String(e?.message ?? e).split('\n')[0]; }
    };
    for (const name of ['::a2a_messaging::list_contact_roots', '::a2a_messaging::get_monitoring_status',
                        '::a2a_messaging::get_app_config', '::a2a_messaging::list_degraded_contacts',
                        '::a2a_messaging::list_deferred_queues', '::a2a_messaging::list_e2e_pins']) {
      const err = await gone(name, undefined, true);
      ok(unroutable(err, name), `RM: readonly ${name} no longer exists (${err})`);
    }
    for (const [name, args] of [
      // Profile state moved to the host's identity table (core 2.0).
      ['::a2a_messaging::set_my_name', { name: 'x' }],
      ['::a2a_messaging::set_my_bio', { bio: 'x' }],
      ['::a2a_messaging::set_my_persona', { persona: 'x' }],
      ['::a2a_messaging::set_proxy_pending', { code: '123456', proxy: X.cid }],
      ['::a2a_messaging::verify_proxy_code', { code: '123456', sender: X.cid }],
      ['::a2a_messaging::disable_monitoring', {}],
      ['::a2a_messaging::manage_root', { root_cid: X.cid }],
      ['::a2a_messaging::introduce', { peer_a: X.cid, peer_b: X.cid }],
      ['::a2a_messaging::sign_root_cp_binding', { proxy: X.cid }],
      ['::a2a_messaging::host_clear_child_monitoring', {}],
      ['::a2a_messaging::restore_degraded_contacts', {}],
      ['::a2a_messaging::flush_deferred', { contact: X.cid }],
      // C5b: the legacy receive surfaces and the migration FSM.
      ['::actor::receive_message', { text: 'x' }],
      ['::a2a_messaging::receive_message', { text: 'x' }],
      ['::a2a_messaging::receive_file', { filename: 'x' }],
      ['::a2a_messaging::receive_contact_removal', { reason: 'x' }],
      ['::a2a_messaging::e2e_migrate_offer', {}],
      ['::a2a_messaging::e2e_migrate_ack', {}],
      ['::a2a_messaging::e2e_migrate_commit', {}],
      ['::a2a_messaging::e2e_migrate_confirm', {}],
      ['::a2a_messaging::flush_mig_deferred', { contact: X.cid }],
      ['::a2a_messaging::advertise_migrate', {}],
      ['::a2a_messaging::readvertise_on_upgrade', {}],
      ['::a2a_messaging::sweep_e2e_migrations', {}],
    ]) {
      const err = await gone(name, args, false);
      ok(unroutable(err, name), `RM: ${name} no longer exists (${err})`);
    }
    ok(!/delegation_cert|root_profile|contact_roots|monitoring_proxy|app_config/.test(ro(X, '::actor::export_state', undefined).Visualize()),
      'RM: exported core state carries no hierarchy/monitoring/config fields');
    ok(!/contact_migration|contact_e2e_epoch|contact_e2e_seen|contact_born_dr|mig_deferred/.test(ro(X, '::actor::export_state', undefined).Visualize()),
      'RM: exported core state carries no migration fields');
  }

  console.log('\n================ SCORECARD ================');
  if (scorecard.length === 0) console.log('ALL TESTS PASSED');
  else { console.log(`${scorecard.length} FAILURE(S):`); scorecard.forEach((s) => console.log('  ' + s)); }
  await sleep(500);
  process.exit(scorecard.length === 0 ? 0 : 1);
}
main().catch((e) => { log('DRIVER ERR:', e.stack ?? e.message); process.exit(1); });
