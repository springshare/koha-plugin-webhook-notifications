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
#
# You should have received a copy of the GNU General Public License
# along with Koha; if not, see <http://www.gnu.org/licenses>.

use Modern::Perl;

use Test::More tests => 2;
use Test::NoWarnings;
use Test::MockModule;

# The version is a '{VERSION}' placeholder until the release build fills it in, which Koha warns about as it loads the
# plugin, and the plugin leaves its try blocks with 'next' when it skips a message
BEGIN {
    my $no_warnings_handler = $SIG{__WARN__};
    $SIG{__WARN__} = sub {
        $no_warnings_handler->(@_)
            unless $_[0] =~ /^Argument "\{VERSION\}" isn't numeric/ || $_[0] =~ /^Exiting (?:subroutine|eval) via next/;
    };
}

use File::Temp qw( tempdir );

use C4::Context;
use Koha::CirculationRules;
use Koha::Database;
use Koha::Notice::Messages;
use Koha::Patrons;
use Koha::Plugins;
use Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications;

use t::lib::TestBuilder;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

subtest 'skip_odue_if_other_if_sms_or_email drops only phone overdues for patrons with an email or sms number' => sub {
    plan tests => 5;
    $schema->storage->txn_begin;

    my $plugin = Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications->new( { enable_plugins => 1 } );
    $plugin->store_data(
        {
            archive_dir                        => tempdir( CLEANUP => 1 ),
            skip_odue_if_other_if_sms_or_email => 1,
        }
    );

    my $webhook_posts = 0;
    my $plugin_mock   = Test::MockModule->new('Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications');
    $plugin_mock->mock( get_oauth_token => sub { 'token' } );
    $plugin_mock->mock( send_to_webhook => sub { $webhook_posts++; return { success => 1, status_line => '200 OK' } } );

    # The skip only applies to letter codes found in the overdue rules, which live in circulation_rules since Koha 26.06
    if ( C4::Context->preference('Version') >= 26.0600022 ) {
        $builder->build_object(
            {
                class => 'Koha::CirculationRules',
                value => {
                    branchcode   => undef,
                    categorycode => undef,
                    itemtype     => undef,
                    rule_name    => 'overdue_1_notice',
                    rule_value   => 'WHODUE',
                },
            }
        );
    } else {

        # Only the first overdue letter is set, as on most sites
        $builder->build( { source => 'Overduerule', value => { letter1 => 'WHODUE', letter2 => undef, letter3 => undef } } );
    }

    my $with_email = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { email => 'patron@example.com', smsalertnumber => undef },
        }
    );
    my $phone_only = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { email => undef, emailpro => undef, B_email => undef, smsalertnumber => undef },
        }
    );

    my @messages;
    for my $message ( [ $with_email, 'WHODUE' ], [ $phone_only, 'WHODUE' ], [ $with_email, 'WHHOLD' ] ) {
        my ( $patron, $letter_code ) = @$message;
        push @messages, $builder->build_object(
            {
                class => 'Koha::Notice::Messages',
                value => {
                    borrowernumber         => $patron->borrowernumber,
                    status                 => 'pending',
                    content                => "---\nwebhook: yes\npatron: " . $patron->borrowernumber . "\n---\n",
                    message_transport_type => 'phone',
                    letter_code            => $letter_code,
                },
            }
        );
    }

    $plugin->before_send_messages( { type => ['phone'], letter_code => [ 'WHODUE', 'WHHOLD' ], verbose => 0 } );

    $_->discard_changes for @messages;
    is( $messages[0]->status, 'deleted', 'overdue for the patron with an email address is skipped' );
    like(
        $messages[0]->failure_code, qr/overdue phone notice skipped/,
        'skipped message records why it was skipped'
    );
    is( $messages[1]->status, 'sent',    'overdue for the phone-only patron is sent' );
    is( $messages[2]->status, 'sent',    'notice that is not an overdue is sent to the patron with an email address' );
    is( $webhook_posts,       2,         'only the unskipped messages are posted to the webhook' );

    $schema->storage->txn_rollback;
};
