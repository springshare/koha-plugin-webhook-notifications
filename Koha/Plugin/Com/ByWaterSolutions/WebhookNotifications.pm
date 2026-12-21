package Koha::Plugin::Com::ByWaterSolutions::WebhookNotifications;

use Modern::Perl;

use base qw(Koha::Plugins::Base);

use C4::Context;
use C4::Log qw(logaction);
use Koha::AuthorisedValues;
use Koha::Caches;
use Koha::CirculationRules;
use Koha::Config::SysPrefs;
use Koha::DateUtils qw(dt_from_string);

use Data::Dumper;
use Digest::SHA qw(sha256_hex);
use File::Path qw(make_path);
use File::Glob qw(bsd_glob);
use File::Slurp qw(read_file write_file);
use IO::Handle;
use List::Util qw(all any);
use URI;

use LWP::UserAgent;
use IO::Compress::Gzip qw(gzip $GzipError);
use Mojo::JSON qw(encode_json decode_json);
use POSIX;
use Try::Tiny;
use YAML::XS qw(Load);

our $VERSION         = "{VERSION}";
our $MINIMUM_VERSION = "{MINIMUM_VERSION}";

# Placeholder shown in the configure form's client_secret field. The real
# secret is never sent to the browser; if this value comes back on save it
# means the user did not retype the secret, so the stored value must be kept.
our $MASKED_SECRET_PLACEHOLDER = "\x{2022}" x 12;

# Messages the plugin claims or gives up are 'deleted': 'failed' can restrict patrons, and 'pending' lets Koha send the raw YAML.
# These failure codes mark its claims: one being sent by a run (the code plus a run id, retried if still claimed after
# an hour), one held for the next run, and one held so long it was given up.
our $CLAIMED_FAILURE_CODE = 'WEBHOOK_CLAIMED';
our $RETRY_FAILURE_CODE   = 'WEBHOOK_RETRY';
our $EXPIRED_FAILURE_CODE = 'WEBHOOK_EXPIRED';
our $STALE_CLAIM_HOURS    = 1;
our $MAX_RETRY_DAYS       = 5;
our $NO_YAML_FAILURE_CODE = 'No webhook: yes YAML in content';
our $OVERDUE_SKIPPED_FAILURE_CODE = 'Patron has an email address or sms number, overdue phone notice skipped.';

# Archive and log files this plugin writes
our $ARCHIVE_DIR_MODE     = 0700;
our $ARCHIVE_FILE_PATTERN = qr/-Notices-.*\.(?:json|log)$/;

# Log of the current run. Not Log4perl: its setup is shared by the whole process, and the hook also runs in Koha's web workers.
our $run_log;

our $CREDENTIALS_PREFERENCE = 'WebhookCredentials';

our @CREDENTIAL_FIELDS = qw(auth_url client_id client_secret notice_url customer_id);
our @REQUIRED_CREDENTIAL_FIELDS = qw(auth_url client_id client_secret notice_url);

# Fields of each row the full payload carries; everything else stays in Koha
our %PAYLOAD_FIELDS = (
    message    => [qw(message_id borrowernumber letter_code message_transport_type time_queued)],
    patron     => [qw(borrowernumber cardnumber firstname surname email smsalertnumber mobile phone categorycode branchcode lang)],
    checkout   => [qw(issue_id borrowernumber itemnumber branchcode checkin_library issuedate date_due returndate auto_renew auto_renew_error)],
    hold       => [qw(reserve_id borrowernumber biblionumber itemnumber branchcode reservedate waitingdate expirationdate patron_expiration_date found cancellationdate cancellation_reason cancellation_reason_description)],
    item       => [qw(itemnumber biblionumber barcode itemcallnumber location homebranch holdingbranch itype enumchron replacementprice)],
    biblio     => [qw(biblionumber title subtitle author)],
    biblioitem => [qw(biblioitemnumber biblionumber isbn issn itemtype)],
    library    => [qw(branchcode branchname branchemail branchphone)],
    itemtype   => [qw(itemtype description)],
);
our %PAYLOAD_ROW_TYPE = ( pickup_library => 'library', holds => 'hold' );

our $metadata = {
    name            => 'Webhook Notifications',
    author          => 'Samuel Mahr',
    date_authored   => '2025-12-09',
    date_updated    => "1900-01-01",
    minimum_version => $MINIMUM_VERSION,
    maximum_version => undef,
    version         => $VERSION,
    description     => 'Plugin to forward messages to a webhook endpoint for processing and sending',
};

our $instance = C4::Context->config('database');
$instance =~ s/koha_//;

# Cache for OAuth2 credentials to avoid redundant DB reads and decryption
our $oauth_credentials_cache;

our $default_archive_dir = C4::Context->config('webhook_archive_path') || "/var/lib/koha/$instance/webhook_notifications_archive";

=head3 new

=cut

sub new {
    my ($class, $args) = @_;

    $args->{'metadata'} = $metadata;
    $args->{'metadata'}->{'class'} = $class;

    my $self = $class->SUPER::new($args);

    return $self;
}

=head3 configure

=cut

