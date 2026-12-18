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
	is($item->{kind}, 'issue', 'kind');
};

# A GitLab backend that answers from @answers and keeps what it was asked.
sub fake_gitlab {
	my (@answers) = @_;
	my @asked;
	my $b = App::Tissues::Backend::GitLab->new(name => 'gl', host => 'gitlab.example.com', project => 'grp/proj',
		run => sub { my ($input, @cmd) = @_; push @asked, { input => $input, cmd => \@cmd }; shift @answers });
	$b->{kind}{'grp/proj'} = 'project';
	$b->{me} = 'me_user';
	return ($b, \@asked);
}

subtest 'GitLab merge requests' => sub {
	my ($b, $asked) = fake_gitlab({ data => { project => { mergeRequests => {
		pageInfo => { hasNextPage => JSON::PP::false },
		nodes => [ {
			id => 'gid://gitlab/MergeRequest/9', iid => '12', title => 'Fix it', webUrl => 'https://x/12',
			state => 'opened', draft => JSON::PP::true, updatedAt => 'u', createdAt => 'c', reference => 'grp/proj!12',
			sourceBranch => 'fix', targetBranch => 'main', author => { username => 'bob' }, milestone => undef,
			assignees => { nodes => [ { id => 'u1', username => 'alice' } ] },
			reviewers => { nodes => [ { id => 'u2', username => 'carol' } ] },
			labels => { nodes => [ { id => 'l1', title => 'bug', color => '#FF0000' } ] },
			headPipeline => { id => 'gid://gitlab/Ci::Pipeline/77', status => 'RUNNING', path => '/grp/proj/-/pipelines/77' },
			approved => JSON::PP::false, approvalsLeft => 1, approvedBy => { nodes => [] }, detailedMergeStatus => 'DRAFT_STATUS',
		} ],
	} } } });
	my @pages;
	my $items = $b->search(parse('type:mr reviewer:me draft:no target:main label:bug'), sub { push @pages, $_[0] });
	my $req = JSON::PP->new->decode($asked->[0]{input});
	like($req->{query}, qr/mergeRequests\(sort: \$sort, after: \$after, first: 100, draft: \$draft/, 'asks for merge requests');
	is_deeply({ map { $_ => $req->{variables}{$_} } qw(state reviewerUsername targetBranches labelName sort) },
		{ state => 'opened', reviewerUsername => 'me_user', targetBranches => ['main'], labelName => ['bug'], sort => 'UPDATED_DESC' },
		'filter arguments');
	ok(!$req->{variables}{draft}, 'draft:no');
	is(scalar @pages, 1, 'pages handed on');
	my $mr = $items->[0];
	is_deeply({ map { $_ => $mr->{$_} } qw(kind ref number project state status author branch target approved approvals approvals_left mergeable) },
		{ kind => 'mr', ref => '!12', number => '12', project => 'grp/proj', state => 'opened', status => 'draft', author => 'bob',
		branch => 'fix', target => 'main', approved => 0, approvals => 0, approvals_left => 1, mergeable => 0 }, 'item');
	is_deeply($mr->{reviewers}, ['carol'], 'reviewers');
	is_deeply($mr->{pipeline}, { id => 77, status => 'running', url => 'https://gitlab.example.com/grp/proj/-/pipelines/77', project => 'grp/proj' }, 'pipeline');
	is($b->web_url(parse('type:mr reviewer:none draft:yes')),
		'https://gitlab.example.com/grp/proj/-/merge_requests?state=opened&reviewer_id=None&draft=yes', 'web page');
};

subtest 'GitLab merge request actions' => sub {
	my ($b, $asked) = fake_gitlab(({ data => { x => { errors => [] } } }) x 2, {}, {});
	my $mr = { kind => 'mr', id => 'gid://gitlab/MergeRequest/9', number => '12', project => 'grp/proj', ref => '!12' };
	$b->set_reviewers($mr, [ { id => 'u2', name => 'carol' } ]);
	my $req = JSON::PP->new->decode($asked->[0]{input});
	like($req->{query}, qr/mergeRequestSetReviewers\(input/, 'reviewers mutation');
	is_deeply($req->{variables}{input}, { projectPath => 'grp/proj', iid => '12', reviewerUsernames => ['carol'], operationMode => 'REPLACE' }, 'reviewers input');
	$b->set_state($mr, 'close');
	like($asked->[1]{input}, qr/"state":"CLOSED"/, 'closes through mergeRequestUpdate');
	$b->approve($mr);
	is_deeply($asked->[2]{cmd}, [ qw(glab api --hostname gitlab.example.com -X POST projects/grp%2Fproj/merge_requests/12/approve) ], 'approve');
	$b->merge($mr, when_pipeline_succeeds => 1, squash => 1);
	is_deeply(JSON::PP->new->decode($asked->[3]{input}), { auto_merge => JSON::PP::true, merge_when_pipeline_succeeds => JSON::PP::true, squash => JSON::PP::true }, 'merge body');
	is($asked->[3]{cmd}[5], 'PUT', 'merge is a PUT');
	is_deeply($b->statuses($mr), [], 'merge requests have no statuses');
};

subtest 'GitLab pipelines' => sub {
	my $node = { id => 'gid://gitlab/Ci::Pipeline/77', status => 'WAITING_FOR_RESOURCE', ref => 'main', commitTitle => "Fix\n\nmore",
		sha => '0123456789abcdef', source => 'push', duration => 30, createdAt => 'c', updatedAt => 'u',
		path => '/grp/proj/-/pipelines/77', user => { username => 'bob' }, project => { fullPath => 'grp/proj' } };
	my ($b, $asked) = fake_gitlab({ data => { project => { pipelines => { pageInfo => {}, nodes => [ $node ] } } } },
		{ data => { project => { pipelines => { count => 5 } } } });
	my $items = $b->search(parse('type:pipeline status:failed branch:main author:me'));
	my $req = JSON::PP->new->decode($asked->[0]{input});
	is_deeply($req->{variables}, { path => 'grp/proj', status => 'FAILED', ref => 'main', username => 'me_user' }, 'filter arguments');
	unlike($req->{query}, qr/sort/, 'pipelines are not sorted');
	is_deeply($items->[0], { kind => 'pipeline', id => 77, number => 77, ref => '#77', title => 'Fix',
		url => 'https://gitlab.example.com/grp/proj/-/pipelines/77', project => 'grp/proj', status => 'pending', state => 'pending',
		branch => 'main', author => 'bob', updated => 'u', created => 'c', duration => 30, source => 'push', sha => '01234567',
		labels => [], label_colours => {}, assignees => [] }, 'item');
	is($b->count({ type => 'pipeline' }), 5, 'count');
	like($asked->[1]{input}, qr/\{ pipelines \{ count \} \}/, 'a count without arguments');
	$b->{kind}{grp} = 'group';
	eval { $b->search(parse('type:pipeline project:grp')) };
	like($@, qr/per project/, 'a group is refused');
	is($b->web_url(parse('type:pipeline status:failed branch:main')),
		'https://gitlab.example.com/grp/proj/-/pipelines?status=failed&ref=main', 'web page');
};

subtest 'GitLab jobs and logs' => sub {
	my $job = sub { my ($id, $name, %x) = @_; { id => "gid://gitlab/Ci::Build/$id", name => $name, status => 'SUCCESS',
		duration => 5, startedAt => 's', webPath => "/grp/proj/-/jobs/$id", allowFailure => JSON::PP::false,
		retried => JSON::PP::false, retryable => JSON::PP::true, cancelable => JSON::PP::false, playable => JSON::PP::false, %x } };
	my ($b, $asked) = fake_gitlab({ data => { project => { pipeline => { stages => { nodes => [
		{ name => 'test', jobs => { nodes => [ $job->(1, 'old', retried => JSON::PP::true), $job->(2, 'unit') ] } },
		{ name => 'deploy', jobs => { nodes => [ $job->(3, 'prod', status => 'MANUAL', playable => JSON::PP::true) ] } },
	] } } } } }, "\e[0Ksection_start:1:build\r\e[0K\e[32;1mBuilding\e[0m\nDownloading 10%\rDownloading 100%\r\nsection_end:2:build\r\e[0Kdone\n");
	my $jobs = $b->jobs({ kind => 'pipeline', id => 77, project => 'grp/proj' });
	like($asked->[0]{input}, qr{"id":"gid://gitlab/Ci::Pipeline/77"}, 'asks for the pipeline');
	is_deeply([ map { "$_->{stage}/$_->{name}" } @$jobs ], [ 'test/unit', 'deploy/prod' ], 'stages in order, retried jobs left out');
	is_deeply($jobs->[1], { id => 3, name => 'prod', stage => 'deploy', status => 'manual', duration => 5, started => 's',
		url => 'https://gitlab.example.com/grp/proj/-/jobs/3', allow_failure => 0, can_retry => 1, can_cancel => 0, can_play => 1 }, 'job');
	is($b->job_log($jobs->[0], { project => 'grp/proj' }), "Building\nDownloading 100%\ndone\n", 'log made readable');
	is_deeply($asked->[1]{cmd}, [ qw(glab api --hostname gitlab.example.com -X GET projects/grp%2Fproj/jobs/2/trace) ], 'log request');
};

subtest 'log timestamps from newer GitLab runners' => sub {
	my $log = "2026-12-16T01:05:14.425970Z 00O\n2026-12-16T01:05:14.426733Z 00O+Running after_script\n"
		. "2026-12-16T01:05:15.308355Z 01O Running after script...\nplain line\n";
	is(App::Tissues::Backend->new->clean_log($log), "Running after_script\nRunning after script...\nplain line\n", 'times and streams removed');
};

subtest 'Jira subtasks' => sub {
	my $st = sub { { key => $_[0], fields => { summary => "Sub $_[0]", status => { name => $_[1], statusCategory => { key => $_[2] } } } } };
	my @asked;
	my %answer = (
		'POST 2/search' => { total => 3, issues => [
			{ key => 'ABC-1', fields => { summary => 'Parent', project => { key => 'ABC' }, status => { name => 'Open', statusCategory => { key => 'new' } },
				subtasks => [ $st->('ABC-2', 'Done', 'done'), $st->('ABC-3', 'Open', 'new') ] } },
			{ key => 'ABC-2', fields => { summary => 'Sub ABC-2', project => { key => 'ABC' }, status => { name => 'Done', statusCategory => { key => 'done' } },
				parent => { key => 'ABC-1', fields => { summary => 'Parent' } } } },
			{ key => 'ABC-4', fields => { summary => 'Alone', project => { key => 'ABC' }, status => { name => 'Open', statusCategory => { key => 'new' } } } },
		] },
		'GET 2/issue/ABC-1' => { key => 'ABC-1', fields => { summary => 'Parent', project => { key => 'ABC' },
			status => { name => 'Open', statusCategory => { key => 'new' } }, subtasks => [ $st->('ABC-2', 'Done', 'done'), $st->('ABC-3', 'Open', 'new') ] } },
		'GET 2/issue/ABC-2' => { key => 'ABC-2', fields => { summary => 'Sub ABC-2', project => { key => 'ABC' },
			status => { name => 'Done', statusCategory => { key => 'done' } }, parent => { key => 'ABC-1', fields => { summary => 'Parent' } } } },
	);
	my $b = App::Tissues::Backend::Jira->new(name => 'j', url => 'https://jira.example.com', project => 'ABC',
		run => sub { my ($m, $path, $body) = @_; push @asked, [ $m, $path, $body ]; $path =~ s/\?.*//;
			$path eq '2/search' && $body->{jql} =~ /^parent/ ? { issues => [] } : $answer{"$m $path"} });
	my $items = $b->search(parse(''));
	is(scalar @asked, 1, 'one request for the list');
	ok((grep { $_ eq 'subtasks' } @{ $asked[0][2]{fields} }) && (grep { $_ eq 'parent' } @{ $asked[0][2]{fields} }), 'asks for parent and subtasks');
	is_deeply($items->[0]{subtasks}, { done => 1, total => 2 }, 'subtask count');
	ok(!$items->[0]{parent}, 'a parent has no parent');
	is_deeply($items->[1]{parent}, { id => 'ABC-1', ref => 'ABC-1', project => 'ABC' }, 'parent of a subtask');
	ok(!exists $items->[2]{parent} && !exists $items->[2]{subtasks}, 'an issue with neither');
	my $d = $b->item($items->[0]);
	is_deeply($d->{subtasks}, [
		{ kind => 'issue', id => 'ABC-2', ref => 'ABC-2', project => 'ABC', title => 'Sub ABC-2', state => 'closed', status => 'done',
			assignees => [], labels => [], milestone => undef, updated => undef, url => 'https://jira.example.com/browse/ABC-2' },
		{ kind => 'issue', id => 'ABC-3', ref => 'ABC-3', project => 'ABC', title => 'Sub ABC-3', state => 'opened', status => 'open',
			assignees => [], labels => [], milestone => undef, updated => undef, url => 'https://jira.example.com/browse/ABC-3' },
	], 'detail lists the subtasks');
	is(scalar @asked, 2, 'no search when the issue lists its subtasks');
	$d = $b->item($items->[1]);
	is_deeply($d->{parent}, { id => 'ABC-1', ref => 'ABC-1', project => 'ABC', title => 'Parent' }, 'detail parent with its title');
	is_deeply($d->{subtasks}, [], 'no subtasks');
	is($asked[-1][2]{jql}, 'parent = "ABC-2" ORDER BY key ASC', 'looks for child issues by parent');
};

subtest 'GitLab parents and subtasks' => sub {
	my $issue = sub { my ($iid, $has) = @_; { id => "gid://gitlab/Issue/$iid", iid => $iid, title => "T$iid", webUrl => "https://x/$iid",
		state => 'opened', updatedAt => 'u', reference => "grp/proj#$iid", hasParent => $has ? JSON::PP::true : JSON::PP::false,
		status => undef, milestone => undef, assignees => { nodes => [] }, labels => { nodes => [] } } };
	my $page = { data => { project => { issues => { pageInfo => {}, nodes => [ $issue->(3, 1), $issue->(2, 0) ] } } } };
	my $parents = { data => { p0 => { workItems => { nodes => [ { iid => '3', widgets => [ {}, { parent => {
		id => 'gid://gitlab/WorkItem/2', iid => '2', title => 'T2', workItemType => { name => 'Issue' }, namespace => { fullPath => 'grp/proj' },
		widgets => [ {}, { children => { count => 2, nodes => [ { state => 'CLOSED' }, { state => 'OPEN' } ] } } ] } } ] } ] } } } };
	my ($b, $asked) = fake_gitlab($page, $parents);
	my $items = $b->search(parse(''));
	is(scalar @$asked, 2, 'one more request for the parents');
	like(JSON::PP->new->decode($asked->[1]{input})->{query}, qr/p0: project\(fullPath: "grp\/proj"\) \{ workItems\(iids: \["3"\]/, 'asks only for issues with a parent');
	is_deeply($items->[0]{parent}, { id => 'gid://gitlab/WorkItem/2', ref => '#2', project => 'grp/proj', title => 'T2',
		subtasks => { done => 1, total => 2 } }, 'parent');
	is_deeply($items->[1]{subtasks}, { done => 1, total => 2 }, 'the parent on the page gets the count');
	ok(!exists $items->[0]{_has_parent} && !exists $items->[1]{parent}, 'no parent, no leftovers');
	($b, $asked) = fake_gitlab({ data => { project => { issues => { pageInfo => {}, nodes => [ $issue->(2, 0) ] } } } });
	$b->search(parse(''));
	is(scalar @$asked, 1, 'no parents, no more requests');
};

subtest 'Jira inbox and history' => sub {
	my $hist = sub { my ($who, $when, @items) = @_; { author => { displayName => $who }, created => $when, items => \@items } };
	my $issue = { key => 'ABC-1', fields => { summary => 'Crash', project => { key => 'ABC' }, updated => '2026-12-15T10:00:00.000+0100',
		status => { name => 'In Progress', statusCategory => { key => 'indeterminate' } } },
		changelog => { histories => [
			$hist->('bob', '2026-12-15T10:00:00.000+0100', { field => 'status', fromString => 'Open', toString => 'In Progress' }),
			$hist->('alice', '2026-12-14T09:00:00.000+0100',
				{ field => 'assignee', toString => 'Bob' }, { field => 'labels', fromString => 'wip', toString => 'bug ui' },
				{ field => 'summary', fromString => 'a', toString => 'b' }, { field => 'Rank', toString => 'Ranked higher' },
				{ field => 'Fix Version', toString => 'v2' }, { field => 'Story Points', fromString => '3' }),
		] } };
	my @asked;
	my $b = App::Tissues::Backend::Jira->new(name => 'j', url => 'https://jira.example.com', project => 'ABC',
		run => sub { my ($m, $path, $body) = @_; push @asked, [ $m, $path, $body ];
			$path eq "2/search" ? ($body->{jql} =~ /^parent/ ? { issues => [] } : $body->{maxResults} ? { issues => [ $issue ] } : { total => 4 }) : $issue });
	my $in = $b->inbox('2026-12-10T08:00:00Z');
	is(scalar @asked, 1, 'one request for the inbox');
	is($asked[0][2]{jql}, '(watcher = currentUser() OR assignee = currentUser() OR reporter = currentUser())'
		. ' AND updated >= "2026-12-09" ORDER BY updated DESC', 'inbox JQL from the day before $since');
	is_deeply($asked[0][2]{expand}, ['changelog'], 'with the changelog');
	like($b->inbox_jql, qr/updated >= -7d /, 'the last week without $since');
	my $e = $in->[0];
	is_deeply({ map { $_ => $e->{$_} } qw(id action author created body unread) },
		{ id => 'ABC-1@2026-12-15T10:00:00.000+0100', action => 'set status to In Progress', author => 'bob',
		created => '2026-12-15T10:00:00.000+0100', body => undef, unread => 1 }, 'entry from the last change');
	is_deeply({ map { $_ => $e->{target}{$_} } qw(kind id ref project title) },
		{ kind => 'issue', id => 'ABC-1', ref => 'ABC-1', project => 'ABC', title => 'Crash' }, 'target is an item');
	is($b->inbox_count, 4, 'inbox count');
	is_deeply($asked[1][2], { jql => $b->inbox_jql =~ s/ ORDER BY.*//r, maxResults => 0 }, 'counted over the last week, without issues');
	ok(!defined $b->mark_done($e) && !defined $b->mark_all_done, 'nothing to mark');
	is(scalar @asked, 2, 'marking asks nothing');
	my $d = $b->item($e->{target});
	like($asked[2][1], qr/^2\/issue\/ABC-1\?.*&expand=changelog$/, 'history comes with the detail');
	is_deeply($d->{history}, [
		map({ { author => 'alice', created => '2026-12-14T09:00:00.000+0100', text => $_ } }
			'assigned to Bob', 'added label bug', 'added label ui', 'removed label wip', 'changed the summary',
			'set fix version v2', 'cleared story points'),
		{ author => 'bob', created => '2026-12-15T10:00:00.000+0100', text => 'set status to In Progress' },
	], 'history oldest first');
	is_deeply($d->{comments}, [], 'comments stay comments');
};

subtest 'GitLab inbox' => sub {
	my @todos = (
		{ id => 'gid://gitlab/Todo/3', action => 'mentioned', body => 'Look @me_user', createdAt => '2026-12-02T10:00:00Z',
			targetType => 'ISSUE', targetUrl => 'https://x/5#note_1', author => { username => 'bob' },
			target => { id => 'gid://gitlab/Issue/50', iid => '5', title => 'Crash', webUrl => 'https://x/5', state => 'opened', reference => 'grp/proj#5' } },
		{ id => 'gid://gitlab/Todo/2', action => 'review_requested', body => 'Fix it', createdAt => '2026-12-01T10:00:00Z',
			targetType => 'MERGEREQUEST', targetUrl => 'https://x/12', author => { username => 'carol' },
			target => { id => 'gid://gitlab/MergeRequest/9', iid => '12', title => 'Fix it', webUrl => 'https://x/12', state => 'opened', reference => 'grp/proj!12' } },
		{ id => 'gid://gitlab/Todo/1', action => 'some_new_thing', body => 'abc', createdAt => '2026-11-30T10:00:00Z',
			targetType => 'COMMIT', targetUrl => 'https://x/c', author => undef, target => { name => 'abc', webUrl => 'https://x/c' } },
	);
	my ($b, $asked) = fake_gitlab({ data => { currentUser => { todos => { nodes => \@todos } } } },
		{ data => { currentUser => { todos => { count => 3 } } } },
		({ data => { x => { errors => [] } } }) x 2);
	my $in = $b->inbox('2026-11-01T00:00:00Z');
	like(JSON::PP->new->decode($asked->[0]{input})->{query}, qr/todos\(state: pending, isSnoozed: false, sort: CREATED_DESC, first: 100\)/, 'asks for pending to-dos');
	is_deeply($in->[0], { id => 'gid://gitlab/Todo/3', action => 'mentioned you', author => 'bob', created => '2026-12-02T10:00:00Z',
		body => 'Look @me_user', unread => 1, target => { kind => 'issue', id => 'gid://gitlab/WorkItem/50', ref => '#5', project => 'grp/proj',
		title => 'Crash', url => 'https://x/5', state => 'opened' } }, 'a mention on an issue');
	is_deeply($in->[1]{target}, { kind => 'mr', id => 'gid://gitlab/MergeRequest/9', number => '12', ref => '!12', project => 'grp/proj',
		title => 'Fix it', url => 'https://x/12', state => 'opened' }, 'a merge request target');
	is($in->[1]{action}, 'asked for your review', 'review request');
	ok(!defined $in->[1]{body}, 'a body that is only the title is left out');
	is_deeply([ @{ $in->[2] }{qw(action author)} ], [ 'some new thing', undef ], 'other actions in words');
	is_deeply($in->[2]{target}, { kind => 'commit', title => 'abc', url => 'https://x/c', state => undef }, 'other targets');
	is($b->inbox_count, 3, 'count');
	like($asked->[1]{input}, qr/todos\(state: pending, isSnoozed: false\) \{ count \}/, 'count asks only for the count');
	$b->mark_done($in->[0]);
	my $req = JSON::PP->new->decode($asked->[2]{input});
	like($req->{query}, qr/todoMarkDone\(input: \$input\)/, 'mark one done');
	is_deeply($req->{variables}{input}, { id => 'gid://gitlab/Todo/3' }, 'by its id');
	$b->mark_all_done;
	like($asked->[3]{input}, qr/todosMarkAllDone\(input/, 'mark all done');
	is(scalar @$asked, 4, 'one request each');
};

subtest 'GitLab history' => sub {
	my $note = sub { my ($system, $body, $html, $who, $at) = @_; { notes => { nodes => [ { system => $system ? JSON::PP::true : JSON::PP::false,
		body => $body, bodyHtml => $html, author => { username => $who }, createdAt => $at } ] } } };
	my $issue = { id => 'gid://gitlab/WorkItem/50', iid => '5', title => 'Crash', webUrl => 'https://x/5', state => 'OPEN', updatedAt => 'u',
		namespace => { fullPath => 'grp/proj' }, author => { username => 'bob' }, createdAt => 'c',
		workItemType => { widgetDefinitions => [] },
		widgets => [ { description => 'd' },
			{ discussions => { nodes => [ $note->(0, 'A comment', undef, 'bob', 't1') ] },
			  history => { nodes => [
				$note->(1, 'changed milestone to /grp%"v 2"', undef, 'alice', 't4'),
				$note->(1, 'added ~1066 label', '<p dir="auto">added <span class="gl-label"><a href="/x"><span class="gl-label-text" style="background-color: #D9534F">bug</span></a></span> label</p>', 'alice', 't3'),
				$note->(1, 'assigned to @carol', undef, 'alice', 't2'),
			] } } ] };
	my $mr = { id => 'gid://gitlab/MergeRequest/9', iid => '12', title => 'Fix it', webUrl => 'https://x/12', state => 'opened', reference => 'grp/proj!12',
		assignees => { nodes => [] }, reviewers => { nodes => [] }, labels => { nodes => [] }, approvedBy => { nodes => [] },
		discussions => { nodes => [
			$note->(1, "added 2 commits\n\n<ul><li>abc - x</li></ul>", '<p>added 2 commits</p>&#x000A;<ul><li>abc</li></ul>', 'bob', 't1'),
			$note->(0, 'Looks good', undef, 'carol', 't2'),
			$note->(1, 'marked this merge request as **ready**', undef, 'bob', 't3'),
			$note->(1, 'changed title from **a** to **b**', undef, 'bob', 't4'),
			$note->(1, 'mentioned in merge request other!3', undef, 'bob', 't5'),
		] } };
	my $closed = { id => 'gid://gitlab/WorkItem/51', iid => '6', title => 'Old', webUrl => 'https://x/6', state => 'OPEN', updatedAt => 'u',
		namespace => { fullPath => 'grp/proj' }, author => { username => 'bob' }, createdAt => 'c',
		workItemType => { widgetDefinitions => [] },
		widgets => [ { description => 'd' }, { discussions => { nodes => [] },
			history => { nodes => [ $note->(1, 'closed', undef, 'alice', '2026-01-01T10:00:00Z') ] } } ] };
	my $by = sub { { state => $_[0], user => { username => $_[1] }, created_at => $_[2], source_commit => $_[3] } };
	my ($b, $asked) = fake_gitlab({ data => { workItem => $issue } }, { data => { project => { mergeRequest => $mr } } },
		[ $by->('merged', 'bob', '2026-01-02T00:00:00Z') ],
		{ data => { workItem => $closed } },
		[ $by->('closed', 'alice', '2026-01-01T11:00:30+01:00'), $by->('reopened', 'bob', '2026-01-03T00:00:00Z'), $by->('closed', 'bob', '2026-01-04T00:00:00Z', 'abcdef1234567') ]);
	my $d = $b->item({ kind => 'issue', id => 'gid://gitlab/WorkItem/50', ref => '#5' });
	my $q = JSON::PP->new->decode($asked->[0]{input})->{query};
	like($q, qr/discussions\(first: 100, filter: ONLY_COMMENTS\)/, 'comments asked for as before');
	like($q, qr/history: discussions\(first: 100, filter: ONLY_ACTIVITY, sort: CREATED_DESC\)/, 'history in the same request');
	is_deeply($d->{comments}, [ { author => 'bob', created => 't1', body => 'A comment' } ], 'comments unchanged');
	is_deeply($d->{history}, [
		{ author => 'alice', created => 't2', text => 'assigned to carol' },
		{ author => 'alice', created => 't3', text => 'added bug label', labels => [ [ 'bug', '#d9534f' ] ] },
		{ author => 'alice', created => 't4', text => 'changed milestone to v 2' },
	], 'history oldest first, label names from the HTML');
	$d = $b->item({ kind => 'mr', project => 'grp/proj', number => '12', ref => '!12' });
	is(scalar @$asked, 3, 'the merge request asks for its state events too');
	like(join(' ', @{ $asked->[2]{cmd} }), qr{merge_requests/12/resource_state_events}, 'from REST');
	is_deeply($d->{comments}, [ { author => 'carol', created => 't2', body => 'Looks good' } ], 'merge request comments');
	is_deeply([ map { $_->{text} } @{ $d->{history} } ],
		[ 'added 2 commits', 'marked as ready', 'changed the title', 'mentioned in other!3', 'merged' ], 'merge request history');
	$d = $b->item({ kind => 'issue', id => 'gid://gitlab/WorkItem/51', ref => '#6', number => 6, project => 'grp/proj' });
	is_deeply([ map { "$_->{author} $_->{text}" } @{ $d->{history} } ],
		[ 'alice closed', 'bob reopened', 'bob closed via commit abcdef12' ], 'closes and reopens join the history, once each');
};

done_testing;
