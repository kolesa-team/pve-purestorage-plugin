package PVE::Storage::Custom::PureStoragePlugin;

use strict;
use warnings;

use Data::Dumper qw( Dumper );    # DEBUG

use IO::File   ();
use File::Path ();

use PVE::JSONSchema ();
use PVE::Network    ();
use PVE::Tools      qw( file_read_firstline run_command );
use PVE::INotify    ();
use PVE::SafeSyslog qw(syslog);
use Sys::Syslog     qw(:macros);

use Digest::SHA    qw( sha256_hex );
use JSON::XS       qw( decode_json encode_json );
use LWP::UserAgent ();
use HTTP::Headers  ();
use HTTP::Request  ();
use URI::Escape    qw( uri_escape );
use File::Basename qw( basename dirname );
use Time::HiRes    qw( gettimeofday sleep );
use Cwd            qw( abs_path );
use List::Util     qw( uniq );
use Fcntl          qw( :flock O_WRONLY O_CREAT O_TRUNC );
use POSIX          qw( _exit strftime WNOHANG );

use base qw(PVE::Storage::Plugin);

push @PVE::Storage::Plugin::SHARED_STORAGE, 'purestorage';
$Data::Dumper::Terse  = 1;    # Removes `$VAR1 =` in output
$Data::Dumper::Indent = 1;    # Outputs everything in one line
$Data::Dumper::Useqq  = 1;    # Uses quotes for strings

# Error code constants for API requests
use constant {
  ERROR_TOKEN_UPDATED => -1,    # Token was refreshed (success, but need to update cache)
  ERROR_SUCCESS       =>  0,    # Request succeeded
  ERROR_API_ERROR     =>  1,    # PureStorage API returned an error
  ERROR_NETWORK_ERROR =>  2,    # Network or connectivity error
  ERROR_AUTH_FAILED   =>  3,    # Authentication failed
};

# Token state constants for authentication state machine
use constant {
  TOKEN_STATE_LOGIN  => 0,      # Performing login request (using api-token)
  TOKEN_STATE_NEEDED => 1,      # Need to obtain session token
  TOKEN_STATE_CACHED => 2,      # Have valid cached session token
};

our $SYSFS_BLOCK    = '/sys/block';                                    # a package variable so that unit tests can point it at a fake tree
our $NVME_MULTIPATH = '/sys/module/nvme_core/parameters/multipath';    # native NVMe multipath; tests point it at a file
our $NVME_CLI;                                                         # nvme-cli binary; tests set it, otherwise /usr/sbin/nvme or /usr/bin/nvme
our $NVME_MAP_TIMEOUT     = 30;                                        # seconds map_volume waits for the nvme-eui device
our $PATH_REMOVAL_TIMEOUT = 10;                                        # seconds the kernel gets to drop the deleted paths
our $STATUS_MARKER_DIR    = '/run/pve-purestorage'
  ;    # the state of the plugin on this node (a failed status, the protection-group sync); a package variable so that unit tests can point it elsewhere
our $STATUS_BACKOFF  = 30;    # seconds a storage stays inactive after a failed status
our $STALE_PATH_WAIT = 3;     # seconds a new volume gets to appear before stale devices are looked for

# The API tokens and the session caches of the storages: root-only and shared by the cluster; a package variable
# so that unit tests can point it elsewhere.
our $SECRET_DIR = '/etc/pve/priv/purestorage';

our $PLUGIN_NAME    = 'ProxmoxVEPlugin';    # the client name in the User-Agent of FlashArray requests
our $PLUGIN_VERSION = '';                   # stamped with the tag version by the release build (scripts/stamp_version.sh); empty otherwise

my $PSFA_API               = '2.26';
my $purestorage_wwn_prefix = '3624a9370';
my $nvme_nqn_prefix        = 'nqn.2010-06.com.purestorage:flasharray.';
my $default_hgsuffix       = "";
my $default_protocol       = 'iscsi';

# Global debug level (can be overridden per-storage or via environment)
my $DEBUG = $ENV{ PURESTORAGE_DEBUG } // 0;

# Set debug level from storage config (updates global $DEBUG)
sub set_debug_from_config {
  my ( $scfg ) = @_;
  if ( defined $scfg && defined $scfg->{ debug } ) {
    $DEBUG = $scfg->{ debug };
  }
}

# --- Internal Verbosity Levels ---
use constant {
  P_ERR   => 0,    # Always: Syslog + PVE Task Log (Red)
  P_WARN  => 1,    # Always: Syslog + PVE Task Log (Yellow)
  P_INFO  => 2,    # Always: Syslog
  P_DEBUG => 3,    # Gated: debug >= 1 (Basic/Token)
  P_VERB  => 4,    # Gated: debug >= 2 (HTTP/Validation)
  P_TRACE => 5,    # Gated: debug >= 3 (Internals)
};

my $logger = sub {
  my ( $level, $msg, $scfg ) = @_;

  # 1. Resolve threshold: Config 'debug' (0,1,2,3) > Env Var > Default 0
  my $debug_cfg = $scfg->{ debug } // $DEBUG // 0;

  # 2. Logic Gate:
  # Levels 0, 1, 2 (Err, Warn, Info) always pass.
  # Level 3+ requires debug_cfg >= (level - 2).
  # (e.g., P_DEBUG (3) passes if debug_cfg >= 1)
  if ( $level > P_INFO ) {
    return if ( $level - P_INFO ) > $debug_cfg;
  }

  # 3. Map to Syslog Priorities
  my $priority = LOG_DEBUG;    # Default for Debug/Verb/Trace
  if    ( $level == P_ERR )  { $priority = LOG_ERR; }
  elsif ( $level == P_WARN ) { $priority = LOG_WARNING; }
  elsif ( $level == P_INFO ) { $priority = LOG_INFO; }

  # 4. PVE Task Log Integration (GUI Visibility)
  if ( $level <= P_INFO ) {
    my $label = ( $level == P_ERR ) ? "ERROR" : ( $level == P_WARN ) ? "WARNING" : "INFO";
    warn "$label: $msg\n";
  }

  # 5. Syslog Execution
  # 'PureStoragePlugin' acts as the 'tag' for journalctl filtering
  syslog( $priority, "PureStoragePlugin[$level] $msg" );
};

my $fatal = sub {
  my ( $msg, $scfg ) = @_;
  $logger->( P_ERR, $msg, $scfg );
  die "$msg\n";
};

### BLOCK: Configuration
sub api {

# PVE 5:   APIVER  2
# PVE 6:   APIVER  3
# PVE 6:   APIVER  4 e6f4eed43581de9b9706cc2263c9631ea2abfc1a / volume_has_feature
# PVE 6:   APIVER  5 a97d3ee49f21a61d3df10d196140c95dde45ec27 / allow rename
# PVE 6:   APIVER  6 8f26b3910d7e5149bfa495c3df9c44242af989d5 / prune_backups (fine, we don't support that content type)
# PVE 6:   APIVER  7 2c036838ed1747dabee1d2c79621c7d398d24c50 / volume_snapshot_needs_fsfreeze (guess we are fine, upstream only implemented it for RDBPlugin; we are not that different to let's say LVM in this regard)
# PVE 6:   APIVER  8 343ca2570c3972f0fa1086b020bc9ab731f27b11 / prune_backups (fine again, see APIVER 6)
# PVE 7:   APIVER  9 3cc29a0487b5c11592bf8b16e96134b5cb613237 / resets APIAGE! changes volume_import/volume_import_formats
# PVE 7.1: APIVER 10 a799f7529b9c4430fee13e5b939fe3723b650766 / rm/add volume_snapshot_{list,info} (not used); blockers to volume_rollback_is_possible (not used)
# PVE 8.4: APIVER 11 e2dc01ac9f06fe37cf434bad9157a50ecc4a99ce / new_backup_provider/sensitive_properties; backup provider might be interesting, we can look at it later
# PVE 9:   APIVER 12 280bb6be777abdccd89b1b1d7bdd4feaba9af4c2 / qemu_blockdev_options/rename_snapshot/get_formats
# PVE 9:   APIVER 13 / hints parameters and on_update_hook_full
# PVE 9:   APIVER 14 / get_identity (optional; we return FlashArray id)
# PVE 9:   APIVER 15 / volume_resize($snapname); volume_snapshot_info virtual-size
# PVE 9:   APIVER 16 / optional volume name and format helper methods (the plugin uses the inherited ones)
#          (snapshot-as-volume-chain N/A for this plugin; snap resize rejected)
# PVE 9.3: APIVER 17 / vm-vol, vm-state, ct-vol volume types (parse_volname keeps returning images, which
#          is accepted for them); web UI metadata in plugindata; isolate-properties from APIVER 17 on

  my $tested_apiver = 17;

  # Use () so this compiles under strict even when PVE::Storage is not loaded yet
  # (e.g. perl -c). At runtime PVE loads Storage before calling api().
  my $apiver = PVE::Storage::APIVER();
  my $apiage = PVE::Storage::APIAGE();

  # the plugin supports multiple PVE generations, currently we did not break anything, tell them what they want to hear if possible
  if ( $apiver >= 2 and $apiver <= $tested_apiver ) {
    return $apiver;
  }

  # if we are still in the APIAGE, we can still report what we have
  if ( $apiver - $apiage < $tested_apiver ) {
    return $tested_apiver;
  }

  # lowest apiver we support
  return 10;
}

sub type {
  return "purestorage";
}

# API 17 lets the properties of the plugin belong to it alone, so that a property of the same name that an in-tree
# plugin gets later cannot keep the plugin from loading. Older versions do not know the flag.
sub isolates_properties {
  my $apiver = PVE::Storage->can( 'APIVER' ) or return 0;
  return $apiver->() >= 17;
}

sub plugindata {
  return {
    content => [ { images => 1, rootdir => 1, none => 1 }, { images => 1, rootdir => 1 } ],

    format => [ { raw => 1 }, 'raw' ],

    # PVE hands the token to the hooks instead of writing it to storage.cfg.
    'sensitive-properties' => { token => 1 },

    # From storage API 17 on, PVE lets the plugin use only its own properties and the common ones.
    ( isolates_properties() ? ( 'isolate-properties' => 1 ) : () ),

    # The web UI of PVE 9.3 builds the dialog of the storage from these; older versions ignore them.
    meta => { 'display-name' => 'Pure Storage FlashArray' },

    # The shared schema would offer qcow2, subvol and vmdk for the format.
    'hidden-properties'   => { format => 1 },
    'advanced-properties' => { map { $_ => 1 } qw( hgsuffix vnprefix check_ssl token_ttl debug pgroup_sync_interval ) },
  };
}

sub properties {
  my $properties = {
    hgsuffix => {
      title       => 'Host group suffix (optional)',
      description => "Host group suffix.",
      type        => 'string',
      default     => $default_hgsuffix
    },
    address => {
      title       => 'Management address',
      description => "PureStorage Management IP address or DNS name.",
      type        => 'string'
    },
    token => {
      title       => 'API token',
      description => "Storage API token.",
      type        => 'string'
    },
    podname => {
      title       => 'Pod (optional)',
      description => "PureStorage pod name",
      type        => 'string'
    },
    vnprefix => {
      title       => 'Volume name prefix (optional)',
      description => "Prefix to add to volume name before sending it to PureStorage array",
      type        => 'string'
    },
    check_ssl => {
      title       => 'Verify TLS certificate (optional)',
      description => "Verify the server's TLS certificate",
      type        => 'boolean',
      default     => 'no'
    },
    protocol => {
      title       => 'Protocol (optional)',
      description => "Storage protocol (iscsi, fc or nvme-tcp). Fixed after the storage is added.",
      type        => 'string',
      enum        => [qw( iscsi fc nvme-tcp )],
      default     => $default_protocol
    },
    token_ttl => {
      title       => 'Session TTL in seconds (optional)',
      description => "Session token time-to-live in seconds.",
      type        => 'integer',
      default     => 3600                                        # Max 10h
    },
    debug => {
      title       => 'Debug level (optional)',
      description => "Enable debug logging (0=off, 1=basic, 2=verbose, 3=trace).",
      type        => 'integer',
      minimum     => 0,
      maximum     => 3,
      default     => 0
    },
    pgroup_sync => {
      title       => 'Protection-group snapshot sync (optional)',
      description => "Import Pure protection-group snapshots into QEMU VM snapshot trees (background; default off).",
      type        => 'boolean',
      default     => 'no'
    },
    pgroup_sync_interval => {
      title       => 'Sync interval in seconds (optional)',
      description => "Minimum seconds between protection-group snapshot sync runs (minimum 30).",
      type        => 'integer',
      minimum     => 30,
      default     => 60
    },
  };

  # Isolated, the plugin can no longer use the vgname of the LVM plugin; before API 17 declaring it would clash with LVM.
  $properties->{ vgname } = {
    title       => 'Volume group (optional)',
    description => 'Pure Storage volume group that holds the volumes of the storage.',
    type        => 'string',
    format      => 'pve-storage-vgname',
    }
    if isolates_properties();

  return $properties;
}

sub options {
  return {
    address => {},    # required, not fixed: a new name of the array or a second array (Active Cluster) changes it

    token => { optional => 1 },    # sensitive properties must be optional; on_add_hook requires it

    hgsuffix             => { optional => 1 },
    vgname               => { optional => 1 },
    podname              => { optional => 1 },
    vnprefix             => { optional => 1 },
    check_ssl            => { optional => 1 },
    protocol             => { optional => 1, fixed => 1 },    # iSCSI and NVMe/TCP are different storages; a disk moves by migration
    token_ttl            => { optional => 1 },
    debug                => { optional => 1 },
    pgroup_sync          => { optional => 1 },
    pgroup_sync_interval => { optional => 1 },
    nodes                => { optional => 1 },
    disable              => { optional => 1 },
    content              => { optional => 1 },
    format               => { optional => 1 },
  };
}

### BLOCK: API token secret

# PVE passes the token, a sensitive property, to these hooks instead of writing it to storage.cfg; they keep it in a
# root-only file and a copy in storage.cfg (see on_add_hook). A storage added by an older plugin version has only the
# copy; setting the token again creates the file.

sub token_file {
  my ( $storeid ) = @_;
  return "$SECRET_DIR/$storeid.pw";
}

sub session_cache_file {
  my ( $storeid, $array_index ) = @_;
  return "$SECRET_DIR/${storeid}_array${array_index}.json";
}

# Creates the directory of the secrets when it is missing; dies when it cannot.
sub ensure_secret_dir {
  return if -d $SECRET_DIR;
  File::Path::make_path( $SECRET_DIR, { mode => 0700 } );
  $logger->( P_DEBUG, "Created secret directory: $SECRET_DIR", undef );
  return;
}

sub remove_file {
  my ( $file ) = @_;
  unlink( $file ) or $!{ ENOENT } or die "unable to delete '$file' - $!\n";
  return;
}

my %legacy_token_warned;

# The API tokens of the arrays, comma-separated like the addresses.
sub purestorage_token {
  my ( $storeid, $scfg ) = @_;

  my $token = eval { file_read_firstline( token_file( $storeid ) ) };
  if ( $@ ) {
    $logger->( P_WARN, "storage '$storeid': cannot read the token file, using the token in storage.cfg - $@", $scfg );
  }
  return $token if defined( $token ) && $token =~ /\S/;

  my $legacy = $scfg->{ token };
  return undef if !defined( $legacy );

  if ( !$legacy_token_warned{ $storeid }++ ) {
    $logger->(
      P_WARN, "storage '$storeid' has no token file, the API token in storage.cfg is deprecated: create the file with 'pvesm set $storeid --token <token>'",
      $scfg
    );
  }
  return $legacy;
}

# The section of the storage in storage.cfg: on_update_hook gets only the options that change.
sub storage_section {
  my ( $storeid ) = @_;
  return PVE::Storage::config()->{ ids }{ $storeid } // {};
}

