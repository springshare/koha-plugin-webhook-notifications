package t::lib::TestCredentials;

# Valid OAuth2 credentials shared by the plugin tests

use Modern::Perl;

use Exporter qw( import );
our @EXPORT_OK = qw( %CREDENTIALS );

our %CREDENTIALS = (
    auth_url      => 'https://auth.example.com/token',
    client_id     => 'client',
    client_secret => 'secret',
    notice_url    => 'https://hooks.example.com/notice',
);

1;
