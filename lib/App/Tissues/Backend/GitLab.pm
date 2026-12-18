package App::Tissues::Backend::GitLab;
# GitLab work items, merge requests and pipelines through GraphQL (and REST
# where GraphQL can't), on any host glab is logged in to.
# `project` may be a project or a group; a group includes its subgroups.
use strict;
use warnings;
use parent 'App::Tissues::Backend';
use App::Tissues::Filter 'filter_type';
use App::Tissues::Time 'epoch';

# GraphQL types of the workItems arguments a filter can use.
my %arg_type = (
	search => 'String', state => 'IssuableState', iid => 'String',
	labelName => '[String!]', milestoneTitle => '[String!]', assigneeUsernames => '[String!]',
	milestoneWildcardId => 'MilestoneWildcardId', assigneeWildcardId => 'AssigneeWildcardId',
	authorUsername => 'String', status => 'WorkItemWidgetStatusFilterInput',
	not => 'NegatedWorkItemFilterInput', types => '[IssueType!]', confidential => 'Boolean',
	weight => 'String', releaseTag => '[String!]', subscribed => 'SubscriptionStatus',
	myReactionEmoji => 'String', healthStatusFilter => 'HealthStatusFilter',
	map({ $_ => 'Time' } map { ("${_}After", "${_}Before") } qw(created updated due closed)),
);

my %sort = (
	updated => 'UPDATED_DESC', created => 'CREATED_DESC', title => 'TITLE_ASC',
	status => 'STATUS_ASC', due => 'DUE_DATE_ASC', milestone => 'MILESTONE_DUE_ASC',
	priority => 'PRIORITY_ASC', weight => 'WEIGHT_DESC',
);

# The issues query takes the same arguments, a few with other types.
my %issue_type = (labelName => '[String]', milestoneTitle => '[String]', not => 'NegatedIssueFilterInput');

# GraphQL types of the mergeRequests arguments a filter can use.
my %mr_type = (
	search => 'String', state => 'MergeRequestState', iids => '[String!]', labelName => '[String]',
	milestoneTitle => 'String', milestoneWildcardId => 'MilestoneWildcardId',
	assigneeUsernames => '[String!]', assigneeWildcardId => 'AssigneeWildcardId',
	reviewerUsername => 'String', reviewerWildcardId => 'ReviewerWildcardId',
	authorUsername => 'String', draft => 'Boolean', not => 'MergeRequestsResolverNegatedParams',
	targetBranches => '[String!]', sourceBranches => '[String!]',
);

# GraphQL types of the pipelines arguments a filter can use.
my %pipeline_type = (status => 'PipelineStatusEnum', ref => 'String', username => 'String', ids => '[ID!]');

# Pipeline and job statuses GitLab has beyond the ones we show.
my %ci_status = (
	waiting_for_resource => 'pending', preparing => 'pending', waiting_for_callback => 'pending',
	scheduled => 'pending', canceling => 'canceled',
);

my $issue_fields = <<'GQL';
id iid title webUrl state updatedAt reference(full: true) hasParent
status { id name } milestone { id title }
assignees { nodes { id username } } labels { nodes { id title color } }
GQL

my $item_fields = <<'GQL';
id iid title webUrl state updatedAt namespace { fullPath }
widgets {
  ... on WorkItemWidgetStatus { status { id name } }
  ... on WorkItemWidgetMilestone { milestone { id title } }
  ... on WorkItemWidgetAssignees { assignees { nodes { id username } } }
  ... on WorkItemWidgetLabels { labels { nodes { id title color } } }
}
GQL

# A work item's parent, and its children with what the list shows of them.
my $parent_fields = q{parent { id iid title workItemType { name } namespace { fullPath }
    widgets { ... on WorkItemWidgetHierarchy { children(first: 100) { count nodes { state } } } } }};

my $hierarchy_fields = <<"GQL";
... on WorkItemWidgetHierarchy {
  $parent_fields
  children(first: 100) { nodes { id iid title webUrl state updatedAt namespace { fullPath }
    widgets {
      ... on WorkItemWidgetStatus { status { id name } }
      ... on WorkItemWidgetAssignees { assignees { nodes { id username } } }
    } } }
}
GQL

my $mr_fields = <<'GQL';
id iid title webUrl state draft updatedAt createdAt reference(full: true)
sourceBranch targetBranch author { username } milestone { id title }
assignees { nodes { id username } } reviewers { nodes { id username } }
labels { nodes { id title color } } headPipeline { id status path }
approved approvalsLeft approvedBy { nodes { username } } detailedMergeStatus
GQL

# A merge request as an issue or pipeline lists it.
my $mr_brief = 'iid title state webUrl reference(full: true) headPipeline { status }';

# The notes of a discussion, as the detail shows them.
my $note_fields = q{notes { nodes { system body author { username } createdAt } }};

# The same with the HTML, which history needs.
my $history_fields = q{notes { nodes { system body bodyHtml author { username } createdAt } }};

# Short words for what a to-do is about; others get their name with spaces.
my %todo_action = (
	assigned => 'assigned you', mentioned => 'mentioned you', directly_addressed => 'mentioned you',
	review_requested => 'asked for your review', approval_required => 'asked for your approval',
	added_approver => 'asked for your approval', build_failed => 'pipeline failed',
	unmergeable => "can't be merged", marked => 'added a to-do', review_submitted => 'reviewed',
	review_approved => 'approved', review_changes_requested => 'asked for changes',
	merge_train_removed => 'removed from the merge train', member_access_requested => 'asked for access',
);

my $todo_fields = <<'GQL';
id action body createdAt targetType targetUrl author { username }
target {
  ... on Todoable { name webUrl }
  ... on Issue { id iid title webUrl state reference(full: true) }
  ... on WorkItem { id iid title webUrl state namespace { fullPath } workItemType { name } }
  ... on Epic { workItemId iid title webUrl state reference(full: true) }
  ... on MergeRequest { id iid title webUrl state reference(full: true) }
}
GQL

my $pipeline_fields = <<'GQL';
id status ref commitTitle sha source duration createdAt updatedAt path
user { username } project { fullPath }
GQL

my $job_fields = <<'GQL';
stages { nodes { name jobs(first: 100) { nodes {
  id name status duration startedAt webPath allowFailure retried retryable cancelable playable
} } } }
GQL

sub new {
	my ($class, %cfg) = @_;
	my $self = $class->SUPER::new(%cfg);
	$self->{host} //= 'gitlab.com';
	$self->{limit} //= 500;
	return $self;
}