# One API token per address and none of them blank, or every node fails on the storage. A line break would reach the
# token file before PVE refuses to write the copy to storage.cfg.
sub check_access {
  my ( $address, $token ) = @_;
  my @addresses = split( ',', $address // '', -1 );
  my @tokens    = split( ',', $token   // '', -1 );

  die "option 'address' has an empty entry\n"  if !@addresses || grep { !/\S/ } @addresses;
  die "option 'token' contains a line break\n" if ( $token // '' ) =~ /[\r\n]/;
  die "option 'token' has an empty entry\n"    if !@tokens || grep { !/\S/ } @tokens;
  die "option 'address' has " . @addresses . " entries and option 'token' " . @tokens . ": give one token per address\n" if @addresses != @tokens;
  return;
}

sub set_token {
  my ( $storeid, $token ) = @_;
  ensure_secret_dir();
  PVE::Tools::file_set_contents( token_file( $storeid ), "$token\n" );
  return;
}

# Older plugin versions read the token only from storage.cfg and cannot load a section without one: on such a node
# pvesm status fails and every write of storage.cfg is refused. The hooks keep a copy of the token there (deprecated),
# so that both versions work in one cluster. PVE writes $scfg to storage.cfg after this hook.
sub on_add_hook {
  my ( $class, $storeid, $scfg, %param ) = @_;
  check_protocol( $scfg );
  my $token = $param{ token } // die "missing value for required option 'token'\n";
  check_access( $scfg->{ address }, $token );
  set_token( $storeid, $token );
  $scfg->{ token } = $token;
  return;
}

# PVE merges $update into storage.cfg after this hook. Storage API 13 and newer call it through the inherited
# on_update_hook_full, older versions (PVE 8.4: API 11) call it directly.
sub on_update_hook {
  my ( $class, $storeid, $update, %param ) = @_;
  my $sets_token = exists( $param{ token } );
  return if !$sets_token && !exists( $update->{ address } );

  my $section = storage_section( $storeid );
  my $token;
  if ( $sets_token ) {
    $token = $param{ token } // die "option 'token' is required and cannot be deleted\n";
  } else {
    $token = purestorage_token( $storeid, $section );
  }
  check_access( $update->{ address } // $section->{ address }, $token );
  return if !$sets_token;

  set_token( $storeid, $token );
  $update->{ token } = $token;
  return;
}

# The plugin talks to at most two arrays (Active Cluster), each with its own session cache.
sub on_delete_hook {
  my ( $class, $storeid, $scfg ) = @_;
  remove_file( $_ ) for token_file( $storeid ), map { session_cache_file( $storeid, $_ ) } 0 .. 1;
  return;
}

### BLOCK: Supporting functions

my $cmd = {

  #  fuser      => '/usr/bin/fuser',
  multipath  => '/sbin/multipath',
  multipathd => '/sbin/multipathd',
  scsi_id    => '/lib/udev/scsi_id',
  blockdev   => '/usr/sbin/blockdev',
  dmsetup    => '/sbin/dmsetup',
  kpartx     => '/sbin/kpartx',
  udevadm    => '/usr/bin/udevadm',
  sync       => '/usr/bin/sync'
};

# Get full path for a command, checking availability
sub get_command_path {
  my ( $name ) = @_;

  # Check all commands on first use
  ensure_commands_checked();

  my $path = $cmd->{ $name };
  if ( !defined $path ) {
    $fatal->( "Unknown command '$name'", undef );
  }

  if ( !-x $path ) {
    $fatal->( "Command '$name' not found or not executable at '$path'", undef );
  }

  return $path;
}

# Check if required commands are available on the system
sub check_commands {
  my @missing;

  foreach my $name ( keys %$cmd ) {
    my $path = $cmd->{ $name };
    if ( !-x $path ) {
      push @missing, "$name ($path)";
    }
  }

  if ( @missing ) {
    my $missing_list = join( ', ', @missing );
    $logger->( P_WARN, "The following commands are not available or not executable: $missing_list. Plugin functionality may be limited", undef );
  }

  return scalar @missing == 0;
}

# Check commands availability - called lazily on first use
my $commands_checked = 0;

sub ensure_commands_checked {
  return if $commands_checked;
  check_commands();
  $commands_checked = 1;
}

sub exec_command {
  my ( $command, $dm, %param ) = @_;

  $dm //= 1;

  # Try to resolve command path if it's a known command name
  my $cmd_name = $command->[0];
  if ( exists $cmd->{ $cmd_name } ) {
    eval { $command->[0] = get_command_path( $cmd_name ); };
    if ( $@ ) {

      # Command not available, but continue with original name
      # This allows system PATH resolution as fallback
      $logger->( P_WARN, $@, undef ) if $dm >= 0;
    }
  }

  $logger->( P_VERB, "execute '" . join( ' ', @$command ) . "'", undef );

  if ( $DEBUG < 3 ) {
    $param{ 'quiet' } = 1 unless exists $param{ 'quiet' };
  }

  eval { run_command( $command, %param ) };
  if ( $@ ) {
    my $error = " :: Cannot execute '" . join( ' ', @$command ) . "'\n  ==> Error :: $@\n";
    $fatal->( "Cannot execute '" . join( ' ', @$command ) . "' ==> $@", undef ) if $dm > 0;

    $logger->( P_WARN, $error, undef ) unless $dm < 0;
    return $dm < 0;
  }

  return $dm >= 0;
}

sub scsi_scan_new {
  my ( $protocol, $scfg ) = @_;

  $logger->( P_DEBUG, "scsi_scan_new", $scfg );

  my $path = '/sys/class/' . $protocol . '_host';
  opendir( my $dh, $path ) or $fatal->( "Cannot open directory: $!", $scfg );
  my @hosts = grep { !/^\.\.?$/ } readdir( $dh );
  closedir( $dh );

  my $count = 0;
  foreach my $host ( @hosts ) {
    next unless $host =~ /^(\w+)$/;
    $path = '/sys/class/scsi_host/' . $1;    # untaint
    if ( -d $path ) {
      device_op( $path, 'scan', '- - -' );
      ++$count;
    } else {
      $logger->( P_WARN, "SCSI host path $path does not exist", $scfg );
    }
  }

  $fatal->( "No SCSI hosts found to scan.", $scfg ) if $count == 0;

  $logger->( P_DEBUG, "Scanned $count host" . ( $count > 1 ? 's' : '' ) . " for new devices", $scfg );
}

sub multipath_check {
  my ( $wwid ) = @_;

  # TODO: Find a better check
  # TODO: Support non-multipath mode
  my $multipath_cmd = get_command_path( 'multipath' );
  my $output        = `$multipath_cmd -l $wwid 2>/dev/null`;

  return $output ne '';
}

sub wait_for {
  my ( $success, $message, $timeout, $delay, $nonfatal ) = @_;

  my $debug = 'Debug :: Waiting for ' . $message;

  $timeout //= 5;
  $delay   //= 0.1;

  # Wait for the device size to update
  my $time = 0;
  while ( $time < $timeout ) {
    if ( &$success() ) {
      if ( $DEBUG && $time > 0 ) {
        $logger->( P_VERB, "$debug",              undef );
        $logger->( P_INFO, ": done in $time sec", undef );
      }
      return 1;
    }

    if ( $DEBUG && $time == 0 ) {
      $logger->( P_VERB, $debug, undef );
    }

    select( undef, undef, undef, $delay );

    $time += $delay;
  }

  $logger->( P_VERB,  $debug,                      undef );
  $logger->( P_DEBUG, ": timeout after $time sec", undef );

  # a caller that expects the wait to fail now and then (and handles it) gets false, not an error in the task log
  return 0 if $nonfatal;
  $fatal->( "Timeout while waiting for $message", undef );
}

# Local alarm-based timeout (PVE::Tools::run_with_timeout is not in @EXPORT_OK).
sub purestorage_run_with_timeout {
  my ( $timeout, $code, @param ) = @_;
  die "got timeout\n" if !defined( $timeout ) || $timeout <= 0;

  my $prev_alarm = alarm 0;
  my $res;
  eval {
    local $SIG{ ALRM } = sub { die "got timeout\n" };
    local $SIG{ __DIE__ };
    alarm( $timeout );
    eval { $res = $code->( @param ) };
    alarm( 0 );
    die $@ if $@;
  };
  my $err = $@;
  alarm $prev_alarm;
  die $err if $err;
  return $res;
}

sub prepare_api_params {
  my ( $parms ) = @_;
  $logger->( P_VERB, "prepare_api_params", undef );

  return $parms unless ref( $parms ) eq 'HASH';

  my @temp;
  my $ref;
  my @ands;
  my $or;
  while ( my ( $key, $value ) = each( %$parms ) ) {
    $ref = ref $value;
    if ( $ref eq 'HASH' ) {
      @temp = ();
      while ( my ( $fname, $fvalue ) = each( %$value ) ) {
        $ref = ref $fvalue;
        if ( $ref eq '' ) {
          $fvalue = [ split( ',', $fvalue ) ];
        } else {
          $fatal->( "Unsupported condition type: $ref", undef ) if $ref ne 'ARRAY';
        }
        $or     = $#$fvalue > 0;
        $fvalue = join( ' or ', map { "$fname='$_'" } @$fvalue );
        $fvalue = '(' . $fvalue . ')' if $or;
        push @temp, $fvalue;
      }
      $value = join( ' and ', @temp );
    } else {
      $value = join( ',', @$value ) if $ref eq 'ARRAY';
    }
    push @ands, uri_escape( $key ) . '=' . uri_escape( $value );
  }

  return join( '&', @ands );
}

sub purestorage_name_prefix {
  my ( $scfg ) = @_;

  my $ckey   = '_vnprefix';
  my $prefix = $scfg->{ $ckey };
  if ( !defined( $prefix ) ) {
    my %parms = (
      vgname  => '/',
      podname => '::'
    );
    my $value;
    my $pkey = '';
    while ( my ( $key, $suffix ) = each( %parms ) ) {
      $value = $scfg->{ $key };
      if ( defined( $value ) ) {
        $fatal->( "Cannot have both \"$pkey\" and \"$key\" provided at the same time", $scfg ) if $pkey ne '';
        $fatal->( "Invalid \"$key\" parameter value \"$value\"",                       $scfg ) if $value !~ m/^\w([\w-]*\w)?$/;
        $prefix = $value . $suffix;
        $pkey   = $key;
      }
    }
    $prefix = '' if $pkey eq '';    # allow no prefix

    $pkey  = 'vnprefix';
    $value = $scfg->{ $pkey };
    if ( defined( $value ) ) {
      $prefix .= $value;
      $fatal->( "Invalid \"$pkey\" parameter value \"$value\"", $scfg ) if $prefix !~ m/^\w([\w-]*\w)?((\/|::)(\w[\w-]*)?)?$/;
    }

    $scfg->{ $ckey } = $prefix;
  }

  return $prefix;
}

sub purestorage_name {
  my ( $scfg, $volname, $snapname ) = @_;

  my $name = length( $volname ) ? purestorage_name_prefix( $scfg ) . $volname : '';
  if ( length( $snapname ) ) {
    my $snap = $snapname;
    $snap =~ s/^(veeam_)/veeam-/;    # s/_/-/g;
    $snap = 'snap-' . $snap unless defined $1;
    $name .= '.' if $name ne '';
    $name .= $snap;
  }

  $logger->(
    P_VERB,
    'purestorage_name ::'
      . ( defined( $volname )  ? ' name="' . $volname . '"'  : '' )
      . ( defined( $snapname ) ? ' snap="' . $snapname . '"' : '' ) . ' => "'
      . $name . '"',
    $scfg
  );

  return $name;
}

# Runs a command that is expected to fail now and then and logs nothing: true when it succeeded. (exec_command with a
# negative $dm is the other way round, it is true when the command failed.)
sub exec_quiet {
  my ( $command ) = @_;

  my @command = @$command;
  eval        { $command[0] = get_command_path( $command[0] ) } if exists $cmd->{ $command[0] };
  return eval { run_command( \@command, quiet => 1 ); 1 } ? 1 : 0;
}

# `multipathd <subcommand> map <wwid>` retried until it is accepted or the timeout is over, quietly: a refusal is logged by
# the error that ends the wait, not per attempt.
sub multipathd_map_retry {
  my ( $subcommand, $wwid, $message, $timeout ) = @_;

  wait_for( sub { exec_quiet( [ 'multipathd', $subcommand, 'map', $wwid ] ) }, "multipath map \"$wwid\" $message", $timeout // 30 );
}

# Right after the volume was activated (`qm resize` of a stopped VM) multipathd may not have the map yet:
# its refusal is retried until the timeout.
sub multipath_resize_map {
  my ( $wwid, $timeout ) = @_;

  multipathd_map_retry( 'resize', $wwid, 'to accept the resize', $timeout );
}

# The removal is refused while something holds the map (a reader of the device, a partition map of the volume):
# the refusal is retried until the timeout, an error after it leaves the volume as it was.
sub multipath_remove_map {
  my ( $wwid, $timeout ) = @_;

  multipathd_map_retry( 'remove', $wwid, 'to be released', $timeout );
}

sub get_device_path_wwn {
  my ( $serial ) = @_;

  $fatal->( "Volume serial is missing", undef ) unless length( $serial );

  # Construct the WWN path
  my $wwn  = lc( $purestorage_wwn_prefix . $serial );
  my $path = '/dev/disk/by-id/wwn-0x' . substr( $wwn, -32 );
  return ( $path, $wwn );
}

sub storage_protocol {
  my ( $scfg ) = @_;

  return $scfg->{ protocol } // $default_protocol;
}

sub storage_api_version {
  my $apiver = PVE::Storage->can( 'APIVER' ) or return 0;
  return $apiver->();
}

# The kernel prints the NGUID as a UUID. The by-id name and this comparison use the 32 hex digits.
sub normalize_nguid {
  my ( $nguid ) = @_;

  return '' unless defined $nguid;
  $nguid = lc( $nguid );
  $nguid =~ s/-//g;
  return $nguid;
}

# Pure's NGUID is 00, the first 14 hex digits of the volume serial, the OUI 24a937, and the last 10.
sub nguid_from_serial {
  my ( $serial ) = @_;

  $fatal->( "Volume serial is missing", undef ) unless length( $serial );
  $serial = lc( $serial );
  $fatal->( "Volume serial \"$serial\" is not 24 hex digits", undef ) unless $serial =~ /^[0-9a-f]{24}$/;
  return '00' . substr( $serial, 0, 14 ) . '24a937' . substr( $serial, 14 );
}

sub nvme_eui_path {
  my ( $nguid ) = @_;

  return '/dev/disk/by-id/nvme-eui.' . normalize_nguid( $nguid );
}

# ($path, $id) of a volume on this node. $id is the multipath WWID, or the NGUID when the protocol is nvme-tcp.
sub volume_host_path {
  my ( $scfg, $serial ) = @_;

  if ( storage_protocol( $scfg ) eq 'nvme-tcp' ) {
    my $nguid = nguid_from_serial( $serial );
    return ( nvme_eui_path( $nguid ), $nguid );
  }
  return get_device_path_wwn( $serial );
}

sub is_block_device {
  my ( $path ) = @_;

  return 0 if !defined( $path ) || $path eq '';
  return -b $path;
}

# nvme-cli is not a hard dependency: iSCSI and Fibre Channel never call it.
sub nvme_command_path {
  my $path = $NVME_CLI;
  if ( !length( $path // '' ) ) {
    $path = -x '/usr/sbin/nvme' ? '/usr/sbin/nvme' : -x '/usr/bin/nvme' ? '/usr/bin/nvme' : '';
  }
  $fatal->( "Command 'nvme' not found. Install the nvme-cli package to use protocol nvme-tcp.", undef )
    if !length( $path ) || !-x $path;
  return $path;
}

# iscsi and fc on every supported PVE. nvme-tcp needs the built-in nvmeof storage, which is PVE 9.3 (API 17).
sub check_protocol {
  my ( $scfg ) = @_;

  my $protocol = storage_protocol( $scfg );
  return $protocol if $protocol eq 'iscsi' || $protocol eq 'fc';
  if ( $protocol eq 'nvme' ) {
    $fatal->( 'Protocol "nvme" is not implemented. Use nvme-tcp.', $scfg );
  }
  $fatal->( "Protocol: \"$protocol\" isn't a valid protocol", $scfg ) if $protocol ne 'nvme-tcp';

  my $api = storage_api_version();
  $fatal->( 'Protocol "nvme-tcp" needs Proxmox VE 9.3 (storage API 17) or newer.', $scfg ) if $api < 17;
  return $protocol;
}

# The binary and the multipath parameter are checked at map and resize, not when the storage is added: nvme_core
# is often not loaded yet, and the node that adds the storage may not be one that maps disks.
sub assert_nvme_host {
  my ( $scfg ) = @_;

  nvme_command_path();
  my $multipath = file_read_firstline( $NVME_MULTIPATH );

  # The file is missing until nvme_core is loaded. A missing module has no controllers, and that error is the
  # useful one. A loaded module that is not multipath would publish one namespace per path.
  return if !defined( $multipath );
  $fatal->( 'Native NVMe multipath is required for protocol nvme-tcp (nvme_core.multipath=Y).', $scfg ) unless $multipath =~ /^Y\b/;
  return;
}

# True when $path is the namespace with this NGUID. udev names the link from the sysfs wwid (eui plus 32 hex
# digits); the nguid file is the same value with dashes, so the dashes are ignored.
sub nvme_path_confirmed {
  my ( $path, $nguid ) = @_;

  return 0 unless is_block_device( $path );
  my $device = abs_path( $path ) // return 0;
  my $name   = basename( $device );
  return 0 unless $name =~ /^(nvme\d+(?:c\d+)?n\d+)$/;
  my $have = file_read_firstline( "$SYSFS_BLOCK/$1/nguid" );
  return normalize_nguid( $have ) eq normalize_nguid( $nguid );
}

sub get_device_size {
  my ( $device ) = @_;
  $logger->( P_DEBUG, "get_device_size($device)", undef );

  my $path = "$SYSFS_BLOCK/" . basename( $device ) . '/size';
  my $size = file_read_firstline( $path ) << 9;

  $logger->( P_DEBUG, "Device \"$device\" size is $size bytes", undef );
  return $size;
}

sub device_op {
  my ( $device_path, $op, $value ) = @_;

  my $file = $device_path . '/' . $op;

  sysopen( my $fh, $file, O_WRONLY ) or $fatal->( "Could not open file \"$file\" for writing.", undef );

  # unbuffered, so that a refusal of the kernel is seen here and not lost on close; the state file refuses
  # "offline" without the trailing newline
  my $written = syswrite( $fh, "$value\n" );
  my $error   = $!;
  close( $fh );
  $logger->( P_WARN, "Kernel refused '$value' for \"$file\": $error", undef ) unless defined $written;
}

sub block_device_action {
  my ( $action, @devices ) = @_;
  $logger->( P_DEBUG, "block_device_action($action,@devices)", undef );

  foreach my $device ( @devices ) {
    if ( $device !~ /^(sd[a-z]+)$/ ) {
      $logger->( P_WARN, "Unexpected device name in block_device_action() => $action $device", undef );
      next;
    }
    $device = $1;    # untaint
    my $device_path = $SYSFS_BLOCK . '/' . $device . '/device';

    # a path that is already gone needs nothing, and must not stop the cleanup of the paths after it
    if ( !-e $device_path ) {
      $logger->( P_DEBUG, "Device $device is already gone, skipping $action", undef );
      next;
    }
    if ( $action eq 'offline' ) {
      $logger->( P_DEBUG, "Taking device offline: $device", undef );
      exec_command( [ 'blockdev', '--flushbufs', '/dev/' . $device ], 0 );
      device_op( $device_path, 'state', 'offline' );
    } elsif ( $action eq 'delete' ) {
      $logger->( P_DEBUG, "Deleting device: $device", undef );
      device_op( $device_path, 'delete', '1' );
    } elsif ( $action eq 'rescan' ) {
      $logger->( P_DEBUG, "Rescanning: $device", undef );
      device_op( $device_path, 'rescan', '1' );
    } else {
      $fatal->( "Unsupported action in block_device_action() => $action", undef );
    }
  }
}

# The WWID in the format sysfs shows ("naa." and 32 hex digits) and in the format of multipath ("3" and the same digits).
sub sysfs_wwid {
  my ( $wwid ) = @_;

  return 'naa.' . substr( lc( $wwid ), -32 );
}

sub multipath_wwid {
  my ( $sysfs_wwid ) = @_;

  return '3' . substr( lc( $sysfs_wwid ), 4 );
}

# The WWID sysfs has cached for every SCSI disk (disk name => WWID), the one the kernel read when it created the disk.
# With a LUN only the disks on it are read.
sub cached_wwids {
  my ( $lun ) = @_;

  my %wwids;
  foreach my $file ( glob( "$SYSFS_BLOCK/sd*/device/wwid" ) ) {
    my $disk = basename( dirname( dirname( $file ) ) );
    next if defined( $lun ) && ( scsi_device_lun( $disk ) // '' ) ne $lun;
    my $wwid = file_read_firstline( $file ) // next;
    $wwids{ $disk } = lc( $wwid );
  }
  return %wwids;
}

# Every path (SCSI disk) of a volume, found by its WWID. The by-id link can point at a single path while the
# multipath map is not up, so it is not enough to find all of them.
sub block_device_paths_by_wwid {
  my ( $wwid ) = @_;

  my %wwids = cached_wwids();
  return grep { $wwids{ $_ } eq sysfs_wwid( $wwid ) } keys %wwids;
}

# Every path of a volume: the slaves found through the by-id link and the paths found by the WWID, each listed once.
sub lun_paths {
  my ( $wwid, @slaves ) = @_;

  return sort( uniq( @slaves, block_device_paths_by_wwid( $wwid ) ) );
}

# What a device answers to INQUIRY now, in the format of the multipath WWID (the sysfs wwid is cached when the device
# is created and a host scan does not read it again). Undef when the device does not answer.
sub scsi_live_wwid {
  my ( $disk ) = @_;

  my $wwid = '';
  eval {
    run_command( [ get_command_path( 'scsi_id' ), '-g', '-u', "/dev/$disk" ], outfunc => sub { $wwid .= $_[0] }, errfunc => sub { }, timeout => 5 );
  };
  return $@ || !length( $wwid ) ? undef : lc( $wwid );
}

sub scsi_device_lun {
  my ( $disk ) = @_;

  my $link = readlink( "$SYSFS_BLOCK/$disk/device" );
  return defined( $link ) && basename( $link ) =~ /:(\d+)$/ ? $1 : undef;
}

# The array gives the LUN number of a removed volume to the next volume. A device of the old volume that is still on
# that LUN keeps the old WWID in sysfs, so the new volume does not appear there. A Pure device whose live WWID differs
# from the cached one is rescanned and becomes a path of the new volume. A device that does not answer is left alone:
# a path that is down is not a proof of a reused LUN. With a LUN only the devices on it are checked.
sub heal_stale_paths {
  my ( $wwid, $lun ) = @_;

  my $pure = 'naa.' . substr( $purestorage_wwn_prefix, 1 );
  my @healed;
  my %wwids = cached_wwids( $lun );
  foreach my $disk ( sort keys %wwids ) {
    my $cached = $wwids{ $disk };
    next if index( $cached, $pure ) != 0 || $cached eq sysfs_wwid( $wwid );

    my $live = scsi_live_wwid( $disk ) // next;
    next if $live eq multipath_wwid( $cached );

    $logger->( P_WARN, "Device \"$disk\" still has the WWID $cached of a removed volume, it answers $live: rescanning", undef );
    block_device_action( 'rescan', $disk );
    push @healed, $disk;
  }
  return @healed;
}

sub block_device_slaves {
  my ( $path ) = @_;

  my $device_path = abs_path( $path );
  $fatal->( "Can't resolve device path for $path", undef ) unless $device_path =~ /^([\/a-zA-Z0-9_\-\.]+)$/;
  $device_path = $1;    # untaint

  $logger->( P_DEBUG, "Device path resolved to \"$device_path\".", undef );

  my $device_name = basename( $device_path );
  my $slaves_path = "$SYSFS_BLOCK/$device_name/slaves";

  my @slaves;
  if ( -d $slaves_path ) {
    opendir( my $dh, $slaves_path ) or die "Cannot open directory: $!";
    @slaves = grep { !/^\.\.?$/ } readdir( $dh );
    closedir( $dh );
  }
  if ( @slaves ) {
    $logger->( P_DEBUG, "Disk \"$device_name\" slaves: " . join( ', ', @slaves ), undef );
  } else {
    $logger->( P_WARN, "Disk \"$device_name\" has no slaves", undef );
    push @slaves, $device_name;
  }
  return $device_path, @slaves;
}

sub cleanup_lvm_on_device {
  my ( $wwid ) = @_;
  $logger->( P_DEBUG, "cleanup_lvm_on_device", undef );

  my $cleaned = 0;

  my @dm_devices;
  eval {
    run_command(
      [ get_command_path( 'dmsetup' ), 'ls' ],
      outfunc => sub {
        my $line = shift;
        if ( $line =~ /^(\S+)\s+\(/ ) {
          push @dm_devices, $1;
        }
      }
    );
  };
  return 0 if $@;

  my @lvm_to_remove;
  foreach my $dm ( @dm_devices ) {
    next if $dm =~ /^${wwid}(-part\d+)?$/;

    my $deps = '';
    eval {
      run_command(
        [ get_command_path( 'dmsetup' ), 'deps', '-o', 'devname', $dm ],
        outfunc => sub { $deps .= shift; },
        errfunc => sub { }
      );
    };

    if ( $deps =~ /${wwid}/ ) {
      push @lvm_to_remove, $dm;
    }
  }

  foreach my $lvm ( reverse sort @lvm_to_remove ) {
    $logger->( P_DEBUG, "Removing LVM device: $lvm", undef );
    my $removed = 0;

    eval {
      run_command( [ get_command_path( 'dmsetup' ), 'remove', $lvm ], errfunc => sub { } );
      $removed = 1;
    };

    if ( !$removed ) {
      eval {
        run_command( [ get_command_path( 'dmsetup' ), 'remove', '--force', $lvm ], errfunc => sub { } );
        $removed = 1;
      };
    }

    $cleaned++ if $removed;
    $logger->( P_WARN, "Failed to remove LVM device $lvm", undef ) unless $removed;
  }

  return $cleaned;
}

sub cleanup_partitions_on_device {
  my ( $wwid ) = @_;
  $logger->( P_DEBUG, "cleanup_partitions_on_device", undef );

  my $cleaned = 0;
  my $dm_path = '/dev/mapper/' . $wwid;

  eval {
    run_command( [ get_command_path( 'kpartx' ), '-d', $dm_path ], errfunc => sub { } );
    $cleaned++;
  };

  opendir( my $dh, '/dev/mapper' ) or return $cleaned;
  my @partitions = grep { /^${wwid}-part\d+$/ } readdir( $dh );
  closedir( $dh );

  foreach my $part ( reverse sort @partitions ) {
    $logger->( P_DEBUG, "Removing partition: $part", undef );
    eval {
      run_command( [ get_command_path( 'dmsetup' ), 'remove', '--force', $part ], errfunc => sub { } );
      $cleaned++;
    };
    $logger->( P_WARN, "Failed to remove partition $part", undef ) if $@;
  }

  return $cleaned;
}

### BLOCK: Token cache management => PVE::Storage::Custom::PureStoragePlugin::sub::token_cache
#
# Race condition mitigation strategy:
# 1. Jitter in is_token_valid() spreads refresh timing across nodes (±2.5%)
# 2. Read-check-write pattern in save_token_to_cache() prevents overwriting newer tokens
# 3. On a rejected session, re-check the file cache before requesting a new token (another node may have refreshed)
# 4. That retry runs once. A rejected token is removed even when its TTL remains, so the retry cannot load it again
# 5. pmxcfs replication is eventually consistent (typically <1s)
#
# Scenario: Two nodes refresh simultaneously
# - Node A and Node B both see expired token at ~80% TTL (with jitter spread)
# - Node A gets token T1, Node B gets token T2
# - Node B tries to write T2, but sees T1 is already cached (created <5s ago), skips write
# - Both nodes use T1 from cache → success
#
# Edge case: If somehow both write (race in pmxcfs replication)
# - Node A has T1 in memory, but file has T2
# - Node A gets 401 on next request
# - Node A re-reads cache, finds valid T2, uses it
# - Success without extra API call
#
# Error scenarios:
# 1. Node B login fails (network/API error) during simultaneous refresh
#    - Node A successfully cached token T1
#    - Node B checks cache after login error, finds T1
#    - Node B uses T1 → continues operating
#    - No service disruption
#
# 2. Worst case: Cache file deleted/corrupted during race
#    - Node gets a rejected session, cache re-read fails
#    - Node requests new token (1 extra API call)
#    - Result: At most 1 extra API call, system remains operational

sub get_token_cache_path {
  my ( $storeid, $array_index ) = @_;

  if ( !eval { ensure_secret_dir(); 1 } ) {
    $logger->( P_WARN, "Failed to create token cache directory $SECRET_DIR: $@", undef );
    return undef;
  }
  return session_cache_file( $storeid, $array_index );
}

sub read_token_cache {
  my ( $cache_path ) = @_;

  return undef unless defined $cache_path;

  if ( !-f $cache_path ) {
    $logger->( P_VERB, "Token cache file does not exist: $cache_path", undef );
    return undef;
  }

  my $token_data;
  eval {
    my $json_text = PVE::Tools::file_get_contents( $cache_path );
    $token_data = decode_json( $json_text );
    $logger->( P_DEBUG, "Read token cache from: $cache_path", undef );
  };
  if ( $@ ) {
    $logger->( P_WARN, "Failed to read token cache from $cache_path: $@", undef );

    # Delete corrupt cache file
    eval { unlink $cache_path };
    return undef;
  }

  return $token_data;
}

sub write_token_cache {
  my ( $cache_path, $token_data ) = @_;

  return unless defined $cache_path;

  my $json_text = encode_json( $token_data );

  # Atomic write: write to temp file, then rename
  my $temp_path = "$cache_path.tmp.$$";

  eval {
    my $fh = IO::File->new( $temp_path, O_WRONLY | O_CREAT | O_TRUNC, 0600 )
      or die "Cannot create temp file $temp_path: $!\n";
    print $fh $json_text . "\n";
    $fh->close();

    rename( $temp_path, $cache_path )
      or die "Cannot rename $temp_path to $cache_path: $!\n";

    $logger->( P_DEBUG, "Wrote token cache to: $cache_path", undef );
  };
  if ( $@ ) {
    $logger->( P_WARN, "Failed to write token cache to $cache_path: $@", undef );

    # Clean up temp file if it exists
    eval { unlink $temp_path if -f $temp_path };
    $fatal->( $@, undef );
  }
}

sub is_token_valid {
  my ( $token_data, $ttl ) = @_;

  return 0 unless defined $token_data;
  return 0 unless defined $token_data->{ auth_token };
  return 0 unless defined $token_data->{ created_at };
  return 0 unless defined $token_data->{ ttl };

  my $now = time();
  my $age = $now - $token_data->{ created_at };

  # Add jitter (±5%) to refresh threshold to prevent thundering herd
  # when multiple nodes check token expiration simultaneously
  my $jitter            = 0.05 * ( rand() - 0.5 );    # -2.5% to +2.5%
  my $refresh_threshold = $ttl * ( 0.8 + $jitter );

  $logger->( P_VERB, "Token validation: now=$now, created_at=$token_data->{ created_at }, age=${age}s, threshold=${refresh_threshold}s", undef );

  if ( $age < $refresh_threshold ) {
    $logger->( P_DEBUG, "Token is valid (age: ${age}s)", undef );
    return 1;
  }

  $logger->( P_DEBUG, "Token needs refresh (age: ${age}s >= threshold: ${refresh_threshold}s)", undef );
  return 0;
}

### BLOCK: API Helper functions => PVE::Storage::Custom::PureStoragePlugin::sub::api_helpers

# A session belongs to one array and one API token: a session cached for another address or token is not used.
sub session_key {
  my ( $url, $token ) = @_;
  return sha256_hex( "$url\n$token" );
}

sub load_auth_token {
  my ( $storeid, $array_index, $scfg, $key ) = @_;

  my $cache_path = defined( $storeid ) ? get_token_cache_path( $storeid, $array_index ) : undef;
  my $ttl        = $scfg->{ token_ttl } || 3600;

  # Try in-memory cache first (fastest, no I/O)
  my $mem_token_key      = '_auth_token' . $array_index;
  my $mem_request_id_key = '_request_id' . $array_index;
  my $mem_session_key    = '_session_key' . $array_index;
  if ( defined( $scfg->{ $mem_token_key } ) && $scfg->{ $mem_token_key } ne '' && ( $scfg->{ $mem_session_key } // '' ) eq $key ) {
    $logger->( P_VERB, "Using cached token from memory", $scfg );
    return ( $scfg->{ $mem_token_key }, $scfg->{ $mem_request_id_key }, $cache_path, $ttl );
  }

  # Try file cache
  if ( $cache_path ) {
    my $cached_token = read_token_cache( $cache_path );
    if ( $cached_token && ( $cached_token->{ key } // '' ) eq $key && is_token_valid( $cached_token, $ttl ) ) {
      my $age = time() - $cached_token->{ created_at };
      $logger->( P_DEBUG, "Using cached token from file (age: ${age}s)", $scfg );

      # Update in-memory cache for faster access next time
      $scfg->{ $mem_token_key }      = $cached_token->{ auth_token };
      $scfg->{ $mem_request_id_key } = $cached_token->{ request_id };
      $scfg->{ $mem_session_key }    = $key;
      return ( $cached_token->{ auth_token }, $cached_token->{ request_id }, $cache_path, $ttl );
    }
  }

  # File cache is expired or missing, return undef to force new token request
  return ( undef, undef, $cache_path, $ttl );
}

sub save_token_to_cache {
  my ( $config, $token_state ) = @_;

  # Only save if this was a login request
  return unless $token_state == TOKEN_STATE_LOGIN;

  # Only save if we have cache path and token
  return unless $config->{ cache_path } && $config->{ auth_token };

  my $now = time();
  my $ttl = $config->{ ttl } || 3600;

  my $token_data = {
    auth_token => $config->{ auth_token },
    request_id => $config->{ request_id },
    key        => session_key( $config->{ url }, $config->{ token } ),
    created_at => $now,
    ttl        => $ttl,
    expires_at => $now + $ttl
  };

  eval {
    # Race condition mitigation: check if another node already wrote a newer token
    my $existing = read_token_cache( $config->{ cache_path } );
    if ( $existing && $existing->{ created_at } > $token_data->{ created_at } - 5 ) {

      # Another node wrote a token within last 5 seconds, use that instead
      $logger->( P_VERB, "Another node already cached a token, skipping write", undef );
      return;
    }

    write_token_cache( $config->{ cache_path }, $token_data );
    $logger->( P_DEBUG, "Token cached to file: $config->{ cache_path }", undef );
  };

  if ( $@ ) {
    $logger->( P_WARN, "Failed to write token cache: $@", undef );
  }
}

# The array has rejected this session. TTL cleanup is not enough: a controller failover
# invalidates a token that is still inside its TTL, and loading that file again skips the login.
# A newer token from another node is left in place.
sub discard_rejected_session {
  my ( $config, $rejected ) = @_;

  $config->{ session_invalidated } = 1;
  $rejected //= '';

  my $path = $config->{ cache_path };
  if ( $path && -f $path ) {
    my $cached = read_token_cache( $path );
    if ( !$cached || ( $cached->{ auth_token } // '' ) eq $rejected ) {
      $logger->( P_DEBUG, "Removing rejected session from token cache", undef );
      unlink $path or $logger->( P_WARN, "Failed to delete token cache $path: $!", undef );
    }
  }

  if ( ( $config->{ auth_token } // '' ) eq $rejected ) {
    delete $config->{ auth_token };
    delete $config->{ request_id };
  }
}

sub is_ignorable_error {
  my ( $action, $content ) = @_;

  my $ignore = $action->{ ignore };
  return 0 unless defined $ignore;

  # Normalize to array
  $ignore = [$ignore] unless ref( $ignore ) eq 'ARRAY';

  # Check if error message is in ignore list
  my $error_msg = $content->{ errors }->[0]->{ message } // '';
  return grep { $_ eq $error_msg } @$ignore;
}

sub try_cached_token {
  my ( $config ) = @_;

  return 0 unless $config->{ cache_path };

  my $cached_token = read_token_cache( $config->{ cache_path } );
  return 0 unless $cached_token && $cached_token->{ auth_token };
  return 0 unless ( $cached_token->{ key } // '' ) eq session_key( $config->{ url }, $config->{ token } );
  return 0 unless is_token_valid( $cached_token, $config->{ ttl } || 3600 );

  my $age = time() - $cached_token->{ created_at };
  $logger->( P_DEBUG, "Using cached token from file (age: ${age}s)", undef );

  $config->{ auth_token } = $cached_token->{ auth_token };
  $config->{ request_id } = $cached_token->{ request_id };

  return 1;
}

### BLOCK: Local multipath => PVE::Storage::Custom::PureStoragePlugin::sub::s

# User-Agent for FlashArray requests, in the format all Pure integrations share: pure/<client name>/<client version>.
# The name ends with a slash even when the version is unknown, so that the value stays parseable.
sub plugin_user_agent {
  return 'pure/' . $PLUGIN_NAME . '/' . $PLUGIN_VERSION;
}

sub purestorage_api_call {
  my ( $scfg, $action, $all, $storeid, $array_index ) = @_;
  $logger->( P_TRACE, "purestorage_api_call", $scfg );

  $all //= 0;

  my $ua = LWP::UserAgent->new( timeout => 15, agent => plugin_user_agent() );
  $ua->ssl_opts(
    verify_hostname => 0,
    SSL_verify_mode => 0x00
  ) unless $scfg->{ check_ssl };

  my $type  = $action->{ type };
  my $login = $type eq 'login' ? 1 : 0;

  my $params = prepare_api_params( $action->{ params } );
  my $path   = $type;
  $path .= '?' . $params if length( $params );

  my $method = $action->{ method };

  my $body = $action->{ body };

  my $error;
  my $content;
  my $url;

  my @urls   = split( ',', $scfg->{ address }                   // '' );
  my @tokens = split( ',', purestorage_token( $storeid, $scfg ) // '' );

  my $array_count        = 0;
  my $success_count      = 0;
  my $last_success_error = ERROR_SUCCESS;
  my $last_success_content;

  # Optional $array_index pins the call to one configured array (e.g. get_identity).
  my @try_indices = defined( $array_index ) ? ( $array_index ) : ( 0, 1 );

  foreach my $i ( @try_indices ) {
    $url = $urls[$i] // '';
    my $token = $tokens[$i] // '';
    next if !defined( $array_index ) && $i && $url eq '' && $token eq '';

    $array_count++;

    my $cf = $url eq '' ? 'address' : $token eq '' ? 'token' : '';
    $fatal->( "Pure Storage \"$cf\" parameter" . ( $i == 0 ? '' : ' for second array' ) . " is not defined.", $scfg ) unless $cf eq '';

    # Load auth token (file cache → memory cache → undef)
    my ( $auth_token, $request_id, $cache_path, $ttl ) = load_auth_token( $storeid, $i, $scfg, session_key( $url, $token ) );

    my $config = {
      ua         => $ua,
      url        => $url,
      token      => $token,
      auth_token => $auth_token,
      request_id => $request_id,
      cache_path => $cache_path,
      ttl        => $ttl
    };

    ( $error, $content ) = purestorage_http_request( $config, $path, $method, $login, $body );

    # A re-login inside a volume call does not return ERROR_TOKEN_UPDATED to this caller.
    # Copy the new session onto $scfg or the next call in this daemon sends the rejected one.
    if ( $error == ERROR_TOKEN_UPDATED
      || ( defined $config->{ auth_token } && $config->{ auth_token } ne ( $auth_token // '' ) ) )
    {
      $scfg->{ '_auth_token' . $i }  = $config->{ auth_token };
      $scfg->{ '_request_id' . $i }  = $config->{ request_id };
      $scfg->{ '_session_key' . $i } = session_key( $url, $token );
    } elsif ( $config->{ session_invalidated } ) {
      delete $scfg->{ '_auth_token' . $i };
      delete $scfg->{ '_request_id' . $i };
      delete $scfg->{ '_session_key' . $i };
    }

    # Handle ignorable API errors. Separate from the session branch above:
    # a call that logged in on the way matches that branch too.
    if ( $error == ERROR_API_ERROR && is_ignorable_error( $action, $content ) ) {
      $error = ERROR_SUCCESS;
    }

    # Track success for this array
    if ( $error <= ERROR_SUCCESS ) {
      $success_count++;
      $last_success_error   = $error;
      $last_success_content = $content;
      $logger->( P_VERB, "Array " . ( $i + 1 ) . " ($url) succeeded", $scfg );
    }

    # Stop on critical authentication error (cannot continue)
    if ( $error == ERROR_AUTH_FAILED ) {
      last;
    }

    # Handle API errors in Active Cluster mode
    if ( $error == ERROR_API_ERROR ) {
      if ( $all && $success_count > 0 ) {

        # Continue to next array - partial success acceptable in Active Cluster
        print "Warning :: Array " . ( $i + 1 ) . " ($url) failed but array(s) succeeded. Continuing...\n";
        next;
      } else {
        last;
      }
    }

    # Stop on success if not processing all arrays
    last if $error <= ERROR_SUCCESS && !$all;
  }

  # Use last successful response if we processed multiple arrays
  if ( $all && $success_count > 0 ) {
    $error   = $last_success_error;
    $content = $last_success_content;
    $logger->( P_VERB, "Processed $array_count array(s), $success_count succeeded", $scfg );
  }

  # Handle fatal errors
  # For operations on all arrays (Active Cluster), fail only if all arrays failed
  if ( $error > ERROR_SUCCESS ) {
    if ( $all && $success_count > 0 ) {

      # At least one array succeeded, so operation is partially successful
      # This is acceptable for Active Cluster scenarios
      print "Warning :: Operation completed on $success_count of $array_count array(s). Some arrays may have failed.\n";
      return $last_success_content;
    }
    my $message = $error == ERROR_AUTH_FAILED ? 'Authentication' : $action->{ name } || "Action '$type' (method '$method')";
    $message = substr( $message, 0, 1 ) eq uc( substr( $message, 0, 1 ) ) ? $message . ' failed' : 'Failed to ' . $message;
    $message = 'PureStorage API :: ' . $message if $error == ERROR_API_ERROR;
    $fatal->( "$message.\n=> Trace:\n==> address: " . $url . "\n" . ( $content ? "==> Message: " . Dumper( $content ) : '' ), $scfg );
  }

  return $content;
}

# HTTP 401 is an expired session. A controller failover also returns the same
# "Invalid session." body on another status, and the TTL of the cached token has not elapsed.
sub session_rejected_by_array {
  my ( $response ) = @_;

  return 1 if $response->code == 401;

  my $content_type = $response->header( 'Content-Type' ) // '';
  return 0 unless $content_type =~ m{application/json}i;

  my $decoded = eval { decode_json( $response->decoded_content // '' ) };
  return 0 if $@ || ref( $decoded ) ne 'HASH' || ref( $decoded->{ errors } ) ne 'ARRAY';

  foreach my $err ( @{ $decoded->{ errors } } ) {
    next unless ref( $err ) eq 'HASH';
    return 1 if ( $err->{ message } // '' ) eq 'Invalid session.';
  }
  return 0;
}

sub purestorage_http_request {
  my ( $config, $path, $method, $login, $body ) = @_;

  my $headers = HTTP::Headers->new( 'Content-Type' => 'application/json' );

  # Determine token state
  my $token_state;
  if ( $login ) {
    $token_state = TOKEN_STATE_LOGIN;
    $headers->header( 'api-token' => $config->{ token } );
  } elsif ( $config->{ auth_token } ) {
    $token_state = TOKEN_STATE_CACHED;
  } else {
    $token_state = TOKEN_STATE_NEEDED;
  }

  my $error;
  my $response;
  my $content;
  my $retry_count = 0;
  my $max_retries = 1;    # Allow one retry for token refresh

  # Retry loop for token expiration (max 1 retry)
  while ( $retry_count <= $max_retries ) {

    # Obtain token if needed
    if ( $token_state > TOKEN_STATE_LOGIN ) {
      if ( $token_state == TOKEN_STATE_NEEDED ) {

        # Check cache first (race condition mitigation)
        unless ( try_cached_token( $config ) ) {

          # Request new token
          $logger->( P_DEBUG, "Requesting new session token", undef );
          ( $error, $content ) = purestorage_http_request( $config, 'login', 'POST', 1 );

          # On failure, try cache again (another node may have succeeded)
          if ( $error > ERROR_SUCCESS ) {
            $logger->( P_VERB, "Login failed, checking if another node cached a token", undef );
            unless ( try_cached_token( $config ) ) {
              return ( $error, $content );
            }
          }
        }
        $token_state = TOKEN_STATE_CACHED;
      } else {
        $logger->( P_VERB, "Using existing session token", undef );
      }
      $headers->header( 'x-auth-token' => $config->{ auth_token } );
    }
    $headers->header( 'X-Request-ID' => $config->{ request_id } ) if $config->{ request_id };

    # Execute HTTP request
    my $request = HTTP::Request->new( $method, $config->{ url } . '/api/' . $PSFA_API . '/' . $path, $headers, length( $body ) ? encode_json( $body ) : undef );
    $response = $config->{ ua }->request( $request );

    # A cached session the array will not accept. 401, or "Invalid session." on another status.
    $error = $response->is_success ? ERROR_SUCCESS : ERROR_API_ERROR;
    if ( $error && $token_state == TOKEN_STATE_CACHED && session_rejected_by_array( $response ) ) {
      $retry_count++;
      if ( $retry_count <= $max_retries ) {
        $logger->( P_DEBUG, "Session rejected by the array, retry $retry_count/$max_retries", undef );

        # Save current token to detect if cache has newer version
        my $old_token = $config->{ auth_token };

        # Try cache first - another node may have already refreshed
        if ( try_cached_token( $config ) && $config->{ auth_token } ne $old_token ) {
          $logger->( P_VERB, "Using refreshed token from another node", undef );
          $token_state = TOKEN_STATE_CACHED;
          next;
        }

        # The file still holds the rejected token. TTL cleanup would leave it, and the next loop would skip login.
        discard_rejected_session( $config, $old_token );
        $token_state = TOKEN_STATE_NEEDED;
        next;
      } else {
        $logger->( P_DEBUG, "Max retries ($max_retries) reached, giving up", undef );
        discard_rejected_session( $config, $config->{ auth_token } );
        last;
      }
    }
    last;
  }

  # Process successful response
  $headers = $response->headers;
  if ( $error == ERROR_SUCCESS ) {
    if ( $token_state == TOKEN_STATE_LOGIN ) {

      # Extract tokens from login response
      $config->{ auth_token } = $headers->header( 'x-auth-token' )
        or $fatal->( "PureStorage API :: Header 'x-auth-token' is missing.", undef );
      $config->{ request_id } = $headers->header( 'x-request-id' );

      # Save token to cache
      save_token_to_cache( $config, $token_state );
    }

    # Signal that token was updated
    $error = ERROR_TOKEN_UPDATED if $token_state < TOKEN_STATE_CACHED;
  }

  # Parse response content
  $content = $response->decoded_content;
  my $content_type = $headers->header( 'Content-Type' ) // '';
  if ( $content_type =~ /application\/json/ ) {
    $content = decode_json( $content );
  } else {

    # Non-JSON response indicates connectivity/network error
    $error   = $login ? ERROR_AUTH_FAILED : ERROR_NETWORK_ERROR if $error == ERROR_API_ERROR;
    $content = { response => $content };
  }

  # FA REST pagination: continuation token may be only in x-next-token
  if ( ref( $content ) eq 'HASH' ) {
    my $next = $headers->header( 'x-next-token' );
    if ( length( $next // '' ) && !length( $content->{ continuation_token } // '' ) ) {
      $content->{ continuation_token } = $next;
    }
  }

  return ( $error, $content );
}

# Paginated list wrapper for FA REST 2.x (limit + continuation_token).
# Do not pass sort — Pure omits continuation_token when sort is set.
sub purestorage_api_list {
  my ( $scfg, $action, $storeid ) = @_;
  $logger->( P_TRACE, "purestorage_api_list", $scfg );

  my %action = %$action;
  my %params = %{ $action{ params } // {} };
  $params{ limit } //= 1000;
  $action{ params } = \%params;

  my @items;
  my $token;
  my $pages     = 0;
  my $truncated = 0;
  while ( 1 ) {
    delete $params{ continuation_token };
    $params{ continuation_token } = $token if length( $token // '' );

    my $response = purestorage_api_call( $scfg, \%action, 0, $storeid );
    push @items, @{ $response->{ items } // [] };

    $token = $response->{ continuation_token };
    last unless length( $token // '' );
    if ( ++$pages >= 10000 ) {    # safety against runaway pagination
      $truncated = 1;
      $logger->(
        P_WARN,
        "purestorage_api_list [$storeid]: truncated after 10000 pages"
          . " (action="
          . ( $action{ name } // $action{ type } // '?' )
          . "); results may be incomplete",
        $scfg
      );
      last;
    }
  }

  return { items => \@items, truncated => $truncated };
}

sub purestorage_list_volumes {
  my ( $class, $scfg, $vmid, $storeid, $destroyed ) = @_;
  $logger->( P_VERB, "purestorage_list_volumes", $scfg );

  $vmid = '*' unless defined( $vmid );
  my $names = "vm-$vmid-disk-*,vm-$vmid-cloudinit,vm-$vmid-state-*";

  return $class->purestorage_get_volumes( $scfg, $names, $storeid, $destroyed );
}

sub purestorage_get_volumes {
  my ( $class, $scfg, $names, $storeid, $destroyed ) = @_;

  my $filter = { name => [ map { purestorage_name( $scfg, $_ ) } split( ',', $names ) ] };
  $filter->{ destroyed } = $destroyed ? 'true' : 'false' if defined $destroyed;

  my $action = {
    name   => $names =~ m/[*,]/ ? 'list volumes' : 'get volume information',
    type   => 'volumes',
    method => 'GET',
    params => { filter => $filter }
  };

  my $response = purestorage_api_list( $scfg, $action, $storeid );

  my $pref_len = length( purestorage_name_prefix( $scfg ) );
  my @volumes  = map {
    my $volname = substr( $_->{ name }, $pref_len );

    my ( undef, undef, $volvm ) = $class->parse_volname( $volname );

    my $ctime = int( $_->{ created } / 1000 );
    {
      name   => $volname,
      vmid   => $volvm,
      serial => $_->{ serial },
      size   => $_->{ provisioned }           || 0,
      used   => $_->{ space }->{ total_used } || 0,
      ctime  => $ctime,
      volid  => $storeid ? "$storeid:$volname" : $volname,
      format => 'raw'
    }
  } @{ $response->{ items } };

  return \@volumes;
}

sub purestorage_get_volume_info {
  my ( $class, $scfg, $volname, $storeid, $destroyed ) = @_;
  $logger->( P_DEBUG, "purestorage_get_volume_info", $scfg );

  my $volumes = $class->purestorage_get_volumes( $scfg, $volname, $storeid, $destroyed );
  foreach my $volume ( @$volumes ) {
    return $volume;
  }

  return undef;
}

sub purestorage_get_existing_volume_info {
  my ( $class, $scfg, $volname, $storeid ) = @_;

  return $class->purestorage_get_volume_info( $scfg, $volname, $storeid, 0 );
}

sub purestorage_get_wwn {
  my ( $class, $scfg, $volname, $storeid ) = @_;
  $logger->( P_DEBUG, "purestorage_get_wwn", $scfg );

  my $volume = $class->purestorage_get_existing_volume_info( $scfg, $volname, $storeid );
  return volume_host_path( $scfg, $volume->{ serial } ) if $volume;

  $logger->( P_WARN, "Can't get volume \"$volname\" info", $scfg );
  return ( '', '' );
}

sub purestorage_volume_connection {
  my ( $class, $storeid, $scfg, $volname, $mode ) = @_;

  my $method = $mode ? 'POST' : 'DELETE';
  $logger->( P_DEBUG, "purestorage_volume_connection :: $method", $scfg );

  my $hname    = PVE::INotify::nodename();
  my $hgsuffix = $scfg->{ hgsuffix } // $default_hgsuffix;
  $hname .= "-" . $hgsuffix if $hgsuffix ne "";

  my $name;
  my $ignore;
  if ( $mode ) {
    $name   = 'create volume connection';
    $ignore = 'Connection already exists.';
  } else {
    $name   = 'delete volume connection';
    $ignore = [ 'Volume has been destroyed.', 'Connection does not exist.' ];
  }

  my $action = {
    name   => $name,
    type   => 'connections',
    method => $method,
    ignore => $ignore,
    params => {
      host_names   => $hname,
      volume_names => purestorage_name( $scfg, $volname )
    }
  };

  # For Active Cluster: connect/disconnect on all arrays (both primary and secondary)
  # This ensures volumes are accessible from both arrays in Active Cluster configuration
  my $response = purestorage_api_call( $scfg, $action, 1, $storeid );

  my $message = ( $response->{ errors } ? 'already ' : '' ) . ( $mode ? 'connected to' : 'disconnected from' );
  $logger->( P_INFO, "Volume \"$volname\" is $message host \"$hname\" on all arrays.", $scfg );

  # true when this call made the change, false when the array had it that way already
  return $response->{ errors } ? 0 : 1;
}

sub purestorage_create_volume {
  my ( $class, $scfg, $volname, $size, $storeid ) = @_;
  $logger->( P_DEBUG, "purestorage_create_volume", $scfg );

  my $action = {
    name   => 'create volume',
    type   => 'volumes',
    method => 'POST',
    params => { names       => purestorage_name( $scfg, $volname ) },
    body   => { provisioned => $size }
  };

  my $response = purestorage_api_call( $scfg, $action, 0, $storeid );

  my $serial = $response->{ items }->[0]->{ serial } or $fatal->( "Failed to retrieve volume serial", $scfg );
  $logger->( P_INFO, "Volume \"$volname\" is created (serial=$serial).", $scfg );

  return 1;
}

sub purestorage_remove_volume {
  my ( $class, $scfg, $volname, $storeid, $eradicate ) = @_;
  $logger->( P_DEBUG, "purestorage_remove_volume", $scfg );

  if ( $volname =~ /^vm-(\d+)-(cloudinit|state-.+)/ ) {
    $eradicate = 1;
  } else {
    $eradicate //= 0;
  }

  # SCSI only. An nvme-tcp namespace has no multipath map; the kernel drops it when the array disconnects it.
  if ( storage_protocol( $scfg ) ne 'nvme-tcp' ) {
    my $volume = $class->purestorage_get_volume_info( $scfg, $volname, $storeid, 0 );
    if ( $volume && $volume->{ serial } ) {
      my ( $path, $wwid ) = get_device_path_wwn( $volume->{ serial } );

      if ( $wwid ne '' && -e "/dev/mapper/$wwid" ) {
        $logger->( P_DEBUG, "Cleaning up local device mappings for $wwid", $scfg );

        # 1. Remove LVM mappings on top of the device
        cleanup_lvm_on_device( $wwid );

        # 2. Remove partition mappings
        cleanup_partitions_on_device( $wwid );

        # 3. Remove multipath device
        if ( multipath_check( $wwid ) ) {
          $logger->( P_DEBUG, "Removing multipath device $wwid", $scfg );
          exec_command( [ 'multipath', '-f', $wwid ], 0 );
        }
      }
    }
  }

  # Disconnect volume from all hosts on all arrays before destroying
  # For Active Cluster: get connections from first array (they are synced) and disconnect from all hosts
  $logger->( P_VERB, "Disconnecting volume from all hosts on all arrays", $scfg );
  my $pure_volname = purestorage_name( $scfg, $volname );

  # Get list of all connections (from first array - in Active Cluster connections are synced)
  my $connections_action = {
    name   => 'list volume connections',
    type   => 'connections',
    method => 'GET',
    params => { volume_names => $pure_volname }
  };

  my $connections_response = purestorage_api_call( $scfg, $connections_action, 0, $storeid );
  my @connections          = @{ $connections_response->{ items } || [] };

  if ( @connections ) {
    $logger->( P_DEBUG, "Found " . scalar( @connections ) . " connection(s) for volume \"$volname\"", $scfg );

    # Collect unique hostnames
    my %unique_hosts;
    foreach my $conn ( @connections ) {
      my $hostname = $conn->{ host }->{ name };
      $unique_hosts{ $hostname } = 1;
    }

    # Disconnect from each unique host on all arrays
    foreach my $hostname ( keys %unique_hosts ) {
      $logger->( P_VERB, "Disconnecting from host \"$hostname\" on all arrays", $scfg );

      my $disconnect_action = {
        name   => 'delete volume connection',
        type   => 'connections',
        method => 'DELETE',
        ignore => [ 'Volume has been destroyed.', 'Connection does not exist.' ],
        params => {
          host_names   => $hostname,
          volume_names => $pure_volname
        }
      };

      # For Active Cluster: disconnect from this host on all arrays
      purestorage_api_call( $scfg, $disconnect_action, 1, $storeid );
    }
    $logger->( P_INFO, "Volume \"$volname\" disconnected from " . scalar( keys %unique_hosts ) . " host(s) on all arrays.", $scfg );
  } else {
    $logger->( P_VERB, "No connections found for volume \"$volname\"", $scfg );
  }
  my $params = { names => $pure_volname };
  my $action = {
    name   => 'destroy volume',
    type   => 'volumes',
    method => 'PATCH',
    ignore => 'Volume has been deleted.',
    params => $params,
    body   => { destroyed => \1 }
  };

  # For Active Cluster: destroy volume on all arrays
  my $response = purestorage_api_call( $scfg, $action, 1, $storeid );

  my $message = ( $response->{ errors } ? 'already ' : '' ) . 'destroyed';
  $logger->( P_INFO, "Volume \"$volname\" is $message.", $scfg );

  if ( $eradicate ) {
    $action = {
      name   => 'eradicate volume',
      type   => 'volumes',
      method => 'DELETE',
      ignore => 'Eradication is disabled.',
      params => $params,
    };

    # For Active Cluster: eradicate volume on all arrays
    purestorage_api_call( $scfg, $action, 1, $storeid );

    $logger->( P_INFO, "Volume \"$volname\" is eradicated.", $scfg );
  }

  return 1;
}

sub purestorage_resize_volume {
  my ( $class, $scfg, $storeid, $volname, $size ) = @_;
  $logger->( P_DEBUG, "purestorage_resize_volume", $scfg );

  # Before the array is grown. An older node must refuse nvme-tcp here, the same way map does.
  check_protocol( $scfg ) if storage_protocol( $scfg ) eq 'nvme-tcp';

  my $action = {
    name   => 'resize volume',
    type   => 'volumes',
    method => 'PATCH',
    params => { names       => purestorage_name( $scfg, $volname ) },
    body   => { provisioned => $size }
  };

  my $response = purestorage_api_call( $scfg, $action, 0, $storeid );

  my $serial = $response->{ items }->[0]->{ serial } or $fatal->( "Failed to retrieve volume serial", $scfg );

  my ( $path, $wwid ) = volume_host_path( $scfg, $serial );

  # return early if the volume is not mapped (normally should not happen)
  return $size unless is_block_device( $path );

  if ( storage_protocol( $scfg ) eq 'nvme-tcp' ) {
    $fatal->( "Device $path is not the namespace of volume \"$volname\" (NGUID $wwid).", $scfg ) unless nvme_path_confirmed( $path, $wwid );
    nvme_ns_rescan( $scfg, $storeid );
    my $device = abs_path( $path ) // $path;
    $logger->( P_DEBUG, "Expected size = $size", $scfg );

    my $new_size;
    my $updated_size = sub {
      $new_size = get_device_size( $device );
      return $new_size >= $size;
    };
    wait_for( $updated_size, "volume \"$volname\" size update" );
    $logger->( P_DEBUG, "New size detected for volume \"$volname\": $new_size bytes.", $scfg );
    $logger->( P_INFO,  "Volume \"$volname\" is resized.",                             $scfg );
    return $new_size;
  }

  my ( $device_path, @slaves ) = block_device_slaves( $path );

  # Rescan every path: a path that keeps the old size makes the multipath map refuse the resize
  block_device_action( 'rescan', lun_paths( $wwid, @slaves ) );

  if ( multipath_check( $wwid ) ) {
    $logger->( P_DEBUG, "Device \"$wwid\" is a multipath device. Proceeding with resizing.", $scfg );
    multipath_resize_map( $wwid );
  }

  $logger->( P_DEBUG, "Expected size = $size", $scfg );

  my $new_size;
  my $updated_size = sub {
    $new_size = get_device_size( $device_path );
    return $new_size >= $size;
  };

  wait_for( $updated_size, "volume \"$volname\" size update" );

  $logger->( P_DEBUG, "New size detected for volume \"$volname\": $new_size bytes.", $scfg );

  $logger->( P_INFO, "Volume \"$volname\" is resized.", $scfg );

  return $new_size;
}

sub purestorage_rename_volume {
  my ( $class, $scfg, $storeid, $source_volname, $target_volname ) = @_;
  $logger->( P_DEBUG, "purestorage_rename_volume", $scfg );

  my $action = {
    name   => 'rename volume',
    type   => 'volumes',
    method => 'PATCH',
    params => { names => purestorage_name( $scfg, $source_volname ) },
    body   => { name  => purestorage_name( $scfg, $target_volname ) }
  };

  purestorage_api_call( $scfg, $action, 0, $storeid );

  $logger->( P_INFO, "Volume \"$source_volname\" is renamed to \"$target_volname\".", $scfg );

  return 1;
}

sub purestorage_snap_volume_create {
  my ( $class, $scfg, $storeid, $snap_name, $volname ) = @_;
  $logger->( P_DEBUG, "purestorage_snap_volume_create", $scfg );

  my $action = {
    name   => 'create volume snapshot',
    type   => 'volume-snapshots',
    method => 'POST',
    params => {
      source_names => purestorage_name( $scfg, $volname ),
      suffix       => purestorage_name( $scfg, undef, $snap_name )
    }
  };

  purestorage_api_call( $scfg, $action, 0, $storeid );

  $logger->( P_INFO, "Volume \"$volname\" snapshot \"$snap_name\" is created.", $scfg );
  return 1;
}

sub purestorage_volume_restore {
  my ( $class, $scfg, $storeid, $volname, $svolname, $snap, $overwrite, $exact_snap_name ) = @_;
  $logger->( P_DEBUG, "purestorage_volume_restore", $scfg );

  my $params = { names => purestorage_name( $scfg, $volname ) };
  $params->{ overwrite } = $overwrite ? 'true' : 'false' if defined $overwrite;

  my $source_name =
    length( $exact_snap_name // '' )
    ? $exact_snap_name
    : purestorage_name( $scfg, $svolname, $snap );

  my $action = {
    name   => 'restore volume',
    type   => 'volumes',
    method => 'POST',
    params => $params,
    body   => {
      source => {
        name => $source_name
      }
    }
  };

  purestorage_api_call( $scfg, $action, 0, $storeid );

  my $source =
    length( $exact_snap_name // '' )
    ? 'snapshot "' . $exact_snap_name . '"'
    : ( length( $snap ) ? 'snapshot "' . $snap . '"' : '' );
  if ( $volname ne $svolname ) {
    $source .= ' of ' if $source ne '';
    $source .= 'volume "' . $svolname . '"';
  }
  $source = ' from ' . $source if $source ne '';

  $logger->( P_INFO, "Volume \"$volname\" is restored$source.", $scfg );
}

sub purestorage_snap_volume_delete {
  my ( $class, $scfg, $storeid, $snap_name, $volname ) = @_;
  $logger->( P_DEBUG, "purestorage_snap_volume_delete", $scfg );

  my $params = { names => purestorage_name( $scfg, $volname, $snap_name ) };
  my $action = {
    name   => 'destroy volume snapshot',
    type   => 'volume-snapshots',
    method => 'PATCH',
    ignore =>
      [ 'Volume snapshot has been destroyed. It can be recovered by purevol recover and eradicated by purevol eradicate.', 'No such volume or snapshot.' ],
    params => $params,
    body   => { destroyed => \1 }
  };
  my $response = purestorage_api_call( $scfg, $action, 0, $storeid );

  my $message = ( $response->{ errors } ? 'already ' : '' ) . 'destroyed';
  $logger->( P_INFO, "Volume \"$volname\" snapshot \"$snap_name\" is $message.", $scfg );

  $action = {
    name   => 'eradicate volume snapshot',
    type   => 'volume-snapshots',
    method => 'DELETE',
    ignore => [ 'No such volume or snapshot.', 'Eradication is disabled.' ],
    params => $params
  };
  $response = purestorage_api_call( $scfg, $action, 0, $storeid );

  $message = ( $response->{ errors } ? 'already ' : '' ) . 'eradicated';
  $logger->( P_INFO, "Volume \"$volname\" snapshot \"$snap_name\" is $message.", $scfg );
  return 1;
}

# True when the array snapshot was created through Proxmox (vol.snap-<name> / veeam-*).
sub purestorage_array_snapshot_is_pve_ui_snapshot {
  my ( $scfg, $volname, $snap_row ) = @_;

  my $suffix = $snap_row->{ suffix } // '';
  return 1 if $suffix =~ /^(snap-|veeam-)/;

  my $base      = purestorage_name( $scfg, $volname );
  my $snap_name = $snap_row->{ name } // '';
  return 0 unless length( $base ) && index( $snap_name, "$base." ) == 0;
  my $rest = substr( $snap_name, length( $base ) + 1 );
  return ( $rest =~ /^(snap-|veeam-)/ ) ? 1 : 0;
}

# Parent protection-group snapshot name (PGROUP.SUFFIX), or undef for volume-only snaps.
sub purestorage_pgroup_parent_name {
  my ( $snap_row, $source_name ) = @_;

  for my $key ( qw(snapshot_group group) ) {
    my $ref = $snap_row->{ $key };
    if ( ref( $ref ) eq 'HASH' && length( $ref->{ name } // '' ) ) {
      return $ref->{ name };
    }
  }

  my $snap_name = $snap_row->{ name } // '';
  return undef unless length( $source_name // '' ) && length( $snap_name );

  # The name of a member snapshot is PGROUP.SUFFIX.VOLUME. For a volume of a pod the array does not repeat the pod in
  # front of the volume (POD::PGROUP.SUFFIX.VOLUME), so the volume is tried with and without it.
  foreach my $volume ( $source_name, $source_name =~ /::(.+)$/ ? $1 : () ) {
    my $tail = '.' . $volume;
    next unless length( $snap_name ) > length( $tail );
    next unless substr( $snap_name, -length( $tail ) ) eq $tail;

    # Volume-only snaps are VOL.SUFFIX — parent would equal nothing useful / empty after strip
    # of a single-segment suffix. Require at least one '.' in the parent (PGROUP.SUFFIX).
    my $parent = substr( $snap_name, 0, length( $snap_name ) - length( $tail ) );
    return $parent if index( $parent, '.' ) >= 0;
  }
  return undef;
}

# PVE snapshot names disallow '.' and ':' (the pod of a group is named POD::PGROUP): sanitize parent PGROUP.SUFFIX → PGROUP-SUFFIX.
sub purestorage_pve_snapname_from_parent {
  my ( $parent ) = @_;
  return undef unless length( $parent // '' );
  my $name = $parent;
  $name =~ s/[.:]/-/g;
  return $name;
}

sub purestorage_pg_description_parent {
  my ( $description ) = @_;
  return undef unless defined $description && $description =~ /^PG:\s*([^\s;]+)/;
  return $1;
}

# Parse "PG: parent; vol: member; ..." into { full_vol => member_snap, ... }. A name of a pod carries "::" (no space after
# the colon), the separator of a pair is ": ".
sub purestorage_pg_description_members {
  my ( $description ) = @_;
  my %members;
  return \%members unless defined $description && $description =~ /^PG:/;
  my ( undef, @pairs ) = split( /;\s*/, $description );
  foreach my $pair ( @pairs ) {
    next unless $pair =~ /^(.+?):\s+(.+)$/;
    my ( $vol, $snap ) = ( $1, $2 );
    $vol  =~ s/^\s+|\s+$//g;
    $snap =~ s/^\s+|\s+$//g;
    $members{ $vol } = $snap if length( $vol ) && length( $snap );
  }
  return \%members;
}

# Build a PVE snapshot config entry without clobbering description/parent. A drive of $storeid that is not among the
# volumes of the snapshot ($snap_volnames, unknown: every drive stays) was added after it and stays out: a rollback has no
# member to restore it from.
sub purestorage_snapshot_entry_from_conf {
  my ( $conf, $snaptime, $description, $storeid, $snap_volnames ) = @_;
  my $entry = {
    snaptime    => $snaptime,
    description => $description,
  };
  my %skip = map { $_ => 1 } qw(snapshots snapstate lock pending description parent digest meta);
  for my $k ( keys %$conf ) {
    next if $skip{ $k };
    next if ref( $conf->{ $k } );
    next if defined( $storeid ) && $snap_volnames && $conf->{ $k } =~ /^\Q$storeid\E:([^,]+)/ && !$snap_volnames->{ $1 };
    $entry->{ $k } = $conf->{ $k };
  }
  return $entry;
}

sub purestorage_vm_snap_description {
  my ( $vmid, $snap ) = @_;
  return undef unless defined $vmid && length( $snap // '' );
  eval { require PVE::QemuConfig };
  return undef if $@;
  my $conf = eval { PVE::QemuConfig->load_config( $vmid ) };
  return undef if $@ || !$conf;
  my $entry = $conf->{ snapshots }->{ $snap };
  return undef unless ref( $entry ) eq 'HASH';
  my $desc = $entry->{ description };
  return defined $desc ? "$desc" : undef;
}

sub purestorage_snap_is_pg_imported {
  my ( $class, $volname, $snap ) = @_;
  my ( undef,  undef,    $vmid ) = eval { $class->parse_volname( $volname ) };
  return 0 unless defined $vmid;
  my $desc = purestorage_vm_snap_description( $vmid, $snap );
  return defined( purestorage_pg_description_parent( $desc ) ) ? 1 : 0;
}

# Resolve imported PVE snap name to the exact Pure member volume-snapshot name.
sub purestorage_resolve_imported_snap {
  my ( $class, $scfg, $storeid, $volname, $pve_snap ) = @_;

  my ( undef, undef, $vmid ) = $class->parse_volname( $volname );
  my $desc   = purestorage_vm_snap_description( $vmid, $pve_snap );
  my $parent = purestorage_pg_description_parent( $desc );

  my $full_vol = purestorage_name( $scfg, $volname );

  if ( length( $desc // '' ) && length( $parent // '' ) ) {
    if ( $desc =~ /(?:^|;\s*)\Q$full_vol\E:\s*([^;]+)/ ) {
      my $member = $1;
      $member =~ s/^\s+|\s+$//g;
      return $member if length( $member );
    }
  }

  return undef unless length( $parent // '' );

  my $expected = $parent . '.' . $full_vol;
  my $resp     = eval {
    purestorage_api_list(
      $scfg,
      {
        name   => 'list volume snapshots',
        type   => 'volume-snapshots',
        method => 'GET',
        params => {
          source_names => $full_vol,
          destroyed    => 'false'
        }
      },
      $storeid
    );
  };
  return undef unless $resp && ref( $resp->{ items } ) eq 'ARRAY';
  for my $row ( @{ $resp->{ items } } ) {
    my $name = $row->{ name } // '';
    return $name if $name eq $expected;
    my $row_parent = purestorage_pgroup_parent_name( $row, $full_vol );
    return $name if length( $row_parent // '' ) && $row_parent eq $parent;
  }
  return undef;
}

# The exact array name of an imported protection-group snapshot, undef for a snapshot taken through Proxmox (its name
# follows from the Proxmox one). An imported snapshot that is not on the array is an error.
sub purestorage_exact_snap_name {
  my ( $class, $scfg, $storeid, $volname, $snap ) = @_;

  return undef unless length( $snap // '' ) && $class->purestorage_snap_is_pg_imported( $volname, $snap );

  my $exact = $class->purestorage_resolve_imported_snap( $scfg, $storeid, $volname, $snap );
  $fatal->( "Pure protection-group snapshot \"$snap\" not found for volume \"$volname\"", $scfg ) unless length( $exact // '' );
  return $exact;
}

# status() forks the protection-group sync and does not wait for it; pvestatd lives for days, so every finished run would
# stay a zombie. The runs started by this process are remembered and reaped (without waiting) on the next call. Only
# these: the other children of the daemon are waited for by its own code.
my @sync_children;

sub purestorage_track_sync_child {
  my ( $pid ) = @_;

  push @sync_children, $pid;
}

sub purestorage_reap_sync_children {
  @sync_children = grep { waitpid( $_, WNOHANG ) == 0 } @sync_children;
}

# Schedule pgroup sync outside status(): non-blocking lock + fork so pvestatd is not stalled.
sub purestorage_maybe_schedule_pgroup_sync {
  my ( $scfg, $storeid ) = @_;
  purestorage_reap_sync_children();
  return unless $scfg->{ pgroup_sync };

  my $interval = $scfg->{ pgroup_sync_interval } // 60;
  $interval = 30 if $interval < 30;

  my $ts_file   = "$STATUS_MARKER_DIR/sync-${storeid}.ts";
  my $lock_file = "$STATUS_MARKER_DIR/sync-${storeid}.lock";
  eval { File::Path::make_path( $STATUS_MARKER_DIR, { mode => 0700 } ) };

  open( my $lf, '>>', $lock_file ) or return;
  flock( $lf, LOCK_EX | LOCK_NB )  or do { close $lf; return; };

  my $last = 0;
  if ( open my $fh, '<', $ts_file ) {
    $last = <$fh> // 0;
    chomp $last;
    close $fh;
  }
  if ( time() - $last < $interval ) {
    close $lf;
    return;
  }

  # Claim this interval under the lock before forking.
  my $tmp = "$ts_file.tmp.$$";
  if ( open my $out, '>', $tmp ) {
    print $out time();
    close $out;
    rename $tmp, $ts_file;
  }

  my $pid = fork();
  if ( !defined $pid ) {
    $logger->( P_WARN, "Pure snapshot sync: fork failed: $!", $scfg );
    close $lf;
    return;
  }
  if ( $pid == 0 ) {

    # Keep $lf open so the lock is held for the duration of the sync; parent
    # closes its copy below. Another status() tick will then fail LOCK_NB.
    eval {
      purestorage_run_with_timeout( 120, sub { purestorage_sync_array_snapshots( $scfg, $storeid ) } );
    };
    $logger->( P_WARN, "Pure snapshot sync: $@", $scfg ) if $@;
    close $lf;
    _exit( 0 );
  }

  purestorage_track_sync_child( $pid );
  close $lf;    # child's inherited FD still holds the exclusive lock
  return;
}

# "YYYYMMDD-HHMMSS" (UTC) of a snapshot time: the part of a Proxmox snapshot name that tells two snapshots with the same
# name apart. UTC, so that every node of a cluster makes the same name.
sub purestorage_snapshot_time_suffix {
  my ( $snaptime ) = @_;

  return strftime( '%Y%m%d-%H%M%S', gmtime( $snaptime ) );
}

# Longest snapshot name Proxmox accepts in an API call (clone, rollback, delete): the pve-snapshot-name type.
our $PVE_SNAPNAME_MAX = 40;

# $base cut so that $base . $tail is not longer than $PVE_SNAPNAME_MAX.
sub purestorage_fit_snapname {
  my ( $base, $tail ) = @_;

  $tail //= '';
  my $name = substr( $base, 0, $PVE_SNAPNAME_MAX - length( $tail ) );
  $name =~ s/-+$// if length( $tail );    # the tail brings its own dash
  return $name . $tail;
}

# Groups that give the same Proxmox name (a-b.c and a.b-c both give a-b-c) would overwrite one entry each cycle. A name that
# an imported entry holds ($held: name => parent of the group in its description) stays with that group, so that a group
# that sorts earlier and shows up later does not take it over. The other groups are taken in the order of their parents,
# the first keeps the name and every later one gets the date and time of its snapshot in the name (and a number when even
# that is taken). A name is never longer than Proxmox accepts: the part before the date is cut, the date stays.
sub purestorage_unique_group_names {
  my ( $groups, $held ) = @_;

  my %taken;
  my @unclaimed;
  foreach my $group ( @$groups ) {
    my $name = purestorage_fit_snapname( $group->{ pve_name } );
    if ( ( $held->{ $name } // '' ) eq $group->{ parent } ) {
      $group->{ pve_name } = $name;
      $taken{ $name } = 1;
    } else {
      push @unclaimed, $group;
    }
  }

  foreach my $group ( sort { $a->{ parent } cmp $b->{ parent } } @unclaimed ) {
    my $name = purestorage_fit_snapname( $group->{ pve_name } );
    if ( $taken{ $name } ) {
      my $dated = '-' . purestorage_snapshot_time_suffix( $group->{ snaptime } );
      my $n     = 1;
      my $try;
      do { $try = purestorage_fit_snapname( $name, $n > 1 ? "$dated-$n" : $dated ); ++$n } while ( $taken{ $try } );
      $name = $try;
    }
    $group->{ pve_name } = $name;
    $taken{ $name } = 1;
  }
  return $groups;
}

# Imports one protection-group snapshot into the snapshots of a VM config, returns 1 when the config changed. A snapshot
# is ours only when its description names a protection group: a snapshot of the user with the same name, with an empty
# description too, stays as it is and the group is imported under a name with the snapshot time.
sub purestorage_import_group {
  my ( $conf, $group, $keep, $storeid ) = @_;

  my $psnaps     = $conf->{ snapshots } //= {};
  my $pve_name   = $group->{ pve_name };
  my $want_desc  = $group->{ description } // '';
  my $final_name = $pve_name;

  if ( exists $psnaps->{ $pve_name } ) {
    my $cur = $psnaps->{ $pve_name }{ description };
    $cur = defined $cur ? "$cur" : '';
    if ( defined( purestorage_pg_description_parent( $cur ) ) ) {
      my $changed = 0;
      if ( length $want_desc && $cur ne $want_desc ) {
        $psnaps->{ $pve_name }{ description } = $want_desc;
        $changed = 1;
      }
      my $old_st = $psnaps->{ $pve_name }{ snaptime };
      $old_st = defined $old_st ? int( 0 + $old_st ) : 0;
      if ( $old_st <= 0 && $group->{ snaptime } > 0 ) {
        $psnaps->{ $pve_name }{ snaptime } = $group->{ snaptime };
        $changed = 1;
      }
      return $changed;
    }

    # Name taken by a snapshot that is not imported: unique fallback. Registered as kept before the early return,
    # so later cycles do not prune and recreate it.
    $final_name = purestorage_fit_snapname( $pve_name, '-' . purestorage_snapshot_time_suffix( $group->{ snaptime } ) );
    $keep->{ $final_name } = 1;
    return 0 if exists $psnaps->{ $final_name };
  }

  $psnaps->{ $final_name } = purestorage_snapshot_entry_from_conf( $conf, $group->{ snaptime }, $want_desc, $storeid, $group->{ volnames } );
  return 1;
}

# Removes a snapshot from a VM config the way Proxmox does it: whatever had it as its parent gets the parent of the removed
# snapshot (or none), so that no parent points at a snapshot that is gone.
sub purestorage_remove_snapshot_entry {
  my ( $conf, $name ) = @_;

  my $snapshots = $conf->{ snapshots };
  my $parent    = $snapshots->{ $name }{ parent };
  delete $snapshots->{ $name };
  foreach my $entry ( $conf, values %$snapshots ) {
    next unless ( $entry->{ parent } // '' ) eq $name;
    if ( $parent ) {
      $entry->{ parent } = $parent;
    } else {
      delete $entry->{ parent };
    }
  }
}

# Import protection-group snapshots into QEMU VM configs (Nimble-style sync).
# The protection-group snapshots of one VM as groups for purestorage_import_group. $parents is parent => { volume => member
# snapshot name }; a group with no member is left out.
sub purestorage_vmid_groups {
  my ( $parents, $pg_created, $pref_len, $fetch_incomplete ) = @_;

  my @groups;
  for my $parent ( sort keys %$parents ) {
    my $members = $parents->{ $parent };

    # Historical completeness: accept any non-empty member set from the snapshot itself. Do not require every *current*
    # VM volume (e.g. a cloudinit disk added later) to be present in past pgroup snaps.
    next unless $members && keys %$members;

    my $pve_name = purestorage_pve_snapname_from_parent( $parent );
    next unless length( $pve_name // '' ) && $pve_name =~ /^[a-zA-Z][a-zA-Z0-9_-]*$/;

    my $created_ms = $pg_created->{ $parent };
    my $snaptime   = ( defined $created_ms && $created_ms > 0 ) ? int( $created_ms / 1000 ) : time();

    my @parts = ( "PG: $parent" );
    push @parts, map { "$_: $members->{$_}" } sort keys %$members;
    push @groups, {
      pve_name    => $pve_name,
      parent      => $parent,
      snaptime    => $snaptime,
      description => join( '; ', @parts ),

      # unknown when the fetch was incomplete: a missing member may only be a missing row
      volnames => $fetch_incomplete ? undef : { map { ( $pref_len ? substr( $_, $pref_len ) : $_ ) => 1 } keys %$members },
    };
  }
  return \@groups;
}

# True when an imported snapshot entry belongs to VM $vmid on this storage: its description names a volume of the VM, one
# that exists now or one that was removed since the import.
sub purestorage_group_entry_is_ours {
  my ( $description, $vmid, $vol_map, $pref ) = @_;

  my $pref_len = length( $pref );
  for my $fvn ( keys %{ purestorage_pg_description_members( $description ) } ) {
    return 1 if exists $vol_map->{ $fvn } && $vol_map->{ $fvn }{ vmid } eq $vmid;
    my $volname = ( $pref_len && index( $fvn, $pref ) == 0 ) ? substr( $fvn, $pref_len ) : $fvn;
    return 1 if $volname =~ /^vm-\Q$vmid\E-(disk-|cloudinit)/;
  }
  return 0;
}

# Removes the imported entries of VM $vmid whose group snapshot is gone from the array ($keep holds the names that are still
# there). Returns 1 when the config changed.
sub purestorage_prune_vanished_groups {
  my ( $conf, $vmid, $keep, $vol_map, $pref ) = @_;

  my $changed = 0;
  my $psnaps  = $conf->{ snapshots };
  for my $sname ( keys %$psnaps ) {
    next if $keep->{ $sname };
    my $desc = $psnaps->{ $sname }{ description };
    $desc = defined $desc ? "$desc" : '';
    next unless defined( purestorage_pg_description_parent( $desc ) );
    next unless purestorage_group_entry_is_ours( $desc, $vmid, $vol_map, $pref );
    purestorage_remove_snapshot_entry( $conf, $sname );
    $changed = 1;
  }
  return $changed;
}

sub purestorage_sync_array_snapshots {
  my ( $scfg, $storeid ) = @_;

  eval { require PVE::QemuConfig };
  return if $@;

  my $pref     = purestorage_name_prefix( $scfg );
  my $pref_len = length( $pref );

  my $vol_resp = eval {
    purestorage_api_list(
      $scfg,
      {
        name   => 'list volumes for snapshot sync',
        type   => 'volumes',
        method => 'GET',
        params => {
          filter => {
            name      => [ map { purestorage_name( $scfg, $_ ) } split( ',', 'vm-*-disk-*,vm-*-cloudinit' ) ],
            destroyed => 'false'
          }
        }
      },
      $storeid
    );
  };
  if ( !$vol_resp || ref( $vol_resp->{ items } ) ne 'ARRAY' ) {
    $logger->( P_WARN, "purestorage_sync [$storeid]: volume list failed; skipping sync", $scfg );
    return;
  }
  my $fetch_incomplete = $vol_resp->{ truncated } ? 1 : 0;

  my %vol_map;    # full_pure_name => { volname, vmid }
  for my $v ( @{ $vol_resp->{ items } } ) {
    my $name = $v->{ name } // '';
    next if $pref_len && index( $name, $pref ) != 0;
    my $volname = $pref_len ? substr( $name, $pref_len ) : $name;
    next unless $volname =~ /^vm-(\d+)-(disk-|cloudinit)/;
    $vol_map{ $name } = { volname => $volname, vmid => $1 };
  }
  $logger->( P_DEBUG, "purestorage_sync [$storeid]: " . scalar( keys %vol_map ) . " PVE volumes found", $scfg );
  return unless %vol_map;

  # Skip volumes owned by LXC containers (this plugin also serves "rootdir"
  # content) - only QEMU VM configs are synced here.
  my %vmid_is_qemu;
  for my $name ( keys %vol_map ) {
    my $vmid = $vol_map{ $name }{ vmid };
    next if exists $vmid_is_qemu{ $vmid };
    $vmid_is_qemu{ $vmid } = -f PVE::QemuConfig->config_file( $vmid ) ? 1 : 0;
  }
  for my $name ( keys %vol_map ) {
    delete $vol_map{ $name } unless $vmid_is_qemu{ $vol_map{ $name }{ vmid } };
  }
  return unless %vol_map;

  my @snaps;
  my @vol_names  = keys %vol_map;
  my $chunk_size = 50;              # keep source_names query string length bounded
  for ( my $i = 0 ; $i < @vol_names ; $i += $chunk_size ) {
    my $end = $i + $chunk_size - 1;
    $end = $#vol_names if $end > $#vol_names;
    my @chunk = @vol_names[ $i .. $end ];
    my $r     = eval {
      purestorage_api_list(
        $scfg,
        {
          name   => 'list volume snapshots',
          type   => 'volume-snapshots',
          method => 'GET',
          params => {
            source_names => \@chunk,
            destroyed    => 'false'
          }
        },
        $storeid
      );
    };
    if ( !$r || ref( $r->{ items } ) ne 'ARRAY' ) {
      $fetch_incomplete = 1;
      next;
    }
    $fetch_incomplete = 1 if $r->{ truncated };
    push @snaps, @{ $r->{ items } };
  }

  my %pg_created;
  my $pg_resp = eval {
    purestorage_api_list(
      $scfg,
      {
        name   => 'list protection group snapshots',
        type   => 'protection-group-snapshots',
        method => 'GET',
        params => { destroyed => 'false' }
      },
      $storeid
    );
  };
  if ( !$pg_resp || ref( $pg_resp->{ items } ) ne 'ARRAY' ) {
    $fetch_incomplete = 1;
  } else {
    $fetch_incomplete = 1 if $pg_resp->{ truncated };
    for my $pg ( @{ $pg_resp->{ items } } ) {
      my $pname = $pg->{ name } // '';
      next unless length( $pname );
      $pg_created{ $pname } = $pg->{ created };
    }
  }

  # vmid => parent => { full_vol => member_snap_name, ... }
  my %by_vmid;
  for my $s ( @snaps ) {
    my $source = ref( $s->{ source } ) eq 'HASH' ? ( $s->{ source }{ name } // '' ) : '';
    next unless length( $source ) && exists $vol_map{ $source };
    my $volname = $vol_map{ $source }{ volname };
    next if purestorage_array_snapshot_is_pve_ui_snapshot( $scfg, $volname, $s );
    my $parent = purestorage_pgroup_parent_name( $s, $source );
    next unless length( $parent // '' );
    next unless exists $pg_created{ $parent };
    my $vmid = $vol_map{ $source }{ vmid };
    $by_vmid{ $vmid }{ $parent }{ $source } = $s->{ name } // ( $parent . '.' . $source );
  }

  # Always touch every discovered QEMU vmid so prune still runs when the array
  # no longer has any complete/live pgroup snapshots for them.
  my %vmids_to_touch = map { $vol_map{ $_ }{ vmid } => 1 } keys %vol_map;

  for my $vmid ( sort { $a <=> $b } keys %vmids_to_touch ) {
    my $groups = purestorage_vmid_groups( $by_vmid{ $vmid } // {}, \%pg_created, $pref_len, $fetch_incomplete );

    eval {
      PVE::QemuConfig->lock_config(
        $vmid,
        sub {
          my $conf = PVE::QemuConfig->load_config( $vmid );
          $conf->{ snapshots } //= {};
          my $changed = 0;

          # the names are taken after the config is read: an entry that holds a name decides who keeps it
          my %held;
          foreach my $name ( keys %{ $conf->{ snapshots } } ) {
            my $parent = purestorage_pg_description_parent( $conf->{ snapshots }{ $name }{ description } );
            $held{ $name } = $parent if defined $parent;
          }
          purestorage_unique_group_names( $groups, \%held );
          my %keep = map { $_->{ pve_name } => 1 } @$groups;

          foreach my $group ( @$groups ) {
            $changed = 1 if purestorage_import_group( $conf, $group, \%keep, $storeid );
          }

          $changed = 1 if !$fetch_incomplete && purestorage_prune_vanished_groups( $conf, $vmid, \%keep, \%vol_map, $pref );

          if ( $changed ) {
            PVE::QemuConfig->write_config( $vmid, $conf );
            $logger->( P_DEBUG, "purestorage_sync [$storeid]: vmid $vmid config updated", $scfg );
          }
        }
      );
    };
    $logger->( P_WARN, "purestorage_sync [$storeid]: vmid $vmid: $@", $scfg ) if $@;
  }
}

### BLOCK: Storage implementation

sub parse_volname {
  my ( $class, $volname ) = @_;
  $logger->( P_TRACE, "parse_volname", undef );

  if ( $volname =~ m/^(vm|base)-(\d+)-(\S+)$/ ) {
    my $vtype = ( $1 eq "vm" ) ? "images" : "base";    # Determine volume type
    my $vmid  = $2;                                    # Extract VMID
    my $name  = $3;                                    # Remaining part of the volume name

    # ($vtype, $name, $vmid, $basename, $basevmid, $isBase, $format)
    return ( $vtype, $name, $vmid, undef, undef, undef, 'raw' );
  }

  $fatal->( "Invalid volume name ($volname)", undef );
  return 0;
}

# The storage id is not part of the filesystem_path API, so path() passes it: the volume lookup needs it for the API token.
sub path {
  my ( $class, $scfg, $volname, $storeid, $snapname ) = @_;
  return $class->filesystem_path( $scfg, $volname, $snapname, $storeid );
}

sub filesystem_path {
  my ( $class, $scfg, $volname, $snapname, $storeid ) = @_;
  $logger->( P_DEBUG, "filesystem_path", $scfg );

  $fatal->( "filesystem_path: snapshot is not implemented ($snapname)", $scfg ) if defined( $snapname );

  # do we even need this?
  my ( $vtype, undef, $vmid ) = $class->parse_volname( $volname );

  my ( $path, $wwid ) = $class->purestorage_get_wwn( $scfg, $volname, $storeid );

  if ( !defined( $path ) || !defined( $vmid ) || !defined( $vtype ) ) {
    return wantarray ? ( "", "", "", "" ) : "";
  }

  return wantarray ? ( $path, $vmid, $vtype, $wwid ) : $path;
}

sub create_base {
  my ( $class, $storeid, $scfg, $volname ) = @_;
  $logger->( P_DEBUG, "create_base", $scfg );
  $fatal->( "Creating base image is currently unimplemented", $scfg );
}

sub clone_image {
  my ( $class, $scfg, $storeid, $volname, $vmid, $snap ) = @_;
  $logger->( P_DEBUG, "clone_image", $scfg );

  my $name = $class->find_free_diskname( $storeid, $scfg, $vmid );

  $class->purestorage_volume_restore( $scfg, $storeid, $name, $volname, $snap, undef, $class->purestorage_exact_snap_name( $scfg, $storeid, $volname, $snap ) );

  return $name;
}

sub find_free_diskname {
  my ( $class, $storeid, $scfg, $vmid, $fmt, $add_fmt_suffix ) = @_;
  $logger->( P_DEBUG, "find_free_diskname", $scfg );

  my $volumes   = $class->purestorage_list_volumes( $scfg, $vmid, $storeid );
  my @disk_list = map { $_->{ name } } @$volumes;

  return PVE::Storage::Plugin::get_next_vm_diskname( \@disk_list, $storeid, $vmid, undef, $scfg );
}

sub alloc_image {
  my ( $class, $storeid, $scfg, $vmid, $fmt, $name, $size ) = @_;
  $logger->( P_DEBUG, "alloc_image", $scfg );

  # Check for supported format (only 'raw' is allowed)
  $fatal->( "Unsupported format ($fmt)", $scfg ) if $fmt ne 'raw';

  # Validate the name format, should start with 'vm-$vmid-disk'
  if ( defined( $name ) ) {
    $fatal->( "Illegal name \"$name\" - should be \"vm-$vmid-(disk-*|cloudinit|state-*)\"", $scfg ) if $name !~ m/^vm-$vmid-(disk-|cloudinit|state-)/;

    # the content API of PVE appends the format as a suffix, the array accepts letters, digits, '_' and '-' only
    $name =~ s/\.\Q$fmt\E$//;
  } else {
    $name = $class->find_free_diskname( $storeid, $scfg, $vmid );
  }

  # Check size (must be between 1MB and 4PB)
  if ( $size < 1024 ) {
    $logger->( P_INFO, "Size is too small ($size kb), adjusting to 1024 kb", $scfg );
    $size = 1024;
  }

  # Convert size from KB to bytes
  my $sizeB = $size * 1024;    # KB => B

  if ( !$class->purestorage_create_volume( $scfg, $name, $sizeB, $storeid ) ) {
    $fatal->( "Failed to create volume \"$name\"", $scfg );
  }

  return $name;
}

sub free_image {
  my ( $class, $storeid, $scfg, $volname, $isBase ) = @_;
  $logger->( P_DEBUG, "free_image", $scfg );

  $class->deactivate_volume( $storeid, $scfg, $volname );

  $class->purestorage_remove_volume( $scfg, $volname, $storeid );

  return undef;
}

sub list_images {
  my ( $class, $storeid, $scfg, $vmid, $vollist, $cache ) = @_;
  set_debug_from_config( $scfg );
  $logger->( P_DEBUG, "list_images ($storeid, vmid=" . ( $vmid // 'all' ) . ")", $scfg );

  return $class->purestorage_list_volumes( $scfg, $vmid, $storeid, 0 );
}

# PVE asks every storage for its status one after another, without a timeout, so an array that does not answer holds
# each round for the HTTP timeout. A failure leaves a marker in a directory of this node (the way to the array is a
# property of the node, and /run goes with a reboot); until the backoff is over the storage is inactive without a call.
sub status_marker_path {
  my ( $storeid ) = @_;

  return "$STATUS_MARKER_DIR/$storeid.failed";
}

sub status_recently_failed {
  my ( $storeid ) = @_;

  my $changed = ( stat( status_marker_path( $storeid ) ) )[9];
  return defined( $changed ) && time() - $changed < $STATUS_BACKOFF;
}

sub status_mark_failed {
  my ( $storeid ) = @_;

  eval {
    File::Path::make_path( $STATUS_MARKER_DIR, { mode => 0700 } );
    my $path = status_marker_path( $storeid );
    open( my $fh, '>', $path ) or die "Cannot write $path: $!\n";
    close( $fh );
  };
  $logger->( P_WARN, "Cannot mark storage \"$storeid\" as failed: $@", undef ) if $@;
}

sub status {
  my ( $class, $storeid, $scfg, $cache ) = @_;
  $logger->( P_DEBUG, "status", $scfg );

  return ( 0, 0, 0, 0 ) if status_recently_failed( $storeid );

  my @status = eval { $class->purestorage_array_status( $storeid, $scfg ) };
  if ( $@ ) {
    my $error = $@;
    status_mark_failed( $storeid );
    die $error;
  }
  unlink( status_marker_path( $storeid ) );
  return @status;
}

sub purestorage_array_status {
  my ( $class, $storeid, $scfg ) = @_;

  my $total;
  my $used;

  # Pod-backed stores: GET pods (not pods/space) — pods/space omits quota_limit and any
  # capacity ceiling, which produced invalid total/free for REST consumers on current FA APIs.
  if ( defined $scfg->{ podname } && $scfg->{ podname } ne '' ) {
    my $podname = $scfg->{ podname };
    $logger->( P_VERB, "Getting pod capacity for pod: $podname", $scfg );

    my $action = {
      name   => 'get pod',
      type   => 'pods',
      method => 'GET',
      params => { names => $podname }
    };
    my $response = purestorage_api_call( $scfg, $action, 0, $storeid );

    my $pod = $response->{ items }->[0];
    $fatal->( "Pod \"$podname\" not found", $scfg ) unless $pod;

    my $space = $pod->{ space } // {};
    my $quota = $pod->{ quota_limit };

    if ( defined( $quota ) && $quota > 0 ) {
      $total = $quota;

      # Pod quotas are logical (provisioned) limits on Purity 6.4+.
      # Prefer total_used over deprecated total_physical on pod space (FA REST 2.x).
      $used = $space->{ used_provisioned } // $space->{ total_used } // $space->{ total_physical } // 0;
    } else {
      my $arr_response = purestorage_api_call( $scfg, { name => 'get array space', type => 'arrays/space', method => 'GET' }, 0, $storeid );
      my $array        = $arr_response->{ items }->[0];
      $fatal->( 'PureStorage API :: No array space data', $scfg ) unless $array;
      unless ( defined $array->{ capacity } ) {
        $logger->( P_WARN, 'arrays/space response missing capacity; reporting total as 0', $scfg );
      }

      $total = $array->{ capacity } // 0;

      # Same scope as non-pod status: capacity and usage both from arrays/space (array-wide).
      my $arr_space = $array->{ space } // {};
      $used = $arr_space->{ total_used } // $arr_space->{ total_physical } // 0;
    }

    my $quota_str = defined( $quota ) ? ( $quota > 0 ? $quota : 'unlimited' ) : 'not set';
    $logger->( P_VERB, "Pod quota_limit: $quota_str", $scfg );
  } else {

    # Get array-wide capacity
    my $response = purestorage_api_call( $scfg, { name => 'get array space', type => 'arrays/space', method => 'GET' }, 0, $storeid );

    my $array = $response->{ items }->[0];
    unless ( defined $array->{ capacity } ) {
      $logger->( P_WARN, 'arrays/space response missing capacity; reporting total as 0', $scfg );
    }

    $total = $array->{ capacity } // 0;

    # Prefer total_used (FA REST 2.x); total_physical deprecated for same metric on newer arrays.
    my $arr_space = $array->{ space } // {};
    $used = $arr_space->{ total_used } // $arr_space->{ total_physical } // 0;
  }

  $total //= 0;
  $used  //= 0;
  $used = $total if $used > $total;

  # Calculate free space (clamp so REST/UI integrations never see negative free)
  my $free = $total - $used;
  $free = 0 if $free < 0;

  # Mark storage as active
  my $active = 1;

  # Optional background import of protection-group snapshots (see pgroup_sync).
  # Forked off status() so pvestatd / GUI storage polls are not blocked.
  purestorage_maybe_schedule_pgroup_sync( $scfg, $storeid );

  # Return total, free, used space and the active status
  return ( $total, $free, $used, $active );
}

sub activate_storage {
  my ( $class, $storeid, $scfg, $cache ) = @_;
  set_debug_from_config( $scfg );
  $logger->( P_DEBUG, "activate_storage ($storeid)", $scfg );

  return 1;
}

sub deactivate_storage {
  my ( $class, $storeid, $scfg, $cache ) = @_;
  $logger->( P_DEBUG, "deactivate_storage", $scfg );

  return 1;
}

sub volume_size_info {
  my ( $class, $scfg, $storeid, $volname, $timeout ) = @_;
  $logger->( P_DEBUG, "volume_size_info", $scfg );

  my $volume = $class->purestorage_get_existing_volume_info( $scfg, $volname, $storeid );

  $fatal->( "PureStorage API :: No volume data found for \"$volname\"", $scfg ) unless $volume;

  $logger->( P_DEBUG, "Provisioned: " . $volume->{ size } . ", Used: " . $volume->{ used }, $scfg );

  return wantarray ? ( $volume->{ size }, 'raw', $volume->{ used }, undef ) : $volume->{ size };
}

# nvme list-subsys -o json is either a list of hosts or one object, both with Subsystems[].Paths[].
sub nvme_subsystem_paths {
  my ( $data ) = @_;

  my @subs;
  if ( ref( $data ) eq 'ARRAY' ) {
    foreach my $host ( @$data ) {
      next unless ref( $host ) eq 'HASH' && ref( $host->{ Subsystems } ) eq 'ARRAY';
      push @subs, @{ $host->{ Subsystems } };
    }
  } elsif ( ref( $data ) eq 'HASH' && ref( $data->{ Subsystems } ) eq 'ARRAY' ) {
    @subs = @{ $data->{ Subsystems } };
  }

  my @paths;
  foreach my $sub ( @subs ) {
    next unless ref( $sub ) eq 'HASH';
    my $paths = $sub->{ Paths };
    next unless ref( $paths ) eq 'ARRAY';
    foreach my $path ( @$paths ) {
      next unless ref( $path ) eq 'HASH';
      push @paths,
        {
          nqn       => $sub->{ NQN }   // '',
          name      => $path->{ Name } // '',
          state     => lc( $path->{ State }     // '' ),
          transport => lc( $path->{ Transport } // '' ),
        };
    }
  }
  return @paths;
}

# Live TCP controllers of the array subsystems. $nqns (when set) is the exact list from the REST API;
# otherwise every FlashArray subsystem on the node counts. FC and RoCE controllers are ignored.
# Returns (\@live_names, \@nqns_without_a_live_controller).
sub nvme_live_controllers {
  my ( $data, $nqns ) = @_;

  my %want     = map { lc( $_ ) => 1 } @{ $nqns // [] };
  my $use_list = keys %want;
  my ( @live, %live_nqn, %seen );
  foreach my $path ( nvme_subsystem_paths( $data ) ) {
    my $nqn   = lc( $path->{ nqn } // '' );
    my $match = $use_list ? $want{ $nqn } : index( $nqn, $nvme_nqn_prefix ) == 0;
    next unless $match;
    next unless ( $path->{ state } // '' ) eq 'live';
    my $transport = $path->{ transport } // '';
    next if $transport ne '' && $transport ne 'tcp';
    my $name = $path->{ name } // '';
    next unless $name =~ /^(nvme\d+)$/;
    $name = $1;
    next if $seen{ $name }++;
    $live_nqn{ $nqn } = 1;
    push @live, $name;
  }
  my @missing = $use_list ? grep { !$live_nqn{ lc( $_ ) } } @$nqns : ();
  return ( \@live, \@missing );
}

sub nvme_no_controller_message {
  my ( @nqns ) = @_;

  my $target = @nqns ? 'subsystem ' . join( ', ', @nqns ) : "a FlashArray subsystem ($nvme_nqn_prefix*)";
  return "No live NVMe/TCP controller for $target. Add an nvmeof storage with content none for the array; the plugin does not open the connection.";
}

# The subsystem NQN of every array, from GET arrays. An array that does not return one drops the whole list,
# and the caller matches the FlashArray NQN prefix instead of skipping that array.
sub purestorage_subsystem_nqns {
  my ( $scfg, $storeid ) = @_;

  my @urls = grep { /\S/ } split( /,/, $scfg->{ address } // '' );
  my @nqns;
  foreach my $i ( 0 .. $#urls ) {
    my $response = eval { purestorage_api_call( $scfg, { name => 'get array', type => 'arrays', method => 'GET' }, 0, $storeid, $i ) };
    if ( $@ ) {

      # One array of an Active Cluster can be unreachable. The prefix match still finds the controllers that are up.
      my $err = $@;
      $err =~ s/\s+\z//;
      $logger->( P_WARN, "Cannot read the subsystem NQN, matching FlashArray subsystems on the node: $err", $scfg );
      return ();
    }
    my $nqn = '';
    $nqn = $response->{ items }[0]{ nqn } // '' if ref( $response ) eq 'HASH';
    $nqn =~ s/^\s+|\s+$//g;
    return () if $nqn eq '';
    push @nqns, $nqn;
  }
  return @nqns;
}

sub nvme_list_subsys {
  my $json = '';
  exec_command(
    [ nvme_command_path(), 'list-subsys', '-o', 'json' ],
    1,
    outfunc => sub {
      my ( $line ) = @_;
      $json .= $line;
      $json .= "\n" if $line !~ /\n\z/;
    },
    errfunc => sub { }
  );
  my $data = eval { decode_json( $json ) };
  $fatal->( "nvme list-subsys returned no JSON" . ( $@ ? ": $@" : '' ), undef ) if !defined( $data ) || $@;
  return $data;
}

# Rescan the live controllers of the array. A namespace added to a subsystem that is already connected does not
# always appear on its own. The plugin does not run nvme connect: the node is connected by an nvmeof storage.
sub nvme_ns_rescan {
  my ( $scfg, $storeid ) = @_;

  assert_nvme_host( $scfg );
  my @nqns = purestorage_subsystem_nqns( $scfg, $storeid );
  my ( $live, $missing ) = nvme_live_controllers( nvme_list_subsys(), @nqns ? \@nqns : undef );
  $fatal->( nvme_no_controller_message( @nqns ), $scfg ) unless @$live;
  $logger->( P_WARN, "No live NVMe/TCP controller for subsystem $_", $scfg ) for @$missing;

  my $bin = nvme_command_path();
  foreach my $ctrl ( @$live ) {
    $logger->( P_DEBUG, "Rescanning NVMe controller $ctrl", $scfg );
    exec_command( [ $bin, 'ns-rescan', "/dev/$ctrl" ], 0 );
  }
  return @$live;
}

sub wait_for_nvme_volume {
  my ( $path, $nguid, $volname ) = @_;

  my $confirmed = sub { return nvme_path_confirmed( $path, $nguid ) };
  return if wait_for( $confirmed, "volume \"$volname\" to map", $NVME_MAP_TIMEOUT, undef, 1 );

  # The namespace can appear between the last poll and this check.
  return if $confirmed->();
  if ( is_block_device( $path ) ) {
    $fatal->( "Device $path is not the namespace of volume \"$volname\" (NGUID $nguid).", undef );
  }
  $fatal->( "Timeout while waiting for volume \"$volname\" to map. The host on the array needs the NQN from /etc/nvme/hostnqn.", undef );
}

# Disconnects the volume on the array and waits for the kernel to drop the namespace. nvme disconnect is not
# used: it would drop every volume on the subsystem. There is no multipath map to remove.
sub purestorage_unmap_nvme {
  my ( $class, $storeid, $scfg, $volname, $after_offline ) = @_;
  $logger->( P_DEBUG, "purestorage_unmap_nvme", $scfg );

  my ( $path, $nguid ) = $class->purestorage_get_wwn( $scfg, $volname, $storeid );

  # A by-id link that is not this NGUID belongs to another namespace. Flushing it would flush that disk.
  my $present = nvme_path_confirmed( $path, $nguid );

  if ( $present ) {
    $logger->( P_VERB, "Flushing filesystem and device buffers for $path", $scfg );
    exec_command( ['sync'] );
    exec_command( [ 'blockdev', '--flushbufs', $path ], 0 );
    eval { exec_command( [ 'udevadm', 'settle', '--timeout=10' ] ) };
    exec_command( ['sync'] );
  }

  my $after_ok    = !$after_offline || eval { $after_offline->(); 1 };
  my $after_error = $@;

  if ( $after_ok && $present ) {
    my $gone = wait_for( sub { return !is_block_device( $path ) }, "namespace of volume \"$volname\" to disappear", $PATH_REMOVAL_TIMEOUT, undef, 1 );
    die "namespace of volume \"$volname\" is still present after the removal: $path\n" unless $gone;
  }

  die $after_error unless $after_ok;
  $logger->( P_DEBUG, "Namespace \"$nguid\" is removed.", $scfg ) if $present;
  return $present ? 1 : 0;
}

# The LUN of a volume that is mapped: of the disk its by-id link leads to, or of the first path of its multipath map.
sub volume_lun {
  my ( $path ) = @_;

  my $device = abs_path( $path ) // return undef;
  $device = basename( $device );
  ( $device ) = map { basename( $_ ) } glob( "$SYSFS_BLOCK/$device/slaves/*" ) if $device =~ /^dm-/;
  return defined( $device ) ? scsi_device_lun( $device ) : undef;
}

# A device of a removed volume on the same LUN hides the new volume: when the path does not show up soon, every Pure
# device is checked, and when it does, the devices on its LUN are.
sub wait_for_volume_path {
  my ( $wwid, $path, $volname ) = @_;

  my $path_exists = sub { return -e $path };
  if ( wait_for( $path_exists, "volume \"$volname\" to map", $STALE_PATH_WAIT, undef, 1 ) ) {
    my $lun = volume_lun( $path );
    heal_stale_paths( $wwid, $lun ) if defined $lun;
  } else {
    heal_stale_paths( $wwid );
    wait_for( $path_exists, "volume \"$volname\" to map", 30 );
  }
}

sub map_volume {
  my ( $class, $storeid, $scfg, $volname, $snapname, $hints ) = @_;
  $logger->( P_DEBUG, "map_volume", $scfg );

  my $protocol = check_protocol( $scfg );
  my ( $path, $id ) = $class->purestorage_get_wwn( $scfg, $volname, $storeid );

  if ( $protocol eq 'nvme-tcp' ) {
    $logger->( P_DEBUG, "Mapping volume \"$volname\" with NGUID $id.", $scfg );
    nvme_ns_rescan( $scfg, $storeid );
    wait_for_nvme_volume( $path, $id, $volname );
    return $path;
  }

  $logger->( P_DEBUG, "Mapping volume \"$volname\" with WWN: " . uc( $id ) . ".", $scfg );
  scsi_scan_new( $protocol, $scfg );

  wait_for_volume_path( $id, $path, $volname );

  # we might end up with operational disk but without multipathing, e.g.
  # if unmapping was interrupted ('remove map' was already done, but slaves were not removed)
  if ( !multipath_check( $id ) ) {
    $logger->( P_DEBUG, "Adding multipath map for device \"$id\"", $scfg );
    exec_command( [ 'multipathd', 'add', 'map', $id ] );

    # Wait for multipath to be fully established
    my $multipath_ready = sub {
      return multipath_check( $id );
    };
    wait_for( $multipath_ready, "multipath map for volume \"$volname\" to be ready", 30 );
  }
  return $path;
}

# PVE::Storage::unmap_volume calls this with a snapshot name as the fourth argument: the signature stays.
sub unmap_volume {
  my ( $class, $storeid, $scfg, $volname, $snapname ) = @_;
  $logger->( P_DEBUG, "unmap_volume", $scfg );

  return $class->purestorage_unmap_volume( $storeid, $scfg, $volname );
}

# True when the device $disk in sysfs is still a path of the volume with $wwid. The kernel hands the name of a deleted path
# to the next volume at once, and that one is not ours; a device that does not tell its WWID counts as ours.
sub path_is_still_of {
  my ( $disk, $wwid ) = @_;

  return 0 unless -e "$SYSFS_BLOCK/$disk";
  my $cached = file_read_firstline( "$SYSFS_BLOCK/$disk/device/wwid" );
  return !defined( $cached ) || lc( $cached ) eq sysfs_wwid( $wwid );
}

# Removes the local paths of a volume. iscsid rescans the sessions regularly and brings a removed path back
# while the volume is still connected on the array, and such a path fails once the array disconnects the volume.
# So every path goes offline first, $after_offline runs (the array disconnect), and only then the paths are
# deleted.
sub purestorage_unmap_volume {
  my ( $class, $storeid, $scfg, $volname, $after_offline ) = @_;
  $logger->( P_DEBUG, "purestorage_unmap_volume", $scfg );

  return $class->purestorage_unmap_nvme( $storeid, $scfg, $volname, $after_offline ) if storage_protocol( $scfg ) eq 'nvme-tcp';

  my ( $path, $wwid ) = $class->purestorage_get_wwn( $scfg, $volname, $storeid );
  my $linked = $path ne '' && -b $path;
  my ( $device_path, @slaves ) = $linked ? block_device_slaves( $path ) : ( undef );

  # The by-id link may point at a single path when the multipath map is not up: remove every path of the volume
  my @remove = lun_paths( $wwid, $linked ? @slaves : () );
  unless ( $linked || @remove ) {
    $after_offline->() if $after_offline;
    return 0;
  }

  # Ensure all data is flushed to disk for write-back cache environments
  $logger->( P_VERB, "Flushing filesystem and device buffers for " . ( $device_path // $wwid ), $scfg );
  exec_command( ['sync'] );
  exec_command( [ 'blockdev', '--flushbufs', $device_path ] ) if defined $device_path;

  # Wait for udev events to settle, ensuring all async operations complete
  eval { exec_command( [ 'udevadm', 'settle', '--timeout=10' ] ) };

  # Final sync to guarantee write-back cache is flushed
  exec_command( ['sync'] );

  if ( multipath_check( $wwid ) ) {
    $logger->( P_DEBUG, "Device \"$wwid\" is a multipath device. Proceeding with multipath removal.", $scfg );

    # remove the link
    multipath_remove_map( $wwid );
  } else {
    $logger->( P_DEBUG, "Device \"$wwid\" is not a multipath device. Skipping multipath removal.", $scfg );
  }

  block_device_action( 'offline', @remove );

  # paths left offline are worse than the race, so they are deleted even when $after_offline fails
  my $after_ok    = !$after_offline || eval { $after_offline->(); 1 };
  my $after_error = $@;
  block_device_action( 'delete', @remove );

  # a path that stays in sysfs is a stale device that fails as soon as the volume is gone from the array
  my @left;
  my $gone = wait_for(
    sub {
      @left = grep { path_is_still_of( $_, $wwid ) } @remove;
      return !@left;
    },
    "paths of volume \"$volname\" to disappear: " . join( ' ', @remove ),
    $PATH_REMOVAL_TIMEOUT,
    undef,
    1
  );
  my $left_error = !$gone ? "paths of volume \"$volname\" are still present after the removal: " . join( ' ', @left ) . "\n" : '';

  die $after_error unless $after_ok;
  die $left_error if $left_error;

  $logger->( P_DEBUG, "Device \"$wwid\" is removed.", $scfg );
  return 1;
}

sub activate_volume {
  my ( $class, $storeid, $scfg, $volname, $snapname, $cache, $hints ) = @_;
  $logger->( P_DEBUG, "activate_volume", $scfg );

  my $connected_now = $class->purestorage_volume_connection( $storeid, $scfg, $volname, 1 );

  # PVE does not undo a failed activation: deactivate here, so that the connection on the array and the paths of
  # a half-mapped volume do not stay behind. Only when this call connected the volume: one that was connected before
  # may be in use (a running guest holds its multipath device), and removing it would take the disk from the guest.
  unless ( eval { $class->map_volume( $storeid, $scfg, $volname, $snapname, $hints ); 1 } ) {
    my $error = $@;
    if ( $connected_now ) {
      eval { $class->deactivate_volume( $storeid, $scfg, $volname, $snapname, $cache ) };
      $logger->( P_WARN, "Rollback of the failed activation of volume \"$volname\" failed: $@", $scfg ) if $@;
    } else {
      $logger->( P_WARN, "Mapping of volume \"$volname\" failed, the volume was connected before and is left as it was", $scfg );
    }
    die $error;
  }
  return 1;
}

sub deactivate_volume {
  my ( $class, $storeid, $scfg, $volname, $snapname, $cache ) = @_;
  $logger->( P_DEBUG, "deactivate_volume", $scfg );

  # the array disconnect is the callback of the removal: it runs between the paths going offline and their deletion
  $class->purestorage_unmap_volume( $storeid, $scfg, $volname, sub { $class->purestorage_volume_connection( $storeid, $scfg, $volname, 0 ) } );

  $logger->( P_INFO, "Volume \"$volname\" is deactivated.", $scfg );

  return 1;
}

sub volume_resize {
  my ( $class, $scfg, $storeid, $volname, $size, $running, $snapname ) = @_;
  $logger->( P_DEBUG, "volume_resize",   $scfg );
  $logger->( P_DEBUG, "New Size: $size", $scfg );

  # APIVER 15: snapshot resize is for snapshot-as-volume-chain backends only.
  $fatal->( "resizing a snapshot is not supported for $class", $scfg ) if $snapname;

  return $class->purestorage_resize_volume( $scfg, $storeid, $volname, $size );
}

sub rename_volume {
  my ( $class, $scfg, $storeid, $source_volname, $target_vmid, $target_volname ) = @_;
  $logger->( P_DEBUG, "rename_volume", $scfg );

  $fatal->( "not implemented in storage plugin \"$class\"", $scfg ) if $class->can( 'api' ) && $class->api() < 10;

  if ( length( $target_volname ) ) {

    # See RBDPlugin.pm (note, currently PVE does not supply $target_volname parameter)
    my $volume = $class->purestorage_get_volume_info( $scfg, $target_volname, $storeid );
    $fatal->( "target volume '$target_volname' already exists", $scfg ) if $volume;
  } else {
    $target_volname = $class->find_free_diskname( $storeid, $scfg, $target_vmid );
  }

  # we need to unmap source volume (see RBDPlugin.pm)
  $class->unmap_volume( $storeid, $scfg, $source_volname );

  $class->purestorage_rename_volume( $scfg, $storeid, $source_volname, $target_volname );

  return "$storeid:$target_volname";
}

sub volume_import {
  my ( $class, $scfg, $storeid, $fh, $volname, $format, $snapshot, $base_snapshot, $with_snapshots, $allow_rename ) = @_;
  $logger->( P_DEBUG, "volume_import", $scfg );
  $fatal->( "=> PVE::Storage::Custom::PureStoragePlugin::sub::volume_import not implemented!", $scfg );

  return 1;
}

sub volume_snapshot {
  my ( $class, $scfg, $storeid, $volname, $snap ) = @_;
  $logger->( P_DEBUG, "volume_snapshot", $scfg );

  $class->purestorage_snap_volume_create( $scfg, $storeid, $snap, $volname );

  return 1;
}

sub volume_snapshot_rollback {
  my ( $class, $scfg, $storeid, $volname, $snap ) = @_;
  $logger->( P_DEBUG, "volume_snapshot_rollback", $scfg );

  $class->purestorage_volume_restore( $scfg, $storeid, $volname, $volname, $snap, 1, $class->purestorage_exact_snap_name( $scfg, $storeid, $volname, $snap ) );

  return 1;
}

sub volume_snapshot_delete {
  my ( $class, $scfg, $storeid, $volname, $snap ) = @_;
  $logger->( P_DEBUG, "volume_snapshot_delete", $scfg );

  if ( $class->purestorage_snap_is_pg_imported( $volname, $snap ) ) {
    $fatal->(
      "Snapshot \"$snap\" is an imported Pure protection-group snapshot; " . "delete it from the Pure array (protection group), not from Proxmox.", $scfg
    );
  }

  $class->purestorage_snap_volume_delete( $scfg, $storeid, $snap, $volname );

  return 1;
}

sub volume_snapshot_info {
  my ( $class, $scfg, $storeid, $volname ) = @_;
  $logger->( P_DEBUG, "volume_snapshot_info", $scfg );

  my $full_vol = purestorage_name( $scfg, $volname );
  my $resp     = eval {
    purestorage_api_list(
      $scfg,
      {
        name   => 'list volume snapshots',
        type   => 'volume-snapshots',
        method => 'GET',
        params => {
          source_names => $full_vol,
          destroyed    => 'false'
        }
      },
      $storeid
    );
  };
  return {} unless $resp && ref( $resp->{ items } ) eq 'ARRAY';

  my %info;
  for my $s ( @{ $resp->{ items } } ) {
    my $array_name = $s->{ name } // '';
    my $created_ms = $s->{ created };
    my $ts         = ( defined $created_ms && $created_ms > 0 ) ? int( $created_ms / 1000 ) : time();
    my $pve_name;

    if ( purestorage_array_snapshot_is_pve_ui_snapshot( $scfg, $volname, $s ) ) {
      my $suffix = $s->{ suffix } // '';
      if ( $suffix =~ /^snap-(.+)$/ ) {
        $pve_name = $1;
        $pve_name =~ s/^veeam-/veeam_/;
      } elsif ( $array_name =~ /\.snap-(.+)$/ ) {
        $pve_name = $1;
        $pve_name =~ s/^veeam-/veeam_/;
      }
    } else {
      my $parent = purestorage_pgroup_parent_name( $s, $full_vol );
      $pve_name = purestorage_pve_snapname_from_parent( $parent ) if length( $parent // '' );
    }
    next unless length( $pve_name // '' );

    my $entry = {
      id        => ( $s->{ id } // $array_name ),
      timestamp => $ts,
    };
    $entry->{ 'virtual-size' } = $s->{ provisioned } if defined $s->{ provisioned };
    $info{ $pve_name } = $entry;
  }
  return \%info;
}

sub volume_rollback_is_possible {
  my ( $class, $scfg, $storeid, $volname, $snap, $blockers ) = @_;
  $logger->( P_DEBUG, "volume_rollback_is_possible", $scfg );

  $blockers //= [];
  if ( $class->purestorage_snap_is_pg_imported( $volname, $snap ) ) {
    my $exact = eval { $class->purestorage_resolve_imported_snap( $scfg, $storeid, $volname, $snap ) };
    unless ( length( $exact // '' ) ) {
      push @$blockers, "Pure protection-group snapshot \"$snap\" not found for \"$volname\"";
      return 0;
    }
    return 1;
  }

  # PVE-created snap: verify array object exists
  my $name = purestorage_name( $scfg, $volname, $snap );
  my $resp = eval {
    purestorage_api_list(
      $scfg,
      {
        name   => 'get volume snapshot',
        type   => 'volume-snapshots',
        method => 'GET',
        params => {
          names     => $name,
          destroyed => 'false'
        }
      },
      $storeid
    );
  };
  my $found = 0;
  if ( $resp && ref( $resp->{ items } ) eq 'ARRAY' ) {
    for my $row ( @{ $resp->{ items } } ) {
      if ( ( $row->{ name } // '' ) eq $name ) { $found = 1; last; }
    }
  }
  unless ( $found ) {
    push @$blockers, "Snapshot \"$snap\" not found on Pure for volume \"$volname\"";
    return 0;
  }
  return 1;
}

sub rename_snapshot {
  my ( $class, $scfg, $storeid, $volname, $snap, $newsnapname ) = @_;
  $fatal->( "rename_snapshot is not supported", $scfg );
}

sub volume_has_feature {
  my ( $class, $scfg, $feature, $storeid, $volname, $snapname, $running ) = @_;
  $logger->( P_DEBUG, "volume_has_feature", $scfg );

  my $features = {
    copy       => { current => 1, snap => 1 },    # full clone is possible
    clone      => { current => 1, snap => 1 },    # linked clone is possible
    snapshot   => { current => 1 },               # taking a snapshot is possible
                                                  # template => { current => 1 }, # conversion to base image is possible
    sparseinit => { current => 1 },               # thin provisioning is supported
    rename     => { current => 1 },               # renaming volumes is possible
  };
  my ( $vtype, $name, $vmid, $basename, $basevmid, $isBase ) = $class->parse_volname( $volname );
  my $key;
  if ( $snapname ) {
    $key = "snap";
  } else {
    $key = $isBase ? "base" : "current";
  }
  return 1 if $features->{ $feature }->{ $key };
  return undef;
}

# APIVER 14: stable backend identity independent of storage.cfg naming.
# Pin to the first configured array so ActiveCluster failover cannot change the id.
sub get_identity {
  my ( $class, $scfg, $storeid ) = @_;
  $logger->( P_DEBUG, "get_identity", $scfg );

  my $response = eval {
    purestorage_api_call(
      $scfg,
      {
        name   => 'get array identity',
        type   => 'arrays',
        method => 'GET',
      },
      0, $storeid,
      0    # first configured array only
    );
  };
  $fatal->( "get_identity: failed to query first configured Pure array: $@", $scfg ) if $@;

  my $items = $response->{ items };
  $fatal->( "get_identity: empty arrays response from Pure", $scfg )
    unless ref( $items ) eq 'ARRAY' && @$items;

  my $arr = $items->[0];
  my $id  = $arr->{ id } // $arr->{ name };
  $fatal->( "get_identity: Pure array entry missing id/name", $scfg ) unless length( $id // '' );

  return "$id";
}
1;
