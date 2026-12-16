package App::Tissues::Time;
use strict;
use warnings;
use Exporter 'import';
use POSIX ();
use Time::Local qw(timegm);

our @EXPORT_OK = qw(epoch ago stamp);

# Seconds since 1970 for a tracker's time, such as 2026-12-09T10:00:00Z or
# 2026-12-09T10:00:00.000+0100. undef if it can't be read.
sub epoch {
	my ($t) = @_;
	my ($y, $mo, $d, $h, $mi, $s, $zone) = ($t // '') =~
		/^(\d{4})-(\d\d)-(\d\d)(?:[T ](\d\d):(\d\d)(?::(\d\d))?(?:\.\d+)?\s*(Z|[+-]\d\d:?\d\d)?)?/ or return;
	my $e = timegm($s // 0, $mi // 0, $h // 0, $d, $mo - 1, $y);
	if ($zone && $zone ne 'Z') {
		my ($sign, $zh, $zm) = $zone =~ /([+-])(\d\d):?(\d\d)/;
		$e -= ($sign eq '-' ? -1 : 1) * ($zh * 3600 + $zm * 60);
	}
	return $e;
}

# How long ago, in words: "just now", "5 min ago", "yesterday", "3 weeks ago".
# $tiny gives "now", "5m", "1d", "3w", "2mo", "1y".
sub ago {
	my ($t, $now, $tiny) = @_;
	my $e = epoch($t) // return '';
	my $s = ($now // time) - $e;
	return $tiny ? 'now' : 'just now' if $s < 60;
	my @units = ([ 'min', 60 ], [ 'hour', 3600 ], [ 'day', 86400 ], [ 'week', 7 * 86400 ], [ 'month', 30 * 86400 ], [ 'year', 365 * 86400 ]);
	my ($name, $size) = @{ $units[0] };
	for (@units) { ($name, $size) = @$_ if $s >= $_->[1] }
	my $n = int($s / $size);
	return $n . { min => 'm', hour => 'h', day => 'd', week => 'w', month => 'mo', year => 'y' }->{$name} if $tiny;
	return 'yesterday' if $name eq 'day' && $n == 1;
	return "$n $name" . ($n == 1 || $name eq 'min' ? '' : 's') . ' ago';
}

# The time in your own time zone, with how long ago: "2026-12-09 11:00, 3 days ago".
sub stamp {
	my ($t, $now) = @_;
	my $e = epoch($t) // return $t;
	return POSIX::strftime('%Y-%m-%d %H:%M', localtime $e) . ', ' . ago($t, $now);
}

1;
