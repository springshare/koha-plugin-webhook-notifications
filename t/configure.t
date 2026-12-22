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

use FindBin;

# Absolute, so the plugin resolves its templates from an absolute bundle path
use Cwd qw( abs_path );
use lib abs_path("$FindBin::RealBin/..");

use Test::More;
use Test::MockModule;
use CGI;
use File::Slurp qw( read_file );

use C4::Context;
use Koha::Database;
use Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications;

use t::lib::Mocks;
use t::lib::TestCredentials qw( %CREDENTIALS );

my $class                  = 'Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications';
my $schema                 = Koha::Database->new->schema;
my $credentials_preference = $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::CREDENTIALS_PREFERENCE;

# A rolled-back preference must not survive in memcached
C4::Context->disable_syspref_cache;

# Rendering the CSRF token opens a session; the mysql session store would commit the test transaction
t::lib::Mocks::mock_preference('SessionStorage', 'tmp');

my $html;
my $plugin_mock = Test::MockModule->new($class);
$plugin_mock->mock(go_home     => sub { });
$plugin_mock->mock(output_html => sub { $html = $_[1] });

sub submit_configure {
    my ($method, $params) = @_;
    local $ENV{REQUEST_METHOD} = $method;
    $html = undef;
    $class->invalidate_oauth_credentials_cache;
    $class->new({cgi => CGI->new($params // {})})->configure;
    return $html;
}

sub mock_koha_conf_credentials {
    my ($credentials) = @_;
    t::lib::Mocks::mock_config("webhook_$_", $credentials->{$_}) for keys %CREDENTIALS;
}

sub start_test {
    $schema->storage->txn_begin;
    C4::Context->set_preference($credentials_preference, '');
    $class->new->store_data({skip_odue_if_other_if_sms_or_email => 0});
}

sub get_stored_skip_odue { $class->new->retrieve_data('skip_odue_if_other_if_sms_or_email') }

subtest 'a POST with op=cud-save stores the settings' => sub {
    start_test();
    submit_configure(POST => {op => 'cud-save', skip_odue_if_other_if_sms_or_email => 1});
    is(get_stored_skip_odue(), 1);
    $schema->storage->txn_rollback;
};

subtest 'a GET never stores the settings' => sub {
    start_test();
    submit_configure(GET => {save => 1, skip_odue_if_other_if_sms_or_email => 1});
    is(get_stored_skip_odue(), 0, 'legacy save=1 is ignored');

    # C4::Auth also refuses cud- ops over GET
    eval { submit_configure(GET => {op => 'cud-save', skip_odue_if_other_if_sms_or_email => 1}) };
    is(get_stored_skip_odue(), 0, 'cud-save over GET is ignored');
    $schema->storage->txn_rollback;
};

subtest 'the payload format is not configurable' => sub {
    start_test();
    unlike(submit_configure('GET'), qr/payload_format/, 'the form has no payload format field');
    submit_configure(POST => {op => 'cud-save', payload_format => 'minimal'});
    is($class->new->retrieve_data('payload_format'), undef, 'a submitted payload format is not stored');
    $schema->storage->txn_rollback;
};

subtest 'the form posts with a CSRF token and a cud- op' => sub {
    my $template = read_file('Koha/Plugin/Com/ByWaterSolutions/WebhookNotifications/configure.tt');
    like($template, qr/<form method="post">/,             'form uses POST');
    like($template, qr/\[% INCLUDE 'csrf-token.inc' %\]/, 'form includes the CSRF token');
    like($template, qr/name="op" value="cud-save"/,       'form submits op=cud-save');
};

subtest 'saving validates the credentials before storing anything' => sub {
    start_test();

    like(
        submit_configure(
            POST => {op => 'cud-save', skip_odue_if_other_if_sms_or_email => 1, auth_url => $CREDENTIALS{auth_url}}
        ),
        qr/All OAuth2 credential fields are required/,
        'partial credentials show the error'
    );
    is(get_stored_skip_odue(), 0, 'and the other settings are not stored');

    for my $field (qw(auth_url notice_url)) {
        like(
            submit_configure(POST => {op => 'cud-save', %CREDENTIALS, $field => 'http://example.com/'}),
            qr/must use https/,
            "an http:// $field is refused"
        );
    }
    ok(!C4::Context->preference($credentials_preference), 'no credentials are stored');

    submit_configure(POST => {op => 'cud-save', %CREDENTIALS});
    is($class->new->get_oauth_credentials->{notice_url}, $CREDENTIALS{notice_url}, 'https credentials are stored');
    $schema->storage->txn_rollback;
};

subtest 'unreadable stored credentials are explained, not reported as configured' => sub {
    start_test();
    C4::Context->set_preference($credentials_preference, 'not-a-valid-ciphertext');
    my $page = submit_configure('GET');
    like($page, qr/could not be decrypted/, 'configure page explains the problem');
    unlike($page, qr/Credentials are configured/, 'and does not claim they are configured');
    $schema->storage->txn_rollback;
};

subtest 'plaintext koha-conf.xml credentials show a warning' => sub {
    start_test();
    mock_koha_conf_credentials(\%CREDENTIALS);

    like(submit_configure('GET'), qr/Save this form to store them encrypted/,
        'before migration, asks to save them');

    $class->new->set_encrypted_syspref($credentials_preference, \%CREDENTIALS);
    like(submit_configure('GET'), qr/remove the webhook_\* entries/, 'after migration, asks to remove them');
    unlike($html, qr/Save this form to store them encrypted/, 'without asking to save again');

    mock_koha_conf_credentials({});
    $schema->storage->txn_rollback;
};

subtest 'saving koha-conf.xml credentials without retyping the secret stores them' => sub {
    start_test();
    mock_koha_conf_credentials(\%CREDENTIALS);

    my $masked_secret = $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::MASKED_SECRET_PLACEHOLDER;
    submit_configure(POST => {op => 'cud-save', %CREDENTIALS, client_secret => $masked_secret});
    my $encrypted_credentials = C4::Context->preference($credentials_preference);
    my $stored_credentials    = $encrypted_credentials && $class->new->decrypt_credentials($encrypted_credentials);
    is(
        $stored_credentials && $stored_credentials->{client_secret},
        $CREDENTIALS{client_secret},
        'the koha-conf.xml secret is stored'
    );

    mock_koha_conf_credentials({});
    $schema->storage->txn_rollback;
};

subtest 'a rejected save asks to re-enter a newly typed secret' => sub {
    start_test();
    my $masked_secret    = $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::MASKED_SECRET_PLACEHOLDER;
    my %http_credentials = (%CREDENTIALS, auth_url => 'http://auth.example.com/token');

    like(
        submit_configure(POST => {op => 'cud-save', %http_credentials}),
        qr/Re-enter the client secret/,
        'a typed secret is not kept'
    );
    unlike(
        submit_configure(POST => {op => 'cud-save', %http_credentials, client_secret => $masked_secret}),
        qr/Re-enter the client secret/,
        'the masked secret needs no re-entry'
    );
    $schema->storage->txn_rollback;
};

subtest 'a new token endpoint host needs the secret again' => sub {
    start_test();
    my $masked_secret = $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::MASKED_SECRET_PLACEHOLDER;
    submit_configure(POST => {op => 'cud-save', %CREDENTIALS});

    my $other_host_url = 'https://auth.attacker.example/token';
    like(
        submit_configure(POST => {op => 'cud-save', %CREDENTIALS, auth_url => $other_host_url, client_secret => $masked_secret}),
        qr/Re-enter the client secret/,
        'keeping the secret for another host is refused'
    );
    is($class->new->get_oauth_credentials->{auth_url}, $CREDENTIALS{auth_url}, 'and the old endpoint is kept');

    my $same_host_url = 'https://auth.example.com/oauth2/token';
    submit_configure(POST => {op => 'cud-save', %CREDENTIALS, auth_url => $same_host_url, client_secret => $masked_secret});
    is($class->new->get_oauth_credentials->{auth_url}, $same_host_url, 'a new path on the same host keeps the secret');

    submit_configure(POST => {op => 'cud-save', %CREDENTIALS, auth_url => $other_host_url, client_secret => 'new-secret'});
    my $credentials = $class->new->get_oauth_credentials;
    is($credentials->{auth_url},      $other_host_url, 'another host with a retyped secret is stored');
    is($credentials->{client_secret}, 'new-secret',    'with the new secret');
    $schema->storage->txn_rollback;
};

done_testing;
