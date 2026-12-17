use strict;
use warnings;
use Test::More;
use JSON::PP;
use App::Tissues::Filter 'parse';
use App::Tissues::Backend::GitHub;

# A backend whose `gh api` calls are answered by %answer (path regex => answer)
# and written to @calls as [method, path, body].
my @calls;
sub backend {
	my (%answer) = @_;
	my $b = App::Tissues::Backend::GitHub->new(name => 'gh', project => 'owner/repo', me => 'alice');
	my $json = JSON::PP->new->canonical;
	$b->{run} = sub {
		my ($input, @cmd) = @_;
		my ($method, $path) = @cmd[5, 6];
		push @calls, [ $method, $path, $input ne '' ? $json->decode($input) : undef ];
		for my $re (keys %answer) {
			next if $path !~ $re;
			my $a = $answer{$re};
			return ref $a eq 'CODE' ? $a->($calls[-1]) : $a;
		}
		return {};
	};
	@calls = ();
	return $b;
}

my %pr = (
	id => 'PR_1', number => 7, title => 'Fix it', url => 'https://github.com/owner/repo/pull/7', state => 'OPEN',
	isDraft => JSON::PP::true, createdAt => '2026-01-01T00:00:00Z', updatedAt => '2026-01-02T00:00:00Z',
	headRefName => 'fix', baseRefName => 'main', mergeable => 'CONFLICTING', reviewDecision => undef,
	headRepository => { nameWithOwner => 'owner/repo' }, repository => { nameWithOwner => 'owner/repo' },
	author => { login => 'bob' }, assignees => { nodes => [ { login => 'carol' } ] },
	labels => { nodes => [ { name => 'bug', color => 'FF0000' } ] }, milestone => { title => 'v1' },
	reviewRequests => { nodes => [ { requestedReviewer => { login => 'dave' } }, { requestedReviewer => { slug => 'core' } } ] },
	latestReviews => { nodes => [ { author => { login => 'erin' }, state => 'APPROVED' } ] },
	commits => { nodes => [ { commit => { statusCheckRollup => { state => 'FAILURE', contexts => { nodes => [
		{ __typename => 'CheckRun', databaseId => 11, name => 'build / linux', status => 'COMPLETED', conclusion => 'FAILURE',
			startedAt => '2026-01-01T00:00:00Z', completedAt => '2026-01-01T00:01:40Z', detailsUrl => 'https://x/11',
			checkSuite => { workflowRun => { databaseId => 99, workflow => { name => 'CI' } } } },
		{ __typename => 'StatusContext', context => 'ci/other', state => 'PENDING', targetUrl => 'https://y', createdAt => '2026-01-01T00:00:00Z' },
	] } } } } ] },
);

my %run = (
	id => 99, run_number => 12, name => 'CI', display_title => 'Fix it', status => 'completed', conclusion => 'failure',
	head_branch => 'fix', head_sha => '0123456789abcdef', event => 'pull_request', html_url => 'https://github.com/owner/repo/actions/runs/99',
	created_at => '2026-01-01T00:00:00Z', run_started_at => '2026-01-01T00:00:00Z', updated_at => '2026-01-01T00:02:00Z',
	actor => { login => 'bob' }, triggering_actor => { login => 'bob' }, repository => { full_name => 'owner/repo' },
	pull_requests => [ { number => 7, base => { repo => { url => 'https://api.github.com/repos/owner/repo' } } },
		{ number => 3, base => { repo => { url => 'https://api.github.com/repos/someone/fork' } } } ],
);