sub configure {
    my ($self, $args) = @_;
    my $cgi = $self->{'cgi'};

    return $self->_show_configuration
        unless $cgi->request_method eq 'POST' && ( $cgi->param('op') // '' ) eq 'cud-save';

    my %credentials = map { $_ => scalar $cgi->param($_) } @CREDENTIAL_FIELDS;

    # The form shows a placeholder for the secret; if it comes back, keep the displayed secret
    my $submitted_secret      = $credentials{client_secret};
    my $displayed_credentials = $self->_read_credentials;
    $credentials{client_secret} = _resolve_client_secret( $submitted_secret,
        $displayed_credentials ? $displayed_credentials->{client_secret} : undef );

    my $has_credentials = any { $credentials{$_} } @REQUIRED_CREDENTIAL_FIELDS;
    my $is_secret_typed = _is_secret_typed($submitted_secret);
    my $error           = $has_credentials && _validate_credentials( \%credentials );
    if ($error) {
        $error .= ' Re-enter the client secret.' if $is_secret_typed;
    } elsif ( $has_credentials
        && $displayed_credentials
        && !$is_secret_typed
        && _get_url_host( $credentials{auth_url} ) ne _get_url_host( $displayed_credentials->{auth_url} ) )
    {
        $error = 'The token endpoint host changed, so the stored client secret is not sent to it. Re-enter the client secret.';
    }
    if ($error) {
        return $self->_show_configuration(
            { %credentials, client_secret => $MASKED_SECRET_PLACEHOLDER, error_message => $error } );
    }

    $self->store_data({
        archive_dir                        => scalar $cgi->param('archive_dir'),
        payload_format                     => scalar $cgi->param('payload_format'),
        skip_odue_if_other_if_sms_or_email => scalar $cgi->param('skip_odue_if_other_if_sms_or_email'),
    });

    if ($has_credentials) {
        $self->_store_credentials( \%credentials );
    }

    $self->go_home();
}

=head3 _validate_credentials

Returns why the credentials cannot be stored, or nothing when they can.

=cut

sub _validate_credentials {
    my ($credentials) = @_;

    return 'All OAuth2 credential fields are required. Please provide auth_url, client_id, client_secret, and notice_url.'
        unless _has_required_credentials($credentials);
    return 'The token endpoint and webhook URLs must use https://.'
        if any { !_is_https( $credentials->{$_} ) } qw(auth_url notice_url);
    return;
}

=head3 _is_https

Returns true when C<$url> uses https.

=cut

sub _is_https {
    my ($url) = @_;
    return ( $url // '' ) =~ m{^https://}i;
}

=head3 _show_configuration

Renders the configure form, with C<$overrides> taking precedence over the stored settings.

=cut

sub _show_configuration {
    my ( $self, $overrides ) = @_;

    my $has_syspref           = C4::Context->preference($CREDENTIALS_PREFERENCE) ? 1 : 0;
    my $displayed_credentials = $self->_read_credentials;

    my $template = $self->get_template({file => 'configure.tt'});
    $template->param(
        archive_dir                        => $self->retrieve_data('archive_dir') || $default_archive_dir,
        payload_format                     => $self->retrieve_data('payload_format') || 'full',
        skip_odue_if_other_if_sms_or_email => $self->retrieve_data('skip_odue_if_other_if_sms_or_email'),
        has_oauth_credentials              => $self->has_oauth_credentials(),
        has_encrypted_credentials          => $has_syspref,
        credentials_unreadable             => $has_syspref && !$displayed_credentials,
        credentials_in_koha_conf           => _read_koha_conf_credentials() ? 1 : 0,
        ( map { $_ => $displayed_credentials->{$_} // '' } @CREDENTIAL_FIELDS ),
        client_secret                      => $MASKED_SECRET_PLACEHOLDER,
        %{ $overrides // {} },
    );

    $self->output_html($template->output());
}

=head3 _resolve_client_secret

Given the client_secret submitted from the configure form and the secret
currently stored, return the value that should be persisted. The form pre-fills
the secret field with a masked placeholder rather than the real secret, so a
submission equal to the placeholder (or empty/undef) means "unchanged" and the
stored secret is kept. Any other value is a genuinely new secret.

=cut

sub _resolve_client_secret {
    my ($submitted, $existing) = @_;
    return _is_secret_typed($submitted) ? $submitted : $existing;
}

=head3 _is_secret_typed

Returns true when the configure form came back with a new secret, not the
placeholder or an empty field.

=cut

sub _is_secret_typed {
    my ($submitted) = @_;
    return defined $submitted && $submitted ne '' && $submitted ne $MASKED_SECRET_PLACEHOLDER;
}

=head3 _get_url_host

Returns the lowercase host of C<$url>, or an empty string when it has none.

=cut

sub _get_url_host {
    my ($url) = @_;
    my $uri = URI->new( $url // '' );
    return $uri->can('host') ? lc $uri->host : '';
}

=head3 install

This is the 'install' method. Any database tables or other setup that should
be done when the plugin if first installed should be executed in this method.
The installation method should always return true if the installation succeeded
or false if it failed.

=cut

sub install {
    my ($self, $args) = @_;

    _make_archive_dir($default_archive_dir);

    # Migrate credentials from koha-conf.xml to system preference
    $self->migrate_credentials_from_koha_conf();

    return 1;
}

=head3 upgrade

This is the 'upgrade' method. It will be triggered when a newer version of a
plugin is installed over an existing older version of a plugin

=cut

sub upgrade {
    my ($self, $args) = @_;

    # Check if migration is needed (only run once)
    unless (C4::Context->preference($CREDENTIALS_PREFERENCE)) {
        $self->migrate_credentials_from_koha_conf();
    }

    chmod $ARCHIVE_DIR_MODE, $default_archive_dir if -d $default_archive_dir;
    $self->_strip_old_archives;

    return 1;
}

=head3 _strip_old_archives

Rewrites archives of earlier versions, which kept whole payloads, down to the
message ids. Each file keeps its age, so cleanup still deletes it on time.

=cut

sub _strip_old_archives {
    my ($self) = @_;

    my %archive_dirs = map { $_ => 1 } grep { $_ && -d $_ } $default_archive_dir, $self->retrieve_data('archive_dir');
    for my $archive_file ( map { bsd_glob("$_/*-Notices-*.json") } sort keys %archive_dirs ) {
        try {
            my $archive = decode_json( scalar read_file($archive_file) );
            return if ( $archive->{json_structure_version} // 0 ) >= 4;

            my ( $accessed_at, $modified_at ) = ( stat $archive_file )[ 8, 9 ];
            write_file(
                $archive_file,
                encode_json({
                    json_structure_version => '4',
                    webhook_plugin_version => $archive->{webhook_plugin_version},
                    payload_format         => $archive->{payload_format},
                    messages               => [ map { _build_archived_message($_) } @{ $archive->{messages} // [] } ],
                })
            );
            chmod 0600, $archive_file;
            utime $accessed_at, $modified_at, $archive_file;
        } catch {
            warn "Could not strip the archive $archive_file: $_";
        };
    }
}

=head3 _build_archived_message

Returns the message ids of a full or minimal payload from an earlier archive.

=cut

sub _build_archived_message {
    my ($payload) = @_;
    my $message = $payload->{message} // {};
    return {
        message_id             => $message->{message_id}             // $payload->{message_id},
        letter_code            => $message->{letter_code}            // $payload->{notice_type},
        message_transport_type => $message->{message_transport_type} // $payload->{transport_type},
    };
}

=head3 _read_overdue_letter_codes

Returns the letter codes of the overdue notices, from overduerules or, on Koha
versions that dropped that table, from the overdue_N_notice circulation rules.

=cut

sub _read_overdue_letter_codes {
    my @letter_codes =
        _has_overduerules_table()
        ? @{ C4::Context->dbh->selectcol_arrayref(q{SELECT letter1 FROM overduerules UNION SELECT letter2 FROM overduerules UNION SELECT letter3 FROM overduerules}) }
        : Koha::CirculationRules->search( { rule_name => { -like => 'overdue\\_%\\_notice' } } )->get_column('rule_value');
    return grep { $_ } @letter_codes;
}

=head3 _has_overduerules_table

Returns true when this Koha still has the overduerules table.

=cut

sub _has_overduerules_table {
    return C4::Context->dbh->selectrow_array(q{SHOW TABLES LIKE 'overduerules'}) ? 1 : 0;
}

=head3 _make_archive_dir

Creates the archive directory, readable by the Koha user only.

=cut

sub _make_archive_dir {
    my ($dir) = @_;

    return if -d $dir;
    make_path( $dir, { mode => $ARCHIVE_DIR_MODE } ) or die "Failed to create path '$dir': $!";
}

=head3 migrate_credentials_from_koha_conf

Migrates OAuth2 credentials from koha-conf.xml to encrypted system preference.
This method runs automatically during install and upgrade.

=cut

sub migrate_credentials_from_koha_conf {
    my ($self) = @_;

    # Check if already migrated
    return if C4::Context->preference($CREDENTIALS_PREFERENCE);

    my $credentials = _read_koha_conf_credentials() or return;

    $self->_store_credentials($credentials);
}

=head3 uninstall

This method will be run just before the plugin files are deleted
when a plugin is uninstalled. It is good practice to clean up
after ourselves!

=cut

sub uninstall {
    my ($self, $args) = @_;

    C4::Context->delete_preference($CREDENTIALS_PREFERENCE) if Koha::Config::SysPrefs->find($CREDENTIALS_PREFERENCE);
    $self->invalidate_oauth_credentials_cache();

    return 1;
}

=head3 get_oauth_token

Fetches an OAuth2 access token using client credentials flow.

Credentials are retrieved from system preference first, with fallback to koha-conf.xml.
The token is kept in Koha's cache until a minute before it expires.

=cut

sub get_oauth_token {
    my ($self) = @_;

    my $credentials = $self->get_oauth_credentials();
    die "No OAuth credentials configured. Please configure webhook OAuth credentials in the plugin settings or koha-conf.xml."
        unless $credentials;

    my $auth_url      = $credentials->{auth_url};
    my $client_id     = $credentials->{client_id};
    my $client_secret = $credentials->{client_secret};

    unless ($auth_url && $client_id && $client_secret) {
        die "Missing required OAuth credentials: auth_url, client_id, client_secret";
    }
    die "The OAuth token endpoint must use https://\n" unless _is_https($auth_url);

    my $cache        = Koha::Caches->get_instance;
    my $cache_key    = _build_oauth_token_cache_key($credentials);
    my $cached_token = $cache->get_from_cache($cache_key);
    return $cached_token if $cached_token;

    my $ua = LWP::UserAgent->new(timeout => 10);

    my $response = $ua->post(
        $auth_url,
        Content_Type => 'application/x-www-form-urlencoded',
        Content      => [
            client_id     => $client_id,
            client_secret => $client_secret,
            grant_type    => 'client_credentials',
        ],
    );

    unless ($response->is_success) {
        # The response body can echo the request, so only the status is reported
        die "OAuth token request failed: " . $response->status_line . "\n";
    }

    my $token_data = decode_json($response->decoded_content);

    unless ($token_data->{access_token}) {
        die "OAuth response did not contain access_token";
    }

    # Dropped a minute early, so a run does not start with a token that is about to expire
    my $cache_seconds = ( $token_data->{expires_in} // 0 ) - 60;
    $cache->set_in_cache( $cache_key, $token_data->{access_token}, { expiry => $cache_seconds } ) if $cache_seconds > 0;

    return $token_data->{access_token};
}

=head3 _build_oauth_token_cache_key

Returns the cache key of the token for C<$credentials>, so changed credentials never reuse an old token.

=cut

sub _build_oauth_token_cache_key {
    my ($credentials) = @_;
    return 'webhook_notifications_oauth_token_' . sha256_hex( join "\n", @{$credentials}{qw( auth_url client_id client_secret )} );
}

=head3 send_to_webhook

Sends notice data to the configured webhook endpoint.

=cut

sub send_to_webhook {
    my ($self, $params) = @_;

    my $credentials = $self->get_oauth_credentials();
    die "No OAuth credentials configured. Cannot send to webhook."
        unless $credentials;

    my $notice_url  = $credentials->{notice_url};
    my $customer_id = $credentials->{customer_id};
    my $token       = $params->{token};
    my $payload     = $params->{payload};

    unless ($notice_url) {
        die "Missing notice_url in OAuth credentials";
    }
    die "The webhook endpoint must use https://\n" unless _is_https($notice_url);

    my $ua = LWP::UserAgent->new(timeout => 60);

    my $json      = encode_json($payload);
    my $threshold = 3 * 1024 * 1024;    # 3MB, half the 6MB Lambda event limit

    my @headers = ( 'Authorization' => "Bearer $token" );
    if ($customer_id) {
        push @headers, 'customer-id' => $customer_id;
    }

    my $body;
    if ( length($json) > $threshold ) {    # encode_json returns UTF-8 bytes
        # gzip and send raw bytes; API Gateway base64s binary content-types
        gzip( \$json => \my $gz ) or die "gzip failed: $GzipError";
        push @headers, 'Content-Type' => 'application/octet-stream';
        push @headers, 'Content-Encoding' => 'gzip';
        $body = $gz;
    }
    else {
        push @headers, 'Content-Type' => 'application/json';
        $body = $json;
    }

    my $response = $ua->post(
        $notice_url,
        @headers,
        Content => $body,
    );

    # The webhook rejected the token, so the next run requests a new one
    Koha::Caches->get_instance->clear_from_cache( _build_oauth_token_cache_key($credentials) )
        if any { $response->code == $_ } 401, 403;

    return {
        success      => $response->is_success,
        status_code  => $response->code,
        status_line  => $response->status_line,
        content      => $response->decoded_content,
    };
}

=head3 load_yaml_documents_from_message_content

Parses YAML from message C<content>. Koha digest notices wrap repeating blocks
in lines of four or more dashes (C<---->); the full body is often not valid
YAML as a single document, so when those delimiters are present we load each
segment separately. Segments that are only comma-separated numeric ids (one
or more lines) are collected and merged with the header mapping in
C<merge_webhook_yaml_documents>. Multi-document YAML without digest delimiters
is still supported. Message content is normalized first (see
C<_normalize_yaml_flat_id_list_blocks>).

=cut

sub load_yaml_documents_from_message_content {
    my ( $self, $content ) = @_;
    my @docs;
    my @orphans;
    return ( \@docs, \@orphans ) unless defined $content && length $content;

    $content = _strip_pound_comments_and_continuations($content);
    $content = _normalize_yaml_flat_id_list_blocks($content);

    if ( $content =~ /\R-{4,}\R/ ) {
        for my $seg ( split( /\R-{4,}\R/, $content ) ) {
            $seg =~ s/\A\s+|\s+\z//g;
            next unless length $seg;
            $seg = _normalize_yaml_flat_id_list_blocks($seg);
            if ( _segment_is_plain_id_list_block($seg) ) {
                push @orphans, $seg;
                next;
            }
            eval {
                my @loaded = Load($seg);
                push @docs, grep { defined && ref $_ eq 'HASH' } @loaded;
            };
        }
    }

    if ( !@docs ) {
        eval {
            my @loaded = Load($content);
            push @docs, grep { defined && ref $_ eq 'HASH' } @loaded;
        };
    }

    return ( \@docs, \@orphans );
}

=head3 merge_webhook_yaml_documents

When digest or multi-document YAML yields several mappings with C<webhook: yes>,
merge them into one mapping so checkout/hold identifiers are combined and only
one webhook POST is sent per message. Plain id-only digest segments (lines of
comma-separated numbers) attach to C<checkouts> when any document declares a
C<checkouts> key, to C<holds> when any document declares C<holds>, or to
C<old_checkouts> when any document declares C<old_checkouts> (even if the value
is empty before digest rows are expanded). Merged old-checkout ids are emitted
under the plural C<old_checkouts>; the singular C<old_checkout> is still read.

=cut

sub merge_webhook_yaml_documents {
    my ( $self, $docs, $orphans ) = @_;
    $docs    = [] unless ref $docs    eq 'ARRAY';
    $orphans = [] unless ref $orphans eq 'ARRAY';

    my @wh = grep { ( $_->{webhook} // '' ) eq 'yes' } @$docs;
    return undef unless @wh;

    my $capture_checkouts     = any { exists $_->{checkouts} } @wh;
    my $capture_holds         = any { exists $_->{holds} } @wh;
    my $capture_old_checkouts = any { exists $_->{old_checkouts} } @wh;

    my @orphan_ids;
    for my $seg ( @$orphans ) {
        push @orphan_ids, _split_trim_ids($seg);
    }

    return $wh[0] if @wh == 1 && !@orphan_ids;

    my %m = ( webhook => 'yes' );
    my ( @c_ids, @h_ids, @oc_ids, @oh_ids );

    if (@orphan_ids) {
        if ($capture_checkouts) {
            push @c_ids, @orphan_ids;
        }
        elsif ($capture_holds) {
            push @h_ids, @orphan_ids;
        }
        elsif ($capture_old_checkouts) {
            push @oc_ids, @orphan_ids;
        }
    }

    for my $y (@wh) {
        push @c_ids,  _split_trim_ids( $y->{checkouts} )     if $y->{checkouts};
        push @c_ids,  _split_trim_ids( $y->{checkout} )      if $y->{checkout};
        push @h_ids,  _split_trim_ids( $y->{holds} )         if $y->{holds};
        push @h_ids,  _split_trim_ids( $y->{hold} )          if $y->{hold};
        push @oc_ids, _split_trim_ids( $y->{old_checkouts} ) if $y->{old_checkouts};
        push @oc_ids, _split_trim_ids( $y->{old_checkout} )  if $y->{old_checkout};
        push @oh_ids, _split_trim_ids( $y->{old_hold} )      if $y->{old_hold};

        $m{patron}     //= $y->{patron};
        $m{library}    //= $y->{library};
        $m{item}       //= $y->{item};
        $m{biblio}     //= $y->{biblio};
        $m{biblioitem} //= $y->{biblioitem};
    }

    @c_ids  = _uniq_preserving_order(@c_ids);
    @h_ids  = _uniq_preserving_order(@h_ids);
    @oc_ids = _uniq_preserving_order(@oc_ids);
    @oh_ids = _uniq_preserving_order(@oh_ids);

    $m{checkouts}     = join( ',', @c_ids )  if @c_ids;
    $m{holds}         = join( ',', @h_ids )  if @h_ids;
    $m{old_checkouts} = join( ',', @oc_ids ) if @oc_ids;
    $m{old_hold}      = join( ',', @oh_ids ) if @oh_ids;

    return \%m;
}

sub _segment_is_plain_id_list_block {
    my ($seg) = @_;
    return 0 unless defined $seg && $seg =~ /\S/;
    for my $line ( split /\R/, $seg ) {
        next unless $line =~ /\S/;
        return 0 unless _line_is_digit_csv($line);
    }
    return 1;
}

sub _line_is_digit_csv {
    my ($line) = @_;
    $line =~ s/\A\s+|\s+\z//g;
    return 0 unless length $line;
    for my $field ( split /\s*,\s*/, $line ) {
        return 0 unless $field =~ /^\d+$/;
    }
    return 1;
}

sub _split_trim_ids {
    my ($s) = @_;
    return () unless defined $s && length $s;
    return map { s/\A\s+|\s+\z//gr } grep { length } split /,/, $s;
}

sub _uniq_preserving_order {
    my %seen;
    return grep { !$seen{$_}++ } @_;
}

sub _cancellation_reason_label {
    my ($code) = @_;
    return undef unless defined $code && length $code;
    my $av = Koha::AuthorisedValues->search({
        category         => 'HOLD_CANCELLATION',
        authorised_value => $code,
    })->next;
    return $av ? $av->lib : $code;
}

=head3 before_send_messages

Plugin hook that runs right before the message queue is processed
in process_message_queue.pl

=cut

sub before_send_messages {
    my ($self, $params) = @_;

    # Logs and archives are readable by the Koha user only
    my $umask = umask 0077;
    my $error;
    try {
        $self->_send_messages($params);
    } catch {
        $error = $_;
    };
    umask $umask;

    # Koha sends whatever is still pending as soon as this hook returns, even when it died
    try {
        _hold_pending_messages($params);
    } catch {
        warn "Cannot hold the pending webhook messages: $_";
    };
    die $error if defined $error;

    return;
}

=head3 _hold_pending_messages

Holds the messages of this run that are still pending for the next run, or Koha
would send their raw YAML itself: messages over the limit, messages queued while
the run was sending, and all of them when the run died before claiming any.

=cut

sub _hold_pending_messages {
    my ($params) = @_;

    return if _is_webhook_skipped($params) || C4::Context->config('webhook_test_mode');
    _hold_messages( Koha::Notice::Messages->search( { status => 'pending', %{ _build_message_filter($params) } } ) );
    return;
}

=head3 _hold_messages

Holds C<$messages> for the next run and returns how many there were.

=cut

sub _hold_messages {
    my ($messages) = @_;
    return $messages->update( { status => 'deleted', failure_code => $RETRY_FAILURE_CODE }, { no_triggers => 1 } ) + 0;
}

=head3 _is_webhook_skipped

Returns true when Koha was asked to send the messages without the webhook.

=cut

sub _is_webhook_skipped {
    my ($params) = @_;
    return ref $params->{type} eq 'ARRAY' && any { $_ eq 'skip_webhook' } @{ $params->{type} };
}

=head3 _build_message_filter

Returns the search conditions for the webhook messages Koha asked to send.
C<where> is left out on purpose: it is how a library keeps webhook messages
from Koha itself (see the README), so the plugin still has to send them.

=cut

sub _build_message_filter {
    my ($params) = @_;

    my $filter = { content => { -like => '%webhook: yes%' } };
    for my $key (qw( message_id borrowernumber )) {
        $filter->{$key} = $params->{$key} if $params->{$key};
    }

    # Koha accepts a list or a single value for each of these
    my ( $types, $letter_codes, $excluded_letter_codes )
        = map { [ grep { defined && length } ref $_ eq 'ARRAY' ? @$_ : $_ ] }
        @{$params}{qw( type letter_code exclude_letter_code )};
    $filter->{message_transport_type} = $types if @$types && $types->[0] ne 'webhook';
    $filter->{letter_code} = { -not_in => $excluded_letter_codes } if @$excluded_letter_codes;
    $filter->{letter_code} = $letter_codes                         if @$letter_codes;

    return $filter;
}

=head3 _send_messages

Claims the matching queued messages and posts each one to the webhook.

=cut

sub _send_messages {
    my ($self, $params) = @_;

    my $is_cronjob = $0 =~ /process_message_queue.pl$/;

    logaction('WEBHOOK_NOTIFICATIONS', 'STARTED', undef, undef, 'cron') if $is_cronjob;

    if (_is_webhook_skipped($params)) {
        logaction('WEBHOOK_NOTIFICATIONS', 'SKIPPED', undef, undef, 'cron') if $is_cronjob;
        return;
    }

    # Koha's web workers send single messages as they are queued, such as password resets, and must not
    # wait on the webhook. 'before_send_messages' holds the message for the next cron run.
    return unless $is_cronjob;

    my $test_mode = C4::Context->config('webhook_test_mode');
    my $verbose   = C4::Context->config('webhook_verbose') || $params->{verbose} || 0;

    my $library_name = C4::Context->preference('LibraryName');
    $library_name =~ s{[ /]}{_}g;
    my $ts       = strftime("%Y-%m-%dT%H-%M-%S", gmtime(time()));
    my $filename = "$ts-Notices-$library_name.json";

    my $archive_dir = $self->retrieve_data('archive_dir') || $default_archive_dir;
    my $realpath    = "$archive_dir/$filename";
    my $payload_format = $self->retrieve_data('payload_format') || 'full';

    my $info = {
        archive_dir    => $archive_dir,
        test_mode      => $test_mode,
        library_name   => $library_name,
        timestamp      => $ts,
        filename       => $filename,
        filepath       => $realpath,
        payload_format => $payload_format,
    };

    _make_archive_dir($archive_dir);

    local $run_log = _open_run_log("$archive_dir/$ts-Notices-$library_name.log");
    $is_cronjob && $run_log && say "WEBHOOK - LOG WRITTEN TO $archive_dir/$ts-Notices-$library_name.log";

    _log('INFO', "Running WebhookNotifications before_send_messages hook");

    if ($archive_dir) {

        if (-d $archive_dir) {
            my $dt = dt_from_string();
            $dt->subtract(days => 30);
            my $age_threshold = $dt->datetime;
            my $dirh;
            try {
                opendir $dirh, $archive_dir or die "Cannot open directory: $!";
            } catch {
                $info->{error_message} = $_;
                logaction('WEBHOOK_NOTIFICATIONS', 'CREATE_DIR_FAILED', undef, encode_json($info), 'cron') if $is_cronjob;
                die "Cannot open directory $archive_dir: $_";
            };
            my @files = readdir $dirh;
            closedir $dirh;

            foreach my $f (@files) {
                next unless $f =~ $ARCHIVE_FILE_PATTERN;
                my $filepath = "$archive_dir/$f";
                my $file_mtime = (stat($filepath))[9];
                if ($file_mtime && $file_mtime < $dt->epoch) {
                    unlink($filepath);
                } else {
                    chmod 0600, $filepath;
                }
            }
        }
    }

    $is_cronjob && say "WEBHOOK - TEST MODE" if $test_mode;
    _log('INFO', "TEST MODE IS ENABLED") if $test_mode;

    my $held_message_condition = { status => 'deleted', failure_code => $RETRY_FAILURE_CODE };
    my $stale_claim_condition  = {
        status       => 'deleted',
        failure_code => { -like => "$CLAIMED_FAILURE_CODE%" },
        updated_on   => { '<' => \[ 'NOW() - INTERVAL ? HOUR', $STALE_CLAIM_HOURS ] },
    };

    my $message_filter = _build_message_filter($params);

    # Held too long to be useful any more, e.g. a hold notice for a hold that has since expired.
    # Only the messages Koha asked to send, so a send of one message does not read the whole queue.
    Koha::Notice::Messages->search(
        {
            -or         => [ $held_message_condition, $stale_claim_condition ],
            time_queued => { '<' => \[ 'NOW() - INTERVAL ? DAY', $MAX_RETRY_DAYS ] },
            %$message_filter,
        }
    )->update( { failure_code => $EXPIRED_FAILURE_CODE }, { no_triggers => 1 } ) unless $test_mode;

    # Pending messages, plus ones held for the next run and ones claimed by a run that died
    my $search_params = {
        -or => [ { status => 'pending' }, $held_message_condition, $stale_claim_condition ],
        %$message_filter,
    };

    $is_cronjob && say "WEBHOOK - SEARCH PARAMETERS: " . Data::Dumper::Dumper($search_params) if $verbose;
    _log('INFO', "SEARCH PARAMETERS: " . Data::Dumper::Dumper($search_params));
    $info->{search_params} = $search_params;

    my $other_params = { order_by => 'message_id' };
    $other_params->{rows} = $params->{limit} if $params->{limit};
    $is_cronjob && say "OTHER PARAMETERS: " . Data::Dumper::Dumper($other_params);
    _log('INFO', "OTHER PARAMETERS: " . Data::Dumper::Dumper($other_params));
    $info->{other_params}         = $other_params;
    $info->{total_messages_count} = 0;

    my $results = {sent => 0, failed => 0};
    my @message_data;
    my $give_up = sub {
        my ($message, $failure_code) = @_;
        $message->update({status => 'deleted', failure_code => $failure_code}) unless $test_mode;
        $results->{failed}++;
        $info->{results}->{sent}->{failed}++;
    };
    my $messages_seen      = {};
    my $messages_generated = 0;

    my $skip_odue_if_other_if_sms_or_email = $self->retrieve_data('skip_odue_if_other_if_sms_or_email');
    my @odue_letter_codes = $skip_odue_if_other_if_sms_or_email ? _read_overdue_letter_codes() : ();

    my @message_ids = Koha::Notice::Messages->search( $search_params, $other_params )->get_column('message_id');

    # Get OAuth token once for this batch, and only when there is something to send
    my ( $oauth_token, $oauth_error );
    if ( @message_ids && !$test_mode ) {
        try {
            $oauth_token = $self->get_oauth_token();
            _log('INFO', "Successfully obtained OAuth token");
        } catch {
            $oauth_error = $_;
        };
    }

    # The search conditions are repeated, so a message another run claimed since the search is not taken too
    my $unclaimed_messages
        = Koha::Notice::Messages->search( { -and => [ $search_params, { message_id => \@message_ids } ] } );

    if ($oauth_error) {
        # Held rather than left pending, or Koha would send the raw templates itself
        my $held_count = @message_ids ? _hold_messages($unclaimed_messages) : 0;
        my $held_log = "Failed to get OAuth token, $held_count messages held for the next run: $oauth_error";
        $is_cronjob && say "WEBHOOK - ERROR - $held_log";
        _log('ERROR', $held_log);
        $info->{oauth_error} = $oauth_error;
        logaction('WEBHOOK_NOTIFICATIONS', 'OAUTH_FAILED', undef, encode_json($info), 'cron') if $is_cronjob;
        return;
    }

    my $run_claim = join ' ', $CLAIMED_FAILURE_CODE, $$, time, int rand 1_000_000;
    my @messages;
    if ($test_mode) {
        @messages = Koha::Notice::Messages->search( { message_id => \@message_ids }, { order_by => 'message_id' } )->as_list;
    } elsif (@message_ids) {
        $unclaimed_messages->update(
            { status => 'deleted', failure_code => $run_claim, updated_on => \'NOW()' }, { no_triggers => 1 } );
        @messages = Koha::Notice::Messages->search( { failure_code => $run_claim }, { order_by => 'message_id' } )->as_list;
    }
    _log('INFO', "FOUND " . scalar @messages . " MESSAGES TO PROCESS");

    if (scalar @messages) {

        $info->{total_messages_count} += scalar @messages;

        foreach my $m (@messages) {
            unless ( $test_mode || _renew_claim( $m, $run_claim ) ) {
                _log('INFO', "MESSAGE ${\($m->id)} skipped - claimed by another run");
                next;
            }
            $info->{results}->{types}->{$m->letter_code}->{$m->message_transport_type}++;

            try {
                $is_cronjob && say "WEBHOOK - WORKING ON MESSAGE " . $m->id if $verbose;
                _log('INFO', "WORKING ON MESSAGE " . $m->id);
                $is_cronjob && say "WEBHOOK - CONTENT:\n" . $m->content if $verbose > 2;
                my $content = $m->content();
                my ( $docs, $orphans ) = $self->load_yaml_documents_from_message_content($content);
                my $yaml    = $self->merge_webhook_yaml_documents( $docs, $orphans );

                unless ($yaml) {
                    _log('INFO', "MESSAGE ${\($m->id)} skipped - no webhook: yes YAML in content");
                    $m->update( { status => 'deleted', failure_code => $NO_YAML_FAILURE_CODE } ) unless $test_mode;
                    next;
                }

                my $patron;

                try {

                        $messages_seen->{$m->message_id} = 1;

                        my $data;
                        $data->{message} = $m->unblessed;

                        # Handle patron key first in case old checkouts or holds have been anonymized
                        try {
                            $patron         //= Koha::Patrons->find($yaml->{patron}) if $yaml->{patron};
                            $data->{patron} //= $patron->unblessed if $patron;
                        } catch {
                            $is_cronjob && say "WEBHOOK - Fetching patron failed - $_";
                        };

                        ## Handle 'checkout' / 'old_checkout' / 'old_checkouts'
                        ## Any of them may hold a merged comma-separated id list.
                        my @checkout_objects;
                        if ($yaml->{checkout}) {
                            push @checkout_objects,
                                grep { $_ }
                                map  { Koha::Checkouts->find($_) }
                                _split_trim_ids( $yaml->{checkout} );
                        }
                        for my $old_key (qw( old_checkout old_checkouts )) {
                            next unless $yaml->{$old_key};
                            push @checkout_objects,
                                grep { $_ }
                                map  { Koha::Old::Checkouts->find($_) }
                                _split_trim_ids( $yaml->{$old_key} );
                        }
                        foreach my $checkout (@checkout_objects) {
                            $patron           //= $checkout->patron;
                            $data->{patron}   = $patron->unblessed;
                            $data->{library} //= $checkout->library->unblessed;

                            my $subdata;
                            my $item = $checkout->item;
                            $subdata->{checkout}   = $checkout->unblessed;
                            $subdata->{item}       = $item->unblessed;
                            $subdata->{biblio}     = $item->biblio->unblessed;
                            $subdata->{biblioitem} = $item->biblioitem->unblessed;
                            $subdata->{itemtype}   = $item->itemtype->unblessed;

                            $data->{checkouts} //= [];
                            push( @{$data->{checkouts}}, $subdata );
                        }

                        ## Handle 'checkouts'
                        if ($yaml->{checkouts}) {
                            my @checkouts = _split_trim_ids( $yaml->{checkouts} );

                            foreach my $id (@checkouts) {
                                my $checkout = Koha::Checkouts->find($id);
                                next unless $checkout;

                                $patron //= $checkout->patron;
                                $data->{patron} //= $patron->unblessed;

                                my $subdata;
                                my $item = $checkout->item;
                                $subdata->{checkout}   = $checkout->unblessed;
                                $subdata->{library}    = $checkout->library->unblessed;
                                $subdata->{item}       = $item->unblessed;
                                $subdata->{biblio}     = $item->biblio->unblessed;
                                $subdata->{biblioitem} = $item->biblioitem->unblessed;
                                $subdata->{itemtype}   = $item->itemtype->unblessed;

                                $data->{checkouts} //= [];
                                push(@{$data->{checkouts}}, $subdata);
                            }
                        }

                        ## Handle 'hold'
                        if ($yaml->{hold}) {
                            my $hold = Koha::Holds->find($yaml->{hold});
                            $give_up->($m, "Hold with id $yaml->{hold} not found"), next unless $hold;

                            my $biblio = $hold->biblio;
                            $give_up->($m, "Bib for hold with id $yaml->{hold} not found"), next unless $biblio;

                            my $biblioitem = $biblio->biblioitem;
                            $give_up->($m, "Bib item for hold with id $yaml->{hold} not found"), next unless $biblioitem;

                            $patron //= $hold->patron;
                            $data->{patron} //= $patron->unblessed;

                            my $subdata;
                            $subdata->{hold}           = $hold->unblessed;
                            $subdata->{hold}->{cancellation_reason_description}
                                = _cancellation_reason_label($hold->cancellation_reason);
                            $subdata->{pickup_library} = $hold->branch->unblessed;
                            $subdata->{biblio}         = $biblio->unblessed;
                            $subdata->{biblioitem}     = $biblioitem->unblessed;

                            if (my $item = $hold->item) {
                                $subdata->{item}     = $item->unblessed;
                                $subdata->{itemtype} = $item->itemtype->unblessed;
                            }

                            $data->{holds} = [$subdata];
                        }

                        ## Handle 'old_hold'
                        if ($yaml->{old_hold}) {
                            my $hold = Koha::Old::Holds->find($yaml->{old_hold});
                            $give_up->($m, "Hold with id $yaml->{old_hold} not found"), next unless $hold;

                            my $biblio = Koha::Biblios->find($hold->biblionumber);
                            $give_up->($m, "Bib for old hold with id $yaml->{old_hold} not found"), next unless $biblio;

                            my $biblioitem = $biblio->biblioitem;
                            $give_up->($m, "Bib for old hold with id $yaml->{old_hold} not found"), next unless $biblioitem;

                            $patron //= $hold->patron;
                            $data->{patron} //= $patron->unblessed;

                            my $hold_data = $hold->unblessed;
                            $hold_data->{cancellation_reason_description}
                                = _cancellation_reason_label($hold->cancellation_reason);

                            my $subdata;
                            $subdata->{holds}          = [$hold_data];
                            my $pickup_library = Koha::Libraries->find($hold->branchcode);
                            $subdata->{pickup_library} = $pickup_library->unblessed if $pickup_library;
                            $subdata->{biblio}         = $biblio->unblessed;
                            $subdata->{biblioitem}     = $biblioitem->unblessed;

                            if (my $item = $hold->item) {
                                $subdata->{item}     = $item->unblessed;
                                $subdata->{itemtype} = $item->itemtype->unblessed;
                            }

                            $data->{holds} = [$subdata];
                        }

                        ## Handle 'holds'
                        if ($yaml->{holds}) {
                            my @holds = _split_trim_ids( $yaml->{holds} );

                            foreach my $id (@holds) {
                                my $hold = Koha::Holds->find($id);
                                next unless $hold;

                                $patron //= $hold->patron;
                                $data->{patron} //= $patron->unblessed;

                                my $subdata;
                                my $item = $hold->item;
                                $subdata->{hold}           = $hold->unblessed;
                                $subdata->{hold}->{cancellation_reason_description}
                                    = _cancellation_reason_label($hold->cancellation_reason);
                                $subdata->{pickup_library} = $hold->branch->unblessed;
                                if ($item) {
                                    $subdata->{item}       = $item->unblessed;
                                    $subdata->{itemtype}   = $item->itemtype->unblessed;
                                    $subdata->{biblio}     = $item->biblio->unblessed;
                                    $subdata->{biblioitem} = $item->biblioitem->unblessed;
                                }

                                $data->{holds} //= [];
                                push(@{$data->{holds}}, $subdata);
                            }
                        }

                        ## Handle misc key/value pairs
                        try {
                            $data->{library} ||= Koha::Libraries->find($yaml->{library})->unblessed if $yaml->{library};
                        } catch {
                            $is_cronjob && say "WEBHOOK - Fetching library failed - $_";
                        };

                        try {
                            $data->{item} ||= Koha::Items->find($yaml->{item})->unblessed if $yaml->{item};
                        } catch {
                            $is_cronjob && say "WEBHOOK - Fetching item failed - $_";
                        };

                        try {
                            $data->{biblio} ||= Koha::Biblios->find($yaml->{biblio})->unblessed
                                if $yaml->{biblio};
                        } catch {
                            $is_cronjob && say "WEBHOOK - Fetching biblio failed - $_";
                        };

                        try {
                            $data->{biblioitem} ||= Koha::Biblioitems->find($yaml->{biblioitem})->unblessed
                                if $yaml->{biblioitem};
                        } catch {
                            $is_cronjob && say "WEBHOOK - Fetching biblioitem failed - $_";
                        };

                        # If enabled, skip sending if this is an overdue notice *and* the patron has an sms number or email address
                        if ($m->message_transport_type eq 'phone' && $skip_odue_if_other_if_sms_or_email && any { $m->letter_code eq $_ } @odue_letter_codes) {
                            my $skip = $patron->notice_email_address || $patron->smsalertnumber;

                            if ($skip) {
                                $m->status('deleted');
                                $m->failure_code($OVERDUE_SKIPPED_FAILURE_CODE);
                                $m->update() unless $test_mode;
                                next;
                            }
                        }

                        if (keys %$data) {
                            # Prepare payload based on format setting
                            my $webhook_payload;
                            if ($payload_format eq 'minimal') {
                                $webhook_payload = $self->build_minimal_payload($data, $yaml);
                            } else {
                                $webhook_payload = _filter_payload_fields($data);
                            }

                            # Send to webhook (unless test mode)
                            my $webhook_success = 1;
                            my $is_transient_failure;
                            unless ($test_mode) {
                                my $webhook_result = $self->send_to_webhook({
                                    token   => $oauth_token,
                                    payload => $webhook_payload,
                                });

                                if ($webhook_result->{success}) {
                                    _log('INFO', "MESSAGE ${\($m->id)} sent to webhook successfully");
                                } else {
                                    $webhook_success      = 0;
                                    $is_transient_failure = _is_transient_failure( $webhook_result->{status_code} );
                                    $is_cronjob && say "WEBHOOK - ERROR - Webhook request failed: $webhook_result->{status_line}";
                                    _log('ERROR', "Webhook request failed for message ${\($m->id)}: $webhook_result->{status_line}");
                                }
                            }

                            if ($webhook_success) {
                                $m->update( { status => 'sent', failure_code => undef } ) unless $test_mode;
                                $messages_generated++;
                                push @message_data, {
                                    message_id             => $m->id,
                                    letter_code            => $m->letter_code,
                                    message_transport_type => $m->message_transport_type,
                                };
                                $is_cronjob && say "WEBHOOK - MESSAGE DATA: " . Data::Dumper::Dumper($webhook_payload) if $verbose > 1;
                                $results->{sent}++;
                                _log('INFO', "MESSAGE ${\($m->id)} SENT");
                                $info->{results}->{sent}->{successful}++;
                            } elsif ($is_transient_failure) {
                                $m->update( { status => 'deleted', failure_code => $RETRY_FAILURE_CODE } );
                                _log('INFO', "MESSAGE ${\($m->id)} held for the next run");
                                $results->{failed}++;
                                $info->{results}->{sent}->{held}++;
                            } else {
                                $give_up->($m, 'WEBHOOK_FAILED');
                            }
                        } else {
                            $give_up->($m, 'NO DATA');
                            _log('INFO', "MESSAGE ${\($m->id)} FAILED");
                        }
                    } catch {
                        $is_cronjob && say "WEBHOOK - ERROR - Processing Message ${\( $m->id )} Failed - $_";
                        _log('ERROR', "Processing Message ${\( $m->id )} Failed - $_");
                        $give_up->($m, "ERROR: $_");
                    };
            } catch {
                $is_cronjob && say "WEBHOOK - ERROR - Processing Message ${\( $m->id )} Failed - $_";
                _log('ERROR', "Processing Message ${\( $m->id )} Failed - $_");
                $give_up->($m, "ERROR: $_");
            };

            _log('INFO', "FINISHED PROCESSING MESSAGE " . $m->id);
        }
    }

    my $dev_version = '{' . 'VERSION' . '}';
    my $v           = $VERSION eq $dev_version ? "DEVELOPMENT VERSION" : $VERSION;
    my $json        = encode_json({
        json_structure_version => '4',
        webhook_plugin_version => $v,
        payload_format         => $payload_format,
        messages               => \@message_data,
    });

    if ($archive_dir) {
        write_file($realpath, $json);
        $is_cronjob && say "WEBHOOK - FILE WRITTEN TO $realpath";
        _log('INFO', "WEBHOOK - FILE WRITTEN TO $realpath");
    }

    logaction('WEBHOOK_NOTIFICATIONS', 'DONE', undef, undef, 'cron') if $is_cronjob;
    logaction('WEBHOOK_NOTIFICATIONS', 'MESSAGES_PROCESSED', undef, encode_json($info), 'cron') if $is_cronjob;
}

=head3 _open_run_log

Opens the log file of a run. A log that cannot be opened does not stop the run:
Koha would then send the raw templates itself.

=cut

sub _open_run_log {
    my ($path) = @_;
    open my $handle, '>>:encoding(UTF-8)', $path or do {
        warn "Cannot open the webhook run log $path: $!";
        return;
    };
    $handle->autoflush;
    return $handle;
}

=head3 _log

Writes C<$message> to the log of the current run.

=cut

sub _log {
    my ( $level, $message ) = @_;
    print {$run_log} strftime( '%Y/%m/%d %H:%M:%S', localtime ), " $level $message\n" if $run_log;
    return;
}

=head3 _renew_claim

Returns true when C<$message> is still claimed by this run, and restarts its
stale claim window. A run that outlasts the window loses its unsent messages
to the next run, which then sends them instead.

=cut

sub _renew_claim {
    my ( $message, $run_claim ) = @_;
    my $renewed_count = Koha::Notice::Messages->search( { message_id => $message->id, failure_code => $run_claim } )
        ->update( { updated_on => \'NOW()' }, { no_triggers => 1 } );
    return $renewed_count > 0;
}

=head3 _is_transient_failure

Returns true when a webhook response with C<$status_code> is worth retrying:
a server error, a timeout (LWP reports those as 500), a rate limit, or rejected
credentials, which say nothing about the message itself.

=cut

sub _is_transient_failure {
    my ($status_code) = @_;
    $status_code //= 0;
    return $status_code >= 500 || any { $status_code == $_ } 401, 403, 408, 429;
}

=head3 _strip_pound_comments_and_continuations

Some notice templates emit invalid YAML where free-text annotations are added
as C<#>-prefixed lines that wrap to subsequent un-prefixed continuation lines.
MessageBee-style notices look like:

  webhook: yes
  holds:
  #Title Small country houses: their repair and enlargement; forty examples
  chosen from five centuries Weaver, Lawrence
  1209903, #Title Fast like a girl: a woman's guide to using the healing power of
  burn fat, boost energy, and balance hormones Pelz, Mindy
  1209902,
  #Title The naked gun DVD gift

YAML's native C<#> handling only covers the first line of a wrapped comment;
the un-prefixed continuation lines get parsed as data and break C<YAML::XS::Load>
(typically because they reintroduce stray colons or unquoted text).

This helper strips:

=over

=item * whole-line C<#> comments (optionally indented);

=item * inline C<#> comments on id-list lines (e.g. C<1209903, #Title ...>);

=item * any subsequent prose continuation lines, up to the next structural
YAML line (blank line, digest delimiter C<---->, known plugin key like
C<webhook:>, C<patron:>, C<holds:>, or a bare numeric id line).

=back

Run before L</_normalize_yaml_flat_id_list_blocks> so the flat-id normalizer
sees clean input.

=cut

sub _strip_pound_comments_and_continuations {
    my ($text) = @_;
    return $text unless defined $text && length $text;

    my @KEYS = qw(
        webhook patron library item biblio biblioitem
        holds hold checkouts checkout old_checkout old_checkouts old_hold
    );
    my $key_re = join '|', map { quotemeta $_ } @KEYS;

    my @lines = split /\R/, $text, -1;
    my @out;
    my $in_comment_block = 0;

    for my $line (@lines) {
        my $is_structural =
               $line =~ /^\s*$/
            || $line =~ /^-{3,}\s*$/
            || $line =~ /^\s*(?:$key_re)\s*:/
            || $line =~ /^\s*\d+\s*,?\s*$/;

        if ( $line =~ /^\s*#/ ) {
            $in_comment_block = 1;
            next;
        }

        if ( $line =~ /^(\s*\d+\s*,?)\s+#.*$/ ) {
            push @out, $1;
            $in_comment_block = 1;
            next;
        }

        if ($in_comment_block) {
            if ($is_structural) {
                $in_comment_block = 0;
                push @out, $line;
            }
            next;
        }

        push @out, $line;
    }

    return join "\n", @out;
}

=head3 _normalize_yaml_flat_id_list_blocks

Some notice templates emit invalid YAML where comma-separated identifiers are
placed on their own lines after an otherwise empty mapping value, e.g.:

  webhook: yes
  holds:
  2,
  1,

C<YAML::XS::Load> rejects that. Collapse those runs into a single line
C<holds: 2,1> so parsing and the rest of this plugin behave as for a
one-line list. Optional blank lines between the key and the first id line are
skipped. Only non-negative integer ids are recognized (same as typical Koha
primary keys).

Applied to every comma-separated id field this plugin reads from YAML.
Called from L</load_yaml_documents_from_message_content> on the full message
and again on each digest segment after C<----> splitting.

=cut

sub _normalize_yaml_flat_id_list_blocks {
    my ($text) = @_;
    return $text unless defined $text && length $text;

    my @KEYS = qw( holds hold checkouts checkout old_checkout old_checkouts old_hold );
    my $key_re = join '|', map { quotemeta $_ } @KEYS;

    my @lines = split /\R/, $text, -1;
    my @out;
    my $i = 0;
    LINE:
    while ( $i < @lines ) {
        my $line = $lines[$i];
        if ( $line =~ /^($key_re):\s*$/ ) {
            my $key    = $1;
            my $cursor = $i + 1;
            while ( $cursor < @lines && $lines[$cursor] =~ /^\s*$/ ) {
                $cursor++;
            }
            my @ids;
            my $id_cursor = $cursor;
            while ( $id_cursor < @lines && $lines[$id_cursor] =~ /^\s*(\d+)\s*,?\s*$/ ) {
                push @ids, $1;
                $id_cursor++;
            }
            if (@ids) {
                push @out, "$key: " . join( ',', @ids );
                $i = $id_cursor;
                next LINE;
            }
        }
        push @out, $line;
        $i++;
    }

    return join "\n", @out;
}

=head3 _filter_payload_fields

The full payload with only the C<%PAYLOAD_FIELDS> of each row.

=cut

sub _filter_payload_fields {
    my ($data) = @_;

    my %row_lists = map { $_ => 1 } qw(checkouts holds);
    my $payload   = _filter_row_fields( { map { $_ => $data->{$_} } grep { !$row_lists{$_} } keys %$data } );
    for my $list ( grep { $data->{$_} } keys %row_lists ) {
        $payload->{$list} = [ map { _filter_row_fields($_) } @{ $data->{$list} } ];
    }

    return $payload;
}

=head3 _filter_row_fields

Picks the allow-listed fields of each row in a hash keyed by row type. Unknown keys are dropped.

=cut

sub _filter_row_fields {
    my ($rows) = @_;

    my %payload_rows;
    for my $key ( keys %$rows ) {
        my $fields = $PAYLOAD_FIELDS{ $PAYLOAD_ROW_TYPE{$key} // $key } or next;
        my $value  = $rows->{$key};
        $payload_rows{$key} = ref $value eq 'ARRAY' ? [ map { _filter_fields( $_, $fields ) } @$value ] : _filter_fields( $value, $fields );
    }

    return \%payload_rows;
}

=head3 _filter_fields

Copies the given fields of a row, skipping ones it does not have.

=cut

sub _filter_fields {
    my ( $row, $fields ) = @_;
    return unless ref $row eq 'HASH';
    return { map { exists $row->{$_} ? ( $_ => $row->{$_} ) : () } @$fields };
}

=head3 build_minimal_payload

Builds a minimal payload with just IDs and notice type.

=cut

sub build_minimal_payload {
    my ($self, $data, $yaml) = @_;

    my $payload = {
        notice_type    => $data->{message}->{letter_code},
        transport_type => $data->{message}->{message_transport_type},
        message_id     => $data->{message}->{message_id},
    };

    # Add relevant IDs based on what's available
    $payload->{patron_id}  = $data->{patron}->{borrowernumber} if $data->{patron};
    $payload->{library_id} = $data->{library}->{branchcode}    if $data->{library};

    # Add hold ID if present
    if ($data->{holds} && @{$data->{holds}}) {
        if (scalar @{$data->{holds}} == 1) {
            $payload->{hold_id} = $data->{holds}->[0]->{hold}->{reserve_id};
        } else {
            $payload->{hold_ids} = [map { $_->{hold}->{reserve_id} } @{$data->{holds}}];
        }
    }

    # Add checkout ID if present
    if ($data->{checkouts} && @{$data->{checkouts}}) {
        if (scalar @{$data->{checkouts}} == 1) {
            $payload->{checkout_id} = $data->{checkouts}->[0]->{checkout}->{issue_id};
        } else {
            $payload->{checkout_ids} = [map { $_->{checkout}->{issue_id} } @{$data->{checkouts}}];
        }
    }

    # Add item ID if present
    $payload->{item_id}   = $data->{item}->{itemnumber}   if $data->{item};
    $payload->{biblio_id} = $data->{biblio}->{biblionumber} if $data->{biblio};

    return $payload;
}

sub api_routes {
    my ($self, $args) = @_;

    my $spec_str = $self->mbf_read('openapi.json');
    my $spec     = decode_json($spec_str);

    return $spec;
}

=head3 encrypt_credentials

Encrypts OAuth2 credentials using AES-256 encryption and stores them as a base64-encoded JSON string.

=cut

sub encrypt_credentials {
    my ($self, $credentials) = @_;

    my $json = encode_json($credentials);

    # Use Koha::Encryption for AES-256 encryption
    require Koha::Encryption;
    my $cipher = Koha::Encryption->new;

    my $encrypted = $cipher->encrypt_hex($json);

    return $encrypted;
}

=head3 decrypt_credentials

Decrypts encrypted OAuth2 credentials and returns them as a hashref, or nothing when they cannot be decrypted
(e.g. a missing or changed encryption_key).

=cut

sub decrypt_credentials {
    my ($self, $encrypted_string) = @_;

    return try {
        require Koha::Encryption;
        my $credentials = decode_json( Koha::Encryption->new->decrypt_hex($encrypted_string) );
        die "not a credentials hash\n" unless ref $credentials eq 'HASH';
        $credentials;
    } catch {
        warn "$CREDENTIALS_PREFERENCE could not be decrypted: $_";
        undef;
    };
}

=head3 get_oauth_credentials

Retrieves OAuth2 credentials with fallback from system preference to koha-conf.xml.

Returns undef if credentials are not configured.

=cut

sub get_oauth_credentials {
    my ($self) = @_;

    # Return cached credentials if available
    return $oauth_credentials_cache if $oauth_credentials_cache;

    $oauth_credentials_cache = $self->_read_credentials;
    return $oauth_credentials_cache;
}

=head3 _read_credentials

Reads the credentials, uncached: the encrypted system preference wins, and one
that cannot be decrypted is not silently replaced by koha-conf.xml.

=cut

sub _read_credentials {
    my ($self) = @_;

    my $encrypted = C4::Context->preference($CREDENTIALS_PREFERENCE);
    return $encrypted ? $self->decrypt_credentials($encrypted) : _read_koha_conf_credentials();
}

=head3 _read_koha_conf_credentials

The plain text credentials in koha-conf.xml, or nothing unless all required ones are set.

=cut

sub _read_koha_conf_credentials {
    my %credentials = map { $_ => C4::Context->config("webhook_$_") } @CREDENTIAL_FIELDS;

    return unless _has_required_credentials( \%credentials );
    return \%credentials;
}

=head3 _has_required_credentials

Returns true when every required credential field is set.

=cut

sub _has_required_credentials {
    my ($credentials) = @_;
    return all { $credentials->{$_} } @REQUIRED_CREDENTIAL_FIELDS;
}

=head3 has_oauth_credentials

Checks if OAuth2 credentials are configured either in system preference or koha-conf.xml.

=cut

sub has_oauth_credentials {
    my ($self) = @_;

    return C4::Context->preference($CREDENTIALS_PREFERENCE) || _read_koha_conf_credentials() ? 1 : 0;
}

=head3 _store_credentials

Stores the OAuth2 credentials encrypted in the WebhookCredentials system preference.

=cut

sub _store_credentials {
    my ( $self, $credentials ) = @_;

    $self->set_encrypted_syspref( $CREDENTIALS_PREFERENCE, { %$credentials, customer_id => $credentials->{customer_id} // '' } );
}

=head3 set_encrypted_syspref

Encrypts and stores OAuth2 credentials as a system preference.

=cut

sub set_encrypted_syspref {
    my ($self, $preference_name, $credentials) = @_;

    my $encrypted = $self->encrypt_credentials($credentials);

    C4::Context->set_preference($preference_name, $encrypted);

    # Invalidate cache to ensure next credential retrieval fetches new values
    $oauth_credentials_cache = undef;
}

=head3 invalidate_oauth_credentials_cache

Explicitly invalidates the OAuth2 credentials cache. Useful when credentials
have been updated via admin interface.

=cut

sub invalidate_oauth_credentials_cache {
    my ($self) = @_;
    $oauth_credentials_cache = undef;
}

sub api_namespace {
    my ($self) = @_;

    return 'webhook_notifications';
}

1;
