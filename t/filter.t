use strict;
use warnings;
use Test::More;
use App::Tissues::Filter qw(parse format_filter);

is_deeply(parse('label:bug -label:wontfix milestone:"v2.0 beta" crash on start'),
	{ label => ['bug'], not_label => ['wontfix'], milestone => 'v2.0 beta', search => 'crash on start' },
	'keys, negation, quotes and free text');
is_deeply(parse('state:open assignee:alice a:bob'), { state => 'opened', assignee => [ 'alice', 'bob' ] },
	'aliases, several values, open means opened');
is_deeply(parse('-milestone:v1 status:qa'), { not_milestone => 'v1', status => 'qa' }, 'a negated milestone');

is_deeply(parse($_), { number => '2037' }, "$_ is a number") for '2037', '#2037', ' #2037 ';
is_deeply(parse('ABC-12'), { number => 'ABC-12' }, 'a Jira key');
is_deeply(parse('group/project#12'), { project => 'group/project', number => '12' }, 'a number in a project');

for my $text ('milestone:"v2.0 beta" label:bug -label:wontfix crash on start', '#2037', 'project:group/project #12',
	'state:opened assignee:alice assignee:bob') {
	is(format_filter(parse($text)), $text, "round trip: $text");
}

done_testing;
