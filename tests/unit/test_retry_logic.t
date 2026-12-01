#!/usr/bin/env perl

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use Test::More;
use File::Temp qw( tempdir );
use HTTP::Response;
use JSON::XS   qw( encode_json );
use File::Temp qw( tempdir );
use PluginLoader;

my $plugin      = PluginLoader::load();
my $request     = $plugin->can( 'purestorage_http_request' ) // BAIL_OUT( "$plugin has no purestorage_http_request" );
my $write_cache = $plugin->can( 'write_token_cache' )        // BAIL_OUT( "$plugin has no write_token_cache" );
my $read_cache  = $plugin->can( 'read_token_cache' )         // BAIL_OUT( "$plugin has no read_token_cache" );
my $session_key = $plugin->can( 'session_key' )              // BAIL_OUT( "$plugin has no session_key" );
my ( $SUCCESS, $API_ERROR, $NETWORK_ERROR ) = map { $plugin->can( $_ )->() } qw( ERROR_SUCCESS ERROR_API_ERROR ERROR_NETWORK_ERROR );

# A user agent that answers from a script and records the requests it got.
package ScriptedUA {
  sub new { my ( $class, @responses ) = @_; return bless { responses => [@responses], seen => [] }, $class }

  sub request {
    my ( $self, $req ) = @_;
    push @{ $self->{ seen } }, $req;
    return shift @{ $self->{ responses } } // die "no scripted response left for " . $req->method . ' ' . $req->uri . "\n";
  }
  sub seen { @{ $_[0]{ seen } } }
}

sub json_response {
  my ( $code, $body, %headers ) = @_;
  my $r = HTTP::Response->new( $code );
  $r->header( 'Content-Type' => 'application/json', %headers );
  $r->content( encode_json( $body ) );
  return $r;
}

sub config {
  my ( $ua, %over ) = @_;
  return { ua => $ua, url => 'https://array.test', token => 'api-token-1', auth_token => 'session-old', ttl => 3600, %over };
}

# A cache file the array has already rejected, still well inside its TTL.
sub rejected_cache {
  my ( $token ) = @_;
  my $dir       = tempdir( CLEANUP => 1 );
  my $path      = "$dir/pure_array0.json";
  my $now       = time();
  $write_cache->(
    $path,
    {
      auth_token => $token,
      request_id => 'req-old',
      key        => $session_key->( 'https://array.test', 'api-token-1' ),
      created_at => $now,
      ttl        => 3600,
      expires_at => $now + 3600
    }
  );
  return $path;
}

# --- success on the first try: no login, no retry ---
{
  my $ua = ScriptedUA->new( json_response( 200, { items => [ { name => 'v1' } ] } ) );
  my ( $error, $content ) = $request->( config( $ua ), 'volumes', 'GET', 0 );
  is( $error,                                     $SUCCESS,      'success on the first request' );
  is( scalar $ua->seen,                           1,             'one request, no retry' );
  is( ( $ua->seen )[0]->header( 'x-auth-token' ), 'session-old', 'the cached session token is sent' );
  is( $content->{ items }[0]{ name },             'v1',          'JSON body is decoded' );
}

# --- 401 on a cached token: log in again, retry once, succeed ---
{
  my $ua = ScriptedUA->new(
    json_response( 401, { errors => [ { message => 'expired' } ] } ),
    json_response( 200, {}, 'x-auth-token' => 'session-new' ),
    json_response( 200, { items => [] } ),
  );
  my $config    = config( $ua );
  my ( $error ) = $request->( $config, 'volumes', 'GET', 0 );
  my @seen      = $ua->seen;
  is( $error,       $SUCCESS, 'success after one re-login' );
  is( scalar @seen, 3,        'request, login, retried request' );
  like( $seen[1]->uri, qr{/login$}, 'the second request is the login' );
  is( $seen[1]->header( 'api-token' ),    'api-token-1', 'the login sends the array API token' );
  is( $seen[2]->header( 'x-auth-token' ), 'session-new', 'the retry carries the new session token' );
  is( $config->{ auth_token },            'session-new', 'the config holds the new session token' );
}

# --- 401 again after the retry: give up, never loop, and drop the rejected session ---
{
  my $path = rejected_cache( 'session-old' );
  my $ua   = ScriptedUA->new(
    json_response( 401, { errors => [ { message => 'expired' } ] } ),
    json_response( 200, {}, 'x-auth-token' => 'session-new' ),
    json_response( 401, { errors => [ { message => 'still expired' } ] } ),
  );
  my $config = config( $ua, cache_path => $path );
  my ( $error, $content ) = $request->( $config, 'volumes', 'GET', 0 );
  is( $error,                             $API_ERROR,      'a second 401 is returned as an API error' );
  is( scalar $ua->seen,                   3,               'exactly one retry: three requests in total' );
  is( $content->{ errors }[0]{ message }, 'still expired', 'the last error body is returned' );
  ok( !-f $path,                        'the cache file is gone when the retry is rejected too' );
  ok( !defined $config->{ auth_token }, 'the rejected session is cleared from the config' );
}

