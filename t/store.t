use strict;
use warnings;
use Test::More;
use File::Temp 'tempdir';
use App::Tissues::Store;

my $dir = tempdir(CLEANUP => 1);
local $ENV{XDG_CACHE_HOME} = "$dir/cache";
my $s = App::Tissues::Store->new(dir => "$dir/config");
ok(-e "$dir/config/config.yaml", 'writes a default config');
is_deeply([ map { $_->{type} } @{ $s->config->{trackers} } ], [ 'gitlab', 'github' ], 'which the YAML reader reads');

$s->add_view({ name => 'Bugs', tracker => 'gitlab', filter => 'label:bug' });
my $item = { tracker => 'gitlab', project => 'grp/proj', id => 'x1', ref => '#1', title => 'One' };
ok($s->toggle_star($item), 'stars an item');
$s->set(group => 'status');

my $again = App::Tissues::Store->new(dir => "$dir/config");
is_deeply([ map { $_->{name} } $again->views ], ['Bugs'], 'views are kept');
ok($again->is_starred($item), 'stars are kept');
is($again->get('group'), 'status', 'settings are kept');
ok(!$again->toggle_star($item), 'unstars an item');

$s->cache('key', [ { id => 1 } ], 123);
is_deeply($s->cached('key'), { loaded => 123, items => [ { id => 1 } ] }, 'caches a list');
ok(!defined $s->cached('other'), 'nothing for an unknown list');

done_testing;
