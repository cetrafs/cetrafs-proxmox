#!/usr/bin/perl

# Concurrent activations of one storage mount it once (issue 19): the
# "is it mounted?" check and the mount run under a per-storage lock, and a
# second activation that arrives while a slow mount is running gives up
# with a clear message instead of starting its own.

use strict;
use warnings;

use File::Temp qw(tempdir);
use POSIX qw(_exit);
use Test::More;
use Time::HiRes qw(sleep);

use PVE::Storage;
use PVE::Storage::Custom::CetraFSPlugin;

my $plugin = 'PVE::Storage::Custom::CetraFSPlugin';
my $dir = tempdir(CLEANUP => 1);
my $mounted = "$dir/mounted";   # stands for /proc/mounts
my $calls = "$dir/calls";       # one line per mount started

{
    no warnings 'redefine';
    *PVE::Storage::Custom::CetraFSPlugin::cetrafs_mount_lockfile = sub { "$dir/lock" };
    *PVE::Storage::Custom::CetraFSPlugin::cetrafs_is_mounted = sub { -e $mounted ? 1 : 0 };
    *PVE::Storage::Custom::CetraFSPlugin::cetrafs_mount = sub {
        open(my $fh, '>>', $calls) or die; print $fh "$$\n"; close($fh);
        sleep($ENV{SLOW_MOUNT} // 0);
        open($fh, '>', $mounted) or die; close($fh);
    };
    *PVE::Storage::Plugin::activate_storage = sub { };
}

my $scfg = { type => 'cetrafs', path => "$dir/mnt", 'cetrafs-device' => '/dev/null' };
mkdir($scfg->{path});

sub run_parallel {
    my ($n) = @_;
    my @kids;
    for (1 .. $n) {
        my $pid = fork() // die;
        if (!$pid) {
            my $ok = eval { $plugin->activate_storage('s1', $scfg, {}); 1 };
            my $msg = $ok ? 'ok' : $@;
            open(my $fh, '>>', "$dir/results") or _exit(2); print $fh $msg =~ s/\n/ /gr, "\n"; close($fh);
            _exit(0);
        }
        push @kids, $pid;
        sleep(0.1);
    }
    waitpid($_, 0) for @kids;
    open(my $fh, '<', "$dir/results") or die; my @r = <$fh>; close($fh);
    open($fh, '<', $calls) or die; my @c = <$fh>; close($fh);
    unlink("$dir/results", $calls, $mounted);
    return (scalar(@c), @r);
}

# A mount that is quick next to the lock wait: every caller waits for the
# first one, sees the storage mounted, and does not mount again.
{
    local $ENV{SLOW_MOUNT} = 1;
    my ($n, @r) = run_parallel(4);
    is($n, 1, 'four concurrent activations mount once');
    is(scalar(grep { /^ok/ } @r), 4, 'and all four succeed');
}

# A mount slower than the lock wait (the 2-minute watch after an unclean
# shutdown): the late callers fail with a message that says why.
{
    my $wait = $plugin->can('MOUNT_LOCK_WAIT') ? $plugin->MOUNT_LOCK_WAIT : 5;
    local $ENV{SLOW_MOUNT} = $wait + 3;
    my ($n, @r) = run_parallel(3);
    is($n, 1, 'activations during a slow mount do not start their own');
    is(scalar(grep { /^ok/ } @r), 1, 'the first one succeeds');
    is(scalar(grep { /still being mounted on this node/ } @r), 2, 'the others say a mount is in progress');
}

done_testing();
