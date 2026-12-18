package App::Tissues::Backend::GitHub;
# GitHub issues, pull requests and workflow runs through `gh api`. `project` is
# owner/repo, or an owner for all of their repositories. GitHub issues have no
# status beyond open and closed, so status is the state. Pull requests are the
# 'mr' items, workflow runs the 'pipeline' items. GitHub has no saved views in
# its API; views stay local.
use strict;
use warnings;
use parent 'App::Tissues::Backend';
use URI::Escape qw(uri_escape_utf8);
use App::Tissues::Filter 'filter_type';
use App::Tissues::Time 'epoch';

my %sort = (updated => 'updated', created => 'created', comments => 'comments');

# Pipeline status from a check's or run's conclusion, once it has completed.
my %conclusion = (success => 'success', failure => 'failed', timed_out => 'failed', action_required => 'failed',
	startup_failure => 'failed', cancelled => 'canceled', skipped => 'skipped', neutral => 'skipped', stale => 'skipped');

# Pipeline status from a check's or run's status while it hasn't completed.
my %progress = (in_progress => 'running', queued => 'pending', waiting => 'pending', requested => 'pending', pending => 'pending');

# Pipeline status from a commit's combined check state.
my %rollup = (success => 'success', failure => 'failed', error => 'failed', pending => 'running', expected => 'pending');

# The workflow run status to ask for, for each pipeline status.
my %run_status = (success => 'success', failed => 'failure', running => 'in_progress', pending => 'queued',
	canceled => 'cancelled', skipped => 'skipped', manual => 'action_required', created => 'requested');

# What the list shows of a pull request.
my $pr_fields = 'fragment pr on PullRequest { id number title url state isDraft createdAt updatedAt headRefName baseRefName'
	. ' mergeable reviewDecision headRepository { nameWithOwner } repository { nameWithOwner } author { login }'
	. ' assignees(first: 20) { nodes { login } } labels(first: 30) { nodes { name color } } milestone { title }'
	. ' reviewRequests(first: 20) { nodes { requestedReviewer { ... on User { login } ... on Team { slug } ... on Bot { login } } } }'
	. ' latestReviews(first: 20) { nodes { author { login } state } }'
	. ' commits(last: 1) { nodes { commit { statusCheckRollup { state } } } } }';

# The checks of a pull request's head commit, as jobs.
my $check_fields = 'fragment checks on PullRequest { commits(last: 1) { nodes { commit { statusCheckRollup { state'
	. ' contexts(first: 100) { nodes { __typename ... on CheckRun { databaseId name status conclusion startedAt completedAt detailsUrl'
	. ' checkSuite { workflowRun { databaseId workflow { name } } } }'
	. ' ... on StatusContext { context state targetUrl createdAt } } } } } } } }';

sub new {
	my ($class, %cfg) = @_;
	my $self = $class->SUPER::new(%cfg);
	$self->{host} //= 'github.com';
	$self->{limit} //= 300;
	return $self;
}

# The input and command line for a `gh api` call.
sub _gh {
	my ($self, $method, $path, $body) = @_;
	return (defined $body ? $self->{json}->encode($body) : '',
		'gh', 'api', '--hostname', $self->{host}, '-X', $method, $path,
		defined $body ? ('--input', '-') : ());
}

# A REST call, its answer decoded.
sub api { my $self = shift; $self->run_json($self->_gh(@_)) }

# A REST call whose answer is plain text, such as a job log.
sub api_text { my $self = shift; $self->run_text($self->_gh(@_)) }

# A GraphQL query or mutation, giving its data.
sub graphql {
	my ($self, $query, %vars) = @_;
	return $self->api(POST => 'graphql', { query => $query, variables => \%vars })->{data};
}

sub me {
	my ($self) = @_;
	$self->{me} //= $self->api(GET => 'user')->{login};
}

# The owner/repo or owner a filter is about.
sub _path {
	my ($self, $f) = @_;
	return $f->{project} || $self->project || die "No repository given. Use project:owner/repo.\n";
}

# The owner/repo a filter is about, for things GitHub only lists per repository.
sub _repo_path {
	my ($self, $f, $what) = @_;
	my $path = $self->_path($f);
	die "$what need a repository: project:owner/repo\n" if $path !~ m{/};
	return $path;
}

# A user name for a search: me is @me.
sub _who { $_[1] eq 'me' ? '@me' : $_[1] }

