#!/usr/bin/env perl

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use Test::More;
use PluginLoader;

my $plugin = PluginLoader::load();

# With storage API 17 the properties of the plugin belong to it alone, so that a property of the same name that an
# in-tree plugin gets later cannot keep it from loading. Isolated, it can no longer use the vgname of the LVM
# plugin and declares its own; before API 17 declaring vgname would clash with LVM and keep the plugin from loading.
sub on_api {
  my ( $apiver, $code ) = @_;
  no warnings qw( redefine once );
  local *PVE::Storage::APIVER = sub { $apiver };
  return $code->();
}

on_api(
  17,
  sub {
    is( $plugin->plugindata()->{ 'isolate-properties' }, 1,                         'API 17: the plugin isolates its properties' );
    is( $plugin->properties()->{ vgname }{ title },      'Volume group (optional)', 'API 17: the plugin declares its own vgname' );

    # Nodes before API 17 check vgname with the format of the LVM plugin: a value they refuse would be dropped there.
    is( $plugin->properties()->{ vgname }{ format }, 'pve-storage-vgname', 'API 17: vgname accepts only what the LVM format of older nodes accepts' );
  }
);
on_api(
  16,
  sub {
    ok( !exists $plugin->plugindata()->{ 'isolate-properties' }, 'API 16: no isolation, the flag is unknown there' );
    ok( !exists $plugin->properties()->{ vgname },               'API 16: vgname stays the one of the LVM plugin' );
  }
);

done_testing;
