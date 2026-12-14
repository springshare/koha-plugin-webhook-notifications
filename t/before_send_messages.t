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

# A rolled-back preference must not survive in memcached
C4::Context->disable_syspref_cache;
my $builder = t::lib::TestBuilder->new;

my ($token_error, $on_post, @posted_payloads);
my $plugin_mock = Test::MockModule->new($class);
$plugin_mock->mock(get_oauth_token => sub { die $token_error if $token_error; 'token' });
$plugin_mock->mock(
    send_to_webhook => sub {
        push @posted_payloads, $_[1]->{payload};
        $on_post->($_[1]->{payload}) if $on_post;
        {success => 1, status_line => '200 OK'};
    }
);

sub create_plugin {
    my ($settings) = @_;
    ($token_error, $on_post, @posted_payloads) = ();
    my $plugin = $class->new;
    $plugin->store_data(
        {archive_dir => tempdir(CLEANUP => 1) . '/archive', payload_format => 'full', %{$settings // {}}});
    return $plugin;
}

sub queue {
    my ($values)   = @_;
    my $updated_on = delete $values->{updated_on};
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
    $message->_result->update({updated_on => \$updated_on}) if $updated_on;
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

sub run_hook { $_[0]->before_send_messages({letter_code => ['WHTEST'], verbose => 0}) }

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
    Koha::Patrons->find($reachable_message->borrowernumber)->set({email => 'patron@example.com'})->store;
    Koha::Patrons->find($phone_only_message->borrowernumber)
        ->set({email => undef, emailpro => undef, B_email => undef, smsalertnumber => undef})
        ->store;

    run_hook($plugin);
    $_->discard_changes for $reachable_message, $phone_only_message;
    is($reachable_message->status,  'deleted', 'skipped for a patron with an email address');
    is($phone_only_message->status, 'sent',    'sent to a patron with only a phone');
    is(scalar @posted_payloads,     1,         'posted once');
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

done_testing;
