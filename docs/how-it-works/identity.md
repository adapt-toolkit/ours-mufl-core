# Identity

An identity in ours.network is a self-sovereign keypair inside one MUFL packet. Its public face
is a signed **address document** (AD): the container id, the key list, and (for end-to-end
capable packets) the public E2E bundle, all self-signed by the packet's keys. There is no
identity hierarchy in the core: every identity stands on its own keys.

Source: [`a2a_messaging.mm`](https://github.com/adapt-toolkit/ours-mufl-core/blob/main/a2a_messaging.mm).

## Bundle verification

During invite redemption and contact restore, each side sends an identity bundle carrying its
AD. The receiver checks it with `verify_identity_bundle` before any registration write:

1. **cid-bind** — the AD's container id must equal the authenticated sender (`$from` of the
   framework-signed envelope).
2. **proof of possession** — `process_address_document` verifies the AD's self-signature and
   internal consistency, and aborts on a forged or inconsistent document.

Older senders may still attach legacy hierarchy slots (`$cert`, `$root_profile`,
`$cp_binding`) to the bundle; the core ignores them and always sends them empty.

## Wire shapes and the structural-records rule

All wire shapes are MUFL record types. The key protocol guarantee is: moving a shape between
libraries never changes its bytes; renaming or retyping a `$field` does. Field names are the
version boundary. See [Versioning](./versioning.md).

The invite shape carries no identity keys — identity material moves inside the encrypted
two-message redeem hop (see [Invites & contacts](./invites-and-contacts.md)).
