#!/usr/bin/perl

# This file is part of Koha.
#
# Koha is free software; you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or
# (at your option) any later version.
#
# Koha is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.

use Modern::Perl;

use Test::More;
use Test::MockModule;
use File::Slurp qw( read_file );
use File::Temp  qw( tempdir );
use Log::Log4perl;
use Mojo::JSON  qw( decode_json );

use C4::Context;
use Koha::CirculationRules;
use Koha::Database;
use Koha::Notice::Messages;
use Koha::Patrons;
use Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications;

use t::lib::Mocks;
use t::lib::TestBuilder;

my $class  = 'Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications';
my $schema = Koha::Database->new->schema;

# Only the cron job sends to the webhook
$0 = 'process_message_queue.pl';

# A rolled-back preference must not survive in memcached
C4::Context->disable_syspref_cache;
my $builder = t::lib::TestBuilder->new;

my ($token_error, $on_post, $webhook_response, @posted_payloads);
my $plugin_mock = Test::MockModule->new($class);
$plugin_mock->mock(get_oauth_token => sub { die $token_error if $token_error; 'token' });
$plugin_mock->mock(
    send_to_webhook => sub {
        push @posted_payloads, $_[1]->{payload};
        $on_post->($_[1]->{payload}) if $on_post;
        $webhook_response // {success => 1, status_code => 200, status_line => '200 OK'};
    }
);

