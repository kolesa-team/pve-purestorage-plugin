#!/usr/bin/env perl

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use Test::More;
use File::Temp     qw( tempdir );
use HTTP::Response ();
use PluginLoader;

my $plugin = PluginLoader::load();
my $token  = $plugin->can( 'purestorage_token' ) // BAIL_OUT( "$plugin has no purestorage_token" );

# The FlashArray API tokens live in a root-only file of the cluster file system. Older plugin versions read the token
# only from storage.cfg, so storage.cfg keeps a copy of it (deprecated) and both versions work in one cluster.
local $PVE::Storage::Custom::PureStoragePlugin::SECRET_DIR = tempdir( CLEANUP => 1 );
my $dir  = $PVE::Storage::Custom::PureStoragePlugin::SECRET_DIR;
my $file = "$dir/pure1.pw";

sub file_token { my ( $f ) = @_; open( my $fh, '<', $f // $file ) or return undef; chomp( my $line = <$fh> ); return $line }

sub write_file { my ( $f, $text ) = @_; open( my $fh, '>', $f ) or die $!; print { $fh } $text; close $fh }

# The section of the storage in storage.cfg as PVE has it before an update.
my %section = ( pure1 => { address => 'a' } );
{
  no warnings qw( redefine once );
  *PVE::Storage::Custom::PureStoragePlugin::storage_section = sub { return $section{ $_[0] } // {} };
}

ok( $plugin->plugindata()->{ 'sensitive-properties' }{ token }, 'PVE hands the token to the hooks, which write the secret file' );
ok( $plugin->options()->{ token }{ optional },                  'the token is optional for PVE (a sensitive property must be), on_add_hook requires it' );

eval { $plugin->on_add_hook( 'pure1', { address => 'a' } ) };
like( $@, qr/token/, 'adding a storage without a token fails' );

# PVE writes $added to storage.cfg after this hook: without a copy there a node with an older version cannot load
# the section, and its pvesm status and writes of storage.cfg fail.
my $added = { address => 'a,b' };
$plugin->on_add_hook( 'pure1', $added, token => 'tok-a,tok-b' );
is_deeply(
  [ file_token(),  $added->{ token } ],
  [ 'tok-a,tok-b', 'tok-a,tok-b' ],
  'adding a storage writes the tokens of both arrays to the secret file and a copy to storage.cfg for older versions'
);

# A storage added by an older plugin version keeps its token in storage.cfg until it is set again.
is( $token->( 'pure2', { token => 'old' } ), 'old',         'without a secret file the token from storage.cfg is used (deprecated)' );
is( $token->( 'pure1', { token => 'old' } ), 'tok-a,tok-b', 'the secret file wins over a token left in storage.cfg' );

my $update = { content => 'images' };
$plugin->on_update_hook( 'pure1', $update );
is_deeply( [ file_token(), exists $update->{ token } ], [ 'tok-a,tok-b', '' ], 'an update without a token touches neither the file nor storage.cfg' );

# PVE merges $update into storage.cfg after this hook: a stale copy there makes an older node fail to log in (401).
$update = {};
$plugin->on_update_hook( 'pure1', $update, token => 'new' );
is_deeply( [ file_token(), $update->{ token } ], [ 'new', 'new' ], 'setting the token writes the file and the copy in storage.cfg' );

# Storage API 13 and newer call the hook through the on_update_hook_full of the base class.
$plugin->on_update_hook_full( 'pure1', $section{ pure1 }, $update = {}, [], { token => 'via-full' } );
is_deeply( [ file_token(), $update->{ token } ], [ 'via-full', 'via-full' ], 'on_update_hook_full of PVE reaches the token hook' );

# A storage without a token cannot log in on any node, and a node with an older version cannot load its section.
eval { $plugin->on_update_hook( 'pure1', {}, token => undef ) };
is_deeply( [ $@ =~ /token/ ? 1 : 0, file_token() ], [ 1, 'via-full' ], 'deleting the token is refused and the file is kept' );

# A blank address or token, one token too few or too many, or a line break in the token would leave a storage that
# fails on every node (or a token file that storage.cfg refuses to copy): refused before anything is written.
for my $case (
  [ 'an empty address',                          sub { $plugin->on_update_hook( 'pure1', { address => '' } ) },               qr/address/ ],
  [ 'a blank address',                           sub { $plugin->on_update_hook( 'pure1', { address => ' ' } ) },              qr/address/ ],
  [ 'a second address without its token',        sub { $plugin->on_update_hook( 'pure1', { address => 'a,b' } ) },            qr/token/ ],
  [ 'an empty token',                            sub { $plugin->on_update_hook( 'pure1', {}, token => '' ) },                 qr/token/ ],
  [ 'a token with a line break',                 sub { $plugin->on_update_hook( 'pure1', {}, token => "t2\r" ) },             qr/line break/ ],
  [ 'a second token without its address',        sub { $plugin->on_update_hook( 'pure1', {}, token => 't1,t2' ) },            qr/address/ ],
  [ 'adding two arrays with one token',          sub { $plugin->on_add_hook( 'pure3', { address => 'a,b' }, token => 't' ) }, qr/token/ ],
  [ 'adding a storage with an empty token',      sub { $plugin->on_add_hook( 'pure3', { address => 'a' }, token => '' ) },    qr/token/ ],
  [ 'adding a storage with a line in the token', sub { $plugin->on_add_hook( 'pure3', { address => 'a' }, token => "t\n" ) }, qr/line break/ ],
  )
{
  my ( $name, $call, $error ) = @$case;
  eval { $call->() };
  is_deeply( [ $@ =~ $error ? 1 : 0, file_token(), -e "$dir/pure3.pw" ? 1 : 0 ], [ 1, 'via-full', 0 ], "$name is refused, no token file changes" );
}

# A token file that is empty or cannot be read must not stop a storage whose storage.cfg still holds the copy.
write_file( "$dir/pure7.pw", "\n" );
is( $token->( 'pure7', { token => 'copy' } ), 'copy', 'an empty token file falls back to the copy in storage.cfg' );
{
  no warnings qw( redefine once );
  local $SIG{ __WARN__ } = sub { };
  local *PVE::Storage::Custom::PureStoragePlugin::file_read_firstline = sub { die "exists but open for reading failed - Input/output error\n" };
  is( $token->( 'pure8', { token => 'copy' } ), 'copy', 'a token file that cannot be read falls back to the copy in storage.cfg' );
}

# The deprecation warning names the storage once per process, not on every call to the array.
{
  my @warnings;
  local $SIG{ __WARN__ } = sub { push @warnings, $_[0] if $_[0] =~ /deprecated/ };
  $token->( $_, { token => 'old' } ) for qw( pure5 pure5 pure6 );
  is_deeply( [ map { /storage '(\w+)'/ ? $1 : '' } @warnings ], [qw( pure5 pure6 )], 'the deprecated token is reported once per storage' );
}

# The login sends the token from the file, not the copy in storage.cfg, which an older node may have left stale.
{
  no warnings qw( redefine once );
  my @sent;
  local *LWP::UserAgent::request = sub {
    my ( $self, $request ) = @_;
    push @sent, $request->header( 'api-token' );
    my $response = HTTP::Response->new( 200, 'OK', [ 'Content-Type' => 'application/json', 'x-auth-token' => 'session' ], '{"items":[]}' );
    $response->request( $request );
    return $response;
  };
  write_file( "$dir/pure10.pw", "tok-file\n" );
  $plugin->can( 'purestorage_api_call' )
    ->( { address => 'https://array.invalid', token => 'tok-cfg', check_ssl => 1 }, { type => 'login', method => 'POST' }, 0, 'pure10' );
  is( $sent[0], 'tok-file', 'the login uses the token file' );
}

# The session caches of the arrays live next to the token; removing the storage leaves no secret of it behind.
$section{ pure1 } = { address => 'a' };
$plugin->on_add_hook( 'pure1', { address => 'a' }, token => 'x' );
my @files = map { "$dir/$_" } qw( pure1_array0.json pure1_array1.json pure2_array0.json );
write_file( $_, '' ) for @files;
$plugin->on_delete_hook( 'pure1', {} );
is_deeply( [ grep { -e } $file, @files ], [ $files[2] ], 'removing the storage removes its token and session caches, not those of another storage' );

write_file( "$dir/pure4.pw", "t\n" );
eval { $plugin->on_delete_hook( 'pure4', {} ) };
is_deeply( [ $@, -e "$dir/pure4.pw" ? 1 : 0 ], [ '', 0 ], 'removing a storage without session caches removes its token file' );

done_testing;
