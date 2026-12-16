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
#   search(\%filter)                 list of items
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
#   web_url(\%filter)                the issue list on the web for a filter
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

# Runs a command with $input on stdin and returns its stdout decoded as JSON.
# Tests replace $self->{run} to answer without the network.
sub run_json {
	my ($self, $input, @cmd) = @_;
	return $self->{run}->($input, @cmd) if $self->{run};
	my $pid = open3(my $in, my $out, my $err = gensym, @cmd);
	binmode $in;
	print $in $input // '';
	close $in;
	my $body = do { local $/; <$out> };
	my $errs = do { local $/; <$err> };
	waitpid $pid, 0;
	my $res = eval { $body =~ /\S/ ? $self->{json}->decode($body) : {} };
	if ($? || !$res) {
		my $msg = $res && ref $res eq 'HASH' ? ($res->{message} // $res->{errors}) : undef;
		$msg = $msg->[0]{message} if ref $msg eq 'ARRAY';
		die "$cmd[0]: " . ($msg || $errs || $body || 'failed') . "\n";
	}
	return $res;
}

sub count       { undef }
sub views       { undef }
sub web_url     { die "This tracker can't show a filter on the web.\n" }
sub view_filter { die "This tracker has no saved views.\n" }
sub save_view   { die "This tracker has no saved views.\n" }
sub delete_view { die "This tracker has no saved views.\n" }

1;
