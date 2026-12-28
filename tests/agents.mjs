// Agents in the loopback suites. The drivers call an agent by a readable name;
// the core addresses it by agent id. Each name stands for one fixed id, so a
// scenario reads "planner -> messenger" while every transaction carries ids.
import { createHash } from 'node:crypto';

const names = new Map();
/** The fixed agent id of a readable test name ('' stays '', to drive the empty cases). */
export function aid(name) {
  if (name === '') return '';
  const id = createHash('sha256').update(name).digest('hex').slice(0, 32);
  names.set(id, name);
  return id;
}
aid('self'); aid('Fake'); // the ids the test actors hard-code
/** The full address of a named test agent. */
export const addr = (name, cid) => ({ address: `${aid(name)}@${cid}` });
/** Rendered state with known agent ids shown as their test names. */
export const named = (text) => String(text).replace(/\b[0-9a-f]{32}\b/g, (id) => names.get(id) ?? id);
export const profile = (agent_name, principal_name = 'tester@host', bio = `bio of ${agent_name}`) => ({ agent_name, principal_name, bio });

const isCid = (v) => typeof v === 'string' && /^[0-9a-f]{64}$/i.test(v);

/** Turn readable names in a transaction's arguments into what the core takes. */
export function toCore(name, targ) {
  // Native values (a parsed state blob) pass through untouched: a copy would lose them.
  if (targ === null || typeof targ !== 'object' || Object.getPrototypeOf(targ) !== Object.prototype) return targ;
  const t = { ...targ };
  if (name === '::a2a_messaging::expose_identity') return { identity: t.rawId ?? aid(t.name), type: t.type };
  if (name === '::a2a_messaging::remove_identity') return { identity: aid(t.name) };
  if (name === '::a2a_messaging::generate_invite' || name === '::a2a_messaging::add_contact') t.profile ??= profile(t.identity);
  for (const key of ['identity', 'local', 'remote']) if (typeof t[key] === 'string') t[key] = aid(t[key]);
  for (const [from, to] of [['from_name', 'from_agent'], ['to_name', 'to_agent']]) {
    if (typeof t[from] === 'string') { t[to] = aid(t[from]); delete t[from]; }
  }
  // A plain contact text is a contact NAME; a bare cid is shorthand for that
  // packet's 'self' agent. Pass addr(...) or { name | address } to be explicit.
  if (typeof t.contact === 'string' && name.startsWith('::a2a_messaging::')) {
    t.contact = isCid(t.contact) ? addr('self', t.contact) : { name: t.contact };
  }
  return t;
}
