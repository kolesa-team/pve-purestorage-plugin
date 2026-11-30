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

done_testing;
