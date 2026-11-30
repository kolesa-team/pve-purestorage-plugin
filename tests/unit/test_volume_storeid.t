#!/usr/bin/env perl

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use Test::More;
use PluginLoader;

my $plugin = PluginLoader::load();

# The API token is found by the storage id, so every lookup of a volume on the array has to carry it:
# without it the request fails with 'Pure Storage "token" parameter is not defined'.
my @seen;
no warnings qw( redefine once );
local *PVE::Storage::Custom::PureStoragePlugin::purestorage_get_volume_info = sub {
  my ( $class, $scfg, $volname, $storeid ) = @_;
  push @seen, $storeid;
  return { serial => 'ABCDEF0123456789ABCDEF01', size => 1, used => 0 };
};

my $scfg = { type => 'purestorage' };
$plugin->path( $scfg, 'vm-100-disk-0', 'pure1' );
$plugin->volume_size_info( $scfg, 'pure1', 'vm-100-disk-0' );

# Map and unmap stop at the WWN lookup: past it they would scan the SCSI hosts of the node the test runs on.
local *PVE::Storage::Custom::PureStoragePlugin::purestorage_get_wwn = sub {
  my ( $class, $scfg, $volname, $storeid ) = @_;
  push @seen, $storeid;
  die "stop\n";
};
eval { $plugin->map_volume( 'pure1', $scfg, 'vm-100-disk-0' ) };
eval { $plugin->purestorage_unmap_volume( 'pure1', $scfg, 'vm-100-disk-0' ) };

is_deeply( \@seen, [ ( 'pure1' ) x 4 ], 'path, volume_size_info, map_volume and the unmap pass the storage id to the volume lookup' );

done_testing;
