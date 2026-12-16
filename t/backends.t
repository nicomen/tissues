use strict;
use warnings;
use Test::More;
use App::Tissues::Filter 'parse';
use App::Tissues::Backend::GitLab;
use App::Tissues::Backend::GitHub;
use App::Tissues::Backend::Jira;

my $f = parse('label:bug -label:wontfix milestone:none assignee:alice crash');

subtest GitLab => sub {
	my $b = App::Tissues::Backend::GitLab->new(name => 'gl', host => 'gitlab.example.com', project => 'grp/proj');
	is_deeply($b->filter_args($f), {
		state => 'opened', labelName => ['bug'], not => { labelName => ['wontfix'] },
		milestoneWildcardId => 'NONE', assigneeUsernames => ['alice'], search => 'crash',
	}, 'query arguments');
	is_deeply($b->filter_args(parse('#5')), { iid => '5', state => 'all' }, 'a number, open or closed');
	is($b->web_url($f), 'https://gitlab.example.com/grp/proj/-/issues?state=opened&label_name%5B%5D=bug'
		. '&not%5Blabel_name%5D%5B%5D=wontfix&milestone_title=None&assignee_username%5B%5D=alice&search=crash', 'web page');
	is($b->web_url(parse('#5')), 'https://gitlab.example.com/grp/proj/-/issues/5', 'web page of a number');
};

subtest GitHub => sub {
	my $b = App::Tissues::Backend::GitHub->new(name => 'gh', project => 'owner/repo');
	is($b->query($f), 'is:issue repo:owner/repo is:open label:bug -label:wontfix no:milestone assignee:alice crash', 'search query');
	like($b->web_url($f), qr{^https://github\.com/owner/repo/issues\?q=is%3Aissue%20}, 'web page');
};

subtest Jira => sub {
	my $b = App::Tissues::Backend::Jira->new(name => 'j', url => 'https://x.atlassian.net', project => 'ABC');
	is($b->jql($f), 'project = "ABC" AND statusCategory != Done AND labels = "bug" AND (labels is EMPTY OR labels != "wontfix")'
		. ' AND fixVersion is EMPTY AND assignee in ("alice") AND text ~ "crash" ORDER BY updated DESC', 'JQL');
	is($b->jql(parse('12')), 'key = "ABC-12" ORDER BY updated DESC', 'a number in the project');
	is($b->jql(parse('XYZ-3')), 'key = "XYZ-3" ORDER BY updated DESC', 'a key in another project');
};

subtest 'GitLab items' => sub {
	my $b = App::Tissues::Backend::GitLab->new(name => 'gl', host => 'gitlab.example.com', project => 'grp/proj');
	my $item = $b->issue_item({
		id => 'gid://gitlab/Issue/7', iid => '3', title => 'Crash', webUrl => 'https://x/3', state => 'opened',
		updatedAt => '2026-01-02T03:04:05Z', reference => 'grp/proj#3',
		status => undef, milestone => { id => 'm1', title => 'v2' },
		assignees => { nodes => [ { id => 'u1', username => 'alice' } ] },
		labels => { nodes => [ { id => 'l1', title => 'bug', color => '#FF0000' }, { id => 'l2', title => 'status::QA' } ] },
	});
	is($item->{id}, 'gid://gitlab/WorkItem/7', 'issue ids become work item ids');
	is($item->{status}, 'qa', 'a status:: label gives the status');
	is_deeply($item->{labels}, [ 'bug', 'status::QA' ], 'labels');
	is_deeply($item->{label_colours}, { bug => '#ff0000' }, 'label colours');
	is($item->{project}, 'grp/proj', 'project from the reference');
};

done_testing;
