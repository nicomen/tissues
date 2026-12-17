package App::Tissues::Filter;
# One filter syntax for every tracker:
#
#   label:linux -label:wontfix status:qa milestone:"Linux - public beta"
#   assignee:me state:closed sort:created some free text
#   type:mr reviewer:me draft:no target:main   (merge or pull requests)
#   type:pipeline branch:main status:failed author:me   (pipelines, or workflow runs)
#   #2037 group/project#2037 ABC-12   (an item by its number)
#
# parse() turns that into a hash, format() turns the hash back into text.
use strict;
use warnings;
use Exporter 'import';

our @EXPORT_OK = qw(parse format_filter filter_type);

# Short and long names for each key.
my %alias = (
	l => 'label', label => 'label', labels => 'label',
	m => 'milestone', milestone => 'milestone',
	a => 'assignee', assignee => 'assignee',
	s => 'status', status => 'status',
	state => 'state', is => 'state',
	author => 'author', by => 'author',
	sort => 'sort',
	p => 'project', project => 'project', in => 'project',
	q => 'native', jql => 'native', native => 'native',
	n => 'number', id => 'number', number => 'number',
	type => 'type', kind => 'type',
	r => 'reviewer', reviewer => 'reviewer', review => 'reviewer',
	draft => 'draft', wip => 'draft',
	target => 'target', into => 'target',
	branch => 'branch', ref => 'branch', source => 'branch',
);

# Keys that take several values; the rest keep the last one given.
my %list = map { $_ => 1 } qw(label assignee reviewer);

# What type: can say, and the names it takes.
my %type = (issue => 'issue', issues => 'issue', mr => 'mr', mrs => 'mr', pr => 'mr', prs => 'mr',
	merge => 'mr', pull => 'mr', pipeline => 'pipeline', pipelines => 'pipeline', ci => 'pipeline',
	run => 'pipeline', runs => 'pipeline', workflow => 'pipeline', inbox => 'inbox', todo => 'inbox', todos => 'inbox', notifications => 'inbox');

# The order keys are written in by format_filter.
my @order = qw(type project number state status branch target draft milestone label assignee reviewer author sort native);

sub parse {
	my ($text) = @_;
	my %f;
	my @words;
	# A bare number or Jira key, alone, is the item with that number.
	return { number => $1 } if $text =~ /^\s*#?(\d+|[A-Z][A-Z0-9_]*-\d+)\s*$/;
	while ($text =~ /\G\s*(-?)(?:(\w+):)?("(?:[^"\\]|\\.)*"|\S+)/gc) {
		my ($neg, $key, $value) = ($1, $2, $3);
		# #123, or group/project#123: the item with that number.
		if (!$neg && !defined $key && $value =~ m{^([^\s#"]*)#(\w[\w-]*)$}) {
			$f{project} = $1 if length $1;
			$f{number} = $2;
			next;
		}
		$value =~ s/^"(.*)"$/$1/s and $value =~ s/\\(.)/$1/g;
		my $name = defined $key ? $alias{ lc $key } : undef;
		if (!$name) {
			push @words, ($neg ? '-' : '') . (defined $key ? "$key:" : '') . $value;
			next;
		}
		if ($list{$name}) {
			push @{ $f{ ($neg ? 'not_' : '') . $name } }, $value;
		} elsif ($neg && $name eq 'milestone') {
			$f{not_milestone} = $value;
		} else {
			$f{$name} = $value;
		}
	}
	$f{search} = join ' ', @words if @words;
	$f{state} = lc $f{state} if $f{state};
	$f{state} = 'opened' if ($f{state} // '') eq 'open';
	# Issues are the default, and are not written out.
	if (my $t = delete $f{type}) { $t = $type{ lc $t } // 'issue'; $f{type} = $t if $t ne 'issue' }
	$f{draft} = $f{draft} =~ /^(?:y|yes|true|1|only)$/i ? 'yes' : 'no' if defined $f{draft};
	return \%f;
}

# The kind of items a filter lists: issue, mr or pipeline.
sub filter_type { $_[0] && $_[0]{type} || 'issue' }

sub format_filter {
	my ($f) = @_;
	my @out;
	my $q = sub { my $v = shift; $v =~ /[\s"]/ ? '"' . ($v =~ s/(["\\])/\\$1/gr) . '"' : $v };
	for my $key (@order) {
		for my $neg ('', 'not_') {
			my $v = $f->{"$neg$key"} // next;
			push @out, map { $key eq 'number' ? "#$_" : ($neg ? '-' : '') . "$key:" . $q->($_) } ref $v ? @$v : $v;
		}
	}
	push @out, $f->{search} if defined $f->{search} && $f->{search} ne '';
	return join ' ', @out;
}

1;
