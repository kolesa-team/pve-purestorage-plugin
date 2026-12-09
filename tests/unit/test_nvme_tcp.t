#!/usr/bin/env perl

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use File::Path qw( make_path );
use File::Temp qw( tempdir );
use Test::More;
use PluginLoader;

my $plugin = PluginLoader::load();
my $pkg    = 'PVE::Storage::Custom::PureStoragePlugin';

my $nguid_of    = $plugin->can( 'nguid_from_serial' )          // BAIL_OUT( "$plugin has no nguid_from_serial" );
my $host_path   = $plugin->can( 'volume_host_path' )           // BAIL_OUT( "$plugin has no volume_host_path" );
my $confirmed   = $plugin->can( 'nvme_path_confirmed' )        // BAIL_OUT( "$plugin has no nvme_path_confirmed" );
my $live        = $plugin->can( 'nvme_live_controllers' )      // BAIL_OUT( "$plugin has no nvme_live_controllers" );
my $no_ctrl     = $plugin->can( 'nvme_no_controller_message' ) // BAIL_OUT( "$plugin has no nvme_no_controller_message" );
my $subsys_nqns = $plugin->can( 'purestorage_subsystem_nqns' ) // BAIL_OUT( "$plugin has no purestorage_subsystem_nqns" );
my $check       = $plugin->can( 'check_protocol' )             // BAIL_OUT( "$plugin has no check_protocol" );
my $host_ok     = $plugin->can( 'assert_nvme_host' )           // BAIL_OUT( "$plugin has no assert_nvme_host" );
my $wait_nvme   = $plugin->can( 'wait_for_nvme_volume' )       // BAIL_OUT( "$plugin has no wait_for_nvme_volume" );

# 00, the first 14 hex digits of the serial, the OUI 24a937, and the last 10. The kernel prints the same
# value with dashes in sysfs; the by-id name does not.
my $serial = '8476f68c18374e7700016a63';
my $nguid  = '008476f68c18374e24a9377700016a63';
is( $nguid_of->( $serial ),       $nguid, 'the NGUID is built from the volume serial' );
is( $nguid_of->( uc( $serial ) ), $nguid, 'the serial is accepted in either case' );
eval { $nguid_of->( 'abc' ) };
like( $@, qr/not 24 hex digits/, 'a serial that is not 24 hex digits is refused' );

my ( $path, $id ) = $host_path->( { protocol => 'nvme-tcp' }, $serial );
is( $path, "/dev/disk/by-id/nvme-eui.$nguid", 'the NVMe device path is the eui by-id link' );
is( $id,   $nguid,                            'the identity returned with that path is the NGUID' );
( $path, $id ) = $host_path->( {}, $serial );
like( $path, qr{^/dev/disk/by-id/wwn-0x}, 'iSCSI and Fibre Channel keep the WWN by-id path' );
unlike( $id, qr/^00/, 'the SCSI identity stays the WWID' );

my $root  = tempdir( CLEANUP => 1 );
my $sysfs = "$root/sys";
make_path( "$sysfs/nvme0n1" );
my $disk = "$root/nvme0n1";
open( my $disk_fh, '>', $disk ) or die $!;
close $disk_fh;
my $link = "$root/nvme-eui.$nguid";
symlink( $disk, $link ) or die $!;

sub write_nguid {
  open( my $fh, '>', "$sysfs/nvme0n1/nguid" ) or die $!;
  print { $fh } "$_[0]\n";
  close $fh;
}
write_nguid( '008476f6-8c18-374e-24a9-377700016a63' );

no warnings 'once';
local $PVE::Storage::Custom::PureStoragePlugin::SYSFS_BLOCK      = $sysfs;
local $PVE::Storage::Custom::PureStoragePlugin::NVME_MAP_TIMEOUT = 1;
{
  no warnings 'redefine';
  local *PVE::Storage::Custom::PureStoragePlugin::is_block_device = sub { return $_[0] eq $link };
  ok( $confirmed->( $link, $nguid ), 'a by-id link is accepted when the sysfs NGUID matches, dashes included' );
  write_nguid( '001111111111111124a9372222222222' );
  ok( !$confirmed->( $link, $nguid ), 'a by-id link that points at a different namespace is not accepted' );
  write_nguid( '008476f6-8c18-374e-24a9-377700016a63' );
}

