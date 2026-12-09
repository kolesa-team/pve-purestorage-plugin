#!/usr/bin/env perl

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use Test::More;
use PluginLoader;

my $plugin = PluginLoader::load();

# A fixed option can only be set when the storage is added: the web UI greys it out and 'pvesm set' refuses it.
# The address has to change when the array gets a new name or a second array joins (Active Cluster).
is_deeply( $plugin->options()->{ address }, {}, 'the address is required when adding a storage and can be changed later' );
is( $plugin->options()->{ protocol }{ fixed }, 1, 'the protocol is fixed after the storage is added' );

# The web UI of PVE 9.3 builds the dialog from this metadata; PVE 8 has no such dialog and ignores it.
my $data = $plugin->plugindata();
is( $data->{ meta }{ 'display-name' }, 'Pure Storage FlashArray', 'the storage type has a readable name in the web UI' );
is_deeply( $data->{ 'hidden-properties' }, { format => 1 }, 'the format is hidden: the plugin supports only raw, the UI would offer qcow2, subvol and vmdk' );
is_deeply(
  [ sort keys %{ $data->{ 'advanced-properties' } } ],
  [qw( check_ssl debug hgsuffix pgroup_sync_interval token_ttl vnprefix )],
  'rarely changed options sit behind the Advanced checkbox'
);

# Fields that may stay empty carry "(optional)" in their label; the address and the token are needed to add a storage.
my $props    = $plugin->properties();
my @unmarked = grep { $_ ne 'address' && $_ ne 'token' && ( $props->{ $_ }{ title } // '' ) !~ /\(optional\)$/ } sort keys %$props;
is_deeply( \@unmarked, [], 'every optional field of the plugin is labelled "(optional)"' );
is_deeply( [ grep { ( $props->{ $_ }{ title } // '' ) =~ /optional/ } qw( address token ) ], [], 'the address and the token are not labelled optional' );

done_testing;
