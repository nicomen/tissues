package App::Tissues::Backend::GitHub;
# GitHub issues through `gh api`. `project` is owner/repo, or an owner for all
# of their repositories. GitHub issues have no status beyond open and closed,
# so status is the state. GitHub has no saved views in its API; views stay local.
use strict;
use warnings;
use parent 'App::Tissues::Backend';
use URI::Escape qw(uri_escape_utf8);

my %sort = (updated => 'updated', created => 'created', comments => 'comments');

sub new {
	my ($class, %cfg) = @_;
	my $self = $class->SUPER::new(%cfg);
	$self->{host} //= 'github.com';
	$self->{limit} //= 300;
	return $self;
}

sub api {
	my ($self, $method, $path, $body) = @_;
	$self->run_json(defined $body ? $self->{json}->encode($body) : '',
		'gh', 'api', '--hostname', $self->{host}, '-X', $method, $path,
		defined $body ? ('--input', '-') : ());
}

sub me {
	my ($self) = @_;
	$self->{me} //= $self->api(GET => 'user')->{login};
}

# The search query for a filter.
sub query {
	my ($self, $f) = @_;
	my $path = $f->{project} || $self->project or die "No repository given. Use project:owner/repo.\n";
	my $q = sub { my $v = shift; $v =~ /\s/ ? qq{"$v"} : $v };
	my @q = ('is:issue', ($path =~ m{/} ? "repo:$path" : "user:$path"));
	my $state = $f->{state} // 'opened';
	push @q, $state eq 'closed' ? 'is:closed' : 'is:open' if $state ne 'all';
	push @q, 'is:' . ($f->{status} eq 'closed' ? 'closed' : 'open') if $f->{status};
	push @q, map { 'label:' . $q->($_) } @{ $f->{label} // [] };
	push @q, map { '-label:' . $q->($_) } @{ $f->{not_label} // [] };
	if (my $m = $f->{milestone}) {
		push @q, $m eq 'none' ? 'no:milestone' : $m eq 'any' ? '-no:milestone' : 'milestone:' . $q->($m);
	}
	push @q, '-milestone:' . $q->($f->{not_milestone}) if $f->{not_milestone};
	for my $a (@{ $f->{assignee} // [] }) {
		push @q, $a eq 'none' ? 'no:assignee' : $a eq 'any' ? '-no:assignee' : 'assignee:' . ($a eq 'me' ? '@me' : $a);
	}
	push @q, map { '-assignee:' . ($_ eq 'me' ? '@me' : $_) } @{ $f->{not_assignee} // [] };
	push @q, 'author:' . ($f->{author} eq 'me' ? '@me' : $f->{author}) if $f->{author};
	push @q, $f->{native} if $f->{native} && !ref $f->{native};
	push @q, $f->{search} if defined $f->{search} && $f->{search} ne '';
	return join ' ', @q;
}

sub search {
	my ($self, $f) = @_;
	# An item asked for by number is looked up directly; search can't find numbers.
	if (defined $f->{number}) {
		my $path = $f->{project} || $self->project;
		die "Give the repository too, as owner/repo#$f->{number}.\n" if !$path || $path !~ m{/};
		my $i = eval { $self->api(GET => "repos/$path/issues/$f->{number}") } or return [];
		$i->{repository_url} //= "/repos/$path";
		return [ $self->to_item($i) ];
	}
	my $q = uri_escape_utf8($self->query($f));
	my $sort = $sort{ $f->{sort} // '' } // 'updated';
	my @items;
	for (my $page = 1; @items < $self->{limit}; $page++) {
		my $res = $self->api(GET => "search/issues?q=$q&sort=$sort&order=desc&per_page=100&page=$page");
		push @items, map { $self->to_item($_) } @{ $res->{items} };
		last if @{ $res->{items} } < 100;
	}
	return \@items;
}

sub count {
	my ($self, $f) = @_;
	return scalar @{ $self->search($f) } if defined $f->{number};
	return $self->api(GET => 'search/issues?q=' . uri_escape_utf8($self->query($f)) . '&per_page=1')->{total_count};
}


sub to_item {
	my ($self, $i) = @_;
	my ($project) = ($i->{repository_url} // '') =~ m{/repos/(.+)$};
	return {
		id => $i->{number}, ref => "#$i->{number}", title => $i->{title}, url => $i->{html_url},
		project => $project, state => $i->{state}, status => $i->{state},
		updated => $i->{updated_at},
		milestone => $i->{milestone} ? $i->{milestone}{title} : undef,
		assignees => [ map { $_->{login} } @{ $i->{assignees} // [] } ],
		labels => [ map { $_->{name} } @{ $i->{labels} // [] } ],
		label_colours => { map { $_->{color} ? ($_->{name} => '#' . lc $_->{color}) : () } @{ $i->{labels} // [] } },
	};
}

sub web_url {
	my ($self, $f) = @_;
	my $path = $f->{project} || $self->project;
	return "https://$self->{host}/$path/issues/$f->{number}" if defined $f->{number} && $path =~ m{/};
	my $q = uri_escape_utf8($self->query($f));
	return $path =~ m{/} ? "https://$self->{host}/$path/issues?q=$q" : "https://$self->{host}/issues?q=$q";
}


sub _repo { "repos/$_[1]{project}" }

sub item {
	my ($self, $item) = @_;
	my $base = $self->_repo($item) . "/issues/$item->{id}";
	my $i = $self->api(GET => $base);
	$i->{repository_url} //= "/repos/$item->{project}";
	my $d = $self->to_item($i);
	$d->{author} = $i->{user}{login};
	$d->{created} = $i->{created_at};
	$d->{description} = $i->{body} // '';
	$d->{comments} = [ map { { author => $_->{user}{login}, created => $_->{created_at}, body => $_->{body} } }
		@{ $self->api(GET => "$base/comments?per_page=100") } ];
	return $d;
}

sub _list {
	my ($self, $path) = @_;
	my @out;
	for (my $page = 1; $page <= 10; $page++) {
		my $res = $self->api(GET => "$path" . ($path =~ /\?/ ? '&' : '?') . "per_page=100&page=$page");
		push @out, @$res;
		last if @$res < 100;
	}
	return \@out;
}

sub statuses   { [ { id => 'open', name => 'open' }, { id => 'closed', name => 'closed' } ] }
sub milestones { [ map { { id => $_->{number}, name => $_->{title} } } @{ $_[0]->_list($_[0]->_repo($_[1]) . '/milestones?state=open') } ] }
sub labels     { [ map { { id => $_->{name}, name => $_->{name}, colour => $_->{color} ? '#' . lc $_->{color} : '' } } @{ $_[0]->_list($_[0]->_repo($_[1]) . '/labels') } ] }
sub users      { [ map { { id => $_->{login}, name => $_->{login} } } @{ $_[0]->_list($_[0]->_repo($_[1]) . '/assignees') } ] }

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

1;
