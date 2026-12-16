package PVE::Storage::Custom::CetraFSPlugin;

# Proxmox VE storage plugin for cetrafs, a clustered shared-disk filesystem.
#
# Every node mounts the same shared LUN (iSCSI / FC) with `mount -t cetrafs`
# and the volume is then used like a directory storage.
#
# The LUN is given either directly ('cetrafs-device') or, like LVM over iSCSI,
# as a LUN of a PVE 'iscsi' storage ('base'). PVE::Storage::activate_storage
# activates the base storage (iSCSI login) before ours. The storage is always
# shared: cetrafs coordinates the nodes through the disk itself (SCSI COMPARE
# AND WRITE), so no cluster-level locking is needed on our side.

use strict;
use warnings;

use Cwd ();

use PVE::INotify;
use PVE::ProcFSTools;
use PVE::Storage;
use PVE::Storage::Plugin;
use PVE::Tools qw(run_command);

use base qw(PVE::Storage::Plugin);

# Highest storage plugin API version this plugin was tested against.
#
# 17: parse_volname() (inherited) returns 'vm-vol' / 'vm-state' / 'ct-vol'
# instead of 'images' for guest volumes; nothing here compares a volume type
# with 'images', so no change was needed.
use constant TESTED_APIVER => 17;

# The storage is the same on all nodes; let PVE treat it as shared (migration
# without copying disks, HA, ...).
push @PVE::Storage::Plugin::SHARED_STORAGE, 'cetrafs'
    if !grep { $_ eq 'cetrafs' } @PVE::Storage::Plugin::SHARED_STORAGE;

sub api {
    my $apiver = PVE::Storage::APIVER;
    return $apiver < TESTED_APIVER ? $apiver : TESTED_APIVER;
}

sub type {
    return 'cetrafs';
}

sub plugindata {
    return {
        content => [
            {
                images => 1,
                rootdir => 1,
                vztmpl => 1,
                iso => 1,
                backup => 1,
                snippets => 1,
                import => 1,
                none => 1,
            },
            { images => 1 },
        ],
        format => [{ raw => 1, qcow2 => 1, vmdk => 1 }, 'raw'],
    };
}

# Property names are global across all storage plugins, so ours are prefixed.
# 'path', 'options' and 'base' are reused from the built-in plugins.
sub properties {
    return {
        'cetrafs-device' => {
            description => "Shared block device holding the cetrafs volume"
                . " (use a stable path, e.g. /dev/disk/by-id/...).",
            type => 'string',
            format => 'pve-storage-path',
        },
    };
}

sub options {
    return {
        path => { fixed => 1 },
        'cetrafs-device' => { fixed => 1, optional => 1 },
        base => { fixed => 1, optional => 1 },
        options => { optional => 1 },
        nodes => { optional => 1 },
        disable => { optional => 1 },
        content => { optional => 1 },
        'content-dirs' => { optional => 1 },
        format => { optional => 1 },
        preallocation => { optional => 1 },
        mkdir => { optional => 1 },
        'create-base-path' => { optional => 1 },
        'create-subdirs' => { optional => 1 },
        bwlimit => { optional => 1 },
        'prune-backups' => { optional => 1 },
        'max-protected-backups' => { optional => 1 },
    };
}

sub check_config {
    my ($class, $sectionId, $config, $create, $skipSchemaCheck) = @_;

    if ($create) {
        $config->{path} = "/mnt/pve/$sectionId" if !$config->{path};

        die "exactly one of 'cetrafs-device' or 'base' is required\n"
            if !!$config->{'cetrafs-device'} == !!$config->{base};

        if (my $device = $config->{'cetrafs-device'}) {
            die "cetrafs-device '$device' is not a stable device path: kernel names like"
                . " /dev/sdX or /dev/dm-N can differ between nodes and boots - use"
                . " /dev/disk/by-id/... or /dev/mapper/<name>\n"
                if is_unstable_device_path($device);
        }
    }

    return $class->SUPER::check_config($sectionId, $config, $create, $skipSchemaCheck);
}

# Helpers

# Kernel-assigned names, numbered in discovery/activation order.
sub is_unstable_device_path {
    my ($device) = @_;

    return $device =~ m!^/dev/(?:[shv]d[a-z]+|xvd[a-z]+|dm-\d+|nvme\d+n\d+)(?:p?\d+)?$!;
}

