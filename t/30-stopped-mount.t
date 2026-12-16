#!/usr/bin/perl

# A mount that has stopped (self-fenced, lease expired, ...) fails every
# I/O with EIO until it is unmounted (cetrafs-proxmox#4). Activating the
# storage brings it back when that is safe -- device reachable, nothing on
# this node using it, and a stop that needs no person -- and otherwise
# fails with the reason instead of an unrelated mkdir error.

use strict;
use warnings;

use Cwd ();
use File::Temp qw(tempdir);
use Test::More;

use PVE::Storage;
use PVE::Storage::Custom::CetraFSPlugin;

my $plugin = 'PVE::Storage::Custom::CetraFSPlugin';
my $dir = tempdir(CLEANUP => 1);

my ($mounted, $state, $usable, $umount_fails, @umounts, @mounts);
{
    no warnings 'redefine';
    *PVE::Storage::Custom::CetraFSPlugin::cetrafs_mount_lockfile = sub { "$dir/lock" };
    *PVE::Storage::Custom::CetraFSPlugin::cetrafs_is_mounted = sub { $mounted };
    *PVE::Storage::Custom::CetraFSPlugin::cetrafs_stopped_state = sub { $mounted ? $state : undef };
    *PVE::Storage::Custom::CetraFSPlugin::cetrafs_device_usable = sub { $usable };
    *PVE::Storage::Custom::CetraFSPlugin::cetrafs_mount = sub { push @mounts, 1; $mounted = 1; $state = undef };
    *PVE::Storage::Custom::CetraFSPlugin::run_command = sub {
        my ($cmd) = @_;
        die "unexpected command @$cmd\n" if $cmd->[0] ne '/bin/umount';
        die "umount error: umount: $cmd->[1]: target is busy.\n" if $umount_fails;
        push @umounts, 1;
        $mounted = 0;
    };
    *PVE::Storage::Plugin::activate_storage = sub { };
}

my $scfg = { type => 'cetrafs', path => "$dir/mnt", 'cetrafs-device' => '/dev/null' };
mkdir($scfg->{path});

sub activate {
    my (%arg) = @_;
    ($mounted, $usable, $umount_fails) = (1, $arg{usable} // 1, $arg{busy} // 0);
    $state = { dev => 'dm-6', stopped => $arg{cause}, corruptions => 0 };
    @umounts = @mounts = ();
    local $SIG{__WARN__} = sub { };
    my $ok = eval { $plugin->activate_storage('s1', $scfg, {}); 1 };
    return ($ok ? '' : $@, scalar(@umounts), scalar(@mounts));
}

for my $cause (qw(lease fenced error device_gone)) {
    my ($err, $u, $m) = activate(cause => $cause);
    ok($err eq '' && $u == 1 && $m == 1, "stopped ($cause), device back, unused: unmounted and mounted again")
        or diag("err='$err' umounts=$u mounts=$m");
}

{
    my ($err, $u, $m) = activate(cause => 'lease', usable => 0);
    ok($err =~ /once the device 'dm-6' is reachable/ && $u == 0 && $m == 0,
        'device still unreachable: left alone, and the reason given') or diag("err='$err' u=$u m=$m");
}
{
    my ($err, $u, $m) = activate(cause => 'lease', busy => 1);
    ok($err =~ /stop the guests/ && $err =~ /target is busy/ && $m == 0,
        'still in use: not mounted again, and told what holds it') or diag("err='$err' u=$u m=$m");
}
for my $cause (qw(corruption manual none)) {
    my ($err, $u, $m) = activate(cause => $cause);
    ok($err =~ /has stopped on this node/ && $u == 0 && $m == 0, "stopped ($cause): needs a person, left alone")
        or diag("err='$err' u=$u m=$m");
}
{
    my ($err) = activate(cause => 'corruption');
    like($err, qr/fsck\.cetra --live/, 'damaged metadata points at fsck');
}

# The mountpoint of a stopped mount does not answer lookups (EIO), so it
# must still be recognised as mounted from its parent's resolved path.
{
    no warnings 'redefine';
    my $real = \&Cwd::realpath;
    local *Cwd::realpath = sub { $_[0] eq $scfg->{path} ? undef : $real->(@_) };
    is(PVE::Storage::Custom::CetraFSPlugin::cetrafs_mount_path($scfg), $real->($dir) . '/mnt',
        'a mountpoint that fails lookups resolves through its parent');
}

done_testing();
