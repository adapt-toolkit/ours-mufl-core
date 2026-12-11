// Core-owned notification integration for ordinary message sends.
//
// Recipients hand each sender a scoped notify_address_t over their established
// encrypted channel. This library owns those opaque handouts, persists them,
// and installs the optional a2a_messaging successful-send middleware. Missing
// or deleted handouts are no-ops; notification delivery is fire-and-forget.
library a2a_notification_integration loads libraries
    current_transaction_info,
    encrypted_channel,
    a2a_versions,
    a2a_messaging,
    a2a_notifications
    uses transactions
{
    receive_notify_address_tx = "::a2a_notification_integration::receive_notify_address".

    // Contact row (my identity, peer cid, remote name) -> validated serialized
    // notify_address_t handed to me by that row's remote identity (C4b: one
    // handout per row, so two rows on one principal never overwrite or delete
    // each other's). Opaque storage composes beside a2a_messaging::export_core_state.
    received_notify_addresses is (a2a_messaging::name_contact_key_t ->> bin) = (,).

    metadef integration_state_t: (
        $version -> int,
        $received_notify_addresses -> (a2a_messaging::name_contact_key_t ->> bin)
    ).

    fn _save_state (_) = (transaction::action::return_data ($kind -> $save_state)).

    // Relationship binding is checked at the handout boundary. The service
    // later validates the token against its signed live exact-token store; the
    // current protocol intentionally requires no sender<->service contact.
    // `row` is MY row: $local = my identity (the notification sender), $peer = the
    // handout's recipient principal, $remote = the recipient identity.
    fn validate_address_for (row: a2a_messaging::name_contact_key_t, blob: bin) -> a2a_notifications::notify_address_t
    {
        addr = a2a_notifications::decode_notify_address blob.
        abort "Notify address token recipient does not match its sender." when (addr $token $c $recipient_cid) != (row $peer).
        abort "Notify address token is not scoped to this contact row." when (addr $token $c $scope) != a2a_notifications::row_scope (_get_container_id()) (row $local) (row $remote).
        return addr.
    }

    // Ordinary consumers are notification clients, not notification services.
    // Install safe no-op service/UI callbacks here so they only need to init
    // this integration. A service host may call a2a_notifications::init after
    // this function to replace the defaults with durable/WebPush hooks.
    init = fn (_:($_read_or_abort -> read: (bin->any)))
    {
        a2a_notifications::init (
            $_read_or_abort -> read,
            $on_notification_posted -> fn (_: any) -> transaction::action::type[] { return []. },
            $on_notifications_marked_read -> fn (_: any) -> transaction::action::type[] { return []. },
            $on_unregistered -> fn (_: any) -> transaction::action::type[] { return []. },
            $on_notify_registration -> fn (_: any) -> transaction::action::type[] { return []. }
        ).
        a2a_messaging::set_post_send_middleware (fn (arg: any) -> transaction::action::type[]
        {
            target_id = (arg $target_id) safe global_id.
            identity = (arg $identity) safe str.
            to_name = (arg $to_name) safe str.
            // Exactly the handout of the row this message was sent on.
            row is a2a_messaging::name_contact_key_t = ($local -> identity, $peer -> target_id, $remote -> to_name).
            address = received_notify_addresses row.
            if address == NIL { return []. }

            wire_id = (arg $wire_id) safe str.
            // Built only from stringified global ids and wire ids, whose hex
            // alphabets require no JSON escaping.
            payload = "{\"v\":1,\"kind\":\"message\",\"sender\":\"" +
                (_str (_get_container_id())) + "\",\"wire_id\":\"" + wire_id + "\"}".
            return [ a2a_notifications::notification_send_action address? payload wire_id identity to_name ].
        }).
        // A removed contact row takes its handout with it, and (best effort) the
        // tokens I issued for it at every service I am registered with.
        a2a_messaging::set_row_removed_middleware (fn (arg: any) -> transaction::action::type[]
        {
            row is a2a_messaging::name_contact_key_t = ($local -> ((arg $identity) safe str), $peer -> ((arg $peer) safe global_id), $remote -> ((arg $remote) safe str)).
            if (received_notify_addresses row) != NIL { delete received_notify_addresses row. }
            scope = a2a_notifications::row_scope (row $peer) (row $remote) (row $local).
            acts is transaction::action::type[] = [].
            // Review #206: the mirror is not evidence about the service (a lost
            // confirm leaves a minted slot unmirrored), so the idempotent revoke goes
            // to EVERY registered service; the mirror entry is dropped when present.
            sc a2a_notifications::my_notify_registrations -- (svc -> )
            {
                mirror = a2a_notifications::my_notify_contact_tokens svc.
                if mirror != NIL && ((mirror?) scope) != NIL
                {
                    m2 is (str ->> a2a_notifications::notify_token_t) = mirror?.
                    delete m2 scope.
                    a2a_notifications::my_notify_contact_tokens svc -> m2.
                }
                // Only over a live contact channel (a service contact removed
                // earlier cannot be reached and must not abort this removal).
                if (a2a_messaging::contacts svc) != NIL
                {
                    acts (_count acts|) -> encrypted_channel::send_encrypted_tx svc (
                        $name -> a2a_notifications::revoke_sender_tokens_tx,
                        $targ -> ($senders -> [scope], $pv -> a2a_versions::wire_version)
                    ).
                }
            }
            return acts.
        }).
    }

    fn handle_receive_notify_address (args: any) -> transaction::results::type
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::external,).
        encrypted_channel::check_encrypted_or_abort ().
        from = current_transaction_info::get_external_envelope_or_abort() $from.
        // C4b: the handout names its row — $from_name (the recipient identity that
        // hands it out) and $to_name (my identity that may notify it). Stored only
        // under an EXISTING row of mine; anything else is ignored.
        from_name = a2a_versions::opt_str (args $from_name) "".
        to_name = a2a_versions::opt_str (args $to_name) "".
        row is a2a_messaging::name_contact_key_t = ($local -> to_name, $peer -> from, $remote -> from_name).
        if from_name == "" || to_name == "" || (a2a_messaging::name_contacts row) == NIL { return transaction::success []. }

        if (args $address) == NIL
        {
            if (received_notify_addresses row) != NIL { delete received_notify_addresses row. }
            return transaction::success [ _save_state NIL ].
        }

        blob = (args $address) safe bin.
        validate_address_for row blob.
        received_notify_addresses row -> blob.
        return transaction::success [ _save_state NIL ].
    }

    trn receive_notify_address args: any
    {
        return handle_receive_notify_address args.
    }

    // Recipient-side distribution: build the sender-scoped handout from the
    // notification client mirror and deliver it over the existing encrypted
    // contact channel. Consumers retain only UI policy, not protocol state.
    trn send_notify_address _:($service -> service_ref: str, $identity -> identity: str, $contact -> contact_ref: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        key = a2a_messaging::resolve_contact identity contact_ref.
        target_id = key $peer.
        blob = a2a_notifications::build_notify_address service_ref identity contact_ref.
        return encrypted_channel::execute_transaction target_id (fn (_) -> transaction::results::type {
            return transaction::success [
                encrypted_channel::send_encrypted_tx target_id (
                    $name -> receive_notify_address_tx,
                    $targ -> ($address -> blob, $from_name -> identity, $to_name -> (key $remote))
                ),
                transaction::action::return_data ($kind -> $data, $payload -> ($sent_to -> target_id)),
                _save_state NIL
            ].
        }).
    }

    // NIL is the wire-level mute/removal signal and intentionally leaves the
    // ordinary messaging relationship untouched.
    trn delete_notify_address _:($identity -> identity: str, $contact -> contact_ref: str)
    {
        current_transaction_info::validate_origin_or_abort (transaction::envelope::origin::user,).
        key = a2a_messaging::resolve_contact identity contact_ref.
        target_id = key $peer.
        return encrypted_channel::execute_transaction target_id (fn (_) -> transaction::results::type {
            return transaction::success [
                encrypted_channel::send_encrypted_tx target_id (
                    $name -> receive_notify_address_tx,
                    $targ -> ($address -> NIL, $from_name -> identity, $to_name -> (key $remote))
                ),
                transaction::action::return_data ($kind -> $data, $payload -> ($sent_to -> target_id)),
                _save_state NIL
            ].
        }).
    }

    fn export_state (_) -> integration_state_t
    {
        return (
            $version -> 1,
            $received_notify_addresses -> received_notify_addresses
        ).
    }

    fn import_state (data: any) -> nil
    {
        abort "Unsupported notification integration state version." when ((data $version) safe int) != 1.
        imported = (data $received_notify_addresses) safe (a2a_messaging::name_contact_key_t ->> bin).
        // Validate now so a corrupt local snapshot cannot turn a later accepted
        // send_message into a middleware parse abort. Handouts of rows that no
        // longer exist are dropped.
        kept is (a2a_messaging::name_contact_key_t ->> bin) = (,).
        sc imported -- (row -> blob)
        {
            validate_address_for row blob.
            if (a2a_messaging::name_contacts row) != NIL { kept row -> blob. }
        }
        received_notify_addresses -> kept.
    }
}
