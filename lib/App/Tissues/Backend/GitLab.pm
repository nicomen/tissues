package App::Tissues::Backend::GitLab;
# GitLab work items through `glab api graphql`, on any host glab is logged in to.
# `project` may be a project or a group; a group includes its subgroups.
use strict;
use warnings;
use parent 'App::Tissues::Backend';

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

my $issue_fields = <<'GQL';
id iid title webUrl state updatedAt reference(full: true)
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

# Posts to the GraphQL endpoint; undef when there's no token or it's refused.
sub post {
	my ($self, $body) = @_;
	my $token = $self->token or return;
	# A forked process opens its own connection.
	if (($self->{http_pid} // 0) != $$) {
		require HTTP::Tiny;
		$self->{http} = HTTP::Tiny->new(keep_alive => 1, agent => 'tissues', timeout => 60);
		$self->{http_pid} = $$;
	}
	my $res = $self->{http}->post("https://$self->{host}/api/graphql", {
		headers => { Authorization => "Bearer $token", 'Content-Type' => 'application/json' },
		content => $body,
	});
	if ($res->{status} == 401) {
		# Refused: it may have expired. Forget it, so the next process asks glab
		# again, and use glab from now on.
		unlink $self->token_file;
		$self->{token} = '';
		return;
	}
	die "GitLab: $res->{status} $res->{reason}\n" if !$res->{success} && $res->{status} != 400;
	return $self->{json}->decode($res->{content});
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

# The workItems arguments for a filter, without sort.
sub filter_args {
	my ($self, $f) = @_;
	# A deep copy, since "not" is filled in below.
	my %a = ref $f->{native} eq 'HASH' ? %{ $self->{json}->decode($self->{json}->encode($f->{native})) } : ();
	my $user = sub { $_[0] eq 'me' ? $self->me : $_[0] };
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
			: ($a{assigneeUsernames} = [ map { $user->($_) } @$as ]);
	}
	$a{not}{assigneeUsernames} = [ map { $user->($_) } @{ $f->{not_assignee} } ] if $f->{not_assignee};
	$a{status} = { name => $f->{status} } if $f->{status};
	$a{authorUsername} = $user->($f->{author}) if $f->{author};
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

# Lists come from the issues query: it filters the same way as workItems and
# answers in half the time. $on_page, if given, gets each page as it comes.
# The issues query for a filter: returns the query, its variables and whether
# it asks a project or a group. $body is what to ask of the connection.
sub issues_query {
	my ($self, $f, $body, $paged) = @_;
	my $path = $f->{project} || $self->project or die "No project given. Use project:group/name.\n";
	my $kind = $self->kind($path);
	my $args = $self->filter_args($f);
	my %vars = (%$args, path => $path);
	$vars{sort} = $sort{ $f->{sort} // '' } // uc($f->{sort} // 'UPDATED_DESC') if $paged;
	my $decl = join ', ', '$path: ID!', $paged ? ('$sort: IssueSort', '$after: String') : (),
		map { "\$$_: " . ($issue_type{$_} // $arg_type{$_}) } sort keys %$args;
	my $pass = join ', ', $paged ? ('sort: $sort', 'after: $after', 'first: 100') : (),
		$kind eq 'group' ? 'includeSubgroups: true' : (), map { "$_: \$$_" } sort keys %$args;
	return ("query($decl) { $kind(fullPath: \$path) { issues($pass) { $body } } }", \%vars, $kind);
}

sub search {
	my ($self, $f, $on_page) = @_;
	my ($query, $vars, $kind) = $self->issues_query($f, "pageInfo { hasNextPage endCursor } nodes { $issue_fields }", 1);
	my @items;
	while (1) {
		my $conn = $self->graphql($query, $vars)->{$kind}{issues};
		my @page = map { $self->issue_item($_) } @{ $conn->{nodes} };
		push @items, @page;
		$on_page->(\@page) if $on_page;
		last if !$conn->{pageInfo}{hasNextPage} || @items >= $self->{limit};
		$vars->{after} = $conn->{pageInfo}{endCursor};
	}
	return \@items;
}

sub count {
	my ($self, $f) = @_;
	my ($query, $vars, $kind) = $self->issues_query($f, 'count');
	return $self->graphql($query, $vars)->{$kind}{issues}{count};
}

# An item from an issues node, which has fields where a work item has widgets.
sub issue_item {
	my ($self, $n) = @_;
	my ($project) = ($n->{reference} // '') =~ /^(.*)#\d+$/;
	return $self->to_item({ %$n, id => $n->{id} =~ s{/Issue/}{/WorkItem/}r, namespace => { fullPath => $project },
		widgets => [ map { { $_ => $n->{$_} } } qw(status milestone assignees labels) ] });
}

sub to_item {
	my ($self, $n) = @_;
	my %w = map { %$_ } @{ $n->{widgets} };
	my @labels = @{ $w{labels}{nodes} // [] };
	my @who = @{ $w{assignees}{nodes} // [] };
	# A status:: label, such as QA, counts where the status field says no more than "new".
	my ($label) = map { $_->{title} =~ /^status::(.*)/ ? lc $1 : () } @labels;
	my $status = lc($w{status}{name} // '');
	return {
		id => $n->{id}, ref => "#$n->{iid}", title => $n->{title}, url => $n->{webUrl},
		project => $n->{namespace}{fullPath}, state => lc $n->{state}, updated => $n->{updatedAt},
		status => $label && ($status eq '' || $status eq 'new') ? $label : $status || 'new',
		milestone => $w{milestone} ? $w{milestone}{title} : undef,
		assignees => [ map { $_->{username} } @who ],
		labels => [ map { $_->{title} } @labels ],
		label_colours => { map { $_->{color} ? ($_->{title} => lc $_->{color}) : () } @labels },
		_assignee_ids => { map { $_->{username} => $_->{id} } @who },
		_label_ids => { map { $_->{title} => $_->{id} } @labels },
	};
}

sub item {
	my ($self, $item) = @_;
	my $data = $self->graphql(<<"GQL", { id => $item->{id} });
query(\$id: WorkItemID!) { workItem(id: \$id) {
  $item_fields
  author { username } createdAt
  workItemType { widgetDefinitions { ... on WorkItemWidgetDefinitionStatus { allowedStatuses { id name } } } }
  widgets {
    ... on WorkItemWidgetDescription { description }
    ... on WorkItemWidgetNotes { discussions(first: 100, filter: ONLY_COMMENTS) {
      nodes { notes { nodes { body author { username } createdAt } } } } }
  }
} }
GQL
	my $n = $data->{workItem} or die "GitLab: $item->{ref} not found\n";
	my $d = $self->to_item($n);
	my %w = map { %$_ } @{ $n->{widgets} };
	$d->{author} = $n->{author}{username};
	$d->{created} = $n->{createdAt};
	$d->{description} = $w{description} // '';
	$d->{comments} = [ map { { author => $_->{author}{username}, created => $_->{createdAt}, body => $_->{body} } }
		map { @{ $_->{notes}{nodes} } } @{ $w{discussions}{nodes} // [] } ];
	my ($def) = grep { $_->{allowedStatuses} } @{ $n->{workItemType}{widgetDefinitions} };
	$d->{_statuses} = [ map { { id => $_->{id}, name => $_->{name} } } @{ $def ? $def->{allowedStatuses} : [] } ];
	return $d;
}

sub statuses {
	my ($self, $item) = @_;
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

sub set_status    { $_[0]->update($_[1], statusWidget => { status => $_[2]{id} }) }
sub set_milestone { $_[0]->update($_[1], milestoneWidget => { milestoneId => $_[2] ? $_[2]{id} : undef }) }
sub set_assignees { $_[0]->update($_[1], assigneesWidget => { assigneeIds => [ map { $_->{id} } @{ $_[2] } ] }) }
sub set_state     { $_[0]->update($_[1], stateEvent => uc $_[2]) }

sub set_labels {
	my ($self, $item, $add, $remove) = @_;
	$self->update($item, labelsWidget => {
		addLabelIds => [ map { $_->{id} } @$add ],
		removeLabelIds => [ map { $_->{id} } @$remove ],
	});
}

sub comment {
	my ($self, $item, $text) = @_;
	$self->mutate('createNote', { noteableId => $item->{id}, body => $text });
}

# The issue list on the web with the same filter, as near as its URL can say it.
sub web_url {
	my ($self, $f) = @_;
	require URI::Escape;
	my $path = $f->{project} || $self->project or die "No project given.\n";
	my $base = "https://$self->{host}/$path/-/issues";
	return "$base/$f->{number}" if defined $f->{number};
	my $user = sub { $_[0] eq 'me' ? $self->me : $_[0] };
	my @q = (state => $f->{state} // 'opened');
	push @q, map { ('label_name[]' => $_) } @{ $f->{label} // [] };
	push @q, map { ('not[label_name][]' => $_) } @{ $f->{not_label} // [] };
	if (my $m = $f->{milestone}) { push @q, milestone_title => $m =~ /^(none|any|upcoming|started)$/i ? ucfirst lc $m : $m }
	push @q, 'not[milestone_title]' => $f->{not_milestone} if $f->{not_milestone};
	for my $a (@{ $f->{assignee} // [] }) { push @q, $a =~ /^(none|any)$/i ? (assignee_id => ucfirst lc $a) : ('assignee_username[]' => $user->($a)) }
	push @q, map { ('not[assignee_username][]' => $user->($_)) } @{ $f->{not_assignee} // [] };
	push @q, author_username => $user->($f->{author}) if $f->{author};
	push @q, search => $f->{search} if defined $f->{search} && $f->{search} ne '';
	push @q, sort => lc $sort{ $f->{sort} } if $f->{sort} && $sort{ $f->{sort} };
	my @pairs;
	push @pairs, URI::Escape::uri_escape_utf8(shift @q) . '=' . URI::Escape::uri_escape_utf8(shift @q) while @q;
	return "$base?" . join '&', @pairs;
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
