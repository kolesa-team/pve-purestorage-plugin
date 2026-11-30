package PVE::Storage::Plugin;
use strict;
use warnings;

# Stub for unit tests on machines without Proxmox VE.
our @SHARED_STORAGE;

# As in PVE 9: storage API 13 and newer call this, and the base passes the sensitive properties on to on_update_hook.
sub on_update_hook_full {
  my ( $class, $storeid, $scfg, $update, $delete, $sensitive ) = @_;
  return $class->on_update_hook( $storeid, $update, %$sensitive );
}

1;