# --- other errors are not retried ---
{
  my $ua = ScriptedUA->new( json_response( 500, { errors => [ { message => 'boom' } ] } ) );
  my ( $error ) = $request->( config( $ua ), 'volumes', 'GET', 0 );
  is( $error,           $API_ERROR, 'a 500 is an API error' );
  is( scalar $ua->seen, 1,          'a 500 is not retried' );
}

# --- "Invalid session." on a non-401 status: log in again, same as a 401 ---
{
  my $ua = ScriptedUA->new(
    json_response( 500, { errors => [ { message => 'Invalid session.', location_context => { resource_type => 'remote-arrays', name => 'pure01' } } ] } ),
    json_response( 200, {}, 'x-auth-token' => 'session-new' ),
    json_response( 200, { items => [] } ),
  );
  my $config    = config( $ua );
  my ( $error ) = $request->( $config, 'volume-connections', 'POST', 0 );
  my @seen      = $ua->seen;
  is( $error,       $SUCCESS, 'success after Invalid session on HTTP 500' );
  is( scalar @seen, 3,        'request, login, retried request' );
  like( $seen[1]->uri, qr{/login$}, 'the second request is the login' );
  is( $seen[2]->header( 'x-auth-token' ), 'session-new', 'the retry carries the new session token' );
  is( $config->{ auth_token },            'session-new', 'the config holds the new session token' );
}

# --- a rejected token still inside its TTL must not be loaded again in place of a login ---
{
  my $path = rejected_cache( 'session-old' );
  my $ua   = ScriptedUA->new(
    json_response( 401, { errors => [ { message => 'Invalid session.' } ] } ),
    json_response( 200, {}, 'x-auth-token' => 'session-new' ),
    json_response( 200, { items => [] } ),
  );
  my $config    = config( $ua, cache_path => $path );
  my ( $error ) = $request->( $config, 'volumes', 'GET', 0 );
  my @seen      = $ua->seen;
  is( $error,       $SUCCESS, 'success after rejecting a cached token that has not expired' );
  is( scalar @seen, 3,        'the unexpired cache file does not skip the login' );
  like( $seen[1]->uri, qr{/login$}, 'login follows the rejected cache' );
  is( $seen[2]->header( 'x-auth-token' ),     'session-new', 'the retry does not send the rejected token' );
  is( $read_cache->( $path )->{ auth_token }, 'session-new', 'the cache file stores the new session' );
}

# --- the same cache file on the failover status ---
{
  my $path = rejected_cache( 'session-old' );
  my $ua   = ScriptedUA->new(
    json_response( 500, { errors => [ { message => 'Invalid session.' } ] } ),
    json_response( 200, {}, 'x-auth-token' => 'session-new' ),
    json_response( 200, { items => [] } ),
  );
  my ( $error ) = $request->( config( $ua, cache_path => $path ), 'volumes', 'GET', 0 );
  is( $error,                                 $SUCCESS,      'HTTP 500 Invalid session with a live cache file recovers' );
  is( scalar $ua->seen,                       3,             'login is not skipped for the failover status' );
  is( $read_cache->( $path )->{ auth_token }, 'session-new', 'the failover path replaces the cache file' );
}

# --- a non-JSON answer is a network error ---
{
  my $html = HTTP::Response->new( 502 );
  $html->header( 'Content-Type' => 'text/html' );
  $html->content( '<html>Bad Gateway</html>' );
  my ( $error, $content ) = $request->( config( ScriptedUA->new( $html ) ), 'volumes', 'GET', 0 );
  is( $error, $NETWORK_ERROR, 'a non-JSON error answer is a network error' );
  like( $content->{ response }, qr/Bad Gateway/, 'the raw body is kept' );
}

# --- pagination token from the x-next-token header ---
{
  my $ua = ScriptedUA->new( json_response( 200, { items => [] }, 'x-next-token' => 'abc123' ) );
  my ( undef, $content ) = $request->( config( $ua ), 'volumes', 'GET', 0 );
  is( $content->{ continuation_token }, 'abc123', 'x-next-token fills continuation_token' );

  $ua = ScriptedUA->new( json_response( 200, { items => [], continuation_token => 'from-body' }, 'x-next-token' => 'abc123' ) );
  ( undef, $content ) = $request->( config( $ua ), 'volumes', 'GET', 0 );
  is( $content->{ continuation_token }, 'from-body', 'a continuation_token in the body wins over the header' );
}

