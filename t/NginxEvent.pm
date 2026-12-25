package t::NginxEvent;

use strict;
use warnings;
use File::Temp qw(tempdir);
use IPC::Run qw(start timeout);
use Test::Nginx::Util ();

sub write_probe_main_config {
    my ($conf) = @_;
    print $conf "pid logs/nginx.pid;\n";

    # Match the worker credentials used by the Test::Nginx server.
    my $user = $Test::Nginx::Util::WorkerUser;
    $user = 'root' if !defined $user && $> == 0;
    print $conf "user $user;\n" if defined $user;
}

sub uses_epoll {
    my ($nginx) = @_;
    if ($ENV{TEST_NGINX_EVENT_TYPE}) {
        return $ENV{TEST_NGINX_EVENT_TYPE} eq 'epoll';
    }

    # nginx reports its default event method at startup, but omits it in -t mode.
    my $dir = tempdir(CLEANUP => 1, TMPDIR => 1);
    mkdir "$dir/logs" or die $!;
    open my $conf, '>', "$dir/nginx.conf" or die $!;
    write_probe_main_config($conf);
    print $conf <<'EOF';
daemon off;
master_process off;
error_log stderr notice;
events {}
EOF
    close $conf or die $!;

    my $log = '';
    my $probe = start [$nginx, '-p', "$dir/", '-c', 'nginx.conf'],
                      '2>', \$log, timeout(5);
    my $method;
    eval {
        while ($probe->pumpable) {
            $probe->pump;
            ($method) = $log =~ /using the "(\w+)" event method/;
            last if defined $method;
        }
    };
    my $err = $@;
    $probe->kill_kill(grace => 1);
    die "could not determine nginx event method: $err$log" unless defined $method;
    return $method eq 'epoll';
}

1;
