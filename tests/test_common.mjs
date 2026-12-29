// Shared driver harness for the loopback test suites.
//
// Extracted from test.mjs so the drivers (test/corpus/mig/migapp) import ONE copy of the wrapper /
// packet bootstrap + the mk/wire/mutate/ro/binv/mkPacket/sleep/log helpers
// instead of duplicating them. Each driver keeps its own tiny scorecard/ok/CUR
// local (they differ in prose and are trivially cheap).
//
// The `wire` handler preserves the protocol_error/notify_agent error-as-data
// capture verbatim (the V-series Additions A/B assertions read code/message/
// context/surface off id.errEvents).
import { resolve } from 'node:path';
import * as fs from 'node:fs';
import { adapt_wrapper } from '@adapt-toolkit/sdk/executables';
import { PacketWrapperConfigurator } from '@adapt-toolkit/sdk/wrappers';
import { object_to_adapt_value } from '@adapt-toolkit/sdk/wrapper';
import { aid, named, toCore } from './agents.mjs';

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// A rendered dictionary can omit the value of a true flag. Read every field
// from the same structured inbox row before accepting a link command.
export function hasLinkCommand(inbox, { wireId, senderCid, fromName, recipient, text }) {
  // fromName and recipient are readable test names.
  for (let i = 0; ; i++) {
    const row = inbox.Reduce(i);
    if (row.IsNil()) return false;
    if (row.Reduce('wire_id').Equals(wireId)
      && row.Reduce('sender').Visualize() === senderCid
      && row.Reduce('from_agent').Equals(aid(fromName))
      && row.Reduce('identity').Equals(aid(recipient))
      && row.Reduce('message_kind').Equals('command')
      && row.Reduce('text').Equals(text)
      && row.Reduce('link').Equals(true)) return true;
  }
}

// Pure per-node state record.
export function mk(name) {
  return { name, pw: null, cid: '', pending: [], rejects: [], events: [], errEvents: [], contactEvents: [],
           captureSaves: false, saves: 0, lastSaved: null, traceEvents: false, eventTrace: [] };
}