my $nqn_a = 'nqn.2010-06.com.purestorage:flasharray.aaa';
my $nqn_b = 'nqn.2010-06.com.purestorage:flasharray.bbb';

sub nvme_path {
  my ( $name, $state, $transport ) = @_;
  return { Name => $name, State => $state, Transport => $transport // 'tcp', Address => 'traddr=10.0.0.1,trsvcid=4420' };
}

sub subsys {
  my ( $nqn, @paths ) = @_;
  return { Name => 'nvme-subsys0', NQN => $nqn, Paths => \@paths };
}

# nvme-cli 2.x wraps subsystems in a host list. Older releases return one object with Subsystems.
my $wrapped =
  [ { HostNQN => 'nqn.2014-08.org.nvmexpress:uuid:host', Subsystems => [ subsys( $nqn_a, nvme_path( 'nvme0', 'live' ), nvme_path( 'nvme1', 'connecting' ) ) ] }
  ];
my $flat = {
  Subsystems => [
    subsys( $nqn_a,                                  nvme_path( 'nvme0', 'live' ), nvme_path( 'nvme2', 'live', 'fc' ), nvme_path( 'nvme0', 'live' ) ),
    subsys( $nqn_b,                                  nvme_path( 'nvme3', 'live' ) ),
    subsys( 'nqn.2014-08.org.nvmexpress:uuid:other', nvme_path( 'nvme4', 'live' ) )
  ]
};

my ( $ctrls, $missing ) = $live->( $wrapped, [$nqn_a] );
is_deeply( $ctrls,   ['nvme0'], 'a live TCP controller is rescanned and a connecting one is not' );
is_deeply( $missing, [],        'a subsystem that has a live controller is not missing' );

( $ctrls, $missing ) = $live->( $flat, undef );
is_deeply( $ctrls,   [qw( nvme0 nvme3 )], 'without an NQN list every FlashArray subsystem is used, once, and FC is not' );
is_deeply( $missing, [],                  'a prefix match has no required subsystem to report missing' );

( $ctrls, $missing ) = $live->( $flat, [ $nqn_a, 'nqn.2010-06.com.purestorage:flasharray.down' ] );
is_deeply( $ctrls,   ['nvme0'],                                       'an exact NQN list does not rescan another FlashArray on the node' );
is_deeply( $missing, ['nqn.2010-06.com.purestorage:flasharray.down'], 'a requested subsystem with no live controller is reported' );

( $ctrls, $missing ) = $live->( $wrapped, [ uc( $nqn_a ) ] );
is_deeply( $ctrls, ['nvme0'], 'an NQN matches without regard to case' );

( $ctrls, $missing ) = $live->( { Subsystems => [ subsys( $nqn_a, nvme_path( 'nvme0', 'connecting' ) ) ] }, [$nqn_a] );
is_deeply( $ctrls,   [],       'no live controller means nothing to rescan' );
is_deeply( $missing, [$nqn_a], 'the subsystem with only a connecting controller is missing' );
like( $no_ctrl->( $nqn_a ), qr/No live NVMe\/TCP controller for subsystem \Q$nqn_a\E/, 'the error names the subsystem' );
like( $no_ctrl->( $nqn_a ), qr/nvmeof storage/,                                        'the error says the connection is an nvmeof storage' );
unlike( $no_ctrl->(), qr/nvme connect/, 'the error does not offer to connect from the plugin' );

# GET arrays supplies the NQN. One array that omits it drops the list, and the caller uses the prefix.
my @responses;
my @indexes;
{
  no warnings 'redefine';
  local *PVE::Storage::Custom::PureStoragePlugin::purestorage_api_call = sub {
    my ( $scfg, $action, $all, $storeid, $index ) = @_;
    push @indexes, [ $all, $index, $action->{ type } ];
    return $responses[$index];
  };
  @responses = ( { items => [ { nqn => $nqn_a } ] }, { items => [ { nqn => "  $nqn_b  " } ] } );
  is_deeply( [ $subsys_nqns->( { address => 'https://a,https://b' }, 'pure' ) ], [ $nqn_a, $nqn_b ], 'each array is asked, and the NQN is trimmed' );
  is_deeply( \@indexes, [ [ 0, 0, 'arrays' ], [ 0, 1, 'arrays' ] ], 'the NQN is read from that array, not from the last success of a fan-out' );

  @indexes   = ();
  @responses = ( { items => [ { nqn => $nqn_a } ] }, { items => [ {} ] } );
  is_deeply( [ $subsys_nqns->( { address => 'https://a,https://b' }, 'pure' ) ], [], 'an array with no NQN falls back to the prefix for every array' );

  @indexes = ();
  local *PVE::Storage::Custom::PureStoragePlugin::purestorage_api_call = sub { die "array unreachable\n" };
  is_deeply( [ $subsys_nqns->( { address => 'https://a,https://b' }, 'pure' ) ], [], 'a failed NQN read falls back to the prefix instead of failing the map' );
}

my $cli = "$root/nvme";
open( my $cli_fh, '>', $cli ) or die $!;
print { $cli_fh } "#!/bin/sh\nexit 0\n";
close $cli_fh;
chmod 0755, $cli or die $!;
my $mp = "$root/multipath";
open( my $mp_fh, '>', $mp ) or die $!;
print { $mp_fh } "Y\n";
close $mp_fh;

# nvme-tcp needs the nvmeof storage of PVE 9.3. The binary and native multipath are checked only then.
*PVE::Storage::APIVER = sub { 17 }
  unless PVE::Storage->can( 'APIVER' );
{
  no warnings 'redefine';
  local *PVE::Storage::APIVER = sub { 11 };
  is( $check->( {} ), 'iscsi', 'iSCSI is unchanged on an older storage API' );
  eval { $check->( { protocol => 'nvme-tcp' } ) };
  like( $@, qr/storage API 17/, 'nvme-tcp is refused before Proxmox VE 9.3' );
  eval { $check->( { protocol => 'nvme' } ) };
  like( $@, qr/Use nvme-tcp/, 'the old nvme value is refused with the name to use' );
  eval { $check->( { protocol => 'sas' } ) };
  like( $@, qr/isn't a valid protocol/, 'an unknown protocol is refused' );
}
{
  no warnings 'redefine';
  local *PVE::Storage::APIVER = sub { 17 };
  is( $check->( { protocol => 'nvme-tcp' } ), 'nvme-tcp', 'adding nvme-tcp on API 17 does not require nvme-cli or a loaded nvme_core' );

  local $PVE::Storage::Custom::PureStoragePlugin::NVME_CLI       = "$root/missing-nvme";
  local $PVE::Storage::Custom::PureStoragePlugin::NVME_MULTIPATH = $mp;
  eval { $host_ok->() };
  like( $@, qr/nvme-cli/, 'the first rescan without nvme-cli fails' );

  local $PVE::Storage::Custom::PureStoragePlugin::NVME_CLI       = $cli;
  local $PVE::Storage::Custom::PureStoragePlugin::NVME_MULTIPATH = "$root/no-such-multipath";
  ok( eval { $host_ok->(); 1 }, 'nvme_core not loaded yet is not a multipath error' ) or diag( $@ );

  local $PVE::Storage::Custom::PureStoragePlugin::NVME_MULTIPATH = $mp;
  open( my $off, '>', $mp ) or die $!;
  print { $off } "N\n";
  close $off;
  eval { $host_ok->() };
  like( $@, qr/multipath=Y/, 'nvme_core loaded without native multipath is refused' );

  open( my $on, '>', $mp ) or die $!;
  print { $on } "Y\n";
  close $on;
  ok( eval { $host_ok->(); 1 }, 'nvme-cli and native multipath pass the host check' ) or diag( $@ );
}

my @cmds;
my $scfg = { protocol => 'nvme-tcp', address => 'https://a' };
{
  no warnings 'redefine';
  local *PVE::Storage::APIVER                                                = sub { 17 };
  local $PVE::Storage::Custom::PureStoragePlugin::NVME_CLI                   = $cli;
  local $PVE::Storage::Custom::PureStoragePlugin::NVME_MULTIPATH             = $mp;
  local *PVE::Storage::Custom::PureStoragePlugin::is_block_device            = sub { return $_[0] eq $link };
  local *PVE::Storage::Custom::PureStoragePlugin::purestorage_get_wwn        = sub { return ( $link, $nguid ) };
  local *PVE::Storage::Custom::PureStoragePlugin::purestorage_subsystem_nqns = sub { return ( $nqn_a ) };
  local *PVE::Storage::Custom::PureStoragePlugin::nvme_list_subsys           = sub { return $wrapped };
  local *PVE::Storage::Custom::PureStoragePlugin::exec_command               = sub { push @cmds, [ @{ $_[0] } ]; return 1 };
  local *PVE::Storage::Custom::PureStoragePlugin::multipath_check            = sub { die "multipath used\n" };

  @cmds = ();
  my $mapped = $plugin->map_volume( 'pure', $scfg, 'vm-100-disk-0' );
  is( $mapped,      $link,        'map_volume returns the confirmed eui path' );
  is( scalar @cmds, 1,            'one rescan' );
  is( $cmds[0][1],  'ns-rescan',  'the rescan is nvme ns-rescan' );
  is( $cmds[0][2],  '/dev/nvme0', 'the live controller is rescanned' );
  my $connected = 0;
  foreach my $argv ( @cmds ) {
    $connected = 1 if grep { $_ eq 'connect' } @$argv;
  }
  ok( !$connected, 'map_volume does not run nvme connect' );

  local *PVE::Storage::Custom::PureStoragePlugin::nvme_list_subsys = sub {
    return { Subsystems => [ subsys( $nqn_a, nvme_path( 'nvme0', 'connecting' ) ) ] };
  };
  @cmds = ();
  eval { $plugin->map_volume( 'pure', $scfg, 'vm-100-disk-0' ) };
  like( $@, qr/No live NVMe\/TCP controller/, 'map_volume fails when the subsystem has no live controller' );
  is( scalar @cmds, 0, 'nothing is rescanned when there is no controller' );
}

{
  local $PVE::Storage::Custom::PureStoragePlugin::NVME_MAP_TIMEOUT = 0.2;
  eval { $wait_nvme->( "$root/missing-namespace", $nguid, 'vm-100-disk-0' ) };
  like( $@, qr{/etc/nvme/hostnqn}, 'a namespace that never appears names the host NQN prerequisite' );
}

# Unmap disconnects on the array and does not touch multipath. A namespace that is present is flushed first.
my @events;
my $present;
{
  no warnings 'redefine';
  local *PVE::Storage::Custom::PureStoragePlugin::purestorage_get_wwn           = sub { return ( $link, $nguid ) };
  local *PVE::Storage::Custom::PureStoragePlugin::is_block_device               = sub { return $present-- > 0 };
  local *PVE::Storage::Custom::PureStoragePlugin::exec_command                  = sub { push @events, join( ' ', @{ $_[0] } ); return 1 };
  local *PVE::Storage::Custom::PureStoragePlugin::purestorage_volume_connection = sub { push @events, 'array disconnect';      return 1 };

  $present = 0;
  @events  = ();
  $plugin->deactivate_volume( 'pure', $scfg, 'vm-100-disk-0' );
  is_deeply( \@events, ['array disconnect'], 'a volume with no namespace is still disconnected, and multipath is not used' );

  $present = 1;
  @events  = ();
  $plugin->deactivate_volume( 'pure', $scfg, 'vm-100-disk-0' );
  is_deeply(
    \@events,
    [ 'sync', "blockdev --flushbufs $link", 'udevadm settle --timeout=10', 'sync', 'array disconnect' ],
    'the namespace is flushed, then the array disconnects it, and the kernel is left to drop it'
  );

  # The by-id name can exist and still be a different namespace. That disk must not be flushed.
  local *PVE::Storage::Custom::PureStoragePlugin::nvme_path_confirmed = sub { return 0 };
  local *PVE::Storage::Custom::PureStoragePlugin::exec_command        = sub { die "flushed another disk\n" };
  @events = ();
  ok( eval { $plugin->deactivate_volume( 'pure', $scfg, 'vm-100-disk-0' ); 1 }, 'a link that is not this NGUID is not flushed' ) or diag( $@ );
  is_deeply( \@events, ['array disconnect'], 'the volume is still disconnected on the array' );
}

{
  no warnings 'redefine';
  local *PVE::Storage::APIVER = sub { 11 };
  local *PVE::Storage::Custom::PureStoragePlugin::purestorage_api_call = sub { die "array was resized\n" };
  eval { $plugin->purestorage_resize_volume( $scfg, 'pure', 'vm-100-disk-0', 4096 ) };
  like( $@, qr/storage API 17/, 'resize of nvme-tcp on an older storage API is refused before the array is changed' );
}

{
  no warnings 'redefine';
  local *PVE::Storage::Custom::PureStoragePlugin::purestorage_api_call = sub {
    return { items => [ { serial => $serial } ] };
  };
  local *PVE::Storage::Custom::PureStoragePlugin::is_block_device   = sub { return 1 };
  local *PVE::Storage::Custom::PureStoragePlugin::nvme_path_confirmed = sub { return 0 };
  local *PVE::Storage::Custom::PureStoragePlugin::nvme_ns_rescan    = sub { push @events, 'ns-rescan'; return };
  @events = ();
  eval { $plugin->purestorage_resize_volume( $scfg, 'pure', 'vm-100-disk-0', 4096 ) };
  like( $@, qr/not the namespace/, 'resize refuses a by-id device whose NGUID does not match' );
  is_deeply( \@events, [], 'the wrong namespace is not rescanned' );

  local *PVE::Storage::Custom::PureStoragePlugin::nvme_path_confirmed = sub { return 1 };
  local *PVE::Storage::Custom::PureStoragePlugin::get_device_size      = sub { return 8192 };
  local *PVE::Storage::Custom::PureStoragePlugin::multipath_resize_map = sub { die "multipath resize\n" };
  @events = ();
  is( $plugin->purestorage_resize_volume( $scfg, 'pure', 'vm-100-disk-0', 4096 ), 8192, 'resize waits for the namespace size' );
  is_deeply( \@events, ['ns-rescan'], 'resize rescans the NVMe controllers and does not resize a multipath map' );
}

{
  no warnings 'redefine';
  local *PVE::Storage::Custom::PureStoragePlugin::purestorage_api_call = sub {
    push @events, $_[1]{ name };
    return { items => [] };
  };
  local *PVE::Storage::Custom::PureStoragePlugin::multipath_check = sub { die "multipath used\n" };
  local *PVE::Storage::Custom::PureStoragePlugin::exec_command    = sub { die "exec used\n" };
  @events = ();
  ok( eval { $plugin->purestorage_remove_volume( $scfg, 'vm-100-disk-0', 'pure1' ); 1 }, 'removing an nvme-tcp volume does not touch the mapper node' )
    or diag( $@ );
  is( $events[0], 'list volume connections', 'removal still disconnects the volume on the array' );
  ok( !grep( { /multipath/ } @events ), 'removal does not run multipath -f' );
}

done_testing;