sub create_plugin {
    my ($settings) = @_;
    ($token_error, $on_post, $webhook_response, @posted_payloads) = ();
    my $plugin = $class->new;
    $plugin->store_data({archive_dir => tempdir(CLEANUP => 1) . '/archive', %{$settings // {}}});
    return $plugin;
}

sub queue {
    my ($values)    = @_;
    my $updated_on  = delete $values->{updated_on};
    my $time_queued = delete $values->{time_queued};
    my $patron     = $builder->build_object({class => 'Koha::Patrons'});
    my $message    = $builder->build_object({
        class => 'Koha::Notice::Messages',
        value => {
            borrowernumber         => $patron->borrowernumber,
            status                 => 'pending',
            failure_code           => undef,
            content                => "---\nwebhook: yes\npatron: " . $patron->borrowernumber . "\n---\n",
            message_transport_type => 'email',
            letter_code            => 'WHTEST',
            %{$values // {}},
        },
    });
    # One statement: updated_on would otherwise move when time_queued is set
    my %timestamps = (
        ($time_queued ? (time_queued => \$time_queued) : ()),
        ($updated_on  ? (updated_on  => \$updated_on)  : ()),
    );
    $message->_result->update(\%timestamps) if %timestamps;
    return $message->discard_changes;
}

sub set_overdue_letter {
    my ($letter_code) = @_;
    if ($class->_has_overduerules_table) {
        C4::Context->dbh->do(q{INSERT INTO overduerules (branchcode, categorycode, letter1) VALUES ('', ?, ?)},
            undef, $builder->build({source => 'Category'})->{categorycode}, $letter_code);
    } else {
        Koha::CirculationRules->set_rule({
            branchcode   => undef,
            categorycode => undef,
            itemtype     => undef,
            rule_name    => 'overdue_1_notice',
            rule_value   => $letter_code,
        });
    }
}

sub run_hook { $_[0]->before_send_messages({letter_code => ['WHTEST', 'WHHOLD'], verbose => 0}) }

my $CLAIMED_FAILURE_CODE = $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::CLAIMED_FAILURE_CODE;
my $RETRY_FAILURE_CODE   = $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::RETRY_FAILURE_CODE;
my $EXPIRED_FAILURE_CODE = $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::EXPIRED_FAILURE_CODE;

subtest 'a sent message is no longer marked as claimed' => sub {
    $schema->storage->txn_begin;
    my $plugin  = create_plugin();
    my $message = queue();

    run_hook($plugin);
    $message->discard_changes;
    is($message->status,       'sent', 'sent');
    is($message->failure_code, undef,  'without the claim marker');
    $schema->storage->txn_rollback;
};

subtest 'a failed OAuth token request holds the messages for the next run' => sub {
    $schema->storage->txn_begin;
    my $plugin  = create_plugin();
    my $message = queue();

    $token_error = "token endpoint down\n";
    run_hook($plugin);
    $message->discard_changes;
    is($message->status, 'deleted', 'claimed, so Koha does not send the raw template itself');
    is(
        $message->failure_code,
        $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::RETRY_FAILURE_CODE,
        'marked for retry'
    );
    is(scalar @posted_payloads, 0, 'nothing posted without a token');

    $token_error = undef;
    run_hook($plugin);
    $message->discard_changes;
    is($message->status,        'sent', 'the next run sends it');
    is($message->failure_code,  undef,  'and clears the claim marker');
    is(scalar @posted_payloads, 1,      'posted once');
    $schema->storage->txn_rollback;
};

subtest 'messages left claimed by a crashed run are retried once stale' => sub {
    $schema->storage->txn_begin;
    my $plugin               = create_plugin();
    my $claimed_failure_code = $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::CLAIMED_FAILURE_CODE;
    my $stranded_message
        = queue({status => 'deleted', failure_code => $claimed_failure_code, updated_on => 'NOW() - INTERVAL 2 HOUR'});
    my $in_flight_message
        = queue({status => 'deleted', failure_code => $claimed_failure_code, updated_on => 'NOW()'});
    my $skipped_message = queue({status => 'deleted', failure_code => 'Patron has an email address or sms number'});

    my $is_claimed_freshly;
    $on_post = sub {
        ($is_claimed_freshly)
            = C4::Context->dbh->selectrow_array(
                'SELECT updated_on > NOW() - INTERVAL 1 MINUTE FROM message_queue WHERE message_id = ?',
                undef, $stranded_message->message_id);
    };
    run_hook($plugin);
    ok($is_claimed_freshly, 're-claiming moves updated_on, so another run does not take it too');
    $_->discard_changes for $stranded_message, $in_flight_message, $skipped_message;
    is($stranded_message->status,  'sent',    'the stranded message is sent');
    is($in_flight_message->status, 'deleted', 'a message another run just claimed is left to that run');
    is($skipped_message->status,   'deleted', 'a message deleted for another reason is left alone');
    is(scalar @posted_payloads,    1,         'only the stranded message is posted');
    $schema->storage->txn_rollback;
};

subtest 'the archive keeps message ids, not patron data, and is private' => sub {
    $schema->storage->txn_begin;
    my $plugin  = create_plugin();
    my $message = queue();
    my $patron  = Koha::Patrons->find($message->borrowernumber);

    run_hook($plugin);

    my $archive_dir = $plugin->retrieve_data('archive_dir');
    is((stat $archive_dir)[2] & 07777, 0700, 'archive directory is 0700');

    my ($json_file) = glob "$archive_dir/*.json";
    ok($json_file, 'run archived');
    is((stat $json_file)[2] & 07777, 0600, 'archive file is 0600');

    my $content = read_file($json_file);
    unlike($content, qr/\Q${\ $patron->surname }\E/, 'no patron data in the archive');
    is_deeply(
        [map { $_->{message_id} } @{decode_json($content)->{messages}}],
        [$message->message_id],
        'archive lists the message id'
    );
    $schema->storage->txn_rollback;
};

subtest 'the full payload sends only allow-listed fields' => sub {
    $schema->storage->txn_begin;
    t::lib::Mocks::mock_preference('item-level_itypes', 1);
    my $plugin   = create_plugin();
    my $item     = $builder->build_sample_item;
    my $checkout = $builder->build_object({class => 'Koha::Checkouts', value => {itemnumber => $item->itemnumber}});
    $checkout->item->set({itemnotes_nonpublic => 'staff only'})->store;
    my $patron = $checkout->patron;
    $patron->set({dateofbirth => '1980-01-01', address => '1 Private Rd', secret => 'totp', opacnote => 'note'})
        ->store;
    queue({
        borrowernumber => $patron->borrowernumber,
        content        => "---\nwebhook: yes\ncheckouts: " . $checkout->issue_id . "\n---\n"
    });

    run_hook($plugin);
    my ($payload) = @posted_payloads;

    is_deeply(
        [sort keys %{$payload->{patron}}],
        [
            sort
                qw( borrowernumber cardnumber firstname surname email smsalertnumber mobile phone categorycode branchcode lang )
        ],
        'patron carries only contact and identity fields'
    );
    is_deeply(
        [sort keys %{$payload->{message}}],
        [sort qw( message_id borrowernumber letter_code message_transport_type time_queued )],
        'message carries no content or addresses'
    );
    my ($row) = @{$payload->{checkouts}};
    ok(!exists $row->{item}->{itemnotes_nonpublic}, 'item staff notes are not sent');
    is($row->{item}->{barcode},        $checkout->item->barcode,      'item barcode is sent');
    is($row->{checkout}->{issue_id},   $checkout->issue_id,           'checkout id is sent');
    is($row->{biblio}->{biblionumber}, $checkout->item->biblionumber, 'biblio id is sent');
    $schema->storage->txn_rollback;
};

subtest 'a stored minimal payload format still sends the full payload' => sub {
    $schema->storage->txn_begin;
    my $plugin  = create_plugin({payload_format => 'minimal'});
    my $message = queue();

    run_hook($plugin);
    my ($payload) = @posted_payloads;
    is($payload->{message}->{message_id},    $message->message_id,     'message row is sent');
    is($payload->{patron}->{borrowernumber}, $message->borrowernumber, 'patron row is sent');
    ok(!exists $payload->{notice_type}, 'not the minimal format');
    my ($archive) = glob $plugin->retrieve_data('archive_dir') . '/*-Notices-*.json';
    is(decode_json(read_file($archive))->{payload_format}, 'full', 'and the archive says so');
    $schema->storage->txn_rollback;
};

subtest 'upgrade deletes the stored payload format' => sub {
    $schema->storage->txn_begin;
    my $plugin = create_plugin({payload_format => 'minimal'});

    local $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::default_archive_dir = tempdir(CLEANUP => 1);
    $plugin->upgrade;
    is($plugin->retrieve_data('payload_format'), undef, 'so a downgrade does not bring back the minimal format');
    $schema->storage->txn_rollback;
};

subtest 'a claimed message without webhook YAML is released' => sub {
    $schema->storage->txn_begin;
    my $plugin  = create_plugin();
    my $message = queue({content => "webhook: yes\n: not yaml ["});

    run_hook($plugin);
    $message->discard_changes;
    is($message->status, 'deleted', 'not left for Koha to send');
    is(
        $message->failure_code,
        $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::NO_YAML_FAILURE_CODE,
        'and no longer claimed'
    );
    $schema->storage->txn_rollback;
};

subtest 'hold payloads send only allow-listed fields' => sub {
    $schema->storage->txn_begin;
    my $plugin = create_plugin();
    my $item   = $builder->build_sample_item;
    my $hold   = $builder->build_object({
        class => 'Koha::Holds',
        value => {
            biblionumber => $item->biblionumber,
            itemnumber   => $item->itemnumber,
            found        => 'W',
            reservenotes => 'patron note',
            branchcode   => $item->homebranch,
        }
    });
    my $old_hold = $builder->build_object({
        class => 'Koha::Old::Holds',
        value =>
            {biblionumber => $item->biblionumber, itemnumber => $item->itemnumber, branchcode => $item->homebranch},
    });
    queue({content => "---\nwebhook: yes\nholds: " . $hold->reserve_id . "\n---\n"});
    queue({content => "---\nwebhook: yes\nold_hold: " . $old_hold->reserve_id . "\n---\n"});

    run_hook($plugin);
    my %payload_fields = %Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::PAYLOAD_FIELDS;
    my ($holds_row, $old_hold_row)
        = map { $_->{holds}->[0] } sort { exists $a->{holds}->[0]->{hold} ? -1 : 1 } @posted_payloads;

    is($holds_row->{hold}->{reserve_id}, $hold->reserve_id, 'hold id is sent');
    ok(!exists $holds_row->{hold}->{reservenotes}, 'hold notes are not sent');
    is_deeply(
        [sort keys %{$holds_row->{pickup_library}}],
        [sort @{$payload_fields{library}}],
        'pickup library is filtered'
    );
    is($old_hold_row->{holds}->[0]->{reserve_id}, $old_hold->reserve_id, 'old hold id is sent');
    ok(!exists $old_hold_row->{holds}->[0]->{reservenotes}, 'old hold notes are not sent');
    is($old_hold_row->{pickup_library}->{branchcode}, $item->homebranch, 'old hold pickup library is sent as data');
    $schema->storage->txn_rollback;
};

subtest 'files from earlier versions are made private' => sub {
    $schema->storage->txn_begin;
    my $plugin      = create_plugin();
    my $archive_dir = $plugin->retrieve_data('archive_dir');
    mkdir $archive_dir, 0755;
    my $old_file = "$archive_dir/2026-12-01T00-00-00-Notices-Library.json";
    File::Slurp::write_file($old_file, '{}');
    chmod 0644, $old_file;

    run_hook($plugin);
    is((stat $old_file)[2] & 07777, 0600, 'existing archive file is 0600');

    local $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::default_archive_dir = $archive_dir;
    $plugin->upgrade;
    is((stat $archive_dir)[2] & 07777, 0700, 'upgrade makes the default archive directory 0700');
    $schema->storage->txn_rollback;
};

subtest 'overdue phone notices are skipped for patrons with another channel' => sub {
    $schema->storage->txn_begin;
    t::lib::Mocks::mock_preference('EmailFieldPrimary', 'email');
    set_overdue_letter('WHTEST');
    my $plugin             = create_plugin({skip_odue_if_other_if_sms_or_email => 1});
    my $reachable_message  = queue({message_transport_type => 'phone'});
    my $phone_only_message = queue({message_transport_type => 'phone'});
    my $reachable_patron   = Koha::Patrons->find($reachable_message->borrowernumber);
    my $hold_call          = queue({
        message_transport_type => 'phone',
        letter_code            => 'WHHOLD',
        borrowernumber         => $reachable_patron->borrowernumber,
        content => "---\nwebhook: yes\npatron: " . $reachable_patron->borrowernumber . "\n---\n",
    });
    $reachable_patron->set({email => 'patron@example.com'})->store;
    Koha::Patrons->find($phone_only_message->borrowernumber)
        ->set({email => undef, emailpro => undef, B_email => undef, smsalertnumber => undef})
        ->store;

    run_hook($plugin);
    $_->discard_changes for $reachable_message, $phone_only_message, $hold_call;
    is($reachable_message->status, 'deleted', 'skipped for a patron with an email address');
    like($reachable_message->failure_code, qr/overdue phone notice skipped/, 'and records why');
    is($phone_only_message->status, 'sent', 'sent to a patron with only a phone');
    is($hold_call->status,          'sent', 'a call that is not an overdue is sent to a patron with an email address');
    is(scalar @posted_payloads,     2,      'posted twice');
    $schema->storage->txn_rollback;
};

subtest 'a run that dies before claiming holds the messages, so Koha does not send the raw YAML' => sub {
    $schema->storage->txn_begin;
    my $plugin        = create_plugin();
    my $message       = queue();
    my $other_message = queue({content => 'A notice without webhook YAML'});

    $plugin_mock->mock(_make_archive_dir => sub { die "disk full\n" });
    eval { run_hook($plugin) };
    is($@, "disk full\n", 'the error is passed on');
    $plugin_mock->unmock('_make_archive_dir');
    $_->discard_changes for $message, $other_message;
    is($message->status,       'deleted',           'not left for Koha to send');
    is($message->failure_code, $RETRY_FAILURE_CODE, 'held for the next run');
    is($other_message->status, 'pending',           'a message that is not for the webhook is left to Koha');

    run_hook($plugin);
    is($message->discard_changes->status, 'sent', 'the next run sends it');
    $schema->storage->txn_rollback;
};

subtest 'a message queued while a run is sending is held' => sub {
    $schema->storage->txn_begin;
    my $plugin = create_plugin();
    queue();

    my $late_message;
    $on_post = sub { $late_message //= queue() };
    run_hook($plugin);
    $late_message->discard_changes;
    is($late_message->status,       'deleted',           'not left for Koha to send');
    is($late_message->failure_code, $RETRY_FAILURE_CODE, 'held for the next run');
    $schema->storage->txn_rollback;
};

subtest 'messages over the limit are held, oldest sent first' => sub {
    $schema->storage->txn_begin;
    my $plugin   = create_plugin();
    my @messages = map { queue() } 1 .. 3;

    $plugin->before_send_messages({letter_code => ['WHTEST'], limit => 2});
    $_->discard_changes for @messages;
    is_deeply([map { $_->status } @messages], [qw( sent sent deleted )], 'the limit is kept');
    is($messages[2]->failure_code, $RETRY_FAILURE_CODE, 'the rest is held for the next run');
    $schema->storage->txn_rollback;
};

subtest 'only the messages Koha asked to send are sent or held' => sub {
    my %params_for = (
        'letter code'          => sub { {letter_code         => [$_[0]->letter_code]} },
        'single letter code'   => sub { {letter_code         => $_[0]->letter_code} },
        'excluded letter code' => sub { {exclude_letter_code => [$_[1]->letter_code]} },
        'transport type'       => sub { {type                => [$_[0]->message_transport_type]} },
        'patron'               => sub { {borrowernumber      => $_[0]->borrowernumber} },
        'message'              => sub { {message_id          => $_[0]->message_id} },
    );
    for my $case (sort keys %params_for) {
        $schema->storage->txn_begin;
        my $plugin            = create_plugin();
        my $requested_message = queue();
        my $other_message     = queue({letter_code => 'WHHOLD', message_transport_type => 'sms'});

        $plugin->before_send_messages($params_for{$case}->($requested_message, $other_message));
        is($requested_message->discard_changes->status, 'sent',    "$case: the requested message is sent");
        is($other_message->discard_changes->status,     'pending', "$case: another message is left alone");
        $schema->storage->txn_rollback;
    }
};

subtest 'nothing is held when the webhook is skipped' => sub {
    $schema->storage->txn_begin;
    my $plugin  = create_plugin();
    my $message = queue();

    $plugin->before_send_messages({type => ['email', 'skip_webhook']});
    is($message->discard_changes->status, 'pending', 'still pending');
    $schema->storage->txn_rollback;
};

subtest 'nothing is held in test mode' => sub {
    $schema->storage->txn_begin;
    t::lib::Mocks::mock_config('webhook_test_mode', 1);
    my $plugin  = create_plugin();
    my $message = queue();

    run_hook($plugin);
    t::lib::Mocks::mock_config('webhook_test_mode', undef);
    is($message->discard_changes->status, 'pending', 'still pending');
    $schema->storage->txn_rollback;
};

subtest 'a --where that keeps webhook messages from Koha does not keep them from the plugin' => sub {
    $schema->storage->txn_begin;
    my $plugin  = create_plugin();
    my $message = queue();

    $plugin->before_send_messages({letter_code => ['WHTEST'], where => "content NOT LIKE '%webhook: yes%'"});
    is($message->discard_changes->status, 'sent', 'sent');
    $schema->storage->txn_rollback;
};

subtest 'cleanup deletes only old plugin files' => sub {
    $schema->storage->txn_begin;
    my $plugin      = create_plugin();
    my $archive_dir = $plugin->retrieve_data('archive_dir');
    mkdir $archive_dir, 0700;
    my $old_plugin_file = "$archive_dir/2026-10-01T00-00-00-Notices-Library.log";
    my $foreign_file    = "$archive_dir/catalog.txt";
    File::Slurp::write_file($_, '') for $old_plugin_file, $foreign_file;
    my $old_mtime = time - 40 * 24 * 60 * 60;
    utime $old_mtime, $old_mtime, $old_plugin_file, $foreign_file;

    run_hook($plugin);
    ok(!-e $old_plugin_file, 'an old plugin file is deleted');
    ok(-e $foreign_file,     'an old file the plugin did not write is kept');
    $schema->storage->txn_rollback;
};

subtest 'the umask is restored after the hook' => sub {
    $schema->storage->txn_begin;
    my $plugin = create_plugin();
    my $umask  = umask 0022;

    run_hook($plugin);
    is(umask, 0022, 'after a run');

    my $search_mock = Test::MockModule->new('Koha::Notice::Messages');
    $search_mock->mock(search => sub { die "database gone\n" });
    eval { run_hook($plugin) };
    is($@,    "database gone\n", 'the error is passed on');
    is(umask, 0022,              'after a run that died');

    umask $umask;
    $schema->storage->txn_rollback;
};

subtest 'a message another run took over is not sent again' => sub {
    $schema->storage->txn_begin;
    my $plugin         = create_plugin();
    my $first_message  = queue();
    my $second_message = queue();

    # As if a later run re-claimed the second message while this run was busy with the first
    my $other_claim = "$CLAIMED_FAILURE_CODE other-run";
    $on_post = sub {
        C4::Context->dbh->do('UPDATE message_queue SET failure_code = ? WHERE message_id = ?',
            undef, $other_claim, $second_message->message_id);
        $on_post = undef;
    };
    run_hook($plugin);
    $_->discard_changes for $first_message, $second_message;
    is($first_message->status,         'sent',       'the first message is sent');
    is(scalar @posted_payloads,        1,            'the taken-over message is not posted');
    is($second_message->failure_code,  $other_claim, 'and is left to the run that took it');
    $schema->storage->txn_rollback;
};

subtest 'messages held too long are given up' => sub {
    $schema->storage->txn_begin;
    my $plugin        = create_plugin();
    my $max_days      = $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::MAX_RETRY_DAYS;
    my $too_old       = "NOW() - INTERVAL " . ($max_days + 1) . " DAY";
    my $old_held      = queue({status => 'deleted', failure_code => $RETRY_FAILURE_CODE, time_queued => $too_old});
    my $old_stranded  = queue({
        status       => 'deleted',
        failure_code => $CLAIMED_FAILURE_CODE,
        time_queued  => $too_old,
        updated_on   => 'NOW() - INTERVAL 2 HOUR',
    });
    my $recent_held = queue({status => 'deleted', failure_code => $RETRY_FAILURE_CODE});

    run_hook($plugin);
    $_->discard_changes for $old_held, $old_stranded, $recent_held;
    is($old_held->status,           'deleted',             'an old held message stays unsent');
    is($old_held->failure_code,     $EXPIRED_FAILURE_CODE, 'and is marked as given up');
    is($old_stranded->failure_code, $EXPIRED_FAILURE_CODE, 'an old stranded message is given up too');
    is($recent_held->status,        'sent',                'a recent held message is sent');
    is(scalar @posted_payloads,     1,                     'only the recent message is posted');
    $schema->storage->txn_rollback;
};

subtest 'a message Koha sends from a web worker is held for the cron job' => sub {
    $schema->storage->txn_begin;
    my $plugin        = create_plugin();
    my $message       = queue();
    my $other_message = queue();
    my $token_requests = 0;
    $plugin_mock->mock(get_oauth_token => sub { $token_requests++; 'token' });

    {
        local $0 = 'opac-password-recovery.pl';
        $plugin->before_send_messages({message_id => $message->message_id});
    }
    $message->discard_changes;
    is($message->status,                        'deleted',           'the message is not left for Koha to send');
    is($message->failure_code,                  $RETRY_FAILURE_CODE, 'and is held for the next run');
    is($other_message->discard_changes->status, 'pending',           'another message is left alone');
    is(scalar @posted_payloads,                 0,                   'nothing is posted');
    is($token_requests,                         0,                   'no token is requested');

    run_hook($plugin);
    is($message->discard_changes->status, 'sent', 'the cron job sends it');
    $plugin_mock->mock(get_oauth_token => sub { die $token_error if $token_error; 'token' });
    $schema->storage->txn_rollback;
};

subtest 'a run with nothing to send does not request a token' => sub {
    $schema->storage->txn_begin;
    my $plugin         = create_plugin();
    my $token_requests = 0;
    $plugin_mock->mock(get_oauth_token => sub { $token_requests++; 'token' });

    $plugin->before_send_messages({letter_code => ['WHNONE']});
    is($token_requests, 0, 'no token is requested');
    $plugin_mock->mock(get_oauth_token => sub { die $token_error if $token_error; 'token' });
    $schema->storage->txn_rollback;
};

subtest 'only the messages Koha asked to send are given up' => sub {
    $schema->storage->txn_begin;
    my $plugin            = create_plugin();
    my $max_days          = $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::MAX_RETRY_DAYS;
    my $too_old           = "NOW() - INTERVAL " . ($max_days + 1) . " DAY";
    my $old_held          = queue({status => 'deleted', failure_code => $RETRY_FAILURE_CODE, time_queued => $too_old});
    my $requested_message = queue();

    $plugin->before_send_messages({message_id => $requested_message->message_id});
    is($requested_message->discard_changes->status, 'sent', 'the requested message is sent');
    is($old_held->discard_changes->failure_code, $RETRY_FAILURE_CODE, 'an old held message outside the request is left alone');
    $schema->storage->txn_rollback;
};

subtest 'a webhook outage or rejected credentials hold the message' => sub {
    $schema->storage->txn_begin;
    my $plugin = create_plugin();

    my %response_for = (
        'server error'       => {success => 0, status_code => 503, status_line => '503 Service Unavailable'},
        'timeout'            => {success => 0, status_code => 500, status_line => '500 read timeout'},
        'rate limit'         => {success => 0, status_code => 429, status_line => '429 Too Many Requests'},
        'expired token'      => {success => 0, status_code => 401, status_line => '401 Unauthorized'},
        'rejected token'     => {success => 0, status_code => 403, status_line => '403 Forbidden'},
    );
    for my $case (sort keys %response_for) {
        my $message = queue();
        $webhook_response = $response_for{$case};
        run_hook($plugin);
        $message->discard_changes;
        is($message->status,       'deleted',           "$case: not failed, so the patron is not restricted");
        is($message->failure_code, $RETRY_FAILURE_CODE, "$case: held for the next run");

        $webhook_response = undef;
        run_hook($plugin);
        $message->discard_changes;
        is($message->status, 'sent', "$case: the next run sends it");
    }

    $schema->storage->txn_rollback;
};

subtest 'a message that cannot be sent never ends as failed, which can restrict the patron' => sub {
    $schema->storage->txn_begin;
    my $plugin     = create_plugin();
    my $missing_id = 2_000_000_000;

    my %case_for = (
        'rejected by the webhook' => {
            response     => {success => 0, status_code => 400, status_line => '400 Bad Request'},
            failure_code => qr/^WEBHOOK_FAILED$/,
        },
        'hold is gone'     => {content => "hold: $missing_id",     failure_code => qr/^Hold with id $missing_id not found$/},
        'old hold is gone' => {content => "old_hold: $missing_id", failure_code => qr/^Hold with id $missing_id not found$/},
        'processing error' => {on_post => sub { die "broken\n" }, failure_code => qr/^ERROR: broken$/},
    );
    for my $case (sort keys %case_for) {
        my ($content, $expected_code) = @{$case_for{$case}}{qw(content failure_code)};
        my $message = queue({$content ? (content => "---\nwebhook: yes\n$content\n---\n") : ()});
        ($webhook_response, $on_post) = @{$case_for{$case}}{qw(response on_post)};
        run_hook($plugin);
        $message->discard_changes;
        is($message->status, 'deleted', "$case: deleted");
        like($message->failure_code, $expected_code, "$case: and records why");
    }
    $schema->storage->txn_rollback;
};

subtest 'test mode does not change messages' => sub {
    $schema->storage->txn_begin;
    t::lib::Mocks::mock_config('webhook_test_mode', 1);
    t::lib::Mocks::mock_preference('EmailFieldPrimary', 'email');
    set_overdue_letter('WHTEST');
    my $plugin               = create_plugin({skip_odue_if_other_if_sms_or_email => 1});
    my $missing_hold_message = queue({content => "---\nwebhook: yes\nhold: 2000000000\n---\n"});
    my $overdue_call_message = queue({message_transport_type => 'phone'});
    Koha::Patrons->find($overdue_call_message->borrowernumber)->set({email => 'patron@example.com'})->store;

    run_hook($plugin);
    is($missing_hold_message->discard_changes->status, 'pending', 'a message for a missing hold');
    is($overdue_call_message->discard_changes->status, 'pending', 'a skipped overdue call');
    t::lib::Mocks::mock_config('webhook_test_mode', undef);
    $schema->storage->txn_rollback;
};

subtest 'a run log that cannot be opened does not stop the run' => sub {
    $schema->storage->txn_begin;
    my $plugin  = create_plugin();
    my $message = queue();

    my $open_run_log = $class->can('_open_run_log');
    $plugin_mock->mock(_open_run_log => sub { $open_run_log->('/missing-directory/run.log') });
    my @warnings;
    {
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        run_hook($plugin);
    }
    $plugin_mock->unmock('_open_run_log');
    is($message->discard_changes->status, 'sent', 'sent');
    ok((grep { /Cannot open the webhook run log/ } @warnings), 'with a warning');
    $schema->storage->txn_rollback;
};

subtest 'the run log leaves the logging of the Koha process alone' => sub {
    $schema->storage->txn_begin;
    my $koha_log = tempdir(CLEANUP => 1) . '/koha.log';
    Log::Log4perl->init(\<<"CONF");
log4perl.logger.opac = WARN, OPAC
log4perl.appender.OPAC = Log::Log4perl::Appender::File
log4perl.appender.OPAC.filename = $koha_log
log4perl.appender.OPAC.layout = SimpleLayout
CONF
    my $plugin  = create_plugin();
    my $message = queue();

    run_hook($plugin);
    my $koha_logger = Log::Log4perl->get_logger('opac.Test');
    $koha_logger->warn('after the hook');
    $koha_logger->debug('below the level');

    my ($run_log_file) = glob $plugin->retrieve_data('archive_dir') . '/*.log';
    my $run_log = read_file($run_log_file);
    is(read_file($koha_log), "WARN - after the hook\n", 'Koha still logs to its own file at its own level');
    unlike($run_log, qr/after the hook|below the level/, 'and not to the run log');
    like($run_log, qr/MESSAGE ${\ $message->message_id } SENT/, 'the run log has the run');
    is((stat $run_log_file)[2] & 07777, 0600, 'and is private');
    $schema->storage->txn_rollback;
};

subtest 'a library name with a slash does not stop the run' => sub {
    $schema->storage->txn_begin;
    t::lib::Mocks::mock_preference('LibraryName', 'North/South Library');
    my $plugin  = create_plugin();
    my $message = queue();

    run_hook($plugin);
    is($message->discard_changes->status, 'sent', 'sent');
    my @files = glob $plugin->retrieve_data('archive_dir') . '/*-Notices-North_South_Library.*';
    is(scalar @files, 2, 'the log and the archive are written');
    $schema->storage->txn_rollback;
};

subtest 'upgrade strips patron data from archives of earlier versions' => sub {
    $schema->storage->txn_begin;
    my $plugin      = create_plugin();
    my $archive_dir = $plugin->retrieve_data('archive_dir');
    mkdir $archive_dir, 0755;

    my $full_archive = "$archive_dir/2026-12-01T00-00-00-Notices-Library.json";
    File::Slurp::write_file(
        $full_archive,
        Mojo::JSON::encode_json({
            json_structure_version => '3',
            payload_format         => 'full',
            messages               => [{
                message => {message_id => 11, letter_code => 'HOLD', message_transport_type => 'email'},
                patron  => {surname    => 'Privatesurname', dateofbirth => '1980-01-01'},
            }],
        })
    );
    my $minimal_archive = "$archive_dir/2026-12-02T00-00-00-Notices-Library.json";
    File::Slurp::write_file(
        $minimal_archive,
        Mojo::JSON::encode_json({
            json_structure_version => '3',
            payload_format         => 'minimal',
            messages               => [{message_id => 12, notice_type => 'ODUE', transport_type => 'sms', patron_id => 7}],
        })
    );
    my $archived_at = time - 5 * 24 * 60 * 60;
    utime $archived_at, $archived_at, $full_archive, $minimal_archive;

    local $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::default_archive_dir = tempdir(CLEANUP => 1);
    $plugin->upgrade;

    my $full_content = read_file($full_archive);
    unlike($full_content, qr/Privatesurname|1980-01-01/, 'patron data is gone');
    is_deeply(
        decode_json($full_content)->{messages},
        [{message_id => 11, letter_code => 'HOLD', message_transport_type => 'email'}],
        'the full archive keeps the message ids'
    );
    is_deeply(
        decode_json(read_file($minimal_archive))->{messages},
        [{message_id => 12, letter_code => 'ODUE', message_transport_type => 'sms'}],
        'the minimal archive keeps the message ids'
    );
    is((stat $full_archive)[9],         $archived_at, 'the file keeps its age, so cleanup still deletes it on time');
    is((stat $full_archive)[2] & 07777, 0600,         'and is private');
    $schema->storage->txn_rollback;
};

done_testing;
