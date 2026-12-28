# core 3.0 ephemeral-invite — loopback test suite

End-to-end behavioural tests for the slim ephemeral-key invite + two-message boxed
redeem (legs 1/2/3) shipped in core 3.0 (`release-notes/3.0.md`).

The core repo is pure mufl libraries with no standalone build, so these tests run
through a small **self-contained test actor** (`test_actor.mu`) that loads the
shared core and supplies the minimum host wiring (storage hooks, a tiny inbox, the
identity-hierarchy helpers, export/import wrappers) plus `qa_*` probe transactions
the driver uses to inject adversarial inputs and read state. **No consumer/daemon
source is vendored** — the actor is derived locally for this repo.

## Files

- **`test_actor.mu`** — the derived test actor (pure mufl; compiles against this
  repo's `core/` via the toolkit).
- **`test.mjs`** — the loopback driver: spins up multiple packets on one broker and
  runs the scenarios, asserting **receiver-side state** (not just send emission).
- **`run.sh`** — builds a throwaway harness, compiles, boots a local broker, runs
  the driver. Exit 0 = all green.
- **`corpus.mjs` / `run_corpus.sh`** — the **wire corpus gate**: replays the
  registered wire-12 shape per surface, exact pre-break producer shapes (refused)
  and malformed shapes through the `a2a_versions` dispatch and asserts the outcome.
  Fast (single packet); a release is green only if this passes.
- **`mig.mjs` / `migapp.mjs`** (`run_mig.sh` / `run_migapp.sh`) — the current-protocol
  e2e recovery suites: decode seam, re-key rotation API, atomicity, the decode guard
  matrix, capability reconcile, reload, the removal key wipe, bounded wire ids and
  duplicate semantics. (The pre-1.0 migration FSM cells were removed in core 1.0.)
- **`mufl_semantics/run.sh`** — toolchain-behavior pins the registry rests on
  (safe-cast extra-field strip, disjunction canonical-order rebuild, 3-version
  dispatch), run against the vendored `@adapt-toolkit/mufl` package.

## Prerequisites (external to this repo)

1. **ADAPT toolkit** — the `mufl-compile` binary + `mufl_stdlib` / `meta` /
   `transactions` (default root `…/adapt-toolkit`).
2. **`@adapt-toolkit` Node SDK** — from any consumer checkout's `node_modules`
   (e.g. `ours-mcp/node_modules`); used only to drive packets in the loopback.
3. **`dev-broker.mjs`** — the local relay launcher (ships in `ours-mcp/scripts`).

Node 18+ (tested on v20).

## Run

```sh
./tests/run.sh
# or override paths:
ADAPT_TOOLKIT=/path/to/adapt-toolkit \
OURS_SDK_NODE_MODULES=/path/to/ours-mcp/node_modules \
DEV_BROKER=/path/to/ours-mcp/scripts/dev-broker.mjs \
PORT=9799 ./tests/run.sh
```

The SDK's leak-tracker prints `###`/`Leak for AdaptValue` lines at exit and inbound
aborts surface as `EVAL_ERROR` on stderr — both are expected noise (the adversarial
scenarios deliberately trigger aborts; `run.sh` forwards only the meaningful
`inbound rejected` lines). The verdict is the final `SCORECARD` + exit code.

## Scenarios asserted

| # | Scenario | What it proves |
|---|----------|----------------|
| T1 | happy-flat | leg-2 consumes the invite + registers the responder; **leg-3 receiver-side**: the responder decrypts the boxed leg-3 with its kept eph priv and registers the inviter; both `list_contacts` show the other; `send_message` round-trips **both** directions over `encrypted_channel`. |
| T3 | single-use | a 2nd leg-1 for the same `invite_id` aborts (`already-redeemed`); inviter state unchanged. |
| T4 | invalid-then-valid | a bad box aborts at decrypt and does **not** consume the invite; a subsequent valid redeem then consumes it. |
| T5 | tamper | a tampered box aborts and mutates **no** state. |
| T6 | cid-bind leg-2 | a boxed AD whose `container_id` ≠ sender aborts; nothing registered/consumed. |
| T7 | PoP leg-2 | an AD with stripped self-signatures aborts in `process_address_document`. |
| T8 | leg-3 gates | unexpected-inviter (sender ≠ pinned cid), cid-bind leg-3, and PoP leg-3 each abort and register nothing. |
| T9 | export-secrecy | `export_core_state` contains **neither** `pending_invite_keys` **nor** `pending_redemption_keys`; `pending_invites` carries only public `{assigned, eph_pub, scheme}` (INV-4). |
| T10 | import migration | `export_state`→`import_state` preserves contacts/peer_ads and resets `pending_invites` (plan §4.4). |
| NI | named identities | `expose_identity`/`remove_identity`; invites require an exposed `$identity` (`IDENTITY_NOT_EXPOSED`); the blob carries `$a`/`$l`/`$p`/`$t` and no `$n`/`$iv`; a custom actor type survives both legs verbatim; leg 3 must repeat the blob's agent ID, names and type; `SAME_PRINCIPAL` refusal; exposure is exported. |
| AG | agent IDs (core 2.0) | a second invite for the same agent keeps the row and my name for it, refreshes the bio and reports `$existing`; an invite whose agent ID, names or type were altered is refused; one agent ID and one principal name on two principals stay two contacts, and a bare agent ID is then ambiguous; a recreated agent with the same name is a different contact and never gets the deleted one's mail. |
| RM | removed surfaces | the deleted hierarchy, monitoring, configuration, cluster and introduction transactions are unroutable (`is not valid for this container`), and the export carries none of their state. |

Hard invariants exercised: **INV-5** (no `contacts`/`peer_ads`
write before lookup → decrypt → cid-bind → PoP) on both legs; **single-use**
consumes both per-side ephemeral stores; **INV-4** (ephemeral secrets never
exported).

The **V-series** follows the same pattern.
V-series (wire-13 boundary): V0 a pre-break invite blob is refused by `add_contact`
with no state change; V1–V4 older leg-1 bodies produce the **error-as-data**
`$protocol_error` notify at the inviter, consume **nothing**, and the same invite
then redeems with the current dialect; VB old, unstamped and nameless file, removal
and receipt bodies have no effect (each with a current-shape positive control);
V6/V7 stamped traffic delivers and is learned passively.