# --- an ignorable connection error after a re-login is still success ---
# purestorage_api_call builds its own user agent, so the script is on LWP::UserAgent::request.
{
  no warnings qw( redefine once );
  my @responses = (
    json_response( 401, { errors => [ { message => 'Invalid session.' } ] } ),
    json_response( 200, {}, 'x-auth-token' => 'session-new', 'x-request-id' => 'req-new' ),
    json_response( 400, { errors => [ { message => 'Connection does not exist.' } ] } ),
  );
  local *LWP::UserAgent::request = sub {
    my ( $self, $req ) = @_;
    my $response = shift @responses // die "no scripted response left for " . $req->method . ' ' . $req->uri . "\n";
    $response->request( $req );
    return $response;
  };

  my $scfg = {
    address       => 'https://array.test',
    token         => 'api-token-1',
    check_ssl     => 1,
    _auth_token0  => 'session-old',
    _session_key0 => $session_key->( 'https://array.test', 'api-token-1' ),
  };
  my $action = {
    name   => 'delete volume connection',
    type   => 'connections',
    method => 'DELETE',
    ignore => [ 'Volume has been destroyed.', 'Connection does not exist.' ]
  };
  local $PVE::Storage::Custom::PureStoragePlugin::SECRET_DIR = tempdir( CLEANUP => 1 );
  my $api = $plugin->can( 'purestorage_api_call' ) // BAIL_OUT( "$plugin has no purestorage_api_call" );
  ok( eval { $api->( $scfg, $action, 1, 'pure1' ); 1 }, 'the call returns after a re-login and "Connection does not exist."' )
    or diag( $@ );
  is( $scfg->{ _auth_token0 }, 'session-new', 'the new session is stored on the storage config' );
}

# --- a session belongs to one array and one API token: after the address or the token of the storage changes, a
# session cached for the old pair would be sent to the new array until the cache aged out (up to 0.8 x token_ttl) ---
{
  my $cache = tempdir( CLEANUP => 1 ) . '/pure1_array0.json';
  my $first = ScriptedUA->new( json_response( 200, {}, 'x-auth-token' => 'session-a' ), json_response( 200, { items => [] } ) );
  $request->( config( $first, url => 'https://a.test', auth_token => undef, cache_path => $cache ), 'volumes', 'GET', 0 );

  my $ua = ScriptedUA->new( json_response( 200, {}, 'x-auth-token' => 'session-b' ), json_response( 200, { items => [] } ) );
  $request->( config( $ua, url => 'https://b.test', auth_token => undef, cache_path => $cache ), 'volumes', 'GET', 0 );
  my @seen = $ua->seen;
  like( $seen[0]->uri, qr{^https://b\.test/.*/login$}, 'a session cached for another array is not used: the new array gets a login' );

  $ua = ScriptedUA->new( json_response( 200, {}, 'x-auth-token' => 'session-c' ), json_response( 200, { items => [] } ) );
  $request->( config( $ua, url => 'https://b.test', token => 'api-token-2', auth_token => undef, cache_path => $cache ), 'volumes', 'GET', 0 );
  like( ( $ua->seen )[0]->uri, qr{/login$}, 'a session cached for another API token is not used' );
}

# --- the session cached in the file is used by the next call only for the same array and API token ---
{
  no warnings qw( redefine once );
  local $PVE::Storage::Custom::PureStoragePlugin::SECRET_DIR = tempdir( CLEANUP => 1 );
  my @seen;
  local *LWP::UserAgent::request = sub {
    my ( $self, $req ) = @_;
    push @seen, $req;
    my $r = $req->uri->path =~ m{/login$} ? json_response( 200, {}, 'x-auth-token' => 'session-' . scalar @seen ) : json_response( 200, { items => [] } );
    $r->request( $req );
    return $r;
  };
  my $call = $plugin->can( 'purestorage_api_call' );
  $call->( { address => 'https://a.test', token => 't1', check_ssl => 1 }, { type => 'volumes', method => 'GET' }, 0, 'pure1' );
  @seen = ();
  $call->( { address => 'https://b.test', token => 't1', check_ssl => 1 }, { type => 'volumes', method => 'GET' }, 0, 'pure1' );
  like( $seen[0]->uri, qr{^https://b\.test/.*/login$}, 'a new address of the storage logs in instead of reusing the cached session' );
}

done_testing;