sub cetrafs_device_path {
    my ($scfg) = @_;

    if (my $base = $scfg->{base}) {
        return PVE::Storage::path(PVE::Storage::config(), $base);
    }

    return $scfg->{'cetrafs-device'};
}

# The configured path with its symlinks resolved, without needing the
# directory itself to answer: on a stopped cetrafs mount every lookup there
# fails with EIO, so realpath() of the mountpoint returned undef and a
# stopped mount looked unmounted (the plugin then tried to mkdir it).
sub cetrafs_mount_path {
    my ($scfg) = @_;

    my $path = $scfg->{path};
    my $real = Cwd::realpath($path);
    return $real if defined($real);

    my ($dir, $base) = $path =~ m!^(.*)/([^/]+)/*$! or return undef;
    $dir = Cwd::realpath($dir eq '' ? '/' : $dir);
    return undef if !defined($dir);

    return $dir eq '/' ? "/$base" : "$dir/$base";
}

sub cetrafs_is_mounted {
    my ($scfg, $mountdata) = @_;

    my $path = cetrafs_mount_path($scfg);
    return 0 if !defined($path);

    $mountdata //= PVE::ProcFSTools::parse_proc_mounts();

    return grep { $_->[1] eq $path && $_->[2] eq 'cetrafs' } @$mountdata;
}

# Always mount with 'nofilelock': without it cetrafs refuses a second open of
# an image on another node, which breaks live migration (the target opens the
# image while the source still has it open). Two nodes never run the same
# guest at once - PVE's guest config ownership and HA, plus qemu's own image
# locking, take care of that, as vSphere does on VMFS.
sub cetrafs_mount_options {
    my ($scfg) = @_;

    my @opts = grep { $_ ne '' } split(/,/, $scfg->{options} // '');
    push @opts, 'nofilelock' if !grep { $_ eq 'nofilelock' } @opts;

    return join(',', @opts);
}

sub cetrafs_mount {
    my ($scfg, $storeid) = @_;

    my $device = cetrafs_device_path($scfg);
    die "cetrafs device '$device' is not a block device\n" if !-b $device;

    # The module is not auto-loaded by 'mount -t cetrafs' (no fs alias), so
    # after boot nothing has loaded it yet.
    run_command(['/sbin/modprobe', 'cetrafs'], errmsg => 'unable to load cetrafs kernel module');

    my $cmd = [
        '/bin/mount', '-t', 'cetrafs', '-o', cetrafs_mount_options($scfg), $device, $scfg->{path},
    ];

    run_command($cmd, errmsg => "mount error for storage '$storeid'");
}

# Kernel name (dm-6, sdb, ...) of the device the storage is mounted from,
# found by device number in mountinfo: the name in /proc/mounts may be a
# path that no longer resolves, and the device's /proc/fs/cetrafs directory
# is named after the kernel name.
sub cetrafs_mount_devname {
    my ($scfg) = @_;

    my $path = cetrafs_mount_path($scfg);
    return undef if !defined($path);

    open(my $fh, '<', '/proc/self/mountinfo') or return undef;
    my $devno;
    while (my $line = <$fh>) {
        chomp $line;
        my @f = split(/ /, $line);
        my ($sep) = grep { $f[$_] eq '-' } 6 .. $#f;
        next if !defined($sep) || ($f[$sep + 1] // '') ne 'cetrafs';
        (my $mp = $f[4]) =~ s/\\([0-7]{3})/chr(oct($1))/ge;
        $devno = $f[2] if $mp eq $path;
    }
    close($fh);
    return undef if !defined($devno);

    my $link = readlink("/sys/dev/block/$devno");
    return undef if !defined($link);

    return ($link =~ m!([^/]+)$!)[0];
}

# What the kernel says about a mounted storage that has STOPPED: undef if it
# is not mounted or still running, else { dev, stopped, corruptions }. A
# stopped mount fails every I/O with EIO until it is unmounted; the reason
# is in /proc/fs/cetrafs/<dev>/info, which answers without device I/O.
sub cetrafs_stopped_state {
    my ($scfg) = @_;

    my $dev = cetrafs_mount_devname($scfg);
    return undef if !defined($dev);

    open(my $fh, '<', "/proc/fs/cetrafs/$dev/info") or return undef;
    my $info = {};
    while (my $line = <$fh>) {
        $info->{$1} = $2 if $line =~ /^(fenced|stopped|corruptions): (\S+)/;
    }
    close($fh);

    return undef if ($info->{fenced} // 'no') ne 'yes';

    return { dev => $dev, stopped => $info->{stopped} // '?', corruptions => $info->{corruptions} // 0 };
}

# Can I/O reach the device again? Checked from sysfs and the multipath
# table, never by reading the device: with queue_if_no_path a read of a
# device with no path hangs, and so would the mount.
sub cetrafs_device_usable {
    my ($name, $depth) = @_;

    $depth //= 0;
    my $sys = "/sys/class/block/$name";
    return 0 if $depth > 8 || !-e $sys;

    if ($name =~ /^dm-\d+$/) {
        my $dmname = PVE::Tools::file_read_firstline("$sys/dm/name");
        if (defined($dmname)) {
            my $table = '';
            eval {
                run_command(['/sbin/dmsetup', 'status', $dmname],
                    outfunc => sub { $table .= "$_[0]\n" }, timeout => 10);
            };
            # path groups list each path as "<major>:<minor> A|F <fails>"
            return $table =~ m!\b\d+:\d+ A\b! ? 1 : 0 if $table =~ / multipath /;
        }
        opendir(my $dh, "$sys/slaves") or return 0;
        my @slaves = grep { !/^\./ } readdir($dh);
        closedir($dh);
        return scalar(grep { cetrafs_device_usable($_, $depth + 1) } @slaves) ? 1 : 0;
    }

    # a partition's SCSI state is its disk's
    my $state = PVE::Tools::file_read_firstline("$sys/device/state")
        // PVE::Tools::file_read_firstline("$sys/../device/state");

    return !defined($state) || $state eq 'running' ? 1 : 0;
}

# Why a mount stopped, as the 'stopped:' line in the kernel's info names it.
my $STOP_REASON = {
    lease => 'its lease ran out: the device could not be reached in time',
    fenced => 'another node took over its share of the volume',
    error => 'the device refused a write',
    device_gone => 'the device went away',
    corruption => 'damaged metadata was found',
    manual => 'it was shut down by hand',
};

# Brings a stopped mount back: unmounts it, so that the caller mounts it
# afresh -- a new registration, which waits as long as any mount after an
# unclean departure. Done only when the device is reachable again and
# nothing on this node still uses the mount (umount refuses a busy one; it
# is never forced or lazy), and never for a stop that asks for a person:
# damaged metadata, or a shutdown somebody requested. Otherwise it dies
# with the reason, which is what PVE then shows for the storage.
sub cetrafs_recover_stopped {
    my ($scfg, $storeid, $state) = @_;

    my $cause = $state->{stopped};
    my $why = $STOP_REASON->{$cause} // "stop cause '$cause'";
    my $msg = "storage '$storeid' has stopped on this node ($why) and every I/O on it fails";

    die "$msg - see the kernel log, stop the guests using it, then check the volume with"
        . " 'fsck.cetra --live' before unmounting and mounting it again\n"
        if $cause eq 'corruption';
    die "$msg - unmount it to bring it back\n" if !$STOP_REASON->{$cause} || $cause eq 'manual';
    die "$msg - it is mounted again once the device '$state->{dev}' is reachable\n"
        if !cetrafs_device_usable($state->{dev});

    for (my $i = 0; $i < 16 && cetrafs_is_mounted($scfg); $i++) {
        eval { run_command(['/bin/umount', $scfg->{path}], errmsg => 'umount error') };
        if (my $err = $@) {
            chomp $err;
            die "$msg - it is mounted again once nothing on this node uses it: stop the guests"
                . " still running on it (fuser -vm $scfg->{path}) [$err]\n";
        }
    }
    die "$msg - unable to unmount it\n" if cetrafs_is_mounted($scfg);
    warn "storage '$storeid' had stopped on this node ($why); unmounted, mounting it again\n";
}

# Storage implementation
# Storage implementation

sub on_add_hook {
    my ($class, $storeid, $scfg, %param) = @_;

    if (my $base = $scfg->{base}) {
        my ($baseid) = PVE::Storage::parse_volume_id($base);

        my $basecfg = PVE::Storage::storage_config(PVE::Storage::config(), $baseid, 1);
        die "base storage ID '$baseid' does not exist\n" if !$basecfg;
        die "unsupported base type '$basecfg->{type}'\n" if $basecfg->{type} ne 'iscsi';
    }

    return undef;
}

sub status {
    my ($class, $storeid, $scfg, $cache) = @_;

    $cache->{mountdata} //= PVE::ProcFSTools::parse_proc_mounts();

    return undef if !cetrafs_is_mounted($scfg, $cache->{mountdata});
    return undef if cetrafs_stopped_state($scfg);

    return $class->SUPER::status($storeid, $scfg, $cache);
}

# How long a second activation waits for a mount already running on this
# node before it gives up with a clear message. Kept short on purpose: a
# cetrafs mount can take minutes (after an unclean departure it watches the
# node's old registration for 2 minutes), and pvestatd must not stall on it.
use constant MOUNT_LOCK_WAIT => 5;

sub cetrafs_mount_lockfile {
    my ($storeid) = @_;

    return "/var/lock/pve-storage-cetrafs-$storeid.lck";
}

sub activate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;

    $cache->{mountdata} //= PVE::ProcFSTools::parse_proc_mounts();

    if (!cetrafs_is_mounted($scfg, $cache->{mountdata}) || cetrafs_stopped_state($scfg)) {
        # pvestatd, the API and guest tasks all activate the storage, and
        # neither mount(8) nor the kernel refuses a second mount of the same
        # filesystem on the same directory: the mount stacks. So the check
        # and the mount run under a per-storage lock, and the check is
        # repeated, from a fresh /proc/mounts, once the lock is held.
        PVE::Tools::lock_file(cetrafs_mount_lockfile($storeid), MOUNT_LOCK_WAIT, sub {
            if (my $state = cetrafs_stopped_state($scfg)) {
                cetrafs_recover_stopped($scfg, $storeid, $state);
            }
            return if cetrafs_is_mounted($scfg);

            my $path = $scfg->{path};

            $class->config_aware_base_mkdir($scfg, $path);

            die "unable to activate storage '$storeid' - directory '$path' does not exist\n"
                if !-d $path;

            cetrafs_mount($scfg, $storeid);
        });
        if (my $err = $@) {
            die "storage '$storeid' is still being mounted on this node by another task"
                . " - a cetrafs mount can wait minutes after an unclean shutdown (see the"
                . " kernel log)\n"
                if $err =~ /^can.t lock file .* got timeout/;
            die $err;
        }
        delete $cache->{mountdata};
    }

    $class->SUPER::activate_storage($storeid, $scfg, $cache);
}

sub deactivate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;

    $cache->{mountdata} //= PVE::ProcFSTools::parse_proc_mounts();

    # A storage mounted by plugin 0.4 or older can carry several stacked
    # mounts of the volume on its directory; one umount takes off only the
    # top one, so repeat until the directory is free (bounded, in case
    # something keeps mounting it).
    for (my $i = 0; $i < 16 && cetrafs_is_mounted($scfg, $cache->{mountdata}); $i++) {
        run_command(['/bin/umount', $scfg->{path}], errmsg => 'umount error');
        $cache->{mountdata} = PVE::ProcFSTools::parse_proc_mounts();
    }
}

# Runs on every node that activates the storage (pvestatd polls it), so this
# is where a node that cannot see the shared device gets reported.
sub check_connection {
    my ($class, $storeid, $scfg) = @_;

    my $device = cetrafs_device_path($scfg);
    return 1 if -b $device;

    my $node = PVE::INotify::nodename();
    die "device '$device' not found on node '$node' - the LUN is not attached to this node\n"
        if $scfg->{base};
    die "device '$device' not found on node '$node' - is multipathd running and configured"
        . " the same on every node?\n"
        if $device =~ m!^/dev/mapper/!;
    die "device '$device' not found on node '$node' - with 'cetrafs-device' every node must"
        . " already see the device (attach / log in to it on each node, or use 'base' with a"
        . " PVE iscsi storage)\n";
}

1;
