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

my $fields = 'summary,status,assignee,labels,fixVersions,updated,project,resolution';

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

sub search {
	my ($self, $f) = @_;
	my $jql = $self->jql($f);
	my @items;
	my ($token, $start) = (undef, 0);
	while (@items < $self->{limit}) {
		my $res = $self->{cloud}
			? $self->api(POST => '3/search/jql', { jql => $jql, fields => [ split /,/, $fields ], maxResults => 100,
				defined $token ? (nextPageToken => $token) : () })
			: $self->api(POST => '2/search', { jql => $jql, fields => [ split /,/, $fields ], maxResults => 100, startAt => $start });
		push @items, map { $self->to_item($_) } @{ $res->{issues} };
		$start += @{ $res->{issues} };
		$token = $res->{nextPageToken};
		last if !@{ $res->{issues} } || ($self->{cloud} ? !$token : $start >= ($res->{total} // 0));
	}
	return \@items;
}

# Jira Cloud counts with approximate-count; Server and Data Center give a total.
sub count {
	my ($self, $f) = @_;
	my $jql = $self->jql($f) =~ s/\s+ORDER BY .*//r;
	return $self->{cloud} ? $self->api(POST => '3/search/approximate-count', { jql => $jql })->{count}
		: $self->api(POST => '2/search', { jql => $jql, maxResults => 0 })->{total};
}


sub to_item {
	my ($self, $i) = @_;
	my $f = $i->{fields};
	my $done = ($f->{status}{statusCategory}{key} // '') eq 'done' || $f->{resolution};
	return {
		id => $i->{key}, ref => $i->{key}, title => $f->{summary},
		url => "$self->{url}/browse/$i->{key}", project => $f->{project}{key},
		state => $done ? 'closed' : 'open', status => lc($f->{status}{name} // ''),
		updated => $f->{updated},
		milestone => @{ $f->{fixVersions} // [] } ? $f->{fixVersions}[0]{name} : undef,
		assignees => $f->{assignee} ? [ $f->{assignee}{displayName} ] : [],
		labels => $f->{labels} // [],
	};
}

sub item {
	my ($self, $item) = @_;
	my $i = $self->api(GET => "2/issue/$item->{id}?fields=$fields,description,reporter,created,comment");
	my $d = $self->to_item($i);
	my $f = $i->{fields};
	$d->{author} = $f->{reporter} ? $f->{reporter}{displayName} : '';
	$d->{created} = $f->{created};
	$d->{description} = $f->{description} // '';
	$d->{comments} = [ map { { author => $_->{author}{displayName}, created => $_->{created}, body => $_->{body} } }
		@{ $f->{comment}{comments} // [] } ];
	return $d;
}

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
