use strict;
use warnings;
use Test::More;
use App::Tissues::Time qw(epoch ago stamp);

my $now = epoch('2026-12-16T12:00:00Z');
is epoch('2026-12-16T13:00:00.000+0100'), $now, 'a time zone is taken into account';
is epoch('2026-12-16T12:00:00Z'), epoch('2026-12-16T12:00:00.123Z'), 'fractions are ignored';
is epoch('nonsense'), undef, 'undef when it cannot be read';

my %cases = (
	'2026-12-16T11:59:30Z' => 'just now',
	'2026-12-16T11:55:00Z' => '5 min ago',
	'2026-12-16T11:00:00Z' => '1 hour ago',
	'2026-12-16T09:00:00Z' => '3 hours ago',
	'2026-12-15T10:00:00Z' => 'yesterday',
	'2026-12-12T12:00:00Z' => '4 days ago',
	'2026-12-01T12:00:00Z' => '2 weeks ago',
	'2026-09-01T12:00:00Z' => '3 months ago',
	'2024-12-01T12:00:00Z' => '2 years ago',
);
is ago($_, $now), $cases{$_}, "$_ is $cases{$_}" for sort keys %cases;
is ago('2026-12-16T11:59:30Z', $now, 1), 'now', 'tiny: now';
is ago('2026-12-16T09:00:00Z', $now, 1), '3h', 'tiny: hours';
is ago('2026-12-15T10:00:00Z', $now, 1), '1d', 'tiny: yesterday is 1d';
is ago('2026-09-01T12:00:00Z', $now, 1), '3mo', 'tiny: months';
is ago(undef, $now), '', 'nothing for no time';
like stamp('2026-12-12T12:00:00Z', $now), qr/^2026-12-1[12] \d\d:\d\d, 4 days ago$/, 'stamp has both';

done_testing;
