#!/usr/bin/env node
// Wire corpus gate: replay the registered v13 shape, PREBREAK payloads (exact
// main@484a18a producer field sets, refused), SYNTHETIC stamped-11 bodies
// (refused by the floor alone) and malformed shapes through the a2a_versions try_narrow_*
// dispatch and assert the outcome. Fast (single packet, no peer traffic) — run it
// via tests/run_corpus.sh, or as part of the full suite via tests/run.sh.
import { resolve } from 'node:path';
import * as fs from 'node:fs';
import { adapt_wrapper } from '@adapt-toolkit/sdk/executables';
import { PacketWrapperConfigurator } from '@adapt-toolkit/sdk/wrappers';
import { object_to_adapt_value } from '@adapt-toolkit/sdk/wrapper';
import { aid } from './agents.mjs';

const BROKER_URL = process.env.BROKER_URL || 'ws://127.0.0.1:9790';
const UNIT_DIR = resolve('.');
const unitHash = fs.readdirSync(UNIT_DIR).find((f) => f.endsWith('.muflo')).slice(0, -'.muflo'.length);
const UNIT = new Uint8Array(fs.readFileSync(resolve(UNIT_DIR, `${unitHash}.muflo`)));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const log = (...a) => process.stderr.write(`[corpus] ${a.join(' ')}\n`);
const scorecard = [];
const ok = (c, m) => { if (!c) { scorecard.push(`✗ ${m}`); console.log(`  ✗ FAIL: ${m}`); } else { console.log(`  ✓ ${m}`); } };