# The search query for a filter of issues or pull requests.
sub query {
	my ($self, $f) = @_;
	my $path = $self->_path($f);
	my $mr = filter_type($f) eq 'mr';
	my $q = sub { my $v = shift; $v =~ /\s/ ? qq{"$v"} : $v };
	my @q = ($mr ? 'is:pr' : 'is:issue', ($path =~ m{/} ? "repo:$path" : "user:$path"));
	my $state = $f->{state} // 'opened';
	my %state = (opened => 'is:open', closed => 'is:closed', merged => 'is:merged');
	$state{closed} = 'is:closed is:unmerged' if $mr;
	push @q, $state{$state} // 'is:open' if $state ne 'all';
	push @q, 'is:' . ($f->{status} eq 'closed' ? 'closed' : 'open') if $f->{status} && !$mr;
	push @q, map { 'label:' . $q->($_) } @{ $f->{label} // [] };
	push @q, map { '-label:' . $q->($_) } @{ $f->{not_label} // [] };
	if (my $m = $f->{milestone}) {
		push @q, $m eq 'none' ? 'no:milestone' : $m eq 'any' ? '-no:milestone' : 'milestone:' . $q->($m);
	}
	push @q, '-milestone:' . $q->($f->{not_milestone}) if $f->{not_milestone};
	for my $a (@{ $f->{assignee} // [] }) {
		push @q, $a eq 'none' ? 'no:assignee' : $a eq 'any' ? '-no:assignee' : 'assignee:' . $self->_who($a);
	}
	push @q, map { '-assignee:' . $self->_who($_) } @{ $f->{not_assignee} // [] };
	push @q, 'author:' . $self->_who($f->{author}) if $f->{author};
	push @q, $self->_pr_terms($f) if $mr;
	push @q, $f->{native} if $f->{native} && !ref $f->{native};
	push @q, $f->{search} if defined $f->{search} && $f->{search} ne '';
	return join ' ', @q;
}

# The search terms only pull requests have: reviewers, draft and branches.
sub _pr_terms {
	my ($self, $f) = @_;
	my @q;
	for my $r (@{ $f->{reviewer} // [] }) {
		push @q, $r eq 'none' ? 'review:none' : $r eq 'any' ? '-review:none' : 'review-requested:' . $self->_who($r);
	}
	push @q, map { '-review-requested:' . $self->_who($_) } @{ $f->{not_reviewer} // [] };
	push @q, 'draft:' . ($f->{draft} eq 'yes' ? 'true' : 'false') if $f->{draft};
	push @q, "base:$f->{target}" if $f->{target};
	push @q, "head:$f->{branch}" if $f->{branch};
	return @q;
}

# Every page of a REST list, up to $max items. $key picks the list out of an
# answer that is an object, $map turns each entry into an item, and $on_page
# gets each page as it comes.
sub _pages {
	my ($self, $path, %o) = @_;
	my $max = $o{max} // 1000;
	my @out;
	for (my $page = 1; @out < $max; $page++) {
		my $res = $self->api(GET => $path . ($path =~ /\?/ ? '&' : '?') . "per_page=100&page=$page");
		my $list = $o{key} ? $res->{ $o{key} } // [] : $res;
		my @page = $o{map} ? map { $o{map}->($_) } @$list : @$list;
		push @out, @page;
		$o{on_page}->(\@page) if $o{on_page};
		last if @$list < 100;
	}
	return \@out;
}

sub search {
	my ($self, $f, $on_page) = @_;
	my $type = filter_type($f);
	return $self->_search_runs($f, $on_page) if $type eq 'pipeline';
	return $self->_search_prs($f, $on_page) if $type eq 'mr';
	# An item asked for by number is looked up directly; search can't find numbers.
	if (defined $f->{number}) {
		my $path = $self->_number_repo($f);
		my $i = eval { $self->api(GET => "repos/$path/issues/$f->{number}") } or return [];
		$i->{repository_url} //= "/repos/$path";
		return [ $self->to_item($i) ];
	}
	my $q = uri_escape_utf8($self->query($f));
	my $sort = $sort{ $f->{sort} // '' } // 'updated';
	return $self->_pages("search/issues?q=$q&sort=$sort&order=desc", key => 'items', max => $self->{limit},
		map => sub { $self->to_item(@_) }, on_page => $on_page);
}

# The repository of an item asked for by number.
sub _number_repo {
	my ($self, $f) = @_;
	my $path = $f->{project} || $self->project;
	die "Give the repository too, as owner/repo#$f->{number}.\n" if !$path || $path !~ m{/};
	return $path;
}

# Pull requests through GraphQL search, which also gives branches and checks.
sub _search_prs {
	my ($self, $f, $on_page) = @_;
	if (defined $f->{number}) {
		my $p = eval { $self->_pr($self->_number_repo($f), $f->{number}, '...pr', $pr_fields) } or return [];
		return [ $self->pr_item($p) ];
	}
	my $q = $self->query($f) . ' sort:' . ($sort{ $f->{sort} // '' } // 'updated') . '-desc';
	my ($after, @items);
	while (@items < $self->{limit}) {
		my $s = $self->graphql('query($q: String!, $after: String) { search(query: $q, type: ISSUE, first: 100, after: $after)'
			. " { pageInfo { hasNextPage endCursor } nodes { ...pr } } } $pr_fields", q => $q, after => $after)->{search};
		my @page = map { $self->pr_item($_) } grep { $_->{number} } @{ $s->{nodes} };
		push @items, @page;
		$on_page->(\@page) if $on_page;
		last if !$s->{pageInfo}{hasNextPage};
		$after = $s->{pageInfo}{endCursor};
	}
	return \@items;
}

# One pull request through GraphQL, with the fields $select asks for.
sub _pr {
	my ($self, $path, $number, $select, @fragments) = @_;
	my ($owner, $name) = split m{/}, $path, 2;
	my $d = $self->graphql('query($o: String!, $r: String!, $n: Int!) { repository(owner: $o, name: $r)'
		. " { pullRequest(number: \$n) { $select } } } @fragments", o => $owner, r => $name, n => 0 + $number);
	return $d->{repository}{pullRequest} || die "No pull request $path#$number.\n";
}

# Workflow runs of a repository.
sub _search_runs {
	my ($self, $f, $on_page) = @_;
	if (defined $f->{number}) {
		my $path = $self->_repo_path($f, 'Pipelines');
		my $r = eval { $self->api(GET => "repos/$path/actions/runs/$f->{number}") } or return [];
		return [ $self->run_item($r) ];
	}
	return $self->_pages($self->_runs_path($f), key => 'workflow_runs', max => $self->{limit},
		map => sub { $self->run_item(@_) }, on_page => $on_page);
}

# The REST path listing the workflow runs a filter asks for.
sub _runs_path {
	my ($self, $f) = @_;
	my $path = $self->_repo_path($f, 'Pipelines');
	my @q;
	push @q, 'branch=' . uri_escape_utf8($f->{branch}) if $f->{branch};
	push @q, 'status=' . uri_escape_utf8($run_status{ $f->{status} } // $f->{status}) if $f->{status};
	push @q, 'actor=' . uri_escape_utf8($f->{author} eq 'me' ? $self->me : $f->{author}) if $f->{author};
	return "repos/$path/actions/runs" . (@q ? '?' . join('&', @q) : '');
}

sub count {
	my ($self, $f) = @_;
	return scalar @{ $self->search($f) } if defined $f->{number};
	if (filter_type($f) eq 'pipeline') {
		my $path = $self->_runs_path($f);
		return $self->api(GET => $path . ($path =~ /\?/ ? '&' : '?') . 'per_page=1')->{total_count};
	}
	return $self->api(GET => 'search/issues?q=' . uri_escape_utf8($self->query($f)) . '&per_page=1')->{total_count};
}

# Label names and their colours from GitHub labels, REST or GraphQL.
sub _labels {
	my ($self, $labels) = @_;
	return (labels => [ map { $_->{name} } @$labels ],
		label_colours => { map { $_->{color} ? ($_->{name} => '#' . lc $_->{color}) : () } @$labels });
}

sub to_item {
	my ($self, $i) = @_;
	my ($project) = ($i->{repository_url} // '') =~ m{/repos/(.+)$};
	return {
		kind => 'issue', id => $i->{number}, ref => "#$i->{number}", title => $i->{title}, url => $i->{html_url},
		project => $project, state => $i->{state}, status => $i->{state},
		updated => $i->{updated_at}, created => $i->{created_at},
		milestone => $i->{milestone} ? $i->{milestone}{title} : undef,
		assignees => [ map { $_->{login} } @{ $i->{assignees} // [] } ],
		$self->_labels($i->{labels} // []),
		$self->_family($i),
	};
}

# An issue's parent and its sub-issue counts, from the REST issue fields.
sub _family {
	my ($self, $i) = @_;
	my @f;
	if (($i->{parent_issue_url} // '') =~ m{/repos/(.+)/issues/(\d+)$}) {
		push @f, parent => { id => 0 + $2, ref => "#$2", project => $1 };
	}
	my $s = $i->{sub_issues_summary};
	push @f, subtasks => { done => $s->{completed}, total => $s->{total} } if $s && $s->{total};
	return @f;
}

# A pipeline status from a check's or run's status and conclusion.
sub run_status {
	my ($self, $status, $conclusion) = @_;
	return $conclusion{ lc($conclusion // '') } // 'failed' if lc($status // '') eq 'completed';
	return $progress{ lc($status // '') } // 'pending';
}

# A pull request item from the GraphQL pull request fields.
sub pr_item {
	my ($self, $p) = @_;
	my $state = { OPEN => 'opened', MERGED => 'merged', CLOSED => 'closed' }->{ $p->{state} } // lc $p->{state};
	my @reviews = @{ $p->{latestReviews}{nodes} // [] };
	my @approvers = map { $_->{author}{login} } grep { $_->{state} eq 'APPROVED' && $_->{author} } @reviews;
	my %seen;
	my @reviewers = grep { defined && !$seen{$_}++ }
		(map { $_->{requestedReviewer} && ($_->{requestedReviewer}{login} // $_->{requestedReviewer}{slug}) } @{ $p->{reviewRequests}{nodes} // [] }),
		(map { $_->{author} && $_->{author}{login} } @reviews);
	my ($commit) = map { $_->{commit} } @{ $p->{commits}{nodes} // [] };
	my $checks = $commit && $commit->{statusCheckRollup};
	my $decision = $p->{reviewDecision} // '';
	return {
		kind => 'mr', id => $p->{number}, number => $p->{number}, node_id => $p->{id}, ref => "#$p->{number}",
		title => $p->{title}, url => $p->{url}, project => $p->{repository}{nameWithOwner},
		state => $state, status => $p->{isDraft} && $state eq 'opened' ? 'draft' : $state eq 'opened' ? 'open' : $state,
		updated => $p->{updatedAt}, created => $p->{createdAt}, author => $p->{author} && $p->{author}{login},
		milestone => $p->{milestone} ? $p->{milestone}{title} : undef,
		assignees => [ map { $_->{login} } @{ $p->{assignees}{nodes} // [] } ],
		$self->_labels($p->{labels}{nodes} // []),
		reviewers => \@reviewers, branch => $p->{headRefName}, target => $p->{baseRefName},
		head_project => $p->{headRepository} && $p->{headRepository}{nameWithOwner},
		pipeline => $checks ? { id => undef, status => $rollup{ lc $checks->{state} } // 'pending', url => "$p->{url}/checks",
			project => $p->{repository}{nameWithOwner}, mr => $p->{number} } : undef,
		approved => $decision eq 'APPROVED' || (!$decision && @approvers) ? 1 : 0, approvals => scalar @approvers,
		approved_by => \@approvers,
		mergeable => { MERGEABLE => 1, CONFLICTING => 0 }->{ $p->{mergeable} // '' },
	};
}

# A workflow run as a pipeline item.
sub run_item {
	my ($self, $r) = @_;
	my $project = $r->{repository}{full_name};
	my $status = $self->run_status($r->{status}, $r->{conclusion});
	my ($start, $end) = (epoch($r->{run_started_at} // $r->{created_at}), epoch($r->{updated_at}));
	my $title = $r->{display_title} // '';
	$title = "$r->{name}: $title" if $title ne $r->{name};
	my $by = $r->{triggering_actor} || $r->{actor};
	return {
		kind => 'pipeline', id => $r->{id}, number => $r->{id}, ref => "#$r->{run_number}", title => $title,
		workflow => $r->{name}, status => $status, state => $status, branch => $r->{head_branch},
		author => $by && $by->{login}, updated => $r->{updated_at}, created => $r->{created_at},
		duration => $r->{status} eq 'completed' && $start && $end ? $end - $start : undef,
		url => $r->{html_url}, project => $project, source => $r->{event}, sha => substr($r->{head_sha} // '', 0, 8),
		labels => [], label_colours => {}, assignees => [],
		# Runs list pull requests of forks too; only this repository's are ours.
		mrs => [ map { { ref => "#$_->{number}", number => $_->{number}, project => $project,
			url => "https://$self->{host}/$project/pull/$_->{number}" } }
			grep { ($_->{base}{repo}{url} // '') =~ m{/repos/\Q$project\E$} } @{ $r->{pull_requests} // [] } ],
	};
}

# A job: the stage is the part of its name before ' / ', else its workflow.
sub job {
	my ($self, %j) = @_;
	my ($stage) = $j{name} =~ m{^(.+?) / };
	my ($start, $end) = (epoch($j{started}), epoch($j{completed}));
	my $busy = $j{status} eq 'running' || $j{status} eq 'pending';
	return {
		id => $j{id}, name => $j{name}, stage => $stage // $j{workflow} // '', status => $j{status},
		duration => $start && $end && $end >= $start ? $end - $start : undef, started => $j{started},
		url => $j{url}, run_id => $j{run_id}, allow_failure => 0,
		can_retry => $j{id} && !$busy ? 1 : 0, can_cancel => $j{run_id} && $busy ? 1 : 0, can_play => 0,
	};
}

# The jobs of a pull request's head commit, from the checks GraphQL fields.
sub _check_jobs {
	my ($self, $p) = @_;
	my ($commit) = map { $_->{commit} } @{ $p->{commits}{nodes} // [] };
	my @jobs;
	for my $c (@{ $commit && $commit->{statusCheckRollup} ? $commit->{statusCheckRollup}{contexts}{nodes} : [] }) {
		if ($c->{__typename} eq 'StatusContext') {
			push @jobs, $self->job(name => $c->{context}, status => $rollup{ lc $c->{state} } // 'pending',
				started => $c->{createdAt}, url => $c->{targetUrl}, workflow => 'status');
			next;
		}
		my $run = $c->{checkSuite} && $c->{checkSuite}{workflowRun};
		push @jobs, $self->job(id => $run ? $c->{databaseId} : undef, name => $c->{name},
			status => $self->run_status($c->{status}, $c->{conclusion}), started => $c->{startedAt},
			completed => $c->{completedAt}, url => $c->{detailsUrl},
			run_id => $run && $run->{databaseId}, workflow => $run && $run->{workflow}{name});
	}
	return \@jobs;
}

# The jobs of a workflow run, or the checks of a pull request (or of its pipeline).
sub jobs {
	my ($self, $item) = @_;
	my $pr = ($item->{kind} // '') eq 'mr' ? $item->{number} : $item->{mr};
	return $self->_check_jobs($self->_pr($item->{project}, $pr, '...checks', $check_fields)) if $pr;
	my $jobs = $self->_pages("repos/$item->{project}/actions/runs/$item->{id}/jobs", key => 'jobs');
	return [ map { $self->job(id => $_->{id}, name => $_->{name}, status => $self->run_status($_->{status}, $_->{conclusion}),
		started => $_->{started_at}, completed => $_->{completed_at}, url => $_->{html_url},
		run_id => $_->{run_id}, workflow => $_->{workflow_name}) } @$jobs ];
}

# A job's log as text, without timestamps and colour codes.
sub job_log {
	my ($self, $job, $item) = @_;
	die "This check has no log on GitHub.\n" if !$job->{id};
	my $log = $self->api_text(GET => "repos/$item->{project}/actions/jobs/$job->{id}/logs");
	$log =~ s/^\xEF\xBB\xBF//;
	$log =~ s/^\d{4}-\d\d-\d\dT[\d:.]+Z //mg;
	return $self->clean_log($log);
}

sub web_url {
	my ($self, $f) = @_;
	my $path = $self->_path($f);
	my $type = filter_type($f);
	my $host = "https://$self->{host}";
	if ($type eq 'pipeline') {
		$path = $self->_repo_path($f, 'Pipelines');
		return "$host/$path/actions/runs/$f->{number}" if defined $f->{number};
		my @q;
		push @q, "branch:$f->{branch}" if $f->{branch};
		push @q, 'is:' . ($run_status{ $f->{status} } // $f->{status}) if $f->{status};
		push @q, 'actor:' . ($f->{author} eq 'me' ? $self->me : $f->{author}) if $f->{author};
		return "$host/$path/actions" . (@q ? '?query=' . uri_escape_utf8(join(' ', @q)) : '');
	}
	my $page = $type eq 'mr' ? 'pull' : 'issues';
	return "$host/$path/$page/$f->{number}" if defined $f->{number} && $path =~ m{/};
	my $q = uri_escape_utf8($self->query($f));
	$page = 'pulls' if $type eq 'mr';
	return $path =~ m{/} ? "$host/$path/$page?q=$q" : "$host/$page?q=$q";
}


sub _repo { "repos/$_[1]{project}" }

sub item {
	my ($self, $item) = @_;
	my $kind = $item->{kind} // 'issue';
	return $self->_pr_detail($item) if $kind eq 'mr';
	return $self->_run_detail($item) if $kind eq 'pipeline';
	my $base = $self->_repo($item) . "/issues/$item->{id}";
	my $i = $self->api(GET => $base);
	$i->{repository_url} //= "/repos/$item->{project}";
	my $d = $self->to_item($i);
	$d->{author} = $i->{user}{login};
	$d->{created} = $i->{created_at};
	$d->{description} = $i->{body} // '';
	$d->{comments} = [ map { $self->_comment($_->{user}, $_->{created_at}, $_->{body}) }
		@{ $self->api(GET => "$base/comments?per_page=100") } ];
	my $timeline = $self->_timeline($item);
	$d->{mrs} = $self->_issue_prs($timeline, $item->{project});
	$d->{history} = $self->_history($timeline, $item->{project});
	# The counts in the list become the sub-issues themselves.
	$d->{subtasks} = $d->{subtasks} ? $self->_sub_issues($base) : [];
	return $d;
}

# The sub-issues of an issue, in GitHub's order, as brief items.
sub _sub_issues {
	my ($self, $base) = @_;
	return [ map {
		my $s = $self->to_item($_);
		+{ (map { $_ => $s->{$_} } qw(kind id ref project title status assignees url)),
			state => $s->{state} eq 'open' ? 'opened' : 'closed' }
	} @{ $self->_pages("$base/sub_issues") } ];
}

# A comment from its author, time and text.
sub _comment {
	my ($self, $who, $when, $body) = @_;
	return { author => $who && $who->{login}, created => $when, body => $body // '' };
}

# Pull requests that mention an issue, from its timeline.
sub _issue_prs {
	my ($self, $timeline, $project) = @_;
	my %seen;
	return [ map {
		my $i = $_->{source}{issue};
		my $state = $i->{pull_request}{merged_at} ? 'merged' : $i->{state} eq 'open' ? 'opened' : 'closed';
		my $in = $i->{repository} && $i->{repository}{full_name};
		# A pull request in another repository is named with it.
		+{ ref => ($in && $in ne $project ? $in : '') . "#$i->{number}", number => $i->{number}, title => $i->{title},
			state => $state, url => $i->{html_url}, project => $in, pipeline_status => undef }
	} grep { ($_->{event} // '') eq 'cross-referenced' && $_->{source}{issue} && $_->{source}{issue}{pull_request}
		&& !$seen{ $_->{source}{issue}{html_url} }++ } @$timeline ];
}

# The first 100 events of an issue's or pull request's timeline, oldest first.
sub _timeline {
	my ($self, $item) = @_;
	return $self->api(GET => $self->_repo($item) . '/issues/' . ($item->{number} // $item->{id}) . '/timeline?per_page=100');
}

# What a timeline event did, as GitHub words it, or undef for events that are
# comments, commits or noise.
my %event_text = (
	labeled => sub { $_[0]{label} && "added label $_[0]{label}{name}" },
	unlabeled => sub { $_[0]{label} && "removed label $_[0]{label}{name}" },
	assigned => sub { "assigned to " . _login($_[0]{assignee}) },
	unassigned => sub { "unassigned " . _login($_[0]{assignee}) },
	closed => sub { ($_[0]{state_reason} // '') eq 'not_planned' ? 'closed as not planned' : 'closed' },
	reopened => sub { 'reopened' },
	renamed => sub { 'changed the title' },
	milestoned => sub { $_[0]{milestone} && "set milestone $_[0]{milestone}{title}" },
	demilestoned => sub { $_[0]{milestone} && "removed milestone $_[0]{milestone}{title}" },
	review_requested => sub { join ' ', 'asked', _reviewer($_[0]), 'for review' },
	review_request_removed => sub { join ' ', 'stopped asking', _reviewer($_[0]), 'for review' },
	reviewed => sub { { approved => 'approved', changes_requested => 'requested changes', dismissed => 'review dismissed' }->{ lc($_[0]{state} // '') } },
	review_dismissed => sub { 'dismissed a review' },
	merged => sub { 'merged' },
	convert_to_draft => sub { 'marked as draft' },
	ready_for_review => sub { 'marked as ready' },
	head_ref_deleted => sub { 'deleted the branch' },
	head_ref_restored => sub { 'restored the branch' },
	head_ref_force_pushed => sub { 'force-pushed' },
	auto_merge_enabled => sub { 'enabled auto-merge' },
	auto_merge_disabled => sub { 'disabled auto-merge' },
	locked => sub { 'locked' },
	unlocked => sub { 'unlocked' },
	pinned => sub { 'pinned' },
	unpinned => sub { 'unpinned' },
	transferred => sub { 'transferred' },
	marked_as_duplicate => sub { 'marked as duplicate' },
	unmarked_as_duplicate => sub { 'marked as not a duplicate' },
	referenced => sub { $_[0]{commit_id} ? 'referenced in commit ' . substr($_[0]{commit_id}, 0, 8) : undef },
	'cross-referenced' => sub {
		my ($e, $project) = @_;
		my $i = $e->{source}{issue} or return undef;
		my $in = $i->{repository} && $i->{repository}{full_name};
		return 'mentioned in ' . ($in && $in ne $project ? $in : '') . "#$i->{number}";
	},
);

sub _login { $_[0] && $_[0]{login} // '' }

# Who a review request is for: a user or a team. GitHub leaves it out when
# the reader may not see it.
sub _reviewer { my $r = $_[0]{requested_reviewer} || $_[0]{requested_team} or return (); $r->{login} // $r->{name} }

# What happened to an issue or pull request, from its timeline, without comments.
sub _history {
	my ($self, $timeline, $project) = @_;
	my @h;
	for my $e (@$timeline) {
		my $how = $event_text{ $e->{event} // '' } or next;
		my $text = $how->($e, $project) // next;
		push @h, { author => _login($e->{actor} || $e->{user}) || undef, created => $e->{created_at} // $e->{submitted_at}, text => $text,
			$e->{label} && $e->{label}{color} ? (labels => [ [ $e->{label}{name}, '#' . lc $e->{label}{color} ] ]) : () };
	}
	return \@h;
}

# A pull request's detail: text, comments, files and checks in one query.
sub _pr_detail {
	my ($self, $item) = @_;
	my $p = $self->_pr($item->{project}, $item->{number} // $item->{id},
		'...pr ...checks body comments(first: 100) { nodes { author { login } createdAt body } }'
		. ' reviews(first: 100) { nodes { author { login } createdAt body } }'
		. ' files(first: 100) { nodes { path additions deletions } }', $pr_fields, $check_fields);
	my $d = $self->pr_item($p);
	$d->{description} = $p->{body} // '';
	$d->{comments} = [ sort { $a->{created} cmp $b->{created} } map { $self->_comment($_->{author}, $_->{createdAt}, $_->{body}) }
		@{ $p->{comments}{nodes} }, grep { ($_->{body} // '') ne '' } @{ $p->{reviews}{nodes} } ];
	$d->{changes} = [ map { { path => $_->{path}, additions => $_->{additions}, deletions => $_->{deletions} } } @{ $p->{files}{nodes} // [] } ];
	$d->{conflicts} = { MERGEABLE => 0, CONFLICTING => 1 }->{ $p->{mergeable} // '' };
	$d->{history} = $self->_history($self->_timeline($item), $item->{project});
	if (my $pipe = $d->{pipeline}) {
		$pipe->{jobs} = $self->_check_jobs($p);
		# The run to retry or cancel: a failing one if any, else the first.
		my ($run) = map { $_->{run_id} } (grep { $_->{run_id} && $_->{status} eq 'failed' } @{ $pipe->{jobs} }),
			grep { $_->{run_id} } @{ $pipe->{jobs} };
		$pipe->{id} = $run;
	}
	return $d;
}

# A workflow run's detail: the run again, with its jobs.
sub _run_detail {
	my ($self, $item) = @_;
	my $d = $self->run_item($self->api(GET => "repos/$item->{project}/actions/runs/$item->{id}"));
	$d->{description} = '';
	$d->{comments} = [];
	$d->{history} = [];
	$d->{jobs} = $self->jobs($d);
	return $d;
}

sub _list {
	my ($self, $path) = @_;
	return $self->_pages($path);
}

sub statuses   { ($_[1]{kind} // 'issue') eq 'issue' ? [ { id => 'open', name => 'open' }, { id => 'closed', name => 'closed' } ] : [] }
sub milestones { [ map { { id => $_->{number}, name => $_->{title} } } @{ $_[0]->_list($_[0]->_repo($_[1]) . '/milestones?state=open') } ] }
sub labels     { [ map { { id => $_->{name}, name => $_->{name}, colour => $_->{color} ? '#' . lc $_->{color} : '' } } @{ $_[0]->_list($_[0]->_repo($_[1]) . '/labels') } ] }
sub users      { [ map { { id => $_->{login}, name => $_->{login} } } @{ $_[0]->_list($_[0]->_repo($_[1]) . '/assignees') } ] }

# Changes an issue or a pull request through the issues API, which takes both.
sub patch {
	my ($self, $item, $body) = @_;
	$self->api(PATCH => $self->_repo($item) . "/issues/$item->{id}", $body);
}

sub set_status    { $_[0]->patch($_[1], { state => $_[2]{id} }) }
sub set_state     { $_[0]->patch($_[1], { state => $_[2] eq 'close' ? 'closed' : 'open' }) }
sub set_milestone { $_[0]->patch($_[1], { milestone => $_[2] ? $_[2]{id} : undef }) }
sub set_assignees { $_[0]->patch($_[1], { assignees => [ map { $_->{id} } @{ $_[2] } ] }) }

sub set_labels {
	my ($self, $item, $add, $remove) = @_;
	my %drop = map { $_->{name} => 1 } @$remove;
	my %seen;
	my @keep = grep { !$drop{$_} && !$seen{$_}++ } @{ $item->{labels} }, map { $_->{name} } @$add;
	$self->patch($item, { labels => \@keep });
}

sub comment {
	my ($self, $item, $text) = @_;
	$self->api(POST => $self->_repo($item) . "/issues/$item->{id}/comments", { body => $text });
}

# The REST path of a pull request.
sub _pull { $_[0]->_repo($_[1]) . "/pulls/$_[1]{id}" }

# A pull request's GraphQL node id, needed by its mutations.
sub _node_id {
	my ($self, $item) = @_;
	return $item->{node_id} //= $self->api(GET => $self->_pull($item))->{node_id};
}

# Approves a pull request.
sub approve {
	my ($self, $item) = @_;
	$self->api(POST => $self->_pull($item) . '/reviews', { event => 'APPROVE' });
}

# Takes back your approval by dismissing your latest approving review.
sub unapprove {
	my ($self, $item) = @_;
	my $me = $self->me;
	my ($review) = grep { $_->{user} && $_->{user}{login} eq $me && $_->{state} eq 'APPROVED' }
		reverse @{ $self->_list($self->_pull($item) . '/reviews') };
	die "You have not approved this pull request.\n" if !$review;
	$self->api(PUT => $self->_pull($item) . "/reviews/$review->{id}/dismissals",
		{ message => 'Approval withdrawn.', event => 'DISMISS' });
}

# Merges a pull request, or turns on auto-merge to merge once checks pass.
sub merge {
	my ($self, $item, %opt) = @_;
	my $method = $opt{squash} ? 'squash' : 'merge';
	if ($opt{when_pipeline_succeeds}) {
		eval {
			$self->graphql('mutation($id: ID!, $m: PullRequestMergeMethod!) { enablePullRequestAutoMerge('
				. 'input: { pullRequestId: $id, mergeMethod: $m }) { clientMutationId } }', id => $self->_node_id($item), m => uc $method);
			1;
		} or die 'GitHub: auto-merge needs to be allowed in the repository settings, and a check to wait for ('
			. ($@ =~ s/\s+$//r) . ")\n";
		return;
	}
	$self->api(PUT => $self->_pull($item) . '/merge', { merge_method => $method });
	# A branch in a fork is not ours to remove.
	if ($opt{remove_branch} && $item->{branch} && ($item->{head_project} // $item->{project}) eq $item->{project}) {
		$self->api(DELETE => $self->_repo($item) . '/git/refs/heads/' . uri_escape_utf8($item->{branch}, '^A-Za-z0-9\-._~/'));
	}
}

# Marks a pull request as a draft, or as ready for review.
sub set_draft {
	my ($self, $item, $draft) = @_;
	my $call = $draft ? 'convertPullRequestToDraft' : 'markPullRequestReadyForReview';
	$self->graphql("mutation(\$id: ID!) { $call(input: { pullRequestId: \$id }) { clientMutationId } }", id => $self->_node_id($item));
}

# Asks the given people to review, and stops asking the others.
sub set_reviewers {
	my ($self, $item, $opts) = @_;
	my %want = map { $_->{id} => 1 } @$opts;
	my %have = map { $_ => 1 } @{ $item->{reviewers} // [] };
	my @add = sort grep { !$have{$_} } keys %want;
	my @drop = sort grep { !$want{$_} } keys %have;
	my $path = $self->_pull($item) . '/requested_reviewers';
	$self->api(POST => $path, { reviewers => \@add }) if @add;
	$self->api(DELETE => $path, { reviewers => \@drop }) if @drop;
}

# Runs a workflow run again: only its failed jobs if it failed.
sub retry_pipeline {
	my ($self, $item) = @_;
	my $run = $self->_run_id($item);
	$self->api(POST => "repos/$item->{project}/actions/runs/$run/" . ($item->{status} eq 'failed' ? 'rerun-failed-jobs' : 'rerun'));
}

# Cancels a workflow run.
sub cancel_pipeline {
	my ($self, $item) = @_;
	$self->api(POST => "repos/$item->{project}/actions/runs/" . $self->_run_id($item) . '/cancel');
}

# The workflow run of a pipeline item, or of a pull request's pipeline.
sub _run_id {
	my ($self, $item) = @_;
	my $id = ($item->{kind} // '') eq 'mr' ? $item->{pipeline} && $item->{pipeline}{id} : $item->{id};
	return $id || die "No workflow run to act on.\n";
}

# Runs one job again.
sub retry_job {
	my ($self, $job, $item) = @_;
	die "This check is not a GitHub Actions job.\n" if !$job->{id};
	$self->api(POST => "repos/$item->{project}/actions/jobs/$job->{id}/rerun");
}

# GitHub can't cancel one job, so this cancels the whole workflow run.
sub cancel_job {
	my ($self, $job, $item) = @_;
	die "This check is not a GitHub Actions job.\n" if !$job->{run_id};
	$self->api(POST => "repos/$item->{project}/actions/runs/$job->{run_id}/cancel");
}

sub play_job { die "GitHub has no manual jobs.\n" }

# What a notification's reason says happened, for those that say more than
# "something changed".
my %reason_text = (mention => 'mentioned you', team_mention => 'mentioned your team', review_requested => 'asked for your review',
	assign => 'assigned you', approval_requested => 'asked for your approval', state_change => 'changed the state',
	invitation => 'invited you', security_alert => 'security alert', ci_activity => 'pipeline finished');

# Unread notifications about issues and pull requests, newest first, at most
# 100. Check suites and workflow runs don't say which run they are about, so
# they are left out, as are discussions, releases and commits.
sub inbox {
	my ($self, $since) = @_;
	return $self->_notifications(2, $since ? '&since=' . uri_escape_utf8($since) : '');
}

# Inbox entries from up to $pages pages of unread notifications; GitHub gives at
# most 50 a page.
sub _notifications {
	my ($self, $pages, $query) = @_;
	my @out;
	for my $page (1 .. $pages) {
		my $list = $self->api(GET => "notifications?all=false&per_page=50&page=$page$query");
		push @out, grep { defined } map { $self->_inbox_entry($_) } @$list;
		last if @$list < 50;
	}
	return \@out;
}

# An inbox entry from a notification thread, or undef if it's not about an
# issue or pull request.
sub _inbox_entry {
	my ($self, $n) = @_;
	my $s = $n->{subject} // {};
	my ($project, $what, $number) = ($s->{url} // '') =~ m{/repos/([^/]+/[^/]+)/(issues|pulls)/(\d+)$} or return undef;
	my $mr = $what eq 'pulls';
	# A latest comment other than the subject itself means someone commented.
	my $commented = ($s->{latest_comment_url} // '') =~ m{/comments/\d+$};
	return {
		id => $n->{id}, author => undef, body => undef, created => $n->{updated_at}, unread => $n->{unread} ? 1 : 0,
		action => $reason_text{ $n->{reason} // '' } // ($commented ? 'commented' : 'changed'),
		target => { kind => $mr ? 'mr' : 'issue', id => 0 + $number, ($mr ? (number => 0 + $number) : ()), ref => "#$number",
			project => $project, title => $s->{title}, state => undef,
			url => "https://$self->{host}/$project/" . ($mr ? 'pull' : 'issues') . "/$number" },
	};
}

# How many notifications wait, as far as the inbox shows them. One request
# gives at most 50.
sub inbox_count { scalar @{ $_[0]->_notifications(1, '') } }

# Marks a notification as read, which takes it out of the inbox.
sub mark_done {
	my ($self, $entry) = @_;
	$self->api(PATCH => "notifications/threads/$entry->{id}");
}

# Marks every notification as read.
sub mark_all_done {
	my ($self) = @_;
	$self->api(PUT => 'notifications', { read => JSON::PP::true });
}

1;
