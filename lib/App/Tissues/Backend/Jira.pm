package App::Tissues::Backend::Jira;
# Jira through its REST API. Config: url, and either email plus token (Jira
# Cloud) or token alone (a personal access token on Jira Server/Data Center).
# The token can be given as token_env, the name of an environment variable.
#
# Milestones are fix versions, statuses are the issue's transitions, and saved
# views are your favourite filters. `project` is a project key.
use strict;
use warnings;
use parent 'App::Tissues::Backend';
use HTTP::Tiny;
use MIME::Base64 'encode_base64';
use URI::Escape 'uri_escape_utf8';
use Time::Local 'timegm';

my $fields = 'summary,status,assignee,labels,fixVersions,updated,project,resolution,parent,subtasks';

sub new {
	my ($class, %cfg) = @_;
	my $self = $class->SUPER::new(%cfg);
	$self->{url} =~ s{/+$}{} if $self->{url};
	$self->{limit} //= 500;
	$self->{cloud} //= $self->{email} ? 1 : 0;
	return $self;
}

sub api {
	my ($self, $method, $path, $body) = @_;
	return $self->{run}->($method, $path, $body) if $self->{run};
	my $token = $self->{token} // $ENV{ $self->{token_env} // 'JIRA_API_TOKEN' }
		or die "Jira: no token. Set token or token_env for $self->{name} in the config.\n";
	my $url = $self->{url} or die "Jira: no url for $self->{name} in the config.\n";
	$self->{http} //= HTTP::Tiny->new(agent => 'tissues', timeout => 30);
	my $res = $self->{http}->request($method, "$url/rest/api/$path", {
		headers => {
			Accept => 'application/json', 'Content-Type' => 'application/json',
			Authorization => $self->{email}
				? 'Basic ' . encode_base64("$self->{email}:$token", '') : "Bearer $token",
		},
		defined $body ? (content => $self->{json}->encode($body)) : (),
	});
	my $data = eval { $res->{content} =~ /\S/ ? $self->{json}->decode($res->{content}) : {} } // {};
	if (!$res->{success}) {
		my $msg = ref $data eq 'HASH' ? join '; ', @{ $data->{errorMessages} // [] }, values %{ $data->{errors} // {} } : '';
		die "Jira: $res->{status} " . ($msg || $res->{reason}) . "\n";
	}
	return $data;
}

sub _q { my $v = shift; $v =~ s/(["\\])/\\$1/g; qq{"$v"} }

sub _user { $_[0] eq 'me' ? 'currentUser()' : _q($_[0]) }

# The JQL for a filter.
sub jql {
	my ($self, $f) = @_;
	# A saved filter's JQL is the base, with its own project, state and order.
	my ($native, $native_order) = $f->{native} && !ref $f->{native}
		? $f->{native} =~ /^\s*(.*?)\s*(?:\bORDER\s+BY\s+(.*?))?\s*$/is : ();
	my @c;
	my $project = $f->{project} || ($native ? undef : $self->project);
	# An item asked for by number: 12 is the project's PROJ-12, and a key names its own project.
	my $key = $f->{number};
	if (defined $key) {
		$key = $key =~ /^\d+$/ && $project ? "$project-$key" : uc $key;
		undef $project;
	}
	push @c, 'project = ' . _q($project) if $project;
	push @c, 'key = ' . _q($key) if defined $key;
	my $state = $f->{state} // ($native || defined $f->{number} ? 'all' : 'opened');
	push @c, $state eq 'closed' ? 'statusCategory = Done' : 'statusCategory != Done' if $state ne 'all';
	push @c, 'status = ' . _q($f->{status}) if $f->{status};
	push @c, map { 'labels = ' . _q($_) } @{ $f->{label} // [] };
	push @c, map { '(labels is EMPTY OR labels != ' . _q($_) . ')' } @{ $f->{not_label} // [] };
	if (my $m = $f->{milestone}) {
		push @c, $m eq 'none' ? 'fixVersion is EMPTY' : $m eq 'any' ? 'fixVersion is not EMPTY' : 'fixVersion = ' . _q($m);
	}
	push @c, '(fixVersion is EMPTY OR fixVersion != ' . _q($f->{not_milestone}) . ')' if $f->{not_milestone};
	if (my $as = $f->{assignee}) {
		push @c, @$as == 1 && $as->[0] eq 'none' ? 'assignee is EMPTY'
			: @$as == 1 && $as->[0] eq 'any' ? 'assignee is not EMPTY'
			: 'assignee in (' . join(', ', map { _user($_) } @$as) . ')';
	}
	push @c, 'assignee not in (' . join(', ', map { _user($_) } @{ $f->{not_assignee} }) . ')' if $f->{not_assignee};
	push @c, 'reporter = ' . _user($f->{author}) if $f->{author};
	push @c, 'text ~ ' . _q($f->{search}) if defined $f->{search} && $f->{search} ne '';
	push @c, "($native)" if defined $native && $native =~ /\S/;
	my $order = { created => 'created DESC', status => 'status ASC', key => 'key ASC' }->{ $f->{sort} // '' } // $native_order // 'updated DESC';
	return join(' AND ', @c) . " ORDER BY $order";
}

# One page of issues for a JQL query: by token on Jira Cloud, by offset on Server.
# With $changelog, each issue comes with its history.
sub page {
	my ($self, $jql, $token, $start, $changelog) = @_;
	return $self->{cloud}
		? $self->api(POST => '3/search/jql', { jql => $jql, fields => [ split /,/, $fields ], maxResults => 100,
			defined $token ? (nextPageToken => $token) : (), $changelog ? (expand => 'changelog') : () })
		: $self->api(POST => '2/search', { jql => $jql, fields => [ split /,/, $fields ], maxResults => 100, startAt => $start // 0,
			$changelog ? (expand => ['changelog']) : () });
}

sub search {
	my ($self, $f, $on_page) = @_;
	my $jql = $self->jql($f);
	my @items;
	my ($token, $start) = (undef, 0);
	while (@items < $self->{limit}) {
		my $res = $self->page($jql, $token, $start);
		my @page = map { $self->to_item($_) } @{ $res->{issues} };
		push @items, @page;
		$on_page->(\@page) if $on_page;
		$start += @{ $res->{issues} };
		$token = $res->{nextPageToken};
		last if !@{ $res->{issues} } || ($self->{cloud} ? !$token : $start >= ($res->{total} // 0));
	}
	return \@items;
}

sub count { $_[0]->count_jql($_[0]->jql($_[1])) }

# Jira Cloud counts with approximate-count; Server and Data Center give a total.
sub count_jql {
	my ($self, $jql) = @_;
	$jql =~ s/\s+ORDER BY .*//;
	return $self->{cloud} ? $self->api(POST => '3/search/approximate-count', { jql => $jql })->{count}
		: $self->api(POST => '2/search', { jql => $jql, maxResults => 0 })->{total};
}


sub _done { my $f = $_[0]{fields}; ($f->{status}{statusCategory}{key} // '') eq 'done' || $f->{resolution} }

# The project key is also the start of an issue key, for issues given without fields.project.
sub _project { $_[0]{fields}{project}{key} // ($_[0]{key} =~ /^(.+)-\d+$/)[0] }

sub to_item {
	my ($self, $i) = @_;
	my $f = $i->{fields};
	my @subs = @{ $f->{subtasks} // [] };
	return {
		kind => 'issue', id => $i->{key}, ref => $i->{key}, title => $f->{summary},
		url => "$self->{url}/browse/$i->{key}", project => _project($i),
		state => _done($i) ? 'closed' : 'opened', status => lc($f->{status}{name} // ''),
		updated => $f->{updated},
		milestone => @{ $f->{fixVersions} // [] } ? $f->{fixVersions}[0]{name} : undef,
		assignees => $f->{assignee} ? [ $f->{assignee}{displayName} ] : [],
		labels => $f->{labels} // [],
		$f->{parent} ? (parent => { id => $f->{parent}{key}, ref => $f->{parent}{key}, project => _project($f->{parent}) }) : (),
		@subs ? (subtasks => { done => scalar(grep { _done($_) } @subs), total => scalar @subs }) : (),
	};
}

# An issue's subtasks. Issues in team-managed projects may have children only
# through their parent field, so with no subtasks one search looks for those.
sub subtasks {
	my ($self, $i) = @_;
	my $subs = $i->{fields}{subtasks} // [];
	$subs = eval { $self->page('parent = ' . _q($i->{key}) . ' ORDER BY key ASC')->{issues} } // [] if !@$subs;
	return [ map { $self->to_item($_) } @$subs ];
}

sub item {
	my ($self, $item) = @_;
	my $i = $self->api(GET => "2/issue/$item->{id}?fields=$fields,description,reporter,created,comment&expand=changelog");
	my $d = $self->to_item($i);
	my $f = $i->{fields};
	$d->{parent}{title} = $f->{parent}{fields}{summary} if $d->{parent};
	$d->{subtasks} = $self->subtasks($i);
	$d->{author} = $f->{reporter} ? $f->{reporter}{displayName} : '';
	$d->{created} = $f->{created};
	$d->{description} = $f->{description} // '';
	$d->{comments} = [ map { { author => $_->{author}{displayName}, created => $_->{created}, body => $_->{body} } }
		@{ $f->{comment}{comments} // [] } ];
	$d->{history} = [ map { my $h = $_; map { { author => $h->{author}{displayName}, created => $h->{created}, text => $_ } } _changes($h) }
		sort { $a->{created} cmp $b->{created} } @{ $i->{changelog}{histories} // [] } ];
	return $d;
}

sub _short { my $v = shift // ''; length $v > 60 ? substr($v, 0, 57) . '...' : $v }

# What one history entry changed, in short lines like "assigned to bob".
sub _changes {
	my ($h) = @_;
	my @out;
	for my $c (@{ $h->{items} // [] }) {
		my $field = lc($c->{field} // '');
		my ($from, $to) = map { $_ // '' } @$c{qw(fromString toString)};
		if ($field eq 'labels') {
			my %was = map { $_ => 1 } split ' ', $from;
			my %is = map { $_ => 1 } split ' ', $to;
			push @out, (map { "added label $_" } grep { !$was{$_} } sort keys %is),
				(map { "removed label $_" } grep { !$is{$_} } sort keys %was);
			next;
		}
		next if $field eq 'rank';
		push @out,
			$field eq 'status' ? "set status to $to"
			: $field eq 'assignee' ? ($to ne '' ? "assigned to $to" : 'unassigned')
			: $field =~ /^(summary|description|environment)$/ ? "changed the $field"
			: $field eq 'fix version' ? ($to ne '' ? "set fix version $to" : "removed fix version $from")
			: $field eq 'resolution' ? ($to ne '' ? "resolved as $to" : 'unresolved')
			: $field eq 'link' ? ($to ne '' ? 'linked: ' . lc $to : 'removed link: ' . lc $from)
			: $field eq 'attachment' ? ($to ne '' ? "attached $to" : "removed attachment $from")
			: $field eq 'comment' ? ($to ne '' ? 'changed a comment' : 'deleted a comment')
			: $to ne '' ? "set $field to " . _short($to)
			: "cleared $field";
	}
	return @out;
}

# Jira has no notifications: the inbox is what changed lately on issues you
# watch, are assigned or reported, newest first. JQL cannot tell who changed an
# issue last, so your own changes are there too.
sub inbox_jql {
	my ($self, $since) = @_;
	my $from = '-7d';
	# Jira reads dates in your own time zone: a day earlier is never too late.
	if (($since // '') =~ /^(\d{4})-(\d\d)-(\d\d)/) {
		my @d = gmtime(timegm(0, 0, 0, $3, $2 - 1, $1) - 86400);
		$from = sprintf '"%04d-%02d-%02d"', $d[5] + 1900, $d[4] + 1, $d[3];
	}
	return "(watcher = currentUser() OR assignee = currentUser() OR reporter = currentUser()) AND updated >= $from ORDER BY updated DESC";
}

sub inbox {
	my ($self, $since) = @_;
	my @out;
	for my $i (@{ $self->page($self->inbox_jql($since), undef, 0, 1)->{issues} // [] }) {
		my ($last) = sort { $b->{created} cmp $a->{created} } @{ $i->{changelog}{histories} // [] };
		my ($text) = $last ? _changes($last) : ();
		my $target = $self->to_item($i);
		push @out, { id => "$i->{key}\@" . ($i->{fields}{updated} // ''), action => $text // 'changed',
			author => $last ? $last->{author}{displayName} : undef, created => $i->{fields}{updated},
			body => undef, unread => 1, target => $target };
	}
	return \@out;
}

sub inbox_count { $_[0]->count_jql($_[0]->inbox_jql) }

# Nothing to mark on Jira: the UI hides entries itself.
sub mark_done     { undef }
sub mark_all_done { undef }

sub statuses {
	my ($self, $item) = @_;
	[ map { { id => $_->{id}, name => $_->{to}{name} // $_->{name} } }
		@{ $self->api(GET => "2/issue/$item->{id}/transitions")->{transitions} } ];
}

sub milestones {
	my ($self, $item) = @_;
	[ map { { id => $_->{id}, name => $_->{name} } } grep { !$_->{released} && !$_->{archived} }
		@{ $self->api(GET => "2/project/$item->{project}/versions") } ];
}

sub labels {
	my ($self, $item) = @_;
	my @out;
	for (my $at = 0; $at < 5000; $at += 1000) {
		my $res = $self->api(GET => "2/label?startAt=$at&maxResults=1000");
		push @out, @{ $res->{values} // [] };
		last if $res->{isLast} // 1;
	}
	[ map { { id => $_, name => $_ } } @out ];
}

sub users {
	my ($self, $item) = @_;
	[ map { { id => $_->{accountId} // $_->{name}, name => $_->{displayName} } }
		@{ $self->api(GET => "2/user/assignable/search?issueKey=$item->{id}&maxResults=200") } ];
}

sub set_status    { $_[0]->api(POST => "2/issue/$_[1]{id}/transitions", { transition => { id => $_[2]{id} } }) }
sub set_milestone { $_[0]->api(PUT => "2/issue/$_[1]{id}", { fields => { fixVersions => $_[2] ? [ { id => $_[2]{id} } ] : [] } }) }
sub comment       { $_[0]->api(POST => "2/issue/$_[1]{id}/comment", { body => $_[2] }) }

# Jira issues have one assignee: the first one chosen.
sub set_assignees {
	my ($self, $item, $users) = @_;
	my $u = $users->[0];
	$self->api(PUT => "2/issue/$item->{id}/assignee",
		$self->{cloud} ? { accountId => $u ? $u->{id} : undef } : { name => $u ? $u->{id} : undef });
}

sub set_labels {
	my ($self, $item, $add, $remove) = @_;
	$self->api(PUT => "2/issue/$item->{id}", { update => { labels => [
		(map { { add => $_->{name} } } @$add), (map { { remove => $_->{name} } } @$remove) ] } });
}

# Closing moves the issue to the first transition into a done status; reopening to the first one out of it.
sub set_state {
	my ($self, $item, $event) = @_;
	my $ts = $self->api(GET => "2/issue/$item->{id}/transitions")->{transitions};
	my ($t) = grep { (($_->{to}{statusCategory}{key} // '') eq 'done') == ($event eq 'close') } @$ts
		or die "Jira: no transition to " . ($event eq 'close' ? 'close' : 'reopen') . " $item->{ref}\n";
	$self->set_status($item, { id => $t->{id} });
}

sub web_url {
	my ($self, $f) = @_;
	return "$self->{url}/issues/?jql=" . uri_escape_utf8($self->jql($f));
}


sub views {
	my ($self) = @_;
	[ map { { id => $_->{id}, name => $_->{name}, url => $_->{viewUrl}, jql => $_->{jql} } }
		@{ $self->api(GET => '2/filter/favourite') } ];
}

sub view_filter {
	my ($self, $project, $id) = @_;
	my $v = $self->api(GET => "2/filter/$id");
	return { native => $v->{jql} };
}

sub save_view {
	my ($self, $project, $name, $f) = @_;
	my $v = $self->api(POST => '2/filter', { name => $name, jql => $self->jql($f), favourite => JSON::PP::true });
	return { id => $v->{id}, name => $v->{name}, url => $v->{viewUrl} };
}

sub delete_view { $_[0]->api(DELETE => "2/filter/$_[2]") }

1;