// Build a harness bound to one broker + unit dir. Returns the driver helpers,
// each of which closes over the shared `wrapper` and unit metadata.
export async function createHarness({ brokerUrl, unitDir, logTag = 't' }) {
  const UNIT_DIR = resolve(unitDir);
  const unitHash = fs.readdirSync(UNIT_DIR).find((f) => f.endsWith('.muflo')).slice(0, -'.muflo'.length);
  const UNIT = new Uint8Array(fs.readFileSync(resolve(UNIT_DIR, `${unitHash}.muflo`)));
  const log = (...a) => process.stderr.write(`[${logTag}] ${a.join(' ')}\n`);

  function wire(id) {
    id.pw.on_return_data = (d) => {
      const kind = d.Reduce('kind').Visualize();
      if (kind === 'notify_agent') {
        const ev = d.Reduce('payload').Reduce('event').Visualize();
        id.events.push(ev);
        if (id.traceEvents) { try { id.eventTrace.push(d.Reduce('payload').Visualize().replace(/\s+/g, ' ').slice(0, 400)); } catch { /* best effort */ } }
        // Capture the full error-as-data payload for $protocol_error events
        // (Additions A/B assertions read code/message/context off it).
        // Contact registration events carry both agents' ids (shown as test
        // names), the introduced names and the actor type — captured for the named-identity cells.
        if (ev === 'contact_accepted' || ev === 'contact_added') {
          const p = d.Reduce('payload');
          const f = (k) => { try { return p.Reduce(k).Visualize(); } catch { return undefined; } };
          id.contactEvents.push({ event: ev, name: f('name'), identity: named(f('identity')),
            remoteName: named(f('remote_agent')), remoteType: f('remote_type'), cid: f('container_id'),
            agentName: f('agent_name'), attempt: f('attempt'), principalName: f('principal_name'), existing: /true/i.test(String(f('existing'))) });
        }
        if (ev === 'protocol_error') {
          const p = d.Reduce('payload');
          id.errEvents.push({
            context: p.Reduce('context').Visualize(),
            message: p.Reduce('message').Visualize(),
            code: p.Reduce('error').Reduce('code').Visualize(),
            errMessage: p.Reduce('error').Reduce('message').Visualize(),
            peerVersion: p.Reduce('error').Reduce('peer_version').Visualize(),
            minSupported: p.Reduce('error').Reduce('min_supported').Visualize(),
            surface: p.Reduce('error').Reduce('surface').Visualize(),
          });
        }
        return;
      }
      if (kind === 'save_state') {
        // Opt-in durability capture (C4 review #191): count every save_state and
        // keep the export_state snapshot a host would have persisted at that point
        // (the SDK host serializes ::actor::export_state on this RET).
        if (id.captureSaves) {
          id.saves += 1;
          id.lastSaved = Buffer.from(id.pw.packet.ExecuteTransaction(object_to_adapt_value({ name: '::actor::export_state', targ: undefined })).Serialize());
        }
        return;
      }
      const p = id.pending.shift(); if (!p) return;
      clearTimeout(p.timer); p.resolve(d.Reduce('payload'));
    };
    id.pw.on_transaction_failure = (msg) => {
      const p = id.pending.shift();
      if (p) { clearTimeout(p.timer); p.reject(new Error(msg)); }
      else { id.rejects.push(String(msg)); log(`${id.name} inbound rejected:`, String(msg).split('\n')[0]); }
    };
  }

  const wrapper = await adapt_wrapper.start(['--broker_address', brokerUrl, '--test_mode',
    '--logger_config', '--level', 'WARNING', '--stdout', 'stderr', '--logger_config_end']);
  wrapper.start();
  await sleep(1500);

  function mutate(id, name, targ) {
    return new Promise((res, rej) => {
      const timer = setTimeout(() => rej(new Error(`${id.name}.${name} timed out`)), 20000);
      id.pending.push({ resolve: res, reject: rej, timer });
      id.pw.add_client_message(object_to_adapt_value({ name, targ: toCore(name, targ) }));
    });
  }
  const ro = (id, name, targ) => id.pw.packet.ExecuteTransaction(object_to_adapt_value({ name, targ: toCore(name, targ) }));
  const binv = (id, buf) => id.pw.packet.NewBinaryFromBuffer(Buffer.from(buf));
  // Every packet exposes one identity ('self', actor type 'agent') so the
  // invite transactions, which act as an exposed identity, have one to use.
  // Pass { expose: false } for a packet with no exposed identity.
  async function mkPacket(id, seed, { expose = true } = {}) {
    const cfg = new PacketWrapperConfigurator();
    cfg.process_arguments(['--unit_hash', unitHash, '--seed_phrase', seed, '--unit_dir_path', UNIT_DIR]);
    await new Promise((res, rej) => {
      const t = setTimeout(() => rej(new Error(`${id.name} create timeout`)), 30000);
      wrapper.packet_manager.create_packet(cfg, (pw) => {
        clearTimeout(t); id.pw = pw; id.cid = pw.packet.GetContainerID().Visualize(); wire(id);
        log(`${id.name} cid ${id.cid.slice(0, 12)}…`); res();
      }, UNIT);
    });
    if (expose) await mutate(id, '::a2a_messaging::expose_identity', { name: 'self', type: 'agent' });
  }

  // Same-cid restart from a saved snapshot: tear the packet down, recreate it
  // from the same seed (same cid), import the snapshot and commit the staged e2e
  // sessions — what the SDK host's restoreIdentity does with state_data.bin.
  async function restartFromSnapshot(id, seed, snapshot) {
    wrapper.remove_packet(id.cid);
    await sleep(500);
    await mkPacket(id, seed, { expose: false });
    await mutate(id, '::actor::import_state', id.pw.packet.ParseValue(new Uint8Array(snapshot)));
    // The host's boot restore then validates and assigns the staged e2e sessions.
    return mutate(id, '::a2a_messaging::commit_e2e_restore', undefined);
  }

  return { wrapper, UNIT_DIR, unitHash, mk, wire, mutate, ro, binv, mkPacket, restartFromSnapshot, sleep, log };
}
