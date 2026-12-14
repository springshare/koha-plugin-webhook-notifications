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
use HTTP::Response;
use Mojo::JSON qw( encode_json );
use Try::Tiny;

use C4::Context;
use Koha::Database;
use Koha::Encryption;
use Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications;

use t::lib::TestCredentials qw( %CREDENTIALS );

my $class                  = 'Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications';
my $schema                 = Koha::Database->new->schema;
my $credentials_preference = $Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications::CREDENTIALS_PREFERENCE;

# A rolled-back preference must not survive in memcached
C4::Context->disable_syspref_cache;

sub store_credentials {
    my ($overrides) = @_;
    $class->new->set_encrypted_syspref($credentials_preference, {%CREDENTIALS, %{$overrides // {}}});
    $class->invalidate_oauth_credentials_cache;
}

sub fetch_stored_credentials {
    $class->invalidate_oauth_credentials_cache;
    return try { $class->new->get_oauth_credentials } catch {"died: $_"};
}

sub capture_error {
    my ($code) = @_;
    return try { $code->(); '' } catch {$_};
}

subtest 'unreadable stored credentials are treated as missing' => sub {
    $schema->storage->txn_begin;
    C4::Context->set_preference($credentials_preference, 'not-a-valid-ciphertext');
    is(fetch_stored_credentials(), undef, 'undecryptable preference');

    C4::Context->set_preference($credentials_preference,
        Koha::Encryption->new->encrypt_hex(encode_json(['not', 'a', 'hash'])));
    is(fetch_stored_credentials(), undef, 'decrypted value that is not a credentials hash');
    $schema->storage->txn_rollback;
};

subtest 'a failed token request does not leak the response body' => sub {
    $schema->storage->txn_begin;
    store_credentials();
    my $ua_mock = Test::MockModule->new('LWP::UserAgent');
    $ua_mock->mock(post => sub { HTTP::Response->new(401, 'Unauthorized', [], 'client_secret=secret is wrong') });

    my $error = capture_error(sub { $class->new->get_oauth_token });
    like($error, qr/401 Unauthorized/, 'error has the status');
    unlike($error, qr/client_secret/, 'error omits the response body');
    $schema->storage->txn_rollback;
};

subtest 'nothing is sent to an http:// URL' => sub {
    $schema->storage->txn_begin;
    my $posts   = 0;
    my $ua_mock = Test::MockModule->new('LWP::UserAgent');
    $ua_mock->mock(post => sub { $posts++; HTTP::Response->new(200, 'OK', [], '{"access_token":"t"}') });

    store_credentials({auth_url => 'http://auth.example.com/token'});
    like(capture_error(sub { $class->new->get_oauth_token }), qr/must use https/, 'token request refused');

    store_credentials({notice_url => 'http://hooks.example.com/notice'});
    like(
        capture_error(sub { $class->new->send_to_webhook({token => 't', payload => {}}) }),
        qr/must use https/,
        'webhook post refused'
    );

    is($posts, 0, 'no request was made');
    $schema->storage->txn_rollback;
};

subtest 'uninstall removes the credentials preference' => sub {
    $schema->storage->txn_begin;
    store_credentials();
    ok($class->new->get_oauth_credentials,                     'credentials are cached');
    ok($class->new->uninstall,                                 'uninstall succeeds');
    ok(!Koha::Config::SysPrefs->find($credentials_preference), 'preference is gone');
    is($class->new->get_oauth_credentials, undef, 'and the cached copy is dropped');
    ok($class->new->uninstall, 'uninstall succeeds when there is nothing to remove');
    $schema->storage->txn_rollback;
};

done_testing;
