package App::Tissues::Backend;
# The interface every tracker implements, and the helpers they share.
#
# An item is a hash:
#   { id, ref, title, url, project, state, status, milestone,
#     assignees => [names], labels => [names], updated }
# A detail adds { description, author, created, comments => [{author, created, body}] }.
# An option, as offered when changing a field, is { id, name }.
#
# Methods:
#   search(\%filter, \&on_page)       list of items; on_page gets each page as it comes
#   count(\%filter)                  how many items match, or undef if unknown
#   item($item)                      the item's detail
#   statuses($item) milestones($item) labels($item) users($item, $search)
#                                    options for the item
#   set_status($item, $opt)  set_milestone($item, $opt|undef)
#   set_assignees($item, \@opts)  set_labels($item, \@add, \@remove)
#   set_state($item, 'close'|'reopen')  comment($item, $text)
#   views($project)                  saved views on the tracker: [{id, name, url}],
#                                    or undef when the tracker has none
#   view_filter($project, $id)       the filter a saved view holds
#   save_view($project, $name, \%filter)  delete_view($project, $id)
#   web_url(\%filter)                the issue, MR or pipeline list on the web for a filter
#
# Every item has kind => 'issue', 'mr' or 'pipeline'; filter_type() in
# Filter.pm says which a filter lists. Merge requests (pull requests) and
# pipelines (workflow runs) also have:
#   jobs($item)                      a pipeline's jobs, or an MR's head pipeline's:
#                                    [{id, name, stage, status, duration, started, url,
#                                      allow_failure, can_retry, can_cancel, can_play}]
#   job_log($job, $item)             a job's log as readable text
#   approve($item)  unapprove($item)  merge($item, %opt)  set_draft($item, $bool)
#   set_reviewers($item, \@opts)
#   retry_pipeline($item)  cancel_pipeline($item)
#   retry_job($job, $item)  cancel_job($job, $item)  play_job($job, $item)
use strict;
use warnings;
use JSON::PP;
use IPC::Open3;
use Symbol 'gensym';

sub new {
	my ($class, %cfg) = @_;
	my $self = bless { %cfg }, $class;
	$self->{json} = JSON::PP->new->utf8->canonical;
	return $self;
}

sub name    { $_[0]{name} }
sub project { $_[0]{project} // '' }

# Runs a command with $input on stdin; gives its exit status, stdout and stderr.
sub run_cmd {
	my ($self, $input, @cmd) = @_;
	my $pid = open3(my $in, my $out, my $err = gensym, @cmd);
	binmode $in;
	print $in $input // '';
	close $in;
	my $body = do { local $/; <$out> };
	my $errs = do { local $/; <$err> };
	waitpid $pid, 0;
	return ($?, $body, $errs);
}

# Runs a command with $input on stdin and returns its stdout as text.
# Tests replace $self->{run} to answer without the network.
sub run_text {
	my ($self, $input, @cmd) = @_;
	return $self->{run}->($input, @cmd) if $self->{run};
	my ($status, $body, $errs) = $self->run_cmd($input, @cmd);
	die "$cmd[0]: " . ($errs || 'failed') . "\n" if $status;
	return $body;
}

# Runs a command with $input on stdin and returns its stdout decoded as JSON.
# Tests replace $self->{run} to answer without the network.
sub run_json {
	my ($self, $input, @cmd) = @_;
	return $self->{run}->($input, @cmd) if $self->{run};
	my ($status, $body, $errs) = $self->run_cmd($input, @cmd);
	my $res = eval { $body =~ /\S/ ? $self->{json}->decode($body) : {} };
	if ($status || !$res) {
		my $msg = $res && ref $res eq 'HASH' ? ($res->{message} // $res->{errors}) : undef;
		$msg = $msg->[0]{message} if ref $msg eq 'ARRAY';
		die "$cmd[0]: " . ($msg || $errs || $body || 'failed') . "\n";
	}
	return $res;
}

# A job log made readable: the last 2 MB, without colour codes, GitLab section
# markers or the progress lines a carriage return writes over.
sub clean_log {
	my ($self, $log) = @_;
	$log //= '';
	$log = substr $log, -2 * 1024 * 1024 if length $log > 2 * 1024 * 1024;
	# Newer GitLab runners start each line with a time and a stream; a + after
	# the stream marks the rest of the line before.
	my $stamp = qr/\d{4}-\d\d-\d\dT[\d:.]+Z \d\d[OE]/;
	$log =~ s/\n$stamp\+//g;
	$log =~ s/^$stamp[+ ]?//mg;
	$log =~ s/\e\[[0-9;?]*[A-Za-z]//g;
	$log =~ s/section_(?:start|end):\d+:[^\r\n]*?\r(?:\e\[0K)?//g;
	$log =~ s/\r\n/\n/g;
	$log =~ s/^[^\n]*\r//mg;
	return $log;
}

sub count       { undef }
sub views       { undef }
sub web_url     { die "This tracker can't show a filter on the web.\n" }
sub view_filter { die "This tracker has no saved views.\n" }
sub save_view   { die "This tracker has no saved views.\n" }
sub delete_view { die "This tracker has no saved views.\n" }

# Merge requests and pipelines, for trackers that have them.
sub jobs            { die "This tracker has no pipelines.\n" }
sub job_log         { die "This tracker has no pipelines.\n" }
sub retry_pipeline  { die "This tracker has no pipelines.\n" }
sub cancel_pipeline { die "This tracker has no pipelines.\n" }
sub retry_job       { die "This tracker has no pipelines.\n" }
sub cancel_job      { die "This tracker has no pipelines.\n" }
sub play_job        { die "This tracker has no pipelines.\n" }
sub approve         { die "This tracker has no merge requests.\n" }
sub unapprove       { die "This tracker has no merge requests.\n" }
sub merge           { die "This tracker has no merge requests.\n" }
sub set_draft       { die "This tracker has no merge requests.\n" }
sub set_reviewers   { die "This tracker has no merge requests.\n" }

1;