subtest 'pull request query' => sub {
	my $b = backend();
	is($b->query(parse('type:mr reviewer:me draft:no target:main branch:fix label:bug')),
		'is:pr repo:owner/repo is:open label:bug review-requested:@me draft:false base:main head:fix', 'open, with reviewer and branches');
	is($b->query(parse('type:mr state:merged')), 'is:pr repo:owner/repo is:merged', 'merged');
	is($b->query(parse('type:mr state:closed reviewer:none')), 'is:pr repo:owner/repo is:closed is:unmerged review:none', 'closed without merging');
	is($b->web_url(parse('type:mr #7')), 'https://github.com/owner/repo/pull/7', 'web page of a pull request');
	like($b->web_url(parse('type:mr')), qr{^https://github\.com/owner/repo/pulls\?q=is%3Apr%20}, 'web page of the list');
};

subtest 'pull request search' => sub {
	my $b = backend(qr/^graphql$/ => { data => { search => { pageInfo => { hasNextPage => JSON::PP::false }, nodes => [ \%pr, {} ] } } });
	my @pages;
	my $items = $b->search(parse('type:mr sort:created'), sub { push @pages, $_[0] });
	is(scalar @calls, 1, 'one request');
	is($calls[0][2]{variables}{q}, 'is:pr repo:owner/repo is:open sort:created-desc', 'sorted search query');
	is(scalar @pages, 1, 'one page given');
	is(scalar @$items, 1, 'non pull requests skipped');
	my $i = $items->[0];
	is_deeply([ @$i{qw(kind id ref state status branch target author mergeable approved approvals)} ],
		[ 'mr', 7, '#7', 'opened', 'draft', 'fix', 'main', 'bob', 0, 1, 1 ], 'fields');
	is_deeply($i->{reviewers}, [ 'dave', 'core', 'erin' ], 'requested and latest reviewers');
	is_deeply($i->{label_colours}, { bug => '#ff0000' }, 'label colours');
	is($i->{pipeline}{status}, 'failed', 'check state as pipeline status');
	is($i->{node_id}, 'PR_1', 'node id for mutations');
};

subtest 'pull request detail' => sub {
	my $b = backend(qr/^graphql$/ => { data => { repository => { pullRequest => { %pr, body => 'Text',
		comments => { nodes => [ { author => { login => 'bob' }, createdAt => '2026-01-03T00:00:00Z', body => 'later' } ] },
		reviews => { nodes => [ { author => { login => 'erin' }, createdAt => '2026-01-02T00:00:00Z', body => 'LGTM' },
			{ author => { login => 'erin' }, createdAt => '2026-01-02T00:00:00Z', body => '' } ] },
		files => { nodes => [ { path => 'a.pl', additions => 3, deletions => 1 } ] } } } } },
		qr{/issues/7/timeline} => [
			{ event => 'committed', sha => 'abc' },
			{ event => 'review_requested', actor => { login => 'bob' }, requested_reviewer => { login => 'dave' }, created_at => '2026-01-01T01:00:00Z' },
			{ event => 'commented', actor => { login => 'bob' }, body => 'later', created_at => '2026-01-03T00:00:00Z' },
			{ event => 'reviewed', state => 'commented', user => { login => 'erin' }, submitted_at => '2026-01-02T00:00:00Z' },
			{ event => 'reviewed', state => 'approved', user => { login => 'erin' }, submitted_at => '2026-01-02T00:00:00Z' },
			{ event => 'convert_to_draft', actor => { login => 'bob' }, created_at => '2026-01-04T00:00:00Z' },
			{ event => 'merged', actor => { login => 'bob' }, created_at => '2026-01-05T00:00:00Z' } ],
	);
	my $d = $b->item({ kind => 'mr', id => 7, number => 7, project => 'owner/repo' });
	is_deeply($calls[0][2]{variables}, { o => 'owner', r => 'repo', n => 7 }, 'asks for the pull request');
	is($d->{description}, 'Text', 'description');
	is_deeply([ map { $_->{body} } @{ $d->{comments} } ], [ 'LGTM', 'later' ], 'comments and reviews by time');
	is_deeply($d->{changes}, [ { path => 'a.pl', additions => 3, deletions => 1 } ], 'changes');
	is($d->{conflicts}, 1, 'conflicts');
	is_deeply($d->{approved_by}, [ 'erin' ], 'approved by');
	is($d->{pipeline}{id}, 99, 'the failing run is the pipeline');
	my ($build, $other) = @{ $d->{pipeline}{jobs} };
	is_deeply([ @$build{qw(id stage name status duration can_retry run_id)} ], [ 11, 'build', 'build / linux', 'failed', 100, 1, 99 ], 'check run job');
	is_deeply([ @$other{qw(stage status can_retry)} ], [ 'status', 'running', 0 ], 'status context job');
	is($calls[-1][1], "repos/owner/repo/issues/7/timeline?per_page=100", "one more request, for the timeline");
	is_deeply([ map { "$_->{author}: $_->{text}" } @{ $d->{history} } ],
		[ "bob: asked dave for review", "erin: approved", "bob: marked as draft", "bob: merged" ], "history without comments and commits");
	is($d->{history}[1]{created}, "2026-01-02T00:00:00Z", "review time");
};

subtest 'workflow runs' => sub {
	my $b = backend(qr{/actions/runs} => { total_count => 1, workflow_runs => [ \%run ] });
	my $items = $b->search(parse('type:pipeline branch:fix status:failed author:me'));
	is($calls[0][1], 'repos/owner/repo/actions/runs?branch=fix&status=failure&actor=alice&per_page=100&page=1', 'request');
	my $r = $items->[0];
	is_deeply([ @$r{qw(kind id ref title status branch author duration source sha workflow)} ],
		[ 'pipeline', 99, '#12', 'CI: Fix it', 'failed', 'fix', 'bob', 120, 'pull_request', '01234567', 'CI' ], 'fields');
	is_deeply([ map { $_->{ref} } @{ $r->{mrs} } ], [ '#7' ], 'pull requests of this repository only');
	is($b->count(parse('type:pipeline')), 1, 'count');
	is($calls[-1][1], 'repos/owner/repo/actions/runs?per_page=1', 'count request');
	eval { $b->search({ type => 'pipeline', project => 'owner' }) };
	is($@, "Pipelines need a repository: project:owner/repo\n", 'an owner is not enough');
	is($b->web_url(parse('type:pipeline branch:main status:failed')),
		'https://github.com/owner/repo/actions?query=branch%3Amain%20is%3Afailure', 'web page');
};

subtest 'jobs and logs' => sub {
	my $b = backend(
		qr{/runs/99/jobs} => { jobs => [ { id => 5, run_id => 99, name => 'test', workflow_name => 'CI', status => 'in_progress',
			started_at => '2026-01-01T00:00:00Z', html_url => 'https://x/5' } ] },
		qr{/jobs/5/logs} => "\xEF\xBB\xBF2026-01-01T00:00:00.1234567Z \e[36;1mhello\e[0m\r\n2026-01-01T00:00:01.0Z 10%\r50%\r100%\n",
	);
	my $jobs = $b->jobs({ kind => 'pipeline', id => 99, project => 'owner/repo' });
	is_deeply([ @{ $jobs->[0] }{qw(id stage status can_retry can_cancel can_play)} ], [ 5, 'CI', 'running', 0, 1, 0 ], 'job');
	is($b->job_log($jobs->[0], { project => 'owner/repo' }), "hello\n100%\n", 'log cleaned up');
};

subtest 'actions' => sub {
	my $b = backend(qr{/reviews\?} => [ { id => 1, user => { login => 'alice' }, state => 'APPROVED' },
		{ id => 2, user => { login => 'alice' }, state => 'APPROVED' }, { id => 3, user => { login => 'bob' }, state => 'APPROVED' } ]);
	my $mr = { kind => 'mr', id => 7, number => 7, node_id => 'PR_1', project => 'owner/repo', branch => 'feat/x',
		head_project => 'owner/repo', reviewers => [ 'dave', 'erin' ], status => 'open', pipeline => { id => 99 } };
	my $did = sub { my @c = @calls; @calls = (); [ map { "$_->[0] $_->[1]" } @c ] };
	$b->approve($mr);
	is_deeply($calls[0][2], { event => 'APPROVE' }, 'approve body');
	$did->();
	$b->unapprove($mr);
	is_deeply($did->(), [ 'GET repos/owner/repo/pulls/7/reviews?per_page=100&page=1', 'PUT repos/owner/repo/pulls/7/reviews/2/dismissals' ], 'unapprove dismisses the latest');
	$b->merge($mr, squash => 1, remove_branch => 1);
	is_deeply($calls[0][2], { merge_method => 'squash' }, 'merge method');
	is_deeply($did->(), [ 'PUT repos/owner/repo/pulls/7/merge', 'DELETE repos/owner/repo/git/refs/heads/feat/x' ], 'merge and remove branch');
	$b->merge($mr, when_pipeline_succeeds => 1);
	like($calls[0][2]{query}, qr/enablePullRequestAutoMerge/, 'auto merge');
	is_deeply($calls[0][2]{variables}, { id => 'PR_1', m => 'MERGE' }, 'auto merge variables');
	$did->();
	$b->set_draft($mr, 1);
	like($calls[0][2]{query}, qr/convertPullRequestToDraft/, 'draft');
	$did->();
	$b->set_reviewers($mr, [ { id => 'erin' }, { id => 'frank' } ]);
	is_deeply([ map { [ $_->[0], $_->[2] ] } @calls ], [ [ POST => { reviewers => ['frank'] } ], [ DELETE => { reviewers => ['dave'] } ] ], 'reviewers');
	$did->();
	$b->set_labels({ %$mr, labels => ['bug'] }, [ { name => 'ui' } ], []);
	is_deeply($did->(), [ 'PATCH repos/owner/repo/issues/7' ], 'labels through the issues API');
	$b->retry_pipeline({ kind => 'pipeline', id => 99, project => 'owner/repo', status => 'failed' });
	$b->cancel_pipeline($mr);
	$b->retry_job({ id => 5 }, $mr);
	$b->cancel_job({ id => 5, run_id => 99 }, $mr);
	is_deeply($did->(), [ 'POST repos/owner/repo/actions/runs/99/rerun-failed-jobs', 'POST repos/owner/repo/actions/runs/99/cancel',
		'POST repos/owner/repo/actions/jobs/5/rerun', 'POST repos/owner/repo/actions/runs/99/cancel' ], 'pipeline actions');
	ok(!eval { $b->play_job({ id => 5 }, $mr) }, 'no manual jobs');
	is_deeply($b->statuses($mr), [], 'no statuses for pull requests');
};

subtest 'issue pull requests' => sub {
	my $b = backend(
		qr{/timeline} => [ { event => 'labeled' },
			{ event => 'labeled', actor => { login => 'bob' }, label => { name => 'bug' }, created_at => '2026-01-01T00:00:00Z' },
			{ event => 'assigned', actor => { login => 'bob' }, assignee => { login => 'carol' }, created_at => '2026-01-01T00:01:00Z' },
			{ event => 'commented', actor => { login => 'bob' }, body => 'hi' },
			{ event => 'closed', actor => { login => 'carol' }, state_reason => 'completed', created_at => '2026-01-02T00:00:00Z' },
			{ event => 'cross-referenced', source => { issue => { number => 7, title => 'Fix it', state => 'closed', html_url => 'u7',
				pull_request => { merged_at => '2026-01-01' }, repository => { full_name => 'owner/repo' } } } },
			{ event => 'cross-referenced', source => { issue => { number => 2, title => 'Other', state => 'open', html_url => 'u2',
				pull_request => {}, repository => { full_name => 'else/where' } } } },
			{ event => 'cross-referenced', source => { issue => { number => 3, state => 'open', html_url => 'u3' } } } ],
		qr{/comments} => [],
		qr{/issues/1$} => { number => 1, title => 'Bug', state => 'open', user => { login => 'bob' } },
	);
	my $d = $b->item({ kind => 'issue', id => 1, project => 'owner/repo' });
	is_deeply([ map { "$_->{ref} $_->{state}" } @{ $d->{mrs} } ], [ '#7 merged', 'else/where#2 opened' ], 'cross-referenced pull requests');
	is(scalar(grep { $_->[1] =~ /timeline/ } @calls), 1, 'one timeline request for pull requests and history');
	is_deeply([ map { ($_->{author} // '-') . ": $_->{text}" } @{ $d->{history} } ], [ 'bob: added label bug', 'bob: assigned to carol',
		'carol: closed', '-: mentioned in #7', '-: mentioned in else/where#2', '-: mentioned in #3' ], 'history without comments');
	is($d->{history}[0]{created}, '2026-01-01T00:00:00Z', 'event time');
	is($d->{kind}, 'issue', 'kind');
	ok(!$d->{parent}, 'no parent');
	is_deeply($d->{subtasks}, [], 'no sub-issues');
	ok(!grep({ $_->[1] =~ /sub_issues/ } @calls), 'sub-issues not asked for');
};

subtest 'sub-issues' => sub {
	my %parent = (number => 1, title => 'Epic', state => 'open', repository_url => 'https://api.github.com/repos/owner/repo',
		sub_issues_summary => { total => 2, completed => 1, percent_completed => 50 });
	my %child = (number => 2, title => 'Part', state => 'closed', repository_url => 'https://api.github.com/repos/owner/repo',
		parent_issue_url => 'https://api.github.com/repos/owner/repo/issues/1', sub_issues_summary => { total => 0, completed => 0 });
	my %plain = (number => 3, title => 'Lone', state => 'open', repository_url => 'https://api.github.com/repos/owner/repo');
	my $b = backend(qr{^search/issues} => { items => [ \%parent, \%child, \%plain ] });
	my ($p, $c, $l) = @{ $b->search(parse('state:all')) };
	is(scalar @calls, 1, 'no extra request for the list');
	is_deeply($p->{subtasks}, { done => 1, total => 2 }, 'sub-issue counts');
	ok(!$p->{parent}, 'top issue has no parent');
	is_deeply($c->{parent}, { id => 1, ref => '#1', project => 'owner/repo' }, 'parent');
	ok(!$c->{subtasks}, 'no counts without sub-issues');
	ok(!$l->{parent} && !$l->{subtasks}, 'plain issue has neither');

	$b = backend(
		qr{/sub_issues} => [ { %child, assignees => [ { login => 'bob' } ], html_url => 'u2' },
			{ %plain, number => 4, repository_url => 'https://api.github.com/repos/else/where', html_url => 'u4' } ],
		qr{/comments|/timeline} => [],
		qr{/issues/1$} => { %parent, user => { login => 'bob' } },
	);
	my $d = $b->item({ kind => 'issue', id => 1, project => 'owner/repo' });
	is($calls[-1][1], 'repos/owner/repo/issues/1/sub_issues?per_page=100&page=1', 'sub-issues request');
	is_deeply($d->{subtasks}, [
		{ kind => 'issue', id => 2, ref => '#2', project => 'owner/repo', title => 'Part', state => 'closed', status => 'closed',
			assignees => [ 'bob' ], url => 'u2' },
		{ kind => 'issue', id => 4, ref => '#4', project => 'else/where', title => 'Lone', state => 'opened', status => 'open',
			assignees => [], url => 'u4' },
	], 'sub-issues in order');
};

subtest inbox => sub {
	my $thread = sub {
		my ($id, $type, $url, %o) = @_;
		return { id => $id, unread => JSON::PP::true, reason => 'subscribed', updated_at => "2026-01-0${id}T00:00:00Z",
			subject => { type => $type, title => "T$id", url => $url, latest_comment_url => $url }, %o };
	};
	my $api = 'https://api.github.com/repos';
	my $b = backend(qr/^notifications/ => [
		$thread->(5, PullRequest => "$api/owner/repo/pulls/7", reason => 'review_requested'),
		$thread->(4, Issue => "$api/else/where/issues/3", reason => 'mention', unread => JSON::PP::false),
		$thread->(3, CheckSuite => undef, reason => 'ci_activity'),
		$thread->(2, Issue => "$api/owner/repo/issues/1",
			subject => { type => 'Issue', title => 'T2', url => "$api/owner/repo/issues/1", latest_comment_url => "$api/owner/repo/issues/comments/9" }),
		$thread->(1, Issue => "$api/owner/repo/issues/2", reason => 'author'),
	]);
	my $in = $b->inbox('2026-01-01T00:00:00Z');
	is($calls[0][1], 'notifications?all=false&per_page=50&page=1&since=2026-01-01T00%3A00%3A00Z', 'request');
	is_deeply([ map { "$_->{id} $_->{action} $_->{unread}" } @$in ],
		[ '5 asked for your review 1', '4 mentioned you 0', '2 commented 1', '1 changed 1' ], 'entries; check suites left out');
	is_deeply($in->[0], { id => 5, action => 'asked for your review', author => undef, body => undef, created => '2026-01-05T00:00:00Z',
		unread => 1, target => { kind => 'mr', id => 7, number => 7, ref => '#7', project => 'owner/repo', title => 'T5', state => undef,
			url => 'https://github.com/owner/repo/pull/7' } }, 'pull request entry');
	is_deeply([ @{ $in->[1]{target} }{qw(kind id ref project url)} ],
		[ 'issue', 3, '#3', 'else/where', 'https://github.com/else/where/issues/3' ], 'issue target');
	@calls = ();
	is($b->inbox_count, 4, 'count');
	is_deeply([ map { $_->[1] } @calls ], [ 'notifications?all=false&per_page=50&page=1' ], 'count in one request');

	@calls = ();
	$b->mark_done($in->[0]);
	$b->mark_all_done;
	is_deeply([ map { "$_->[0] $_->[1]" } @calls ], [ 'PATCH notifications/threads/5', 'PUT notifications' ], 'mark read');
	ok($calls[1][2]{read}, 'all read');
};

done_testing;
