package App::Tissues::Store;
# The config (trackers, written by hand) and the state the app keeps
# (local views and starred items), both under ~/.config/tissues.
use strict;
use warnings;
use JSON::PP;
use CPAN::Meta::YAML ();
use File::Path 'make_path';

my $default_config = <<'YAML';
# Trackers tissues can show. type is gitlab, github or jira.
# project is where a filter looks when it names no project:
# a GitLab project or group, a GitHub owner/repo or owner, or a Jira project key.
# Saved views on the tracker are listed for project and for view_projects.
trackers:
  - name: gitlab
    type: gitlab
    host: gitlab.com             # or your own GitLab
    project: gitlab-org/cli
  - name: github
    type: github
    project: cli/cli
#  - name: jira
#    type: jira
#    url: https://example.atlassian.net
#    email: you@example.com       # leave out for a Server/Data Center token
#    token_env: JIRA_API_TOKEN    # or token: ...
#    project: ABC

# Lists sort by status in this order. Others come last.
#status_order:
#  - in progress
#  - to do
#  - backlog

# Colours for statuses, added to or overriding the built-in ones.
# Colours: black red green yellow blue magenta cyan white grey default.
#status_colours:
#  qa: green
#  on hold: red
YAML

sub new {
	my ($class, %args) = @_;
	my $dir = $args{dir} // ($ENV{XDG_CONFIG_HOME} // "$ENV{HOME}/.config") . '/tissues';
	my $self = bless { dir => $dir, json => JSON::PP->new->utf8->canonical->pretty }, $class;
	make_path($dir);
	if (!-e $self->config_file) {
		open my $fh, '>', $self->config_file or die "$self->{dir}: $!\n";
		print $fh $default_config;
	}
	$self->{config} = load_yaml($self->config_file);
	$self->{state} = -e $self->state_file
		? $self->{json}->decode(do { local (@ARGV, $/) = $self->state_file; <> })
		: { views => [], stars => [] };
	return $self;
}

# The config. CPAN::Meta::YAML, which comes with Perl, reads the plain YAML it needs.
sub load_yaml {
	my ($file) = @_;
	open my $fh, '<:encoding(UTF-8)', $file or die "$file: $!\n";
	my $yaml = eval { CPAN::Meta::YAML->read_string(do { local $/; <$fh> }) }
		or die "$file: " . ($@ || CPAN::Meta::YAML->errstr) =~ s/\s+$//r . "\n";
	return $yaml->[0] // {};
}

sub config_file { "$_[0]{dir}/config.yaml" }
sub state_file  { "$_[0]{dir}/state.json" }
sub config      { $_[0]{config} }
sub trackers    { @{ $_[0]{config}{trackers} // [] } }
sub views       { @{ $_[0]{state}{views} } }
sub stars       { @{ $_[0]{state}{stars} } }

sub save {
	my ($self) = @_;
	my $tmp = $self->state_file . '.tmp';
	open my $fh, '>', $tmp or die "$tmp: $!\n";
	print $fh $self->{json}->encode($self->{state});
	close $fh or die "$tmp: $!\n";
	rename $tmp, $self->state_file or die "$tmp: $!\n";
}

sub get { $_[0]{state}{ $_[1] } }
sub set { $_[0]{state}{ $_[1] } = $_[2]; $_[0]->save }

sub add_view {
	my ($self, $view) = @_;
	$self->{state}{views} = [ (grep { $_->{name} ne $view->{name} } $self->views), $view ];
	$self->save;
}

sub delete_view {
	my ($self, $name) = @_;
	$self->{state}{views} = [ grep { $_->{name} ne $name } $self->views ];
	$self->save;
}

# The last list each filter loaded, so a view shows at once while it refreshes.
# Kept in ~/.cache/tissues, one file per filter.
sub cache_file {
	my ($self, $key) = @_;
	require Digest::MD5;
	my $dir = $self->{cache_dir} //= cache_dir();
	return "$dir/" . Digest::MD5::md5_hex($key) . '.json';
}

# Where tissues keeps what it can fetch again: ~/.cache/tissues.
sub cache_dir {
	my $dir = ($ENV{XDG_CACHE_HOME} // "$ENV{HOME}/.cache") . '/tissues';
	make_path($dir);
	return $dir;
}

sub cached {
	my ($self, $key) = @_;
	my $file = $self->cache_file($key);
	return -e $file ? eval { $self->{json}->decode(do { local (@ARGV, $/) = $file; <> }) } : undef;
}

sub cache {
	my ($self, $key, $items, $loaded) = @_;
	my $file = $self->cache_file($key);
	open my $fh, '>', "$file.tmp" or return;
	print $fh $self->{json}->encode({ loaded => $loaded, items => $items });
	close $fh and rename "$file.tmp", $file;
}

# Issues keep the key they always had; other kinds add theirs, so pipeline
# #12 and issue #12 differ.
sub star_key {
	my ($self, $i) = @_;
	join "\0", (map { $_ // '' } @{$i}{qw(tracker project id)}), ($i->{kind} // 'issue') eq 'issue' ? () : $i->{kind};
}

sub is_starred {
	my ($self, $item) = @_;
	my $key = $self->star_key($item);
	scalar grep { $self->star_key($_) eq $key } $self->stars;
}

# Stars or unstars an item; returns whether it is starred now.
sub toggle_star {
	my ($self, $item) = @_;
	my $key = $self->star_key($item);
	my @rest = grep { $self->star_key($_) ne $key } $self->stars;
	my $starred = @rest == $self->stars;
	push @rest, { map { $_ => $item->{$_} } grep { !/^_/ } keys %$item } if $starred;
	$self->{state}{stars} = \@rest;
	$self->save;
	return $starred;
}

# Keeps starred items' titles and statuses current as they're seen in lists.
sub refresh_stars {
	my ($self, @items) = @_;
	my %seen = map { $self->star_key($_) => $_ } @items;
	my $changed;
	for my $s ($self->stars) {
		my $i = $seen{ $self->star_key($s) } or next;
		$s->{$_} = $i->{$_}, $changed = 1 for grep { !/^_/ } keys %$i;
	}
	$self->save if $changed;
}

1;
