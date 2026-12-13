#!/usr/bin/env bash
# Automatic OS updates must not restart the printer services (issue #60): the installer's
# needrestart drop-in is in place, and needrestart's own config, read with it as needrestart
# reads it, skips Klipper, Moonraker and the q2-* services but still restarts the others.
# Run by tests/host/run.sh as root, after the CI install and its re-run.
set -euo pipefail
conf=/etc/needrestart/conf.d/q2-offload.conf
fail() { echo "FAIL: $*"; exit 1; }

[ -f "$conf" ] || fail "${conf} not installed"
[ "$(stat -c %a "$conf")" = 644 ] || fail "${conf} is not 644"
cmp -s "$conf" /home/q2/q2-offload/host/needrestart/q2-offload.conf || fail "${conf} differs from the repo"

# needrestart itself, installed after the q2-offload install, as on a host where it comes later
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends needrestart >/dev/null
perl - /etc/needrestart/needrestart.conf <<'PL' || fail "needrestart would restart a printer service"
# needrestart's scope: what its config may use
our %nrconf = (verbosity => 0);
our $LOGPREF = '[test]';
sub set_verbosity {}
# As needrestart does: evaluate its config, which evaluates every conf.d/*.conf
eval do { local(@ARGV, $/) = $ARGV[0]; <> };
die "config error: $@" if $@;
sub restarts {
    my ($rc) = @_;
    foreach my $re (sort keys %{$nrconf{override_rc}}) {
        return $nrconf{override_rc}{$re} if $rc =~ /$re/;
    }
    return 1;
}
my $bad = 0;
foreach my $svc (qw(klipper.service moonraker.service q2-serial-bridge@main:7001.service
                    q2-serial-bridge@mmu:7003.service q2-link-watch.service q2-detect.service
                    q2-offload.service)) {
    if (restarts($svc)) { print "would restart $svc\n"; $bad = 1; }
}
foreach my $svc (qw(ssh.service nginx.service cron.service)) {
    unless (restarts($svc)) { print "would no longer restart $svc\n"; $bad = 1; }
}
exit $bad;
PL
echo "needrestart: printer services skipped, others still restarted"
