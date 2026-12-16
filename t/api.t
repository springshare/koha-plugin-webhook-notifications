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

use Test::More tests => 4;
use Test::NoWarnings;
use Test::Mojo;

# The version is a '{VERSION}' placeholder until the release build fills it in, which Koha warns about as it loads the plugin
BEGIN {
    my $no_warnings_handler = $SIG{__WARN__};
    $SIG{__WARN__} = sub {
        $no_warnings_handler->(@_) unless $_[0] =~ /^Argument "\{VERSION\}" isn't numeric/;
    };
}

use Koha::Database;
use Koha::Notice::Messages;
use Koha::Plugins;

use t::lib::TestBuilder;
use t::lib::Mocks;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

t::lib::Mocks::mock_preference( 'RESTBasicAuth', 1 );

# The plugin routes are only added to the API when the plugin is installed and enabled as the app starts
$schema->storage->txn_begin;
Koha::Plugins->new->InstallPlugins( { include => ['Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications'] } );
Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications->new->enable;

my $t = Test::Mojo->new('Koha::REST::V1');

my $password = 'thePassword123';

my $authorized_patron = $builder->build_object( { class => 'Koha::Patrons', value => { flags => 0 } } );
$builder->build(
    {
        source => 'UserPermission',
        value  => {
            borrowernumber => $authorized_patron->borrowernumber,
            module_bit     => 13,
            code           => 'edit_notices',
        },
    }
);
$authorized_patron->set_password( { password => $password, skip_validation => 1 } );
my $authorized_userid = $authorized_patron->userid;

my $unauthorized_patron = $builder->build_object( { class => 'Koha::Patrons', value => { flags => 0 } } );
$unauthorized_patron->set_password( { password => $password, skip_validation => 1 } );
my $unauthorized_userid = $unauthorized_patron->userid;

sub _enqueue_message {
    return $builder->build_object(
        {
            class => 'Koha::Notice::Messages',
            value => {
                status                 => 'pending',
                subject                => 'Original subject',
                content                => 'Original content',
                message_transport_type => 'email',
                letter_code            => 'WHTEST',
            },
        }
    );
}

subtest 'update_message_status() tests' => sub {
    plan tests => 11;

    my $message = _enqueue_message();
    my $path    = "/api/v1/contrib/webhook_notifications/message/" . $message->id . "/status?status=sent&content=Changed";

    $t->post_ok($path)
        ->status_is(401);

    $message->discard_changes;
    is( $message->status,  'pending',          'An anonymous request does not change the status' );
    is( $message->content, 'Original content', 'An anonymous request does not change the content' );

    $t->post_ok("//$unauthorized_userid:$password\@$path")
        ->status_is(403);

    $message->discard_changes;
    is( $message->status,  'pending',          'A user without edit_notices does not change the status' );
    is( $message->content, 'Original content', 'A user without edit_notices does not change the content' );

    $t->post_ok("//$authorized_userid:$password\@$path")
        ->status_is(204);

    $message->discard_changes;
    is( $message->status, 'sent', 'A user with edit_notices changes the status' );
};

subtest 'a failed delivery does not restrict the patron' => sub {
    plan tests => 6;

    my $message = _enqueue_message();
    my $path    = "//$authorized_userid:$password\@/api/v1/contrib/webhook_notifications/message/" . $message->id . "/status";

    $t->post_ok("$path?status=failed")->status_is(204);
    $message->discard_changes;
    is( $message->status,       'deleted',                 'Stored as deleted: failed can restrict the patron' );
    is( $message->failure_code, 'WEBHOOK_DELIVERY_FAILED', 'The failure code records the failed delivery' );

    $t->post_ok("$path?status=sent");
    is( $message->discard_changes->failure_code, undef, 'A later sent status clears the failure code' );
};

subtest 'update_message_content() tests' => sub {
    plan tests => 9;

    my $message = _enqueue_message();
    my $path    = "/api/v1/contrib/webhook_notifications/message/" . $message->id . "/content?content=Changed";

    $t->post_ok($path)
        ->status_is(401);

    $message->discard_changes;
    is( $message->content, 'Original content', 'An anonymous request does not change the content' );

    $t->post_ok("//$unauthorized_userid:$password\@$path")
        ->status_is(403);

    $message->discard_changes;
    is( $message->content, 'Original content', 'A user without edit_notices does not change the content' );

    $t->post_ok("//$authorized_userid:$password\@$path")
        ->status_is(204);

    $message->discard_changes;
    is( $message->content, 'Changed', 'A user with edit_notices changes the content' );
};

$schema->storage->txn_rollback;