async function main() {
  const wrapper = await adapt_wrapper.start(['--broker_address', BROKER_URL, '--test_mode',
    '--logger_config', '--level', 'WARNING', '--stdout', 'stderr', '--logger_config_end']);
  wrapper.start();
  await sleep(1500);

  const id = { name: 'C', pw: null, pending: [], rejects: [] };
  id.wire = () => {
    id.pw.on_return_data = (d) => {
      const kind = d.Reduce('kind').Visualize();
      if (kind === 'notify_agent' || kind === 'save_state') return;
      const p = id.pending.shift(); if (!p) return;
      clearTimeout(p.timer); p.resolve(d.Reduce('payload'));
    };
    id.pw.on_transaction_failure = (msg) => {
      const p = id.pending.shift();
      if (p) { clearTimeout(p.timer); p.reject(new Error(msg)); }
      else { id.rejects.push(String(msg)); }
    };
  };
  const cfg = new PacketWrapperConfigurator();
  cfg.process_arguments(['--unit_hash', unitHash, '--seed_phrase', 'corpus-gate-01', '--unit_dir_path', UNIT_DIR]);
  await new Promise((res, rej) => {
    const t = setTimeout(() => rej(new Error('packet create timeout')), 30000);
    wrapper.packet_manager.create_packet(cfg, (pw) => { clearTimeout(t); id.pw = pw; id.wire(); res(); }, UNIT);
  });
  await sleep(800);
  const mutate = (name, targ) => new Promise((res, rej) => {
    const timer = setTimeout(() => rej(new Error(`${name} timed out`)), 20000);
    id.pending.push({ resolve: res, reject: rej, timer });
    id.pw.add_client_message(object_to_adapt_value({ name, targ }));
  });

  const r = await mutate('::actor::qa_corpus_narrow', {});
  const g = (path) => path.split('.').reduce((v, k) => v.Reduce(k), r).Visualize();
  const T = (s) => /true/i.test(String(s));

  console.log('=== corpus: dialect boundary ===');
  ok(g('versions.wire') === '13' && g('versions.min') === '13', `wire_version 13 and min_wire_version 13 (got ${g('versions.wire')}/${g('versions.min')})`);

  console.log('=== corpus: registry sir (v13 only) ===');
  ok(T(g('sir.v13.ok')) && /\"ping\"/.test(g('sir.v13.catalog')), 'sir v13: ok, opaque command catalog preserved');
  ok(g('sir.v13.agent') === aid('planner') && g('sir.v13.principal') === 'tester@host' && g('sir.v13.bio') === 'b', 'sir v13: agent id, principal name and bio are carried');
  ok(g('sir.v13.name') === 'Twelve' && g('sir.v13.type') === 'printer', 'sir v13: agent name and CUSTOM actor type survive unchanged');
  ok(!T(g('sir.notype.ok')) && g('sir.notype.code') === 'payload_shape_unrecognized', 'sir v13 without $type: shape error-as-data');
  ok(!T(g('sir.etype.ok')) && g('sir.etype.code') === 'payload_shape_unrecognized', 'sir v13 with an EMPTY $type: shape error-as-data');
  ok(!T(g('sir.ename.ok')) && g('sir.ename.code') === 'payload_shape_unrecognized', 'sir v13 with an EMPTY $agent_name: shape error-as-data');
  for (const [k, what] of [['badid', 'a malformed agent id'], ['nopr', 'no principal name'], ['nobio', 'no $bio field'], ['bigbio', 'a bio over the limit']]) {
    ok(!T(g(`sir.${k}.ok`)) && g(`sir.${k}.code`) === 'payload_shape_unrecognized', `sir v13 with ${what}: shape error-as-data`);
  }
  ok(!T(g('sir.w12.ok')) && g('sir.w12.code') === 'peer_version_unsupported' && g('sir.w12.peer_v') === '12', 'the exact wire-12 sir body: refused as too old');
  ok(!T(g('sir.unstamped.ok')) && g('sir.unstamped.code') === 'peer_version_unsupported' && g('sir.unstamped.peer_v') === '0', 'sir unstamped (no $pv): refused as a too-old dialect');
  ok(!T(g('sir.v11.ok')) && g('sir.v11.code') === 'peer_version_unsupported', 'PREBREAK v11 sir bundle (main@484a18a producer shape): refused with peer_version_unsupported');
  ok(!T(g('sir.syn11.ok')) && g('sir.syn11.code') === 'peer_version_unsupported', 'SYNTHETIC principal-shaped sir stamped 11: refused by the floor');
  ok(g('sir.v11.peer_v') === '11' && g('sir.v11.min') === '13' && /too old/.test(g('sir.v11.msg')) && /minimum supported is v13/.test(g('sir.v11.msg')),
    `v11 refusal carries peer_version=11 min_supported=13 and a readable message (${g('sir.v11.msg').slice(0, 100)})`);
  ok(!T(g('sir.v5.ok')) && g('sir.v5.code') === 'peer_version_unsupported', 'old v5 sir bundle (hierarchy slots): refused');
  ok(!T(g('sir.bad.ok')) && g('sir.bad.code') === 'peer_version_unsupported', 'sir with no fields at all: refused (no $pv)');
  ok(T(g('sir.fut.ok')) && g('sir.fut.name') === 'Fut' && T(g('sir.fut.stripped_future')), 'sir $pv=14 (future): narrows as v13, unknown field stripped');
  ok(!T(g('sir.wid.ok')) && g('sir.wid.code') === 'payload_shape_unrecognized', 'sir mistyped $invite_id (int): shape error-as-data, no cast abort');
  ok(!T(g('sir.wnm.ok')) && g('sir.wnm.code') === 'payload_shape_unrecognized', 'sir mistyped $agent_name (int): shape error-as-data, no cast abort');
  ok(!T(g('sir.wpv.ok')) && g('sir.wpv.code') === 'peer_version_unsupported', 'sir mistyped $pv (str): read as unstamped, refused');

  console.log('=== corpus: registry cin (v13 only) ===');
  ok(T(g('cin.v13.ok')) && /\"ping\"/.test(g('cin.v13.catalog')), 'cin v13: ok, opaque command catalog preserved');
  ok(g('cin.v13.name') === 'Inviter' && g('cin.v13.type') === 'application', 'cin v13: inviting agent name and type carried');
  ok(!T(g('cin.nn.ok')) && g('cin.nn.code') === 'payload_shape_unrecognized', 'cin v13 without $agent_name: shape error-as-data');
  ok(!T(g('cin.en.ok')) && g('cin.en.code') === 'payload_shape_unrecognized', 'cin v13 with an EMPTY $agent_name: shape error-as-data');
  ok(!T(g('cin.et.ok')) && g('cin.et.code') === 'payload_shape_unrecognized', 'cin v13 with an EMPTY $type: shape error-as-data');
  ok(!T(g('cin.v11.ok')) && g('cin.v11.code') === 'peer_version_unsupported', 'PREBREAK v11 cin bundle (main@484a18a producer shape): refused');
  ok(!T(g('cin.v5.ok')) && g('cin.v5.code') === 'peer_version_unsupported', 'old v5 cin bundle (hierarchy slots): refused');

  console.log('=== corpus: application message body (v13 only) ===');
  ok(T(g('msg.v13.ok')) && g('msg.v13.kind') === 'command' && g('msg.v13.from') === aid('planner') && g('msg.v13.to') === aid('messenger'), 'msg v13: kind and both agent ids preserved');
  ok(!T(g('msg.v11.ok')) && g('msg.v11.code') === 'peer_version_unsupported' && g('msg.v11.peer_v') === '11', 'PREBREAK v11 message body (main@484a18a producer shape, no names): refused with peer_version_unsupported');
  ok(!T(g('msg.syn11.ok')) && g('msg.syn11.code') === 'peer_version_unsupported', 'SYNTHETIC named message stamped 11: refused by the floor');
  ok(!T(g('msg.v10.ok')) && g('msg.v10.code') === 'peer_version_unsupported', 'v10 message body: refused');
  ok(!T(g('msg.w12.ok')) && g('msg.w12.code') === 'peer_version_unsupported', 'the exact wire-12 message body (ends by name): refused as too old');
  ok(!T(g('msg.noname.ok')) && g('msg.noname.code') === 'payload_shape_unrecognized', 'msg v13 without agent ids: shape error');
  ok(!T(g('msg.nokind.ok')) && g('msg.nokind.code') === 'payload_shape_unrecognized', 'msg v13 without kind: shape error, never text');
  ok(!T(g('msg.unknown_kind.ok')) && g('msg.unknown_kind.code') === 'payload_shape_unrecognized', 'msg v13: unknown enum kind rejected as error-as-data');
  ok(!T(g('msg.bad_kind_type.ok')) && g('msg.bad_kind_type.code') === 'payload_shape_unrecognized', 'msg v13: non-string kind rejected as error-as-data');
  ok(!T(g('msg.missing_wire.ok')) && g('msg.missing_wire.code') === 'payload_shape_unrecognized', 'msg v13: missing wire_id rejected');
  ok(!T(g('msg.bad_wire.ok')) && g('msg.bad_wire.code') === 'payload_shape_unrecognized', 'msg v13: non-string wire_id rejected');
  ok(!T(g('msg.bad_reply_wire.ok')) && g('msg.bad_reply_wire.code') === 'payload_shape_unrecognized', 'msg v13: malformed reply wire_id rejected');
  ok(!T(g('msg.bad_reply_sentence.ok')) && g('msg.bad_reply_sentence.code') === 'payload_shape_unrecognized', 'msg v13: malformed reply sentence rejected');
  ok(T(g('msg.fut.ok')) && T(g('msg.fut.stripped_future')), 'msg $pv=14 (future): narrows as v13, unknown field stripped');

  console.log('\n================ CORPUS ================');
  if (scorecard.length === 0) console.log('CORPUS: ALL GREEN');
  else { console.log(`${scorecard.length} FAILURE(S):`); scorecard.forEach((s) => console.log('  ' + s)); }
  await sleep(300);
  process.exit(scorecard.length === 0 ? 0 : 1);
}
main().catch((e) => { log('DRIVER ERR:', e.stack ?? e.message); process.exit(1); });
