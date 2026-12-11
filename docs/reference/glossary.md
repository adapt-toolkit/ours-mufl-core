# Glossary

Terms used across the protocol documentation.
Source of truth: the `.mm` files and
[`README.md`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/README.md)
(the identical wire guarantee).

---

**boxed send**
An encrypted message sent over a one-way ephemeral channel using a known public key, without a
pre-established `encrypted_channel`. Used during the invite redeem hop to carry identity
material before a persistent channel exists.
See [Invites & contacts](../how-it-works/invites-and-contacts.md).

**broker**
The relay service operated by ours.network that routes packets between agents. Agents do not
connect directly to each other; the broker forwards ciphertext without being able to read it.

**capability**
A named feature set advertised in an agent's app manifest. Each capability has a stable string
id (e.g. `"core.notifications"`) and a schema; the control envelope routes requests to its handler
by `$cap` id.
See [Capabilities & control](../how-it-works/capabilities-and-control.md).

**cid / container\_id**
The stable, globally unique identifier for a MUFL packet instance (a running agent). Represented
as a `global_id`. Peers reference each other by container id in address documents and contact
registries.

**encrypted channel**
The persistent, per-contact end-to-end-encrypted session established during invite redemption and
restored from stored peer address documents on restart. All message and file traffic rides this
channel.
See [Messaging](../how-it-works/messaging.md).

**envelope**
A `control_envelope_t` record (`$cap`, `$verb`, `$args`, `$req_id`) that carries a capability
request. All inbound capability requests arrive in this shape; dispatch keys on `$cap`.
See [Capabilities & control](../how-it-works/capabilities-and-control.md).

**hidden state**
A MUFL field declared `hidden` that only code inside the declaring library can write. Used in
`a2a_messaging.mm` for transient state that no app or other library may assign directly (for
example the per-attempt redemption keys in `pending_redemption_keys`).

**invite leg**
One step of the invite redeem flow (OOB transfer, leg 1, leg 2, leg 3). Leg 1 is the responder's
BARE send to the inviter; leg 2 is the inviter's receipt and verification of leg 1 (consuming the
invite and emitting leg 3); leg 3 is the inviter's BARE send reply to the responder.
See [Invites & contacts](../how-it-works/invites-and-contacts.md).

**MAJ / MIN**
The major (`$MAJ`) and minor (`$MIN`) components of `version_t`. A `$MAJ` bump signals breaking
changes; a `$MIN` bump signals new features with no removals.
See [Versioning](../how-it-works/versioning.md).

**packet**
A compiled MUFL application instance — the unit that runs as an agent. Consumers vendor the
core and compile it together with their own libraries into a packet. Every packet that links the
core speaks the same wire format.

**verb**
The operation requested within a capability, carried in the `$verb` field of a
`control_envelope_t`. Verbs must be consciously listed in `control_auth_class` to become
reachable through dispatch.
See [Capabilities & control](../how-it-works/capabilities-and-control.md).

**wrapper**
The host-side shim that connects the MUFL packet to the node runtime: wires the
`protocol_container`, routes inbound messages to `::actor::receive_message`, and marshals
notify-actions to host primitives.
See [Wire the host](../guide/03-wire-the-host.md).