# Requests go straight to the GraphQL endpoint with glab's token, over a
# connection that is kept open. Without a token they go through `glab api`.
sub graphql {
	my ($self, $query, $vars) = @_;
	my $body = $self->{json}->encode({ query => $query, variables => $vars // {} });
	my $res = $self->post($body)
		// $self->run_json($body, 'glab', 'api', '--hostname', $self->{host}, 'graphql', '--input', '-');
	die "GitLab: $res->{errors}[0]{message}\n" if $res->{errors};
	return $res->{data};
}

# The token for this host: GITLAB_TOKEN, or the one glab keeps. Asking glab
# can take seconds, so its answer is kept in ~/.cache/tissues, readable only
# by you, until GitLab refuses it. '' when there is none.
sub token {
	my ($self) = @_;
	return $self->{token} if defined $self->{token};
	return $self->{token} = $ENV{GITLAB_TOKEN} if $ENV{GITLAB_TOKEN};
	return $self->{token} = '' if $self->{run};
	my $file = $self->token_file;
	if (open my $fh, '<', $file) {
		my $t = <$fh> // '';
		$t =~ s/\s+//g;
		return $self->{token} = $t if $t ne '';
	}
	my $t = `glab config get token --host \Q$self->{host}\E 2>/dev/null` // '';
	$t =~ s/\s+//g;
	if ($t ne '') {
		my $old = umask 077;
		if (open my $fh, '>', "$file.tmp") {
			print $fh "$t\n";
			close $fh and rename "$file.tmp", $file;
		}
		umask $old;
	}
	return $self->{token} = $t;
}

sub token_file {
	my ($self) = @_;
	require App::Tissues::Store;
	return App::Tissues::Store::cache_dir() . "/token-$self->{host}";
}

# The connection to the host, kept open; a forked process opens its own.
sub http {
	my ($self) = @_;
	if (($self->{http_pid} // 0) != $$) {
		require HTTP::Tiny;
		$self->{http} = HTTP::Tiny->new(keep_alive => 1, agent => 'tissues', timeout => 60);
		$self->{http_pid} = $$;
	}
	return $self->{http};
}

# Sends a request with the token; the response, or undef when there's no
# token or it's refused.
sub send_request {
	my ($self, $method, $url, $body) = @_;
	my $token = $self->token or return;
	my $res = $self->http->request($method, $url, {
		headers => { Authorization => "Bearer $token", 'Content-Type' => 'application/json' },
		defined $body ? (content => $body) : (),
	});
	if ($res->{status} == 401) {
		# Refused: it may have expired. Forget it, so the next process asks glab
		# again, and use glab from now on.
		unlink $self->token_file;
		$self->{token} = '';
		return;
	}
	return $res;
}

# Posts to the GraphQL endpoint; undef when there's no token or it's refused.
sub post {
	my ($self, $body) = @_;
	my $res = $self->send_request(POST => "https://$self->{host}/api/graphql", $body) or return;
	die "GitLab: $res->{status} $res->{reason}\n" if !$res->{success} && $res->{status} != 400;
	return $self->{json}->decode($res->{content});
}

# A REST call to /api/v4/$path: the answer decoded, or as text when $text is
# set. Without a token it goes through `glab api`.
sub rest {
	my ($self, $method, $path, $data, $text) = @_;
	my $body = defined $data ? $self->{json}->encode($data) : undef;
	if (my $res = $self->send_request($method, "https://$self->{host}/api/v4/$path", $body)) {
		if (!$res->{success}) {
			my $err = eval { $self->{json}->decode($res->{content}) } // {};
			my $msg = ref $err eq 'HASH' ? $err->{message} // $err->{error} : undef;
			$msg = $self->{json}->encode($msg) if ref $msg;
			die "GitLab: " . ($msg // "$res->{status} $res->{reason}") . "\n";
		}
		return $res->{content} if $text;
		return $res->{content} =~ /\S/ ? $self->{json}->decode($res->{content}) : {};
	}
	my @cmd = ('glab', 'api', '--hostname', $self->{host}, '-X', $method, $path,
		defined $body ? ('-H', 'Content-Type: application/json', '--input', '-') : ());
	return $text ? $self->run_text($body, @cmd) : $self->run_json($body, @cmd);
}

# Runs a mutation and dies with the errors it gives back.
sub mutate {
	my ($self, $name, $input, $fields) = @_;
	my $type = ucfirst($name) . 'Input';
	$type = 'CreateNoteInput' if $name eq 'createNote';
	my $data = $self->graphql("mutation(\$input: $type!) { $name(input: \$input) { errors ${\ ($fields // '') } } }",
		{ input => $input });
	my $errors = $data->{$name}{errors} // [];
	die "GitLab: @$errors\n" if @$errors;
	return $data->{$name};
}

sub me {
	my ($self) = @_;
	$self->{me} //= $self->graphql('{ currentUser { username } }')->{currentUser}{username};
}

# A username from a filter, with 'me' as the signed-in user.
sub user_name {
	my ($self, $name) = @_;
	return $name eq 'me' ? $self->me : $name;
}

# The project or group a filter asks about.
sub path_of {
	my ($self, $f) = @_;
	return $f->{project} || $self->project || die "No project given. Use project:group/name.\n";
}

# The REST path of an item's project.
sub project_api {
	my ($self, $item) = @_;
	require URI::Escape;
	return 'projects/' . URI::Escape::uri_escape($item->{project});
}

# The number at the end of a global ID such as gid://gitlab/Ci::Pipeline/12.
sub gid_number { defined $_[1] && $_[1] =~ m{(\d+)$} ? $1 : $_[1] }

# Whether an item is a merge request.
sub is_mr { ($_[1]{kind} // '') eq 'mr' }

# The workItems arguments for a filter, without sort.
sub filter_args {
	my ($self, $f) = @_;
	# A deep copy, since "not" is filled in below.
	my %a = ref $f->{native} eq 'HASH' ? %{ $self->{json}->decode($self->{json}->encode($f->{native})) } : ();
	# An item asked for by number is found whether it is open or closed.
	$a{iid} = "$f->{number}" if defined $f->{number};
	$a{state} = $f->{state} // (defined $f->{number} ? 'all' : 'opened');
	$a{search} = $f->{search} if defined $f->{search};
	$a{labelName} = $f->{label} if $f->{label};
	$a{not}{labelName} = $f->{not_label} if $f->{not_label};
	if (my $m = $f->{milestone}) {
		$m =~ /^(none|any|upcoming|started)$/i ? ($a{milestoneWildcardId} = uc $m) : ($a{milestoneTitle} = [$m]);
	}
	$a{not}{milestoneTitle} = [ $f->{not_milestone} ] if $f->{not_milestone};
	if (my $as = $f->{assignee}) {
		@$as == 1 && $as->[0] =~ /^(none|any)$/i ? ($a{assigneeWildcardId} = uc $as->[0])
			: ($a{assigneeUsernames} = [ map { $self->user_name($_) } @$as ]);
	}
	$a{not}{assigneeUsernames} = [ map { $self->user_name($_) } @{ $f->{not_assignee} } ] if $f->{not_assignee};
	$a{status} = { name => $f->{status} } if $f->{status};
	$a{authorUsername} = $self->user_name($f->{author}) if $f->{author};
	return \%a;
}

# The mergeRequests arguments for a filter, without sort. GitLab takes one
# reviewer, so only the first is used.
sub mr_args {
	my ($self, $f) = @_;
	my %a;
	$a{iids} = [ "$f->{number}" ] if defined $f->{number};
	$a{state} = $f->{state} // (defined $f->{number} ? 'all' : 'opened');
	$a{search} = $f->{search} if defined $f->{search} && $f->{search} ne '';
	$a{labelName} = $f->{label} if $f->{label};
	$a{not}{labelName} = $f->{not_label} if $f->{not_label};
	if (my $m = $f->{milestone}) {
		$m =~ /^(none|any|upcoming|started)$/i ? ($a{milestoneWildcardId} = uc $m) : ($a{milestoneTitle} = $m);
	}
	$a{not}{milestoneTitle} = $f->{not_milestone} if $f->{not_milestone};
	if (my $as = $f->{assignee}) {
		@$as == 1 && $as->[0] =~ /^(none|any)$/i ? ($a{assigneeWildcardId} = uc $as->[0])
			: ($a{assigneeUsernames} = [ map { $self->user_name($_) } @$as ]);
	}
	$a{not}{assigneeUsernames} = [ map { $self->user_name($_) } @{ $f->{not_assignee} } ] if $f->{not_assignee};
	if (my ($r) = @{ $f->{reviewer} // [] }) {
		$r =~ /^(none|any)$/i ? ($a{reviewerWildcardId} = uc $r) : ($a{reviewerUsername} = $self->user_name($r));
	}
	$a{not}{reviewerUsername} = $self->user_name($f->{not_reviewer}[0]) if $f->{not_reviewer};
	$a{authorUsername} = $self->user_name($f->{author}) if $f->{author};
	$a{draft} = $f->{draft} eq 'yes' ? JSON::PP::true : JSON::PP::false if $f->{draft};
	$a{targetBranches} = [ $f->{target} ] if $f->{target};
	$a{sourceBranches} = [ $f->{branch} ] if $f->{branch};
	return \%a;
}

# The pipelines arguments for a filter.
sub pipeline_args {
	my ($self, $f) = @_;
	my %a;
	$a{ids} = [ "gid://gitlab/Ci::Pipeline/$f->{number}" ] if defined $f->{number};
	$a{status} = uc $f->{status} if $f->{status};
	$a{ref} = $f->{branch} if $f->{branch};
	$a{username} = $self->user_name($f->{author}) if $f->{author};
	return \%a;
}

# The filter hash for workItems arguments, as a saved view stores them.
sub args_filter {
	my ($self, $a) = @_;
	my %a = %{ $a // {} };
	my %f;
	$f{state} = delete $a{state} if $a{state};
	$f{search} = delete $a{search} if defined $a{search};
	$f{label} = delete $a{labelName} if $a{labelName};
	$f{milestone} = (delete $a{milestoneTitle})->[0] if $a{milestoneTitle};
	$f{milestone} = lc delete $a{milestoneWildcardId} if $a{milestoneWildcardId};
	$f{assignee} = delete $a{assigneeUsernames} if $a{assigneeUsernames};
	$f{assignee} = [ lc delete $a{assigneeWildcardId} ] if $a{assigneeWildcardId};
	$f{status} = (delete $a{status})->{name} if $a{status} && $a{status}{name};
	$f{author} = delete $a{authorUsername} if $a{authorUsername};
	if (my $not = delete $a{not}) {
		$f{not_label} = delete $not->{labelName} if $not->{labelName};
		$f{not_milestone} = (delete $not->{milestoneTitle})->[0] if $not->{milestoneTitle};
		$f{not_assignee} = delete $not->{assigneeUsernames} if $not->{assigneeUsernames};
		$a{not} = $not if %$not;
	}
	delete @a{qw(fullPath)};
	# Arguments we can't pass on are dropped; the UI says which.
	my @dropped = grep { !$arg_type{$_} } keys %a;
	delete @a{@dropped};
	$f{native} = \%a if %a;
	$f{dropped} = \@dropped if @dropped;
	return \%f;
}

# Whether a path is a project or a group, asked for once.
sub kind {
	my ($self, $path) = @_;
	$self->{kind}{$path} //= do {
		my $d = $self->graphql('query($p: ID!) { project(fullPath: $p) { id } group(fullPath: $p) { id } }', { p => $path });
		$d->{project} ? 'project' : $d->{group} ? 'group' : die "GitLab: no project or group $path\n";
	};
}

# How each type of filter is listed: the connection, its arguments and
# their types, the fields of a node, the sort type and how a node becomes
# an item. Issues come from the issues query: it filters the same way as
# workItems and answers in half the time.
sub list_spec {
	my ($self, $f) = @_;
	my $type = filter_type($f);
	return { field => 'mergeRequests', args => $self->mr_args($f), types => \%mr_type,
		fields => $mr_fields, sort => 'MergeRequestSort', map => 'mr_item' } if $type eq 'mr';
	return { field => 'pipelines', args => $self->pipeline_args($f), types => \%pipeline_type,
		fields => $pipeline_fields, map => 'pipeline_item', project_only => 1 } if $type eq 'pipeline';
	return { field => 'issues', args => $self->filter_args($f), types => { %arg_type, %issue_type },
		fields => $issue_fields, sort => 'IssueSort', map => 'issue_item' };
}

# The list query for a filter: returns the query, its variables, whether it
# asks a project or a group, and the spec. Paged asks for nodes, else the count.
sub list_query {
	my ($self, $f, $paged) = @_;
	my $s = $self->list_spec($f);
	my $path = $self->path_of($f);
	my $kind = $self->kind($path);
	die "GitLab: pipelines are listed per project; $path is a group. Use project:$path/name.\n"
		if $s->{project_only} && $kind eq 'group';
	my $args = $s->{args};
	my %vars = (%$args, path => $path);
	my $sorted = $paged && $s->{sort};
	$vars{sort} = $sort{ $f->{sort} // '' } // uc($f->{sort} // 'UPDATED_DESC') if $sorted;
	my $decl = join ', ', '$path: ID!', $sorted ? "\$sort: $s->{sort}" : (), $paged ? '$after: String' : (),
		map { "\$$_: $s->{types}{$_}" } sort keys %$args;
	my $pass = join ', ', $sorted ? 'sort: $sort' : (), $paged ? ('after: $after', 'first: 100') : (),
		$kind eq 'group' ? 'includeSubgroups: true' : (), map { "$_: \$$_" } sort keys %$args;
	my $body = $paged ? "pageInfo { hasNextPage endCursor } nodes { $s->{fields} }" : 'count';
	my $call = $pass ne "" ? "$s->{field}($pass)" : $s->{field};
	return ("query($decl) { $kind(fullPath: \$path) { $call { $body } } }", \%vars, $kind, $s);
}

sub search {
	my ($self, $f, $on_page) = @_;
	my ($query, $vars, $kind, $s) = $self->list_query($f, 1);
	my $to_item = $s->{map};
	my @items;
	while (1) {
		my $conn = $self->graphql($query, $vars)->{$kind}{ $s->{field} };
		my @page = map { $self->$to_item($_) } @{ $conn->{nodes} };
		$self->add_parents(\@page) if $to_item eq 'issue_item';
		push @items, @page;
		$on_page->(\@page) if $on_page;
		last if !$conn->{pageInfo}{hasNextPage} || @items >= $self->{limit};
		$vars->{after} = $conn->{pageInfo}{endCursor};
	}
	return \@items;
}

sub count {
	my ($self, $f) = @_;
	my ($query, $vars, $kind, $s) = $self->list_query($f);
	return $self->graphql($query, $vars)->{$kind}{ $s->{field} }{count};
}

# The issues query only tells whether an issue has a parent. One more request
# finds the parents of those that have one, with how many of each parent's
# children are done, and the parents on the page get that count too.
sub add_parents {
	my ($self, $page) = @_;
	my %iids;
	push @{ $iids{ $_->{project} } }, $_->{ref} =~ s/^#//r for grep { delete $_->{_has_parent} } @$page;
	return if !%iids;
	my @paths = sort keys %iids;
	my $query = join ' ', 'query {', (map { sprintf 'p%d: project(fullPath: "%s") { workItems(iids: [%s], first: 100) { nodes { iid widgets { %s } } } }',
		$_, $paths[$_], join(',', map { qq{"$_"} } @{ $iids{ $paths[$_] } }), "... on WorkItemWidgetHierarchy { $parent_fields }" } 0 .. $#paths), '}';
	my $data = eval { $self->graphql($query) } or return;
	my %by_ref = map { ($_->{project} . $_->{ref}) => $_ } @$page;
	for my $i (0 .. $#paths) {
		for my $n (@{ $data->{"p$i"}{workItems}{nodes} // [] }) {
			my ($h) = grep { exists $_->{parent} } @{ $n->{widgets} };
			my $p = $h && $h->{parent} or next;
			my $item = $by_ref{"$paths[$i]#$n->{iid}"} or next;
			$item->{parent} = $self->parent_of($p);
			my $parent = $by_ref{ $item->{parent}{project} . $item->{parent}{ref} };
			$parent->{subtasks} = $item->{parent}{subtasks} if $parent && $item->{parent}{subtasks};
		}
	}
}

# The parent key of an item, from a parent node.
sub parent_of {
	my ($self, $p) = @_;
	my ($w) = grep { $_->{children} } @{ $p->{widgets} // [] };
	my @kids = $w ? @{ $w->{children}{nodes} } : ();
	return {
		id => $p->{id}, title => $p->{title}, project => $p->{namespace}{fullPath},
		ref => (($p->{workItemType}{name} // '') eq 'Epic' ? '&' : '#') . $p->{iid},
		@kids ? (subtasks => { done => scalar(grep { lc $_->{state} eq 'closed' } @kids), total => $w->{children}{count} // scalar @kids }) : (),
	};
}

# An item from an issues node, which has fields where a work item has widgets.
sub issue_item {
	my ($self, $n) = @_;
	my ($project) = ($n->{reference} // '') =~ /^(.*)#\d+$/;
	my $item = $self->to_item({ %$n, id => $n->{id} =~ s{/Issue/}{/WorkItem/}r, namespace => { fullPath => $project },
		widgets => [ map { { $_ => $n->{$_} } } qw(status milestone assignees labels) ] });
	$item->{_has_parent} = 1 if $n->{hasParent};
	return $item;
}

# The item keys for a list of label nodes.
sub label_keys {
	my ($self, $labels) = @_;
	my @labels = @{ $labels // [] };
	return (
		labels => [ map { $_->{title} } @labels ],
		label_colours => { map { $_->{color} ? ($_->{title} => lc $_->{color}) : () } @labels },
		_label_ids => { map { $_->{title} => $_->{id} } @labels },
	);
}

# The item keys for a list of assignee nodes.
sub assignee_keys {
	my ($self, $who) = @_;
	my @who = @{ $who // [] };
	return (assignees => [ map { $_->{username} } @who ], _assignee_ids => { map { $_->{username} => $_->{id} } @who });
}

sub to_item {
	my ($self, $n) = @_;
	my %w = map { %$_ } @{ $n->{widgets} };
	my @labels = @{ $w{labels}{nodes} // [] };
	# A status:: label, such as QA, counts where the status field says no more than "new".
	my ($label) = map { $_->{title} =~ /^status::(.*)/ ? lc $1 : () } @labels;
	my $status = lc($w{status}{name} // '');
	return {
		kind => 'issue', id => $n->{id}, ref => "#$n->{iid}", title => $n->{title}, url => $n->{webUrl},
		project => $n->{namespace}{fullPath}, state => lc $n->{state}, updated => $n->{updatedAt},
		status => $label && ($status eq '' || $status eq 'new') ? $label : $status || 'new',
		milestone => $w{milestone} ? $w{milestone}{title} : undef,
		$self->assignee_keys($w{assignees}{nodes}),
		$self->label_keys(\@labels),
	};
}

# A pipeline or job status as we show it, lower case.
sub ci_status {
	my ($self, $s) = @_;
	$s = lc($s // '');
	return $ci_status{$s} // $s;
}

# The web address of a path GitLab gives, such as a pipeline's.
sub web { defined $_[1] ? "https://$_[0]{host}$_[1]" : undef }

# A merge request item from a mergeRequests node.
sub mr_item {
	my ($self, $n) = @_;
	my ($project) = ($n->{reference} // '') =~ /^(.*)!\d+$/;
	my $state = lc $n->{state};
	my $p = $n->{headPipeline};
	my $merge = $n->{detailedMergeStatus} // '';
	return {
		kind => 'mr', id => $n->{id}, number => $n->{iid}, ref => "!$n->{iid}", title => $n->{title},
		url => $n->{webUrl}, project => $project, state => $state,
		status => $n->{draft} && $state eq 'opened' ? 'draft' : $state eq 'opened' ? 'open' : $state,
		updated => $n->{updatedAt}, created => $n->{createdAt},
		author => $n->{author} ? $n->{author}{username} : undef,
		reviewers => [ map { $_->{username} } @{ $n->{reviewers}{nodes} // [] } ],
		branch => $n->{sourceBranch}, target => $n->{targetBranch},
		milestone => $n->{milestone} ? $n->{milestone}{title} : undef,
		$self->assignee_keys($n->{assignees}{nodes}),
		$self->label_keys($n->{labels}{nodes}),
		pipeline => $p ? { id => $self->gid_number($p->{id}), status => $self->ci_status($p->{status}),
			url => $self->web($p->{path}), project => $project } : undef,
		approved => $n->{approved} ? 1 : 0,
		approvals => scalar @{ $n->{approvedBy}{nodes} // [] },
		approvals_left => $n->{approvalsLeft},
		mergeable => $merge eq 'MERGEABLE' ? 1 : $merge =~ /^(|UNCHECKED|CHECKING|PREPARING|APPROVALS_SYNCING)$/ ? undef : 0,
	};
}

# A pipeline item from a pipelines node.
sub pipeline_item {
	my ($self, $n) = @_;
	my $id = $self->gid_number($n->{id});
	my $status = $self->ci_status($n->{status});
	return {
		kind => 'pipeline', id => $id, number => $id, ref => "#$id",
		title => (split /\n/, $n->{commitTitle} // '')[0] // '', url => $self->web($n->{path}),
		project => $n->{project}{fullPath}, status => $status, state => $status,
		branch => $n->{ref}, author => $n->{user} ? $n->{user}{username} : undef,
		updated => $n->{updatedAt}, created => $n->{createdAt}, duration => $n->{duration},
		source => $n->{source}, sha => substr($n->{sha} // '', 0, 8),
		labels => [], label_colours => {}, assignees => [],
	};
}

# A merge request as an issue or pipeline lists it.
sub mr_brief {
	my ($self, $n) = @_;
	my ($project) = ($n->{reference} // '') =~ /^(.*)!\d+$/;
	return { ref => "!$n->{iid}", number => $n->{iid}, title => $n->{title}, state => lc $n->{state},
		url => $n->{webUrl}, project => $project,
		pipeline_status => $n->{headPipeline} ? $self->ci_status($n->{headPipeline}{status}) : undef };
}

# The jobs of a pipeline node, stage by stage; retried jobs are left out.
sub to_jobs {
	my ($self, $p) = @_;
	return [] if !$p;
	my @jobs;
	for my $stage (@{ $p->{stages}{nodes} // [] }) {
		push @jobs, map { {
			id => $self->gid_number($_->{id}), name => $_->{name}, stage => $stage->{name},
			status => $self->ci_status($_->{status}), duration => $_->{duration}, started => $_->{startedAt},
			url => $self->web($_->{webPath}), allow_failure => $_->{allowFailure} ? 1 : 0,
			can_retry => $_->{retryable} ? 1 : 0, can_cancel => $_->{cancelable} ? 1 : 0, can_play => $_->{playable} ? 1 : 0,
		} } grep { !$_->{retried} } @{ $stage->{jobs}{nodes} // [] };
	}
	return \@jobs;
}

# The notes of a list of discussion nodes.
sub notes_of {
	my ($self, $discussions) = @_;
	return map { @{ $_->{notes}{nodes} } } @{ $discussions // [] };
}

# The comments of a list of discussion nodes, without system notes.
sub comments_of {
	my ($self, $discussions) = @_;
	[ map { { author => $_->{author}{username}, created => $_->{createdAt}, body => $_->{body} } }
		grep { !$_->{system} } $self->notes_of($discussions) ];
}

# What happened to an item: the system notes of a list of discussion nodes.
sub history_of {
	my ($self, $discussions) = @_;
	[ map { my $labels = note_labels($_);
		{ author => $_->{author}{username}, created => $_->{createdAt}, text => $self->note_text($_), $labels ? (labels => $labels) : () } }
		grep { $_->{system} } $self->notes_of($discussions) ];
}

# A system note as short text: its first line, without markup. The HTML has
# the names of labels that the text gives by number.
sub note_text {
	my ($self, $n) = @_;
	my ($t) = ($n->{bodyHtml} // '') =~ m{<p[^>]*>(.*?)</p>}s;
	$t //= (split /\n/, $n->{body} // '')[0] // '';
	$t =~ s/<[^>]*>//g;
	$t = unhtml($t);
	$t =~ s/\[([^\]]*)\]\([^)]*\)/$1/g;
	$t =~ s/\*\*//g;
	$t =~ s/(^|\s)[~@]"([^"]+)"/$1$2/g;
	$t =~ s/(^|\s)[~@%]([^\s"]+)/$1$2/g;
	$t =~ s/\S*%"([^"]+)"/$1/g;
	$t =~ s/ \(moved\)//g;
	$t =~ s/ this (?:merge request|issue|task|work item|epic)\b//;
	$t =~ s/^(mentioned in) (?:merge request|issue|task|epic) /$1 /;
	$t = 'changed the title' if $t =~ /^changed title from/;
	$t =~ s/\s+/ /g;
	$t =~ s/^ | $//g;
	return lcfirst $t;
}

# The labels a system note names, as [name, colour], in the order it names
# them. Two labels can share a name, as a group's and a project's can.
sub note_labels {
	my ($n) = @_;
	my ($p) = ($n->{bodyHtml} // '') =~ m{<p[^>]*>(.*?)</p>}s or return undef;
	my @labels;
	while ($p =~ m{<span class="gl-label-text[^"]*"[^>]*?style="background-color: (#[0-9a-f]{6})"[^>]*>([^<]*)</span>}gi) {
		push @labels, [ unhtml($2), lc $1 ];
	}
	return @labels ? \@labels : undef;
}

# Text with HTML's entities turned back into characters.
sub unhtml {
	my ($t) = @_;
	$t =~ s/&#x([0-9a-f]+);/chr hex $1/gie;
	$t =~ s/&#(\d+);/chr $1/ge;
	$t =~ s/&(lt|gt|quot|amp);/{ lt => '<', gt => '>', quot => '"', amp => '&' }->{$1}/ge;
	return $t;
}

sub item {
	my ($self, $item) = @_;
	my $kind = $item->{kind} // 'issue';
	return $self->mr_detail($item) if $kind eq 'mr';
	return $self->pipeline_detail($item) if $kind eq 'pipeline';
	my $data = $self->graphql(<<"GQL", { id => $item->{id} });
query(\$id: WorkItemID!) { workItem(id: \$id) {
  $item_fields
  author { username } createdAt
  workItemType { widgetDefinitions { ... on WorkItemWidgetDefinitionStatus { allowedStatuses { id name } } } }
  widgets {
    ... on WorkItemWidgetDescription { description }
    $hierarchy_fields
    ... on WorkItemWidgetNotes {
      discussions(first: 100, filter: ONLY_COMMENTS) { nodes { $note_fields } }
      history: discussions(first: 100, filter: ONLY_ACTIVITY, sort: CREATED_DESC) { nodes { $history_fields } } }
    ... on WorkItemWidgetDevelopment {
      closingMergeRequests(first: 20) { nodes { mergeRequest { $mr_brief } } }
      relatedMergeRequests(first: 20) { nodes { $mr_brief } } }
  }
} }
GQL
	my $n = $data->{workItem} or die "GitLab: $item->{ref} not found\n";
	my $d = $self->to_item($n);
	my %w = map { %$_ } @{ $n->{widgets} };
	$d->{author} = $n->{author}{username};
	$d->{created} = $n->{createdAt};
	$d->{description} = $w{description} // '';
	$d->{comments} = $self->comments_of($w{discussions}{nodes});
	# The newest 100 changes, oldest first.
	$d->{history} = $self->history_of([ reverse @{ $w{history}{nodes} // [] } ]);
	$self->add_state_events($d, $self->project_api($item) . "/issues/$item->{number}") if $item->{number} && ($d->{ref} // '') !~ /^&/;
	my %seen;
	$d->{mrs} = [ grep { !$seen{"$_->{project}$_->{ref}"}++ } map { $self->mr_brief($_) }
		(map { $_->{mergeRequest} // () } @{ $w{closingMergeRequests}{nodes} // [] }),
		@{ $w{relatedMergeRequests}{nodes} // [] } ];
	# Subtasks, and the parent, from the hierarchy.
	my ($h) = grep { exists $_->{children} } @{ $n->{widgets} };
	if ($h) {
		$d->{parent} = $self->parent_of($h->{parent}) if $h->{parent};
		my @kids = map { $self->to_item($_) } @{ $h->{children}{nodes} // [] };
		$d->{subtasks} = \@kids;
	}
	my ($def) = grep { $_->{allowedStatuses} } @{ $n->{workItemType}{widgetDefinitions} };
	$d->{_statuses} = [ map { { id => $_->{id}, name => $_->{name} } } @{ $def ? $def->{allowedStatuses} : [] } ];
	return $d;
}

# Closes, reopens and merges. GitLab keeps these as state events rather than
# notes, so they come from REST and join the history in time order. One that
# a note already tells, as older items have, is left out.
sub add_state_events {
	my ($self, $d, $path) = @_;
	my $events = eval { $self->rest(GET => "$path/resource_state_events?per_page=100") };
	return if ref $events ne 'ARRAY';
	my @history = @{ $d->{history} // [] };
	for my $e (@$events) {
		my $state = $e->{state} // next;
		my $at = epoch($e->{created_at}) // 0;
		next if grep { ($_->{text} // '') =~ /^\Q$state\E\b/ && abs((epoch($_->{created}) // 0) - $at) < 120 } @history;
		push @history, { author => $e->{user} && $e->{user}{username}, created => $e->{created_at},
			text => $state . ($e->{source_commit} ? ' via commit ' . substr($e->{source_commit}, 0, 8) : '') };
	}
	$d->{history} = [ sort { (epoch($a->{created}) // 0) <=> (epoch($b->{created}) // 0) } @history ];
}


# A merge request's detail: description, comments, changes, approvals and
# the jobs of its head pipeline, in one request.
sub mr_detail {
	my ($self, $item) = @_;
	my $data = $self->graphql(<<"GQL", { path => $item->{project}, iid => "$item->{number}" });
query(\$path: ID!, \$iid: String!) { project(fullPath: \$path) { mergeRequest(iid: \$iid) {
  $mr_fields
  description conflicts diffStats { path additions deletions }
  headPipeline { $job_fields }
  discussions(first: 100) { nodes { $history_fields } }
} } }
GQL
	my $n = $data->{project} && $data->{project}{mergeRequest} or die "GitLab: $item->{ref} not found\n";
	my $d = $self->mr_item($n);
	$d->{description} = $n->{description} // '';
	$d->{comments} = $self->comments_of($n->{discussions}{nodes});
	$d->{history} = $self->history_of($n->{discussions}{nodes});
	$self->add_state_events($d, $self->mr_api($item));
	$d->{changes} = [ map { { path => $_->{path}, additions => $_->{additions}, deletions => $_->{deletions} } }
		@{ $n->{diffStats} // [] } ];
	$d->{approved_by} = [ map { $_->{username} } @{ $n->{approvedBy}{nodes} // [] } ];
	$d->{conflicts} = $n->{conflicts} ? 1 : 0;
	$d->{pipeline}{jobs} = $self->to_jobs($n->{headPipeline}) if $d->{pipeline};
	return $d;
}

# A pipeline node with its jobs and merge request.
sub pipeline_node {
	my ($self, $p) = @_;
	my $data = $self->graphql(<<"GQL", { path => $p->{project}, id => "gid://gitlab/Ci::Pipeline/$p->{id}" });
query(\$path: ID!, \$id: CiPipelineID!) { project(fullPath: \$path) { pipeline(id: \$id) {
  $pipeline_fields
  mergeRequest { $mr_brief }
  $job_fields
} } }
GQL
	return $data->{project} && $data->{project}{pipeline} || die "GitLab: pipeline $p->{id} not found\n";
}

# A pipeline's detail: its jobs, and the merge request it ran for.
sub pipeline_detail {
	my ($self, $item) = @_;
	my $n = $self->pipeline_node($item);
	my $d = $self->pipeline_item($n);
	$d->{jobs} = $self->to_jobs($n);
	$d->{mrs} = $n->{mergeRequest} ? [ $self->mr_brief($n->{mergeRequest}) ] : [];
	return $d;
}

# The jobs of a pipeline item, or of a merge request's head pipeline.
sub jobs {
	my ($self, $item) = @_;
	my $p = $self->is_mr($item) ? $item->{pipeline} : $item;
	return [] if !$p;
	return $self->to_jobs($self->pipeline_node({ %$p, project => $p->{project} // $item->{project} }));
}

# A job's log as text, made readable.
sub job_log {
	my ($self, $job, $item) = @_;
	require Encode;
	my $log = $self->rest(GET => $self->project_api($item) . "/jobs/$job->{id}/trace", undef, 1);
	return $self->clean_log(Encode::decode('UTF-8', $log // ''));
}

sub statuses {
	my ($self, $item) = @_;
	return [] if $self->is_mr($item);
	$item->{_statuses} // $self->item($item)->{_statuses};
}

# Runs a paged query on project(fullPath) or group(fullPath), whichever exists.
sub _paged {
	my ($self, $item, $field, $args, $fields) = @_;
	my @out;
	my %vars = (path => $item->{project});
	while (1) {
		my $data = $self->graphql("query(\$path: ID!, \$after: String) {"
			. " project(fullPath: \$path) { $field(first: 100, after: \$after, $args) { pageInfo { hasNextPage endCursor } nodes { $fields } } } }",
			\%vars);
		my $conn = $data->{project}{$field};
		push @out, @{ $conn->{nodes} };
		last if !$conn->{pageInfo}{hasNextPage} || @out >= 1000;
		$vars{after} = $conn->{pageInfo}{endCursor};
	}
	return \@out;
}

sub milestones {
	my ($self, $item) = @_;
	[ map { { id => $_->{id}, name => $_->{title} } }
		@{ $self->_paged($item, 'milestones', 'includeAncestors: true, state: active, sort: DUE_DATE_ASC', 'id title') } ];
}

sub labels {
	my ($self, $item) = @_;
	[ sort { lc $a->{name} cmp lc $b->{name} }
		map { { id => $_->{id}, name => $_->{title}, colour => lc($_->{color} // ''), full => $_->{__typename} eq 'GroupLabel' ? 'group label' : 'project label' } }
		@{ $self->_paged($item, 'labels', 'includeAncestorGroups: true', 'id title color __typename') } ];
}

sub users {
	my ($self, $item) = @_;
	my %seen;
	[ sort { lc $a->{name} cmp lc $b->{name} } grep { !$seen{ $_->{id} }++ }
		map { $_->{user} ? { id => $_->{user}{id}, name => $_->{user}{username}, full => $_->{user}{name} } : () }
		@{ $self->_paged($item, 'projectMembers', 'relations: [DIRECT, INHERITED, INVITED_GROUPS]', 'user { id username name }') } ];
}

sub update {
	my ($self, $item, %input) = @_;
	$self->mutate('workItemUpdate', { id => $item->{id}, %input });
}

# Runs a mergeRequest* mutation on a merge request.
sub mr_mutate {
	my ($self, $name, $item, %input) = @_;
	$self->mutate($name, { projectPath => $item->{project}, iid => "$item->{number}", %input });
}

sub set_status {
	my ($self, $item, $opt) = @_;
	die "GitLab: merge requests have no status\n" if $self->is_mr($item);
	$self->update($item, statusWidget => { status => $opt->{id} });
}

sub set_milestone {
	my ($self, $item, $m) = @_;
	return $self->mr_mutate('mergeRequestSetMilestone', $item, milestoneId => $m ? $m->{id} : undef) if $self->is_mr($item);
	$self->update($item, milestoneWidget => { milestoneId => $m ? $m->{id} : undef });
}

sub set_assignees {
	my ($self, $item, $who) = @_;
	return $self->mr_mutate('mergeRequestSetAssignees', $item,
		assigneeUsernames => [ map { $_->{name} } @$who ], operationMode => 'REPLACE') if $self->is_mr($item);
	$self->update($item, assigneesWidget => { assigneeIds => [ map { $_->{id} } @$who ] });
}

sub set_state {
	my ($self, $item, $state) = @_;
	return $self->mr_mutate('mergeRequestUpdate', $item, state => $state eq 'close' ? 'CLOSED' : 'OPEN')
		if $self->is_mr($item);
	$self->update($item, stateEvent => uc $state);
}

sub set_labels {
	my ($self, $item, $add, $remove) = @_;
	if ($self->is_mr($item)) {
		for ([ ADD => $add ], [ REMOVE => $remove ]) {
			my ($mode, $opts) = @$_;
			$self->mr_mutate('mergeRequestSetLabels', $item, labelIds => [ map { $_->{id} } @$opts ], operationMode => $mode)
				if @$opts;
		}
		return;
	}
	$self->update($item, labelsWidget => {
		addLabelIds => [ map { $_->{id} } @$add ],
		removeLabelIds => [ map { $_->{id} } @$remove ],
	});
}

sub set_reviewers {
	my ($self, $item, $who) = @_;
	$self->mr_mutate('mergeRequestSetReviewers', $item, reviewerUsernames => [ map { $_->{name} } @$who ], operationMode => 'REPLACE');
}

sub set_draft {
	my ($self, $item, $draft) = @_;
	$self->mr_mutate('mergeRequestSetDraft', $item, draft => $draft ? JSON::PP::true : JSON::PP::false);
}

sub comment {
	my ($self, $item, $text) = @_;
	$self->mutate('createNote', { noteableId => $item->{id}, body => $text });
}

# The REST path of a merge request.
sub mr_api {
	my ($self, $item) = @_;
	return $self->project_api($item) . "/merge_requests/$item->{number}";
}

sub approve   { $_[0]->rest(POST => $_[0]->mr_api($_[1]) . '/approve') }
sub unapprove { $_[0]->rest(POST => $_[0]->mr_api($_[1]) . '/unapprove') }

# Merges now, or when the pipeline succeeds (auto-merge).
sub merge {
	my ($self, $item, %opt) = @_;
	my %body;
	$body{squash} = $opt{squash} ? JSON::PP::true : JSON::PP::false if exists $opt{squash};
	$body{should_remove_source_branch} = $opt{remove_branch} ? JSON::PP::true : JSON::PP::false if exists $opt{remove_branch};
	# auto_merge is the newer name; older GitLab reads the other.
	$body{auto_merge} = $body{merge_when_pipeline_succeeds} = JSON::PP::true if $opt{when_pipeline_succeeds};
	$self->rest(PUT => $self->mr_api($item) . '/merge', \%body);
}

sub retry_pipeline  { $_[0]->rest(POST => $_[0]->project_api($_[1]) . "/pipelines/$_[1]{id}/retry") }
sub cancel_pipeline { $_[0]->rest(POST => $_[0]->project_api($_[1]) . "/pipelines/$_[1]{id}/cancel") }
sub retry_job       { $_[0]->rest(POST => $_[0]->project_api($_[2]) . "/jobs/$_[1]{id}/retry") }
sub cancel_job      { $_[0]->rest(POST => $_[0]->project_api($_[2]) . "/jobs/$_[1]{id}/cancel") }
sub play_job        { $_[0]->rest(POST => $_[0]->project_api($_[2]) . "/jobs/$_[1]{id}/play") }

# The issue, merge request or pipeline list on the web with the same filter,
# as near as its URL can say it.
sub web_url {
	my ($self, $f) = @_;
	require URI::Escape;
	my $path = $self->path_of($f);
	my $type = filter_type($f);
	my $base = "https://$self->{host}/$path/-/" . { issue => 'issues', mr => 'merge_requests', pipeline => 'pipelines' }->{$type};
	return "$base/$f->{number}" if defined $f->{number};
	my @q = $type eq 'pipeline' ? $self->pipeline_web_query($f) : $self->web_query($f, $type);
	my @pairs;
	push @pairs, URI::Escape::uri_escape_utf8(shift @q) . '=' . URI::Escape::uri_escape_utf8(shift @q) while @q;
	return @pairs ? "$base?" . join '&', @pairs : $base;
}

# The web list's query parameters for an issue or merge request filter.
sub web_query {
	my ($self, $f, $type) = @_;
	my @q = (state => $f->{state} // 'opened');
	push @q, map { ('label_name[]' => $_) } @{ $f->{label} // [] };
	push @q, map { ('not[label_name][]' => $_) } @{ $f->{not_label} // [] };
	if (my $m = $f->{milestone}) { push @q, milestone_title => $m =~ /^(none|any|upcoming|started)$/i ? ucfirst lc $m : $m }
	push @q, 'not[milestone_title]' => $f->{not_milestone} if $f->{not_milestone};
	for my $a (@{ $f->{assignee} // [] }) { push @q, $a =~ /^(none|any)$/i ? (assignee_id => ucfirst lc $a) : ('assignee_username[]' => $self->user_name($a)) }
	push @q, map { ('not[assignee_username][]' => $self->user_name($_)) } @{ $f->{not_assignee} // [] };
	push @q, author_username => $self->user_name($f->{author}) if $f->{author};
	if ($type eq 'mr') {
		for my $r (@{ $f->{reviewer} // [] }) { push @q, $r =~ /^(none|any)$/i ? (reviewer_id => ucfirst lc $r) : (reviewer_username => $self->user_name($r)) }
		push @q, draft => $f->{draft} if $f->{draft};
		push @q, target_branch => $f->{target} if $f->{target};
		push @q, source_branch => $f->{branch} if $f->{branch};
	}
	push @q, search => $f->{search} if defined $f->{search} && $f->{search} ne '';
	push @q, sort => lc $sort{ $f->{sort} } if $f->{sort} && $sort{ $f->{sort} };
	return @q;
}

# The web list's query parameters for a pipeline filter.
sub pipeline_web_query {
	my ($self, $f) = @_;
	my @q;
	push @q, status => $f->{status} if $f->{status};
	push @q, ref => $f->{branch} if $f->{branch};
	push @q, username => $self->user_name($f->{author}) if $f->{author};
	return @q;
}

# The signed-in user's to-do list, newest first. GitLab can't ask for those
# after a time, so $since is not used.
sub inbox {
	my ($self, $since) = @_;
	my $todos = $self->graphql("{ currentUser { todos(state: pending, isSnoozed: false, sort: CREATED_DESC, first: 100) { nodes { $todo_fields } } } }")
		->{currentUser}{todos}{nodes};
	return [ map { $self->todo_entry($_) } @{ $todos // [] } ];
}

# An inbox entry from a to-do node.
sub todo_entry {
	my ($self, $t) = @_;
	my $target = $self->todo_target($t);
	my $body = $t->{body};
	# Without a comment, GitLab gives the target's title as the body.
	undef $body if defined $body && ($body eq '' || $body eq ($target->{title} // ''));
	return {
		id => $t->{id}, action => $todo_action{ $t->{action} } // $t->{action} =~ tr/_/ /r,
		author => $t->{author} ? $t->{author}{username} : undef,
		created => $t->{createdAt}, body => $body, unread => 1, target => $target,
	};
}

# The item a to-do is about, as search gives it. Targets that aren't issues
# or merge requests (commits, designs, ...) get the kind GitLab gives them.
sub todo_target {
	my ($self, $t) = @_;
	my $n = $t->{target} // {};
	my $type = $t->{targetType} // '';
	my %x = (title => $n->{title} // $n->{name}, url => $n->{webUrl} // $t->{targetUrl},
		state => defined $n->{state} ? lc $n->{state} : undef);
	if ($type eq 'MERGEREQUEST') {
		my ($project) = ($n->{reference} // '') =~ /^(.*)!\d+$/;
		return { %x, kind => 'mr', id => $n->{id}, number => $n->{iid}, ref => "!$n->{iid}", project => $project };
	}
	if ($type eq 'ISSUE') {
		my ($project) = ($n->{reference} // '') =~ /^(.*)#\d+$/;
		return { %x, kind => 'issue', id => $n->{id} =~ s{/Issue/}{/WorkItem/}r, ref => "#$n->{iid}", project => $project };
	}
	if ($type eq 'WORKITEM') {
		return { %x, kind => 'issue', id => $n->{id}, project => $n->{namespace}{fullPath},
			ref => (($n->{workItemType}{name} // '') eq 'Epic' ? '&' : '#') . $n->{iid} };
	}
	if ($type eq 'EPIC') {
		my ($project) = ($n->{reference} // '') =~ /^(.*)&\d+$/;
		return { %x, kind => 'issue', id => $n->{workItemId}, ref => "&$n->{iid}", project => $project };
	}
	return { %x, kind => lc $type };
}

sub inbox_count {
	my ($self) = @_;
	$self->graphql('{ currentUser { todos(state: pending, isSnoozed: false) { count } } }')->{currentUser}{todos}{count};
}

sub mark_done {
	my ($self, $entry) = @_;
	$self->mutate('todoMarkDone', { id => $entry->{id} });
}

sub mark_all_done {
	my ($self) = @_;
	$self->mutate('todosMarkAllDone', {});
}

sub views {
	my ($self, $path) = @_;
	my $ns = $self->graphql('query($path: ID!) { namespace(fullPath: $path) {'
		. ' savedViews(first: 100) { nodes { id name shareUrl } } } }', { path => $path })->{namespace};
	return [] if !$ns;
	[ map { { id => $_->{id}, name => $_->{name}, url => $_->{shareUrl} } } @{ $ns->{savedViews}{nodes} } ];
}

sub view_filter {
	my ($self, $path, $id) = @_;
	my $ns = $self->graphql('query($path: ID!, $id: WorkItemsSavedViewsSavedViewID) { namespace(fullPath: $path) {'
		. ' savedViews(id: $id) { nodes { filters sort } } } }', { path => $path, id => $id })->{namespace};
	my ($v) = @{ $ns ? $ns->{savedViews}{nodes} : [] } or die "GitLab: saved view not found\n";
	my $f = $self->args_filter($v->{filters});
	$f->{project} = $path;
	my %by_enum = reverse %sort;
	$f->{sort} = $by_enum{ $v->{sort} } // lc $v->{sort} if $v->{sort} && $v->{sort} ne 'UPDATED_DESC';
	return $f;
}

sub save_view {
	my ($self, $path, $name, $f) = @_;
	my $r = $self->mutate('workItemSavedViewCreate', {
		namespacePath => $path, name => $name, isPrivate => JSON::PP::true,
		filters => $self->filter_args($f), displaySettings => { viewMode => 'list' },
		sort => $sort{ $f->{sort} // '' } // 'UPDATED_DESC',
	}, 'savedView { id name shareUrl }');
	my $v = $r->{savedView};
	return { id => $v->{id}, name => $v->{name}, url => $v->{shareUrl} };
}

sub delete_view {
	my ($self, $path, $id) = @_;
	$self->mutate('workItemSavedViewDelete', { id => $id });
}

1;
