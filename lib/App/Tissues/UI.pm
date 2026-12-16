package App::Tissues::UI;
# The terminal UI: saved views on the left, the items they find on the right,
# and a detail screen to read an item, change its fields and comment on it.
use strict;
use warnings;
use utf8;
use Curses qw(KEY_ENTER KEY_UP KEY_DOWN KEY_LEFT KEY_RIGHT KEY_PPAGE KEY_NPAGE KEY_SR KEY_SF KEY_HOME KEY_END KEY_BTAB KEY_DC KEY_BACKSPACE KEY_F BUTTON1_CLICKED BUTTON1_DOUBLE_CLICKED BUTTON4_PRESSED $COLS $LINES);
use Curses::UI;

# Curses::UI reads its texts from Curses/UI/Language/english.pm as a file,
# which a single-file install doesn't have. Then these, the ones tissues
# needs, are used instead.
{
	no warnings 'redefine';
	my $load = \&Curses::UI::Language::loadlanguage;
	*Curses::UI::Language::loadlanguage = sub ($;) {
		my ($lang) = @_;
		return $lang if eval { $load->(@_); 1 };
		$lang->store(@$_) for [ button_ok => 'o:OK' ], [ button_cancel => 'c:Cancel' ], [ button_yes => 'y:Yes' ],
			[ button_no => 'n:No' ], [ error_title => 'Error message' ],
			[ screen_too_small => "Your screen is too small for this application.\nMake it bigger and start again.\nPress Ctrl+C to exit..." ];
		return $lang;
	};
}
use File::Temp;
use POSIX ();
use Time::HiRes ();
use List::Util qw(max min);
use Text::Wrap ();
use App::Tissues::Time qw(ago stamp);
use App::Tissues::Filter qw(parse format_filter);
use App::Tissues::UI::Paint;
use JSON::PP;

my %backend_class = (
	gitlab => 'App::Tissues::Backend::GitLab',
	github => 'App::Tissues::Backend::GitHub',
	jira   => 'App::Tissues::Backend::Jira',
);

my $ESC = "\e";
my @ENTER = (KEY_ENTER, "\n", "\r");

my $help = <<'TEXT';
Lists
  Up, Down, PgUp, PgDn   move (Shift+Up and Shift+Down page too)
  Tab                    move between the views, the items and the reading pane
  >                      in the views, marks the view that is open
  Left, Right            scroll items sideways; Left at the edge goes to the views
  Mouse                  wheel scrolls, click picks, double click opens
  Enter                  open the view or item (in the reading pane when it shows)
  /                      change the filter, sort and grouping in a form
  n                      a new view, from an empty filter
  g                      go to an item by number
  S                      sort by a column; again to reverse (or click a column name)
  C                      choose the columns to show, and their order (Shift+Up/Down)
  G                      group the items by a column, under a row for each value
  K                      compact list: the first letters of status, assignees and labels
  [ ]                    make the views, list or reading pane smaller or larger
                         (or drag the line between them with the mouse)
  Enter, Space, click     on a group heading: fold or unfold it (Right unfolds, Left folds)
  z                      fold or unfold all groups
  Space                  on an item: select it; s m a l c x o * then change all selected
  A                      select all items, or none if all are
  Esc                    in the list: select none
  V, F4                  hide or show the views
  P                      reading pane: off, below the items, beside them
  t                      switch tracker
  v                      save the filter, sort, grouping and columns as a view
  d                      delete the highlighted view
  o                      open the highlighted view in the browser
  r, Ctrl+R, F5          refresh
  q                      quit

Items, in the list or opened
  s  status       m  milestone     a  assignees     l  labels
  c  comment      x  close or reopen
  o  open in browser               *  star or unstar
  Esc             back to the list (from an opened item or the pane)

Filter syntax
  label:linux -label:bug status:qa milestone:"Linux - public beta"
  milestone:none assignee:me assignee:none author:me state:closed state:all
  sort:created project:group/name some words to search for
  #2037 group/project#2037 ABC-12 find an item by its number, open or closed.
  jql:"..." passes Jira JQL, or extra GitHub search terms, as they are.
TEXT

# The keys the footer shows: in the lists, and for an item.
my @list_keys = ([ Enter => 'open' ], [ Space => 'select' ], [ '/' => 'filter' ], [ n => 'new view' ], [ g => 'go to #' ], [ S => 'sort' ], [ G => 'group' ], [ z => 'fold' ],
	[ C => 'columns' ], [ K => 'compact' ], [ F4 => 'views' ], [ P => 'pane' ], [ r => 'refresh' ], [ '?' => 'help' ], [ q => 'quit' ]);
my @item_keys = ([ Esc => 'back' ], [ s => 'status' ], [ m => 'milestone' ], [ a => 'assignees' ], [ l => 'labels' ],
	[ c => 'comment' ], [ x => 'close/reopen' ], [ o => 'browser' ], [ '*' => 'star' ], [ r => 'refresh' ]);
my %theme = %App::Tissues::UI::Paint::theme;

sub new {
	my ($class, %args) = @_;
	my $self = bless { store => $args{store}, rows => [], vrows => [], json => JSON::PP->new->utf8->canonical }, $class;
	for my $t ($self->{store}->trackers) {
		my $class = $backend_class{ lc($t->{type} // '') } or die "Tracker $t->{name}: unknown type $t->{type}\n";
		eval "require $class; 1" or die $@;
		$self->{trackers}{ $t->{name} } = $class->new(%$t);
		push @{ $self->{tracker_names} }, $t->{name};
	}
	die "No trackers in " . $self->{store}->config_file . "\n" if !$self->{tracker_names};
	my @order = @{ $self->{store}->config->{status_order} // [] };
	$self->{rank}{ lc $order[$_] } = $_ for 0 .. $#order;
	return $self;
}

sub backend { $_[0]{trackers}{ $_[1] } or die "No tracker named $_[1] in the config.\n" }

# Bindings for the main lists: movement only, so other keys reach the window.
sub list_bindings {
	return (
		KEY_UP() => 'option-prev', KEY_DOWN() => 'option-next', 'k' => 'option-prev', 'j' => 'option-next',
		KEY_PPAGE() => 'option-prevpage', KEY_NPAGE() => 'option-nextpage',
		KEY_SR() => 'option-prevpage', KEY_SF() => 'option-nextpage',
		KEY_HOME() => 'option-first', KEY_END() => 'option-last',
		"\t" => 'loose-focus', KEY_BTAB() => 'loose-focus',
	);
}

sub run {
	my ($self) = @_;
	$ENV{ESCDELAY} //= 25;
	my $cui = $self->{cui} = App::Tissues::UI::Root->new(-clear_on_exit => 1, -color_support => 1, -utf8 => 1);
	my $win = $self->{win} = $cui->add('main', 'Window', -title => 'tissues');
	$self->{header} = $win->add('header', 'App::Tissues::UI::Line', -y => 0, -width => -1, -text => 'tissues');
	$self->{rule_top} = $win->add('rule_top', 'App::Tissues::UI::Rule', -y => 1, -height => 1, -join => '┬');
	$self->{views_lb} = $win->add('views', 'App::Tissues::UI::List', -spans => sub { $self->{vrows}[ $_[0] ]{spans} }, -bar => 1,
		-title => 'Views', -htmltext => 0, -values => [], -labels => {});
	$self->{items_lb} = $win->add('items', 'App::Tissues::UI::List', -spans => sub { $self->{rows}[ $_[0] ]{spans} }, -ipadtop => 1,
		-header => sub { $self->column_header }, -bar => 1,
		-title => 'Items', -htmltext => 0, -values => [], -labels => {});
	# The reading pane, below or beside the items.
	$self->{pane_view} = $win->add('pane', 'App::Tissues::UI::Viewer', -ipadleft => 1, -wrapping => 1,
		-title => 'Item', -text => '');
	# Thin lines between the panes, placed by arrange.
	$self->{rule_views} = $win->add('rule_views', 'App::Tissues::UI::Rule', -vertical => 1, -width => 1);
	$self->{rule_pane} = $win->add('rule_pane', 'App::Tissues::UI::Rule');
	$self->{rule_bottom} = $win->add('rule_bottom', 'App::Tissues::UI::Rule', -height => 1, -join => '┴');
	$self->{footer} = $win->add('footer', 'App::Tissues::UI::Line', -y => -1, -width => -1, -text => '');
	# The footer shows the keys for where the focus is.
	$self->{views_lb}->onFocus(sub { $self->footer_keys(\@list_keys) });
	$self->{items_lb}->onFocus(sub { $self->footer_keys(\@list_keys) });
	$self->{pane_view}->onFocus(sub { $self->footer_keys(\@item_keys) });
	# Listbox puts its own bindings over any given to new(), so they are set here.
	$_->{-bindings} = { list_bindings() } for @{$self}{qw(views_lb items_lb)};

	$self->{views_lb}->set_binding(sub { $self->open_view_row }, @ENTER);
	$self->{views_lb}->set_binding(sub { $self->delete_view }, 'd', KEY_DC);
	$self->{views_lb}->set_binding(sub { $self->open_view_browser }, 'o');
	# On a group heading, Enter and Space fold or unfold the group. On an item,
	# Space selects it, for changing several at once; A selects all, Esc none.
	$self->{items_lb}->set_binding(sub { $self->toggle_fold or $self->open_item }, @ENTER);
	$self->{items_lb}->set_binding(sub { $self->toggle_fold or $self->toggle_select }, ' ');
	$self->{items_lb}->set_binding(sub { $self->select_all }, 'A');
	$self->{items_lb}->set_binding(sub { $self->select_none }, $ESC);
	$self->{items_lb}->onSelectionChange(sub { $self->pane_follow });
	# Left and Right scroll the items sideways; Left at the left edge goes to the
	# views, if they show, and Right in the views comes back.
	my $items = $self->{items_lb};
	# On a group heading they unfold and fold it instead.
	$items->set_binding(sub { $self->toggle_fold(0) or $items->scroll_x(10) }, KEY_RIGHT);
	$items->set_binding(sub { $self->toggle_fold(1) or $items->scroll_x(-10) or !$self->{views_lb}->focusable or $self->{views_lb}->focus }, KEY_LEFT);
	$self->{views_lb}->set_binding(sub { $items->focus }, KEY_RIGHT);
	$self->bind_item_keys($self->{items_lb}, sub { $self->targets });
	$self->bind_mouse($self->{views_lb}, sub { $self->open_view_row });
	$self->bind_mouse($items, sub { $self->open_item });
	# A click on the column names sorts by that column.
	my $click = $items->{-mousebindings}{ BUTTON1_CLICKED() };
	$items->set_mouse_binding(sub { my ($w, $ev, $x, $y) = @_; $y < 0 ? $self->sort_by_click($x) : ($w->do_routine($click, $ev, $x, $y), $self->toggle_fold) }, BUTTON1_CLICKED());

	$win->set_binding(sub { $self->filter_form }, '/');
	$win->set_binding(sub { $self->filter_form(new => 1) }, 'n');
	$win->set_binding(sub { $self->toggle_compact }, 'K');
	$win->set_binding(sub { $self->resize_focused(-1) }, '[');
	$win->set_binding(sub { $self->resize_focused(1) }, ']');
	$win->set_binding(sub { $self->go_to }, 'g');
	$win->set_binding(sub { $self->choose_order }, 'S');
	$win->set_binding(sub { $self->choose_columns }, 'C');
	$win->set_binding(sub { $self->choose_group }, 'G');
	$win->set_binding(sub { $self->fold_all }, 'z');
	$win->set_binding(sub { $self->toggle_sidebar }, 'V', KEY_F(4));
	$win->set_binding(sub { $self->cycle_pane }, 'P');
	$win->set_binding(sub { $self->switch_tracker }, 't');
	$win->set_binding(sub { $self->save_view }, 'v');
	$win->set_binding(sub { $self->reload }, 'r', "\cR", KEY_F(5));
	$win->set_binding(sub { $self->show_help }, '?', KEY_F(1));
	$win->set_binding(sub { exit 0 }, 'q', "\cC");

	$self->build_detail;
	$self->bind_viewer($self->{pane_view}, sub { $self->{pane_item} }, sub { $self->{items_lb}->focus }, sub { $self->load_pane });
	for my $w (@{$self}{qw(views_lb items_lb pane_view)}) {
		$w->set_binding(sub { $self->next_focus(1) }, "\t");
		$w->set_binding(sub { $self->next_focus(-1) }, KEY_BTAB);
	}
	$cui->{-on_layout} = sub { $self->arrange };
	$cui->{-on_mouse} = sub { $self->drag(@_) };
	$self->report_mouse_motion(1);
	$self->arrange;
	$win->layout;
	# The local views and the last list show first; the tracker's views come after.
	my $last = $self->{store}->get('last_view') // '';
	$self->load_views(local => 1);
	my ($row) = grep { $last && ($_->{label} // '') eq $last } @{ $self->{vrows} };
	if (!$row && $last =~ /^remote:/) {
		$self->{open_when_loaded} = $last;
	} else {
		($row) = grep { $_->{kind} } @{ $self->{vrows} } if !$row;
		$self->open_view($row) if $row;
	}
	$self->{items_lb}->focus;
	$cui->draw;
	$self->load_views;
	$cui->mainloop;
}

# Item keys work the same in the list and in the opened item.
sub bind_item_keys {
	my ($self, $widget, $get) = @_;
	my %keys = (
		s => sub { $self->change_status(@_) }, m => sub { $self->change_milestone(@_) },
		a => sub { $self->change_assignees(@_) }, l => sub { $self->change_labels(@_) },
		c => sub { $self->add_comment(@_) }, x => sub { $self->toggle_state(@_) },
		o => sub { $self->open_browser(@_) }, '*' => sub { $self->toggle_star(@_) },
	);
	for my $key (keys %keys) {
		my $act = $keys{$key};
		$widget->set_binding(sub { my @items = $get->() or return; $self->guard(sub { $act->(@items) }) }, $key);
	}
}

# Runs $code, showing any error it dies with.
sub guard {
	my ($self, $code, $busy) = @_;
	$self->{cui}->status($busy) if $busy;
	my $ok = eval { $code->(); 1 };
	my $err = $@;
	$self->{cui}->nostatus if $busy;
	$self->{cui}->error(-message => $err =~ s/\s+$//r, -title => 'Error') if !$ok;
	return $ok;
}

# Puts focus back where it was after a picker closes.
sub refocus {
	my ($self, $from) = @_;
	my $widget = $from && !$from->hidden ? $from : $self->{detail_item} ? $self->{detail_view} : $self->{items_lb};
	$widget->{-parent}->focus;
	$widget->focus;
	$self->{cui}->draw;
}

# Shows keys in the footers, as [key, what it does]: the given ones, or the last.
sub footer_keys {
	my ($self, $keys) = @_;
	$self->{footer_keys} = $keys if $keys;
	my $hints = sub { map { ([ " $_->[0]", $theme{accent}, 'bold' ], [ " $_->[1] ", $theme{dim} ]) } @_ };
	$self->set_line($self->{footer}, $hints->(@{ $self->{footer_keys} // \@list_keys }));
	$self->set_line($self->{detail_footer}, $hints->(@item_keys)) if $self->{detail_footer};
}

# Sets a App::Tissues::UI::Line to parts: [text, colour, attribute...].
sub set_line {
	my ($self, $line, @parts) = @_;
	my %row = $self->parts(@parts);
	$line->{-spans} = $row{spans};
	$line->text($row{text});
}

# Shows a message in the footer for a few seconds; then the keys come back.
sub message {
	my ($self, $text) = @_;
	# On the line above the footer, so the keys stay in sight.
	for my $rule (grep { $_ } @{$self}{qw(rule_bottom rule_detail)}) {
		$rule->{-text} = $text;
		$rule->intellidraw;
	}
	if (defined $text) {
		$self->{message_until} = Time::HiRes::time() + 5;
		$self->start_poll;
	} else {
		delete $self->{message_until};
	}
}

## Views

# Lists the views: the local ones and Starred at once, the tracker's saved
# views as they come. local: only the views kept here. cached: the tracker's
# views as last loaded. Otherwise they load again in the background.
sub load_views {
	my ($self, %o) = @_;
	if (!$o{local} && !($o{cached} && $self->{remote_rows})) {
		$self->stop_job($self->{views_job});
		my %got;
		my @trackers = map { my $b = $self->{trackers}{$_}; my %seen;
			[ $_, grep { defined && !$seen{$_}++ } $b->project, @{ $b->{view_projects} // [] } ] } @{ $self->{tracker_names} };
		$self->{remote_rows} //= [ { text => '' }, { $self->parts([ '  loading views...', $theme{dim} ]) } ];
		$self->{views_job} = $self->background(
			sub {
				my ($send) = @_;
				for my $t (@trackers) {
					my ($name, @projects) = @$t;
					for my $project (@projects) {
						my $views = eval { $self->{trackers}{$name}->views($project) };
						$send->({ name => $name, project => $project, $@ ? (error => "$@") : (views => $views) });
					}
				}
			},
			sub { my ($m) = @_; push @{ $got{ $m->{name} } }, $m },
			sub {
				delete $self->{views_job};
				$self->{remote_rows} = [ map { $self->remote_view_rows(@{ $got{$_} // [] }) } @{ $self->{tracker_names} } ];
				$self->show_views;
				# The view open when tissues last quit, if it is one of these.
				my $want = delete $self->{open_when_loaded} or return;
				my ($row) = grep { ($_->{label} // '') eq $want } @{ $self->{vrows} };
				($row) = grep { $_->{kind} } @{ $self->{vrows} } if !$row;
				$self->guard(sub { $self->open_view($row) }) if $row;
			});
	}
	$self->{show_remote} = !$o{local};
	$self->show_views;
}

# The rows for a tracker's saved views, from what the background job sent.
sub remote_view_rows {
	my ($self, @got) = @_;
	my @rows;
	for my $m (@got) {
		next if !$m->{error} && !defined $m->{views};
		push @rows, { text => '' }, { $self->section($m->{name}, $m->{project}) };
		if ($m->{error}) {
			push @rows, { $self->parts([ '  could not load: ' . ($m->{error} =~ s/\s+$//r), 'red' ]) };
			next;
		}
		push @rows, { $self->parts([ '  no saved views', $theme{dim} ]) } if !@{ $m->{views} };
		push @rows, map { { kind => 'remote', tracker => $m->{name}, project => $m->{project}, view => $_,
			label => "remote:$m->{name}:$_->{id}", parts => [ [ $_->{name} ] ] } } @{ $m->{views} };
	}
	return @rows;
}

sub show_views {
	my ($self) = @_;
	my @rows = ({ $self->section('Views') });
	push @rows, map { { kind => 'local', view => $_, label => "local:$_->{name}", parts => [ [ $_->{name} ] ] } }
		$self->{store}->views;
	push @rows, { kind => 'starred', label => 'starred', parts => [ [ '*', 'yellow', 'bold' ], [ ' Starred' ], [ ' · ' . scalar($self->{store}->stars), $theme{dim} ] ] };
	push @rows, @{ $self->{remote_rows} // [] } if $self->{show_remote};
	$self->{vrows} = \@rows;
	$self->mark_view;
}

# Marks the open view with a ">" in the views list.
sub mark_view {
	my ($self) = @_;
	my $on = $self->{cur} && $self->{cur}{row} ? $self->{cur}{row}{label} : '';
	for my $r (grep { $_->{kind} } @{ $self->{vrows} }) {
		my $open = $r->{label} eq $on;
		# The open view is bold, after a bar.
		%$r = (%$r, $self->parts([ $open ? '▌ ' : '  ', $theme{accent} ], map { [ @$_[0, 1], $open ? 'bold' : () ] } @{ $r->{parts} }));
	}
	$self->set_rows($self->{views_lb}, $self->{vrows});
}

sub set_rows {
	my ($self, $lb, $rows) = @_;
	my $pos = $lb->{-ypos} // 0;
	$lb->values([ 0 .. $#$rows ]);
	$lb->labels({ map { $_ => $rows->[$_]{text} } 0 .. $#$rows });
	$lb->{-ypos} = $pos > $#$rows ? 0 : $pos;
	$lb->intellidraw;
}

sub open_view_row {
	my ($self) = @_;
	my $row = $self->{vrows}[ $self->{views_lb}->get_active_id // -1 ] or return;
	return if !$row->{kind};
	$self->guard(sub { $self->open_view($row) });
	$self->{items_lb}->focus;
}

sub open_view {
	my ($self, $row) = @_;
	my %cur = (row => $row);
	$self->{selected} = {};
	$self->stop_job($self->{filter_job});
	if ($row->{kind} eq 'local') {
		%cur = (%cur, title => $row->{view}{name}, tracker => $row->{view}{tracker}, filter => parse($row->{view}{filter}));
	} elsif ($row->{kind} eq 'remote') {
		%cur = (%cur, title => $row->{view}{name}, tracker => $row->{tracker});
		# A saved view's filter comes from the tracker, in the background the first time.
		my $key = $row->{label};
		if (!$self->{view_filters}{$key}) {
			$self->{cur} = { %cur, filter => {} };
			$self->{items} = [];
			$self->{loaded} = undef;
			$self->{loading} = { tracker => $row->{tracker}, items => [] };
			$self->mark_view;
			$self->show_items;
			my $b = $self->backend($row->{tracker});
			my $f;
			$self->{filter_job} = $self->background(
				sub { $_[0]->({ filter => $b->view_filter($row->{project}, $row->{view}{id}) }) },
				sub { my ($m) = @_; $f = $m->{filter}; $self->message("$row->{view}{name}: $m->{error}") if $m->{error} },
				sub {
					delete $self->{filter_job};
					delete $self->{loading};
					return $self->show_items if !$f;
					$self->{view_filters}{$key} = $f;
					$self->show_view({ %cur, filter => $f });
				});
			return;
		}
		$cur{filter} = $self->{view_filters}{$key};
	} else {
		%cur = (%cur, title => 'Starred items', starred => 1);
	}
	$self->show_view(\%cur);
}

# Makes %$cur the open view, and loads its items.
sub show_view {
	my ($self, $cur) = @_;
	$self->{cur} = $cur;
	$self->mark_view;
	$self->{store}->set(last_view => $cur->{row}{label});
	$self->reload;
	my @dropped = @{ $cur->{filter} && $cur->{filter}{dropped} || [] };
	$self->message("This view also filters on @dropped, which tissues can't use; those are left out.") if @dropped;
}

sub reload {
	my ($self) = @_;
	my $cur = $self->{cur} or return;
	$self->message;
	$self->stop_loading;
	if ($cur->{starred}) {
		# Fetched again, so they show their current status. One that fails keeps what was stored.
		my @items;
		$self->guard(sub {
			@items = map { my $s = $_; eval { $self->fetch($s) } // $s } $self->{store}->stars;
			$self->{store}->refresh_stars(@items);
		}, 'Loading starred items...');
		$self->{items} = \@items;
		$self->{loaded} = time;
		$self->show_items;
		return;
	}
	# The list this filter loaded last time shows at once; the new one loads behind it.
	my $f = $cur->{filter};
	my $key = join "\0", $cur->{tracker}, $self->{json}->encode({ map { $_ => $f->{$_} } grep { $_ ne 'dropped' } keys %$f });
	my $cached = $self->{store}->cached($key);
	$self->{items} = $cached ? $cached->{items} : [];
	$self->{loaded} = $cached && $cached->{loaded};
	$self->{loading} = { key => $key, tracker => $cur->{tracker}, items => [], cached => !!$cached };
	$self->show_items;
	$self->start_loading;
}

# Searches in a child process, which sends each page back as a line of JSON,
# so the list fills in as pages come and keys work meanwhile.
# Lists load in a child process, which sends each page back as it comes, so
# the list fills in and keys work meanwhile.
sub start_loading {
	my ($self) = @_;
	my $l = $self->{loading};
	my $backend = $self->backend($l->{tracker});
	my $filter = $self->{cur}{filter};
	$l->{job} = $self->background(
		sub { my $send = shift; $backend->search($filter, sub { $send->({ page => shift }) }) },
		sub {
			my $msg = shift;
			$l->{error} = $msg->{error} =~ s/\s+$//r if $msg->{error};
			return if !$msg->{page};
			$_->{tracker} = $l->{tracker} for @{ $msg->{page} };
			push @{ $l->{items} }, @{ $msg->{page} };
			$l->{changed} = 1;
		},
		sub { $l->{done} = $l->{changed} = 1 });
}

sub stop_loading {
	my ($self) = @_;
	my $l = delete $self->{loading} or return;
	$self->stop_job($l->{job});
}

# Shows what the list has loaded so far.
sub list_update {
	my ($self) = @_;
	my $l = $self->{loading} or return;
	# Drawn only while the main screen shows, not over an opened item or a dialog.
	return if !$l->{changed} || !$self->main_focused;
	$l->{changed} = 0;
	# A list from the cache stays until the new one is complete.
	$self->{items} = $l->{items} if !$l->{cached} || $l->{done} && !$l->{error};
	if ($l->{done}) {
		delete $self->{loading};
		if ($l->{error}) {
			$self->{cui}->error(-title => 'Error', -message => $l->{error});
		} else {
			$self->{loaded} = time;
			$self->{store}->cache($l->{key}, $l->{items}, $self->{loaded});
			$self->{store}->refresh_stars(@{ $l->{items} });
		}
	}
	$self->show_items(keep => 1);
}

sub main_focused {
	my ($self) = @_;
	my $f = $self->{cui}->focus_path(-1);
	return grep { $f == $_ } @{$self}{qw(items_lb views_lb pane_view)};
}

# Runs $work in a child process. What it gives its $send comes back to
# $on_msg here as the main loop polls, and $on_done runs when it ends.
sub background {
	my ($self, $work, $on_msg, $on_done) = @_;
	pipe(my $r, my $w) or die "pipe: $!\n";
	my $pid = fork // die "fork: $!\n";
	if (!$pid) {
		close $r;
		# Curses' signal handlers would reset the terminal when this process is stopped.
		$SIG{$_} = 'DEFAULT' for qw(TERM INT QUIT HUP TSTP WINCH);
		open STDIN, '<', '/dev/null';
		$w->autoflush(1);
		my $send = sub { print $w $self->{json}->encode(shift), "\n" };
		eval { $work->($send); 1 } or $send->({ error => "$@" });
		# _exit, so the child leaves the terminal as it is.
		POSIX::_exit(0);
	}
	close $w;
	$r->blocking(0);
	my $job = { pid => $pid, fh => $r, buf => '', on_msg => $on_msg, on_done => $on_done };
	push @{ $self->{jobs} }, $job;
	$self->start_poll;
	return $job;
}

sub stop_job {
	my ($self, $job) = @_;
	return if !$job || !$job->{fh};
	$self->{jobs} = [ grep { $_ != $job } @{ $self->{jobs} } ];
	kill TERM => $job->{pid};
	close delete $job->{fh};
	waitpid $job->{pid}, 0;
}

# Curses::UI timers count whole seconds; this one runs every time keys are
# read, 10 times a second, while there is something to wait for.
sub start_poll {
	my ($self) = @_;
	my $cui = $self->{cui};
	return if $cui->{-timers}{poll};
	$cui->set_timer('poll', sub { $self->poll });
	$cui->{-timers}{poll}{-time} = 0;
	$cui->{-read_timeout} = 0.1;
}

sub poll {
	my ($self) = @_;
	for my $job (@{ $self->{jobs} }) {
		my $n;
		while ($n = sysread $job->{fh}, my $chunk, 1 << 16) { $job->{buf} .= $chunk }
		$job->{on_msg}->($self->{json}->decode($1)) while $job->{buf} =~ s/^(.*)\n//;
		$job->{ended} = 1 if defined $n && $n == 0;
	}
	for my $job (grep { $_->{ended} } @{ $self->{jobs} }) {
		$self->{jobs} = [ grep { $_ != $job } @{ $self->{jobs} } ];
		close delete $job->{fh};
		waitpid $job->{pid}, 0;
		$job->{on_done}->() if $job->{on_done};
	}
	$self->message if $self->{message_until} && Time::HiRes::time() >= $self->{message_until};
	$self->list_update;
	if ($self->{pane_due} && Time::HiRes::time() >= $self->{pane_due}) {
		delete $self->{pane_due};
		$self->load_pane;
	}
	$self->{cui}->delete_timer('poll') if !@{ $self->{jobs} } && !$self->{loading} && !$self->{pane_due} && !$self->{message_until};
}

sub show_items {
	my ($self, %o) = @_;
	my $active = $o{keep} && $self->current_item;
	my $cur = $self->{cur};
	my @items = @{ $self->{items} };
	my %projects = map { ($_->{project} // '') => 1 } @items;
	$self->{many_projects} = keys %projects > 1;
	my @rows = $self->item_rows(@items);
	$self->layout_columns(\@items);
	%$_ = (%$_, $self->item_row($_->{item})) for grep { $_->{item} } @rows;
	$self->{rows} = \@rows;
	# Refreshing keeps the same item highlighted.
	my $key = $active && $self->{store}->star_key($active);
	my ($at) = $key ? grep { $rows[$_]{item} && $self->{store}->star_key($rows[$_]{item}) eq $key } 0 .. $#rows : ();
	$self->{items_lb}{-ypos} = $at // ($o{keep} ? $self->{items_lb}{-ypos} : 0);
	$self->{items_lb}{-xoffset} = 0 if !$o{keep};
	$self->set_rows($self->{items_lb}, \@rows);
	$self->show_header;
	$self->pane_follow;
}

# The title bar: the view, its filter, how many items, and how many are selected.
sub show_header {
	my ($self) = @_;
	my $cur = $self->{cur} or return;
	my @items = @{ $self->{items} // [] };
	my $sel = () = $self->selected;
	my $l = $self->{loading};
	my $when = $self->{loaded} ? 'updated ' . when_loaded($self->{loaded}) : '';
	$when = join ', ', $l->{cached} ? ($when, 'refreshing...') : ('loading...') if $l;
	my $filter = $cur->{filter} ? format_filter({ map { $_ => $cur->{filter}{$_} } grep { $_ ne 'dropped' && $_ ne 'native' || !ref $cur->{filter}{$_} } keys %{ $cur->{filter} } }) : '';
	$self->set_line($self->{header}, [ ' tissues', $theme{accent}, 'bold' ], [ ' › ', $theme{dim} ],
		[ $cur->{title}, 'default', 'bold' ], $cur->{changed} ? [ ' (changed)', $theme{dim} ] : (),
		[ '   ' . join(' · ', $cur->{tracker} ? "$cur->{tracker}: " . ($self->{filter_job} ? 'loading the view...' : $filter || 'all open items') : 'items you starred',
			scalar(@items) . ' items', $when || ()), $theme{dim} ],
		$sel ? [ " · $sel selected", 'green', 'bold' ] : ());
}

# Builds a row from parts: [text, colour, attribute...].
sub parts {
	my ($self, @parts) = @_;
	my ($text, @spans) = ('');
	for my $p (@parts) {
		my ($t, @style) = @$p;
		push @spans, [ length $text, length $t, @style ] if @style;
		$text .= $t;
	}
	return (text => $text, spans => \@spans);
}

# Colours for common statuses. status_colours in the config adds to them or changes them.
my %status_colour = (
	'ready for release' => 'green', merged => 'green', qa => 'green', done => 'green',
	'code review' => 'cyan', 'design review' => 'cyan', 'in ux' => 'cyan',
	wip => 'yellow', 'in progress' => 'yellow',
	'ready for dev' => 'blue', 'next up' => 'blue', 'to do' => 'blue',
	new => 'white', prioritized => 'magenta', 'on hold' => 'red', backlog => 'grey',
	open => 'green', closed => 'magenta', "won't do" => 'grey', duplicate => 'grey',
);

sub status_colour {
	my ($self, $status) = @_;
	my $s = lc($status // '');
	return $self->{store}->config->{status_colours}{$s} // $status_colour{$s} // 'default';
}

# The text and colours of an item's row.
# Columns an item row can show. Title is always shown, last, as it takes the
# room that is left; the others line up, each as wide as its widest value, up
# to max. value gives a column's text for an item, colour its colour, and
# group marks the ones the list can be grouped by.
my @columns = (
	{ id => 'number', name => 'Number', label => '#', max => 24, colour => $theme{dim}, value => sub {
		my ($self, $i) = @_;
		($self->{many_projects} || $self->{cur}{starred} ? ($i->{project} // '') =~ s{.*/}{}r : '') . $i->{ref};
	} },
	{ id => 'status', name => 'Status', max => 14, value => sub { $_[1]{status} }, short => 'ST', compact => sub { short($_[1]{status}) },
		colour => sub { $_[0]->status_colour($_[1]{status}) }, group => 1 },
	{ id => 'assignee', name => 'Assignee', max => 18, empty => "none", value => sub { join ', ', @{ $_[1]{assignees} // [] } }, colour => 'cyan', group => 1,
		short => 'AS', compact => sub { join ' ', map { short($_) } @{ $_[1]{assignees} // [] } } },
	{ id => 'milestone', name => 'Milestone', max => 24, value => sub { $_[1]{milestone} }, colour => 'magenta', group => 1 },
	{ id => 'labels', name => 'Labels', max => 30, value => sub { join ', ', @{ $_[1]{labels} // [] } }, colour => 'blue',
		short => 'LB', compact => sub { join ' ', map { short($_) } @{ $_[1]{labels} // [] } },
		pieces => sub { $_[0]->label_pieces($_[1]) } },
	{ id => 'updated', name => 'Updated', max => 12, value => sub { ago($_[1]{updated}) }, short => 'UPD', compact => sub { ago($_[1]{updated}, undef, 1) }, colour => $theme{dim} },
	{ id => 'project', name => 'Project', max => 30, value => sub { $_[1]{project} }, group => 1 },
	{ id => 'state', name => 'State', max => 6, value => sub { $_[1]{state} }, group => 1,
		colour => sub { ($_[1]{state} // '') eq 'closed' ? 'red' : 'green' } },
	{ id => 'title', name => 'Title', max => 60, value => sub { $_[1]{title} } },
);
my %column = map { $_->{id} => $_ } @columns;
my @default_columns = qw(number status assignee);

sub value { my ($self, $id, $item) = @_; $column{$id}{value}->($self, $item) // '' }

# Sort, grouping and columns are kept for each view: what was chosen in the
# open view, or else what was chosen last anywhere.
sub display {
	my ($self, $key) = @_;
	my $view = $self->{cur} && $self->{cur}{row} && ($self->{store}->get('view_display') // {})->{ $self->{cur}{row}{label} };
	return $view && exists $view->{$key} ? $view->{$key} : $self->{store}->get($key);
}

sub set_display {
	my ($self, $key, $value) = @_;
	if (my $row = $self->{cur} && $self->{cur}{row}) {
		my $all = $self->{store}->get('view_display') // {};
		$all->{ $row->{label} }{$key} = $value;
		$self->{store}->set(view_display => $all);
	}
	$self->{store}->set($key => $value);
}

# The wheel-down event. Older Curses modules, such as the one Debian and
# Ubuntu package, lack the name; the value is the one ncurses 6 uses.
sub wheel_down { Curses->can('BUTTON5_PRESSED') ? Curses::BUTTON5_PRESSED() : 2 << 20 }

# The columns shown, in the order chosen with C. Title always shows, last
# unless moved. A choice saved before columns could be moved keeps the table's order.
sub shown_columns {
	my ($self) = @_;
	my $ids = $self->display('column_order') // do {
		my %on = map { $_ => 1 } @{ $self->display('columns') // \@default_columns };
		[ map { $_->{id} } grep { $on{ $_->{id} } } @columns ];
	};
	my @ids = grep { $column{$_} } @$ids;
	push @ids, 'title' if !grep { $_ eq 'title' } @ids;
	return map { $column{$_} } @ids;
}

# Works out where each shown column starts and how wide it is.
sub layout_columns {
	my ($self, $items) = @_;
	my ($x, @layout) = (4);
	my @shown = $self->shown_columns;
	# The sorted column has room for its arrow too.
	my $sorted = ($self->display('order') // {})->{column} // '';
	my $name_width = sub { length($self->column_name($_[0])) + ($_[0]{id} eq $sorted ? 2 : 0) };
	for my $i (0 .. $#shown) {
		my $c = $shown[$i];
		push @layout, { %$c, x => $x };
		# The last column takes the room that is left.
		last if $i == $#shown;
		# Room for the name, its arrow if sorted, and the values.
		my $empty = $c->{empty} && !$self->compact_column($c) ? length $c->{empty} : 0;
		my $w = max($name_width->($c), $empty, map { length $self->shown($c, $_) } @$items);
		$w = $c->{max} if $w > $c->{max};
		$layout[-1]{width} = $w;
		$x += $w + 1;
	}
	# The title gets the room the other columns leave, wherever it is.
	my ($title) = grep { $_->{id} eq 'title' && defined $_->{width} } @layout;
	if ($title) {
		# Room is kept for the last column, which has no width of its own.
		my $last = $layout[-1];
		my $need = $last == $title ? 0 : max($name_width->($last), map { length $self->shown($last, $_) } @$items);
		my $room = ($self->{items_lb} ? $self->{items_lb}->canvaswidth : $COLS) - $x - 1;
		$room -= $need;
		my $w = max($title->{width}, $title->{width} + $room);
		my $longest = max(0, map { length $self->shown($title, $_) } @$items);
		$w = $longest if $w > $longest && $longest >= $title->{width};
		my $more = $w - $title->{width};
		$title->{width} = $w;
		$_->{x} += $more for grep { $_->{x} > $title->{x} } @layout;
	}
	$self->{layout} = \@layout;
}

# Compares two items by a column. Empty values come last.
sub compare {
	my ($self, $column, $x, $y) = @_;
	my $text = sub { my ($p, $q) = map { lc } @_; ($p eq '') <=> ($q eq '') || $p cmp $q };
	my $rank = sub { $self->{rank}{ lc($_[0]{status} // '') } // keys %{ $self->{rank} } };
	my $number = sub { ($_[0]{ref} // '') =~ /(\d+)/ ? $1 : 0 };
	return $column eq 'status' ? $rank->($x) <=> $rank->($y) || $text->($x->{status} // '', $y->{status} // '')
		: $column eq 'number' ? $text->($x->{project} // '', $y->{project} // '') || $number->($x) <=> $number->($y)
		: $column eq 'updated' ? ($x->{updated} // '') cmp ($y->{updated} // '')
		: $text->($self->value($column, $x), $self->value($column, $y));
}

# The items in the order chosen with S: by default status, then number,
# or as the tracker sorted them when the filter has a sort:.
sub sorted {
	my ($self, @items) = @_;
	my $order = $self->display('order');
	return @items if !$order && $self->{cur}{filter} && $self->{cur}{filter}{sort};
	my $by = $order ? $order->{column} : 'status';
	my @sorted = sort { $self->compare($by, $a, $b) || $self->compare('number', $a, $b) } @items;
	return $order && $order->{desc} ? reverse @sorted : @sorted;
}

# The rows of the list: the items, under a heading row for each value of the
# column they are grouped by.
# Folded groups are kept for each view, grouping and filter.
sub fold_key {
	my ($self) = @_;
	my $cur = $self->{cur} or return '';
	return join "\0", $cur->{row} ? $cur->{row}{label} : $cur->{tracker} // '', $self->display('group') // 'milestone',
		$cur->{changed} && $cur->{filter} ? format_filter($cur->{filter}) : '';
}

sub folded { my ($self) = @_; @{ ($self->{store}->get('folds') // {})->{ $self->fold_key } // [] } }

# Saves the folded groups and shows the items again, on the heading of $at.
sub set_folded {
	my ($self, $at, @groups) = @_;
	my $folds = $self->{store}->get('folds') // {};
	my %seen;
	@groups = grep { !$seen{$_}++ } @groups;
	if (@groups) { $folds->{ $self->fold_key } = \@groups } else { delete $folds->{ $self->fold_key } }
	$self->{store}->set(folds => $folds);
	$self->show_items(keep => 1);
	my ($i) = grep { defined $self->{rows}[$_]{group} && $self->{rows}[$_]{group} eq $at } 0 .. $#{ $self->{rows} };
	$self->{items_lb}{-ypos} = $i // 0;
	$self->{items_lb}->intellidraw;
}

# Folds or unfolds the group whose heading is highlighted: to $fold if given,
# else the other way. Returns false off a heading, or if it already was so.
sub toggle_fold {
	my ($self, $fold) = @_;
	my $row = $self->{rows}[ $self->{items_lb}->get_active_id // -1 ];
	return if !$row || !defined $row->{group};
	my %folded = map { $_ => 1 } $self->folded;
	my $now = !$folded{ $row->{group} };
	return if defined $fold && $now != $fold;
	$self->set_folded($row->{group}, $now ? ($self->folded, $row->{group}) : grep { $_ ne $row->{group} } $self->folded);
	return 1;
}

# Folds all groups, or unfolds them all if all are folded.
sub fold_all {
	my ($self) = @_;
	my @groups = map { $_->{group} } grep { defined $_->{group} } @{ $self->{rows} // [] };
	return $self->message('The items are not grouped. G groups them.') if !@groups;
	my %folded = map { $_ => 1 } $self->folded;
	my $row = $self->{rows}[ $self->{items_lb}->get_active_id // -1 ];
	my $at = $row && ($row->{group} // $self->group_of($row->{item}));
	$self->set_folded($at // $groups[0], (grep { !$folded{$_} } @groups) ? @groups : ());
}

# The group an item is in, or undef if the items are not grouped.
sub group_of {
	my ($self, $item) = @_;
	my $group = $self->display('group') // 'milestone';
	return $group && $item ? $self->value($group, $item) : undef;
}

# Unfolds the group of $item if it is folded, and highlights the item.
sub reveal {
	my ($self, $item) = @_;
	my $key = $self->{store}->star_key($item);
	my $in = grep { $self->{store}->star_key($_) eq $key } @{ $self->{items} // [] } or return;
	my $g = $self->group_of($item);
	$self->set_folded($g, grep { $_ ne $g } $self->folded) if defined $g && grep { $_ eq $g } $self->folded;
	my ($i) = grep { $self->{rows}[$_]{item} && $self->{store}->star_key($self->{rows}[$_]{item}) eq $key } 0 .. $#{ $self->{rows} };
	$self->{items_lb}{-ypos} = $i if defined $i;
	$self->{items_lb}->intellidraw;
}

sub item_rows {
	my ($self, @items) = @_;
	my @sorted = $self->sorted(@items);
	my $group = $self->display('group') // 'milestone';
	return map { { item => $_ } } @sorted if !$group;
	my (%in, @values);
	for (@sorted) {
		my $v = $self->value($group, $_);
		push @values, $v if !$in{$v};
		push @{ $in{$v} }, $_;
	}
	my %folded = map { $_ => 1 } $self->folded;
	return map {
		my ($list, $fold) = ($in{$_}, $folded{$_});
		# The text says it all, for screen readers: the name, the count, and whether it is folded.
		({ group => $_, $self->parts([ ($fold ? ' ▸ ' : ' ▾ ') . ($_ eq '' ? 'No ' . lc $column{$group}{name} : $_), $theme{heading}, 'bold' ],
			[ ' · ' . @$list . (@$list == 1 ? ' item' : ' items') . ($fold ? ', folded' : ''), $theme{dim} ]) },
			$fold ? () : map { { item => $_ } } @$list);
	} sort 
{ $self->compare($group, $in{$a}[0], $in{$b}[0]) } @values;
}

# The names above the item columns; the sorted one has an arrow.
sub column_header {
	my ($self) = @_;
	my $order = $self->display('order') // {};
	my ($text, @spans) = ('    ');
	for my $c (@{ $self->{layout} // [] }) {
		my $on = ($order->{column} // '') eq $c->{id};
		my $name = uc($self->column_name($c)) . ($on ? $order->{desc} ? ' ↓' : ' ↑' : '');
		$text .= ' ' x ($c->{x} - length $text);
		push @spans, [ length $text, length $name, $on ? ($theme{accent}, 'bold') : ($theme{dim}, 'bold') ];
		$text .= $name;
	}
	my $hint = '   (C columns, G group, S or a click sorts)';
	push @spans, [ length $text, length $hint, $theme{dim} ];
	return [ $text . $hint, \@spans ];
}

# Sorts by a column, or reverses the order if it is sorted by it already.
# No column: status, then number.
sub set_order {
	my ($self, $column) = @_;
	my $order = $self->display('order');
	$order = !$column ? undef
		: $order && $order->{column} eq $column ? { column => $column, desc => !$order->{desc} }
		: { column => $column, desc => $column eq 'updated' };
	$self->set_display(order => $order);
	$self->show_items(keep => 1);
}

# Picks a column to sort by, or the default order, which comes last so that
# typing a column's name finds the column. $again notes the current column.
sub pick_order {
	my ($self, $order, $again) = @_;
	my $default = 'Status, then number';
	return $self->pick(title => 'Sort items by', current => [ $order ? $column{ $order->{column} }{name} : $default ],
		options => [ (map { +{ id => $_->{id}, name => $_->{name},
				full => $again && $order && $order->{column} eq $_->{id} ? $again : '' } } @columns),
			{ id => '', name => $default, full => 'the default' } ]);
}

sub choose_order {
	my ($self) = @_;
	my $order = $self->display('order');
	my $pick = $self->pick_order($order, 'again to reverse') or return;
	$self->set_order($pick->{id});
}

# Picks the columns and their order: the shown ones first, as they are now.
sub choose_columns {
	my ($self) = @_;
	my @shown = $self->shown_columns;
	my %shown = map { $_->{id} => 1 } @shown;
	my $picks = $self->pick(title => 'Columns to show (Title always shows)', multi => 1, reorder => 1,
		current => [ map { $_->{name} } @shown ],
		options => [ map { +{ id => $_->{id}, name => $_->{name} } } @shown, grep { !$shown{ $_->{id} } } @columns ]) or return;
	$self->set_display(column_order => [ map { $_->{id} } @$picks ]);
	$self->show_items(keep => 1);
}

sub choose_group {
	my ($self) = @_;
	my $group = $self->display('group') // 'milestone';
	my $pick = $self->pick(title => 'Group items by',
		current => [ $group ? $column{$group}{name} : 'Nothing' ],
		options => [ { id => '', name => 'Nothing', full => 'one list' }, map { +{ id => $_->{id}, name => $_->{name} } } grep { $_->{group} } @columns ]) or return;
	$self->set_display(group => $pick->{id});
	$self->show_items(keep => 1);
}

sub sort_by_click {
	my ($self, $x) = @_;
	$x += $self->{items_lb}{-xoffset} // 0;
	my ($c) = grep { $x >= $_->{x} } reverse @{ $self->{layout} // [] };
	$self->set_order($c->{id}) if $c;
}

# The mouse wheel scrolls a widget; a double click on a list row runs $open.
sub bind_mouse {
	my ($self, $w, $open) = @_;
	$w->set_mouse_binding(sub { $w->process_bindings(KEY_UP) for 1 .. 3 }, BUTTON4_PRESSED());
	$w->set_mouse_binding(sub { $w->process_bindings(KEY_DOWN) for 1 .. 3 }, wheel_down());
	return if !$open;
	my $click = $w->{-mousebindings}{ BUTTON1_CLICKED() };
	$w->set_mouse_binding(sub { $w->do_routine($click, @_[1 .. $#_]); $open->() }, BUTTON1_DOUBLE_CLICKED());
}

# An item's labels as parts, each in its colour from the tracker, with commas between.
sub label_pieces {
	my ($self, $item) = @_;
	my @l = @{ $item->{labels} // [] };
	return map { ($_ ? [ ($self->display('compact') ? ' ' : ', '), $theme{dim} ] : ()), [ ($self->display('compact') ? short($l[$_]) : $l[$_]), $self->label_colour($item, $l[$_]) ] } 0 .. $#l;
}

sub label_colour {
	my ($self, $item, $label) = @_;
	return App::Tissues::UI::Paint::readable(($item->{label_colours} // {})->{$label}) // 'blue';
}

# The compact list shows the first letters of status, assignees and labels.
sub compact_column { my ($self, $c) = @_; $c->{compact} && $self->display('compact') }

sub column_name { my ($self, $c) = @_; $self->compact_column($c) ? $c->{short} : $c->{label} // $c->{name} }

# A column's text for an item, as the list shows it.
sub shown {
	my ($self, $c, $i) = @_;
	return $self->compact_column($c) ? $c->{compact}->($self, $i) // '' : $self->value($c->{id}, $i);
}

# The first three letters of a name, after any scope: status::QA is QA.
sub short { my ($v) = @_; $v = ($v // '') =~ s/.*:://r; $v =~ s/^\W+//; substr $v, 0, 3 }

sub toggle_compact {
	my ($self) = @_;
	$self->set_display(compact => !$self->display('compact'));
	$self->show_items(keep => 1);
	$self->message($self->display('compact') ? 'Compact list: the first letters of status, assignees and labels. K again for the full names.' : 'Full names in the list.');
}

# A column of an item's row as parts, fitted to the column's width: one part,
# or with -pieces several, each in its own colour.
sub cell_parts {
	my ($self, $c, $i) = @_;
	my $w = $c->{width};
	if ($c->{pieces} && $w) {
		my ($left, @out) = ($w);
		for my $p ($c->{pieces}->($self, $i)) {
			last if $left <= 0;
			my $t = length $p->[0] > $left ? substr($p->[0], 0, $left - 1) . '…' : $p->[0];
			push @out, [ $t, @$p[ 1 .. $#$p ] ];
			$left -= length $t;
		}
		return @out, [ ' ' x ($left + 1) ];
	}
	my $v = $self->shown($c, $i);
	my $colour = ref $c->{colour} ? $c->{colour}->($self, $i) : $c->{colour};
	# An empty cell can say so, dimmed.
	($v, $colour) = ($self->compact_column($c) ? '-' : $c->{empty}, $theme{dim}) if $v eq '' && $c->{empty};
	return [ $w ? fit($v, $w) . ' ' : $v, $colour ? $colour : () ];
}

# Text cut to $w columns, ending in … if cut, or padded to $w.
sub fit { my ($v, $w) = @_; length $v > $w ? substr($v, 0, $w - 1) . '…' : sprintf '%-*s', $w, $v }

sub item_row {
	my ($self, $i) = @_;
	my $closed = ($i->{state} // '') eq 'closed' && ($i->{status} // '') ne 'closed'
		&& !grep { $_->{id} eq 'state' } @{ $self->{layout} };
	return $self->parts(
		[ ' ' . ($self->is_selected($i) ? '✓' : ' '), 'green', 'bold' ],
		[ ($self->{store}->is_starred($i) ? '*' : ' ') . ' ', 'yellow', 'bold' ],
		(map { $self->cell_parts($_, $i) } @{ $self->{layout} }),
		$closed ? [ ' (closed)', 'red' ] : (),
	);
}

sub heading { my ($self, $text, $colour) = @_; $self->parts([ $text, $colour // 'yellow', 'bold' ]) }

# A section of the views: its name in dim capitals, with a dim note.
sub section {
	my ($self, $name, $note) = @_;
	$self->parts([ ' ' . uc $name, $theme{dim}, 'bold' ], defined $note ? [ " · $note", $theme{dim} ] : ());
}

## Selecting several items

sub is_selected { my ($self, $item) = @_; $item && $self->{selected}{ $self->{store}->star_key($item) } }

# The selected items, as they are now in the list.
sub selected {
	my ($self) = @_;
	return grep { $self->is_selected($_) } @{ $self->{items} // [] };
}

# The items a change is for: the selected ones, or else the highlighted one.
sub targets {
	my ($self) = @_;
	my @sel = $self->selected;
	return @sel ? @sel : $self->current_item // ();
}

sub toggle_select {
	my ($self) = @_;
	my $item = $self->current_item or return;
	my $key = $self->{store}->star_key($item);
	$self->{selected}{$key} ? delete $self->{selected}{$key} : ($self->{selected}{$key} = 1);
	$self->selection_changed;
	$self->{items_lb}->process_bindings(KEY_DOWN);
}

sub select_all {
	my ($self) = @_;
	my @items = @{ $self->{items} // [] };
	return $self->select_none if @items && $self->selected == @items;
	$self->{selected} = { map { $self->{store}->star_key($_) => 1 } @items };
	$self->selection_changed;
}

sub select_none {
	my ($self) = @_;
	return if !%{ $self->{selected} // {} };
	$self->{selected} = {};
	$self->selection_changed;
}

sub selection_changed {
	my ($self) = @_;
	%$_ = (%$_, $self->item_row($_->{item})) for grep { $_->{item} } @{ $self->{rows} };
	$self->set_rows($self->{items_lb}, $self->{rows});
	$self->show_header;
	my $n = () = $self->selected;
	$self->message($n ? "$n selected. s m a l c x o * change them all; Esc selects none." : 'None selected.');
}

sub current_item {
	my ($self) = @_;
	my $row = $self->{rows}[ $self->{items_lb}->get_active_id // -1 ];
	return $row && $row->{item};
}

## The filter form

# The fields of the filter form: the filter key, its name, and how it is set.
my @form_fields = (
	{ key => 'search', name => 'Search', kind => 'text', hint => 'words in the title or description' },
	{ key => 'status', name => 'Status', kind => 'one', from => 'status' },
	{ key => 'label', name => 'Labels', kind => 'many', from => 'labels' },
	{ key => 'not_label', name => 'Without labels', kind => 'many', from => 'labels' },
	{ key => 'milestone', name => 'Milestone', kind => 'one', from => 'milestone', extra => [qw(none any)] },
	{ key => 'assignee', name => 'Assignee', kind => 'many', from => 'assignees', extra => [qw(me none any)] },
	{ key => 'author', name => 'Author', kind => 'one', from => 'author', extra => ['me'] },
	{ key => 'state', name => 'Open or closed', kind => 'one', choices => [qw(opened closed all)] },
	{ key => 'project', name => 'Project', kind => 'text', hint => 'a project or group; empty for the tracker\'s own' },
);

# A form for the filter, with a picker for each field, and the sort and
# grouping. new: start from no filter, for a new view.
sub filter_form {
	my ($self, %o) = @_;
	my $cur = $self->{cur} // { tracker => $self->{tracker_names}[0], title => 'Search', filter => {} };
	return $self->message('Starred items have no filter. Open a view or press t to pick a tracker first.') if $cur->{starred};
	my $copy = sub { $self->{json}->decode($self->{json}->encode($_[0])) };
	my %f = $o{new} ? () : %{ $copy->({ map { $_ => $cur->{filter}{$_} } grep { $_ ne 'dropped' } keys %{ $cur->{filter} // {} } }) };
	# A saved view's own GitLab filter, which has no text form, is kept as it is.
	my $native = ref $f{native} ? delete $f{native} : undef;
	my ($order, $group) = ($self->display('order'), $self->display('group') // 'milestone');
	my $cui = $self->{cui};
	my $from = $cui->focus_path(-1);
	my @actions = (
		{ act => 'show', name => '▸ Show the items' },
		{ act => 'save', name => '▸ Save as a view...' },
		{ act => 'text', name => '▸ Edit as text...' },
	);
	my @rows = (@form_fields, { key => 'order', name => 'Sort' }, { key => 'group', name => 'Group' }, {}, @actions);
	my $w = $cui->add('form', 'Window', -border => 1, -centered => 1, -title => ($o{new} ? 'New view' : "Filter: $cur->{title}") . " on $cur->{tracker}",
		-width => ($COLS < 84 ? $COLS - 4 : 80), -height => ($LINES < @rows + 7 ? $LINES - 2 : @rows + 5));
	my @spans;
	my $lb = $w->add('rows', 'App::Tissues::UI::List', -spans => sub { $spans[ $_[0] ] }, -y => 0, -padbottom => 3,
		-values => [], -labels => {}, -bar => 1, -htmltext => 0);
	$lb->{-bindings} = { list_bindings() };
	my $text = $w->add('text', 'App::Tissues::UI::Line', -y => -3, -width => -1, -text => '');
	my $count = $w->add('count', 'App::Tissues::UI::Line', -y => -2, -width => -1, -text => '');
	$w->add('hint', 'Label', -y => -1, -width => -1,
		-text => 'Enter: change or do  Delete: clear  /: as text  Esc: cancel');
	my $job;
	my $show = sub {
		my @r = map {
			my $r = $_;
			!$r->{name} ? +{ text => '' }
			: $r->{act} ? +{ $self->parts([ "  $r->{name}", $theme{accent}, 'bold' ]) }
			: +{ $self->parts([ sprintf('  %-16s', $r->{name}), $theme{dim} ],
				$self->form_value($r, \%f, $order, $group)) };
		} @rows;
		@spans = map { $_->{spans} } @r;
		my $pos = $lb->{-ypos} // 0;
		$lb->values([ 0 .. $#r ]);
		$lb->labels({ map { $_ => $r[$_]{text} } 0 .. $#r });
		$lb->{-ypos} = $pos;
		my $t = format_filter(\%f);
		$self->set_line($text, [ ' Filter: ', $theme{dim} ], [ $t eq '' ? 'all open items' : $t ]);
		# How many match, counted on the tracker in the background.
		$self->stop_job($job);
		$self->set_line($count, [ ' counting...', $theme{dim} ]);
		my $b = $self->backend($cur->{tracker});
		my %q = (%f, $native && !defined $f{native} ? (native => $native) : ());
		$job = $self->background(sub { $_[0]->({ n => $b->count(\%q) }) }, sub {
			my ($m) = @_;
			$self->set_line($count, $m->{error} ? [ ' could not count: ' . ($m->{error} =~ s/\s+$//r), 'red' ]
				: defined $m->{n} ? ([ " $m->{n}", 'default', 'bold' ], [ $m->{n} == 1 ? ' item matches' : ' items match', $theme{dim} ])
				: [ ' (this tracker cannot count without loading)', $theme{dim} ]);
			$count->intellidraw;
		});
		$w->intellidraw;
	};
	my $result;
	my $act = sub {
		my $r = $rows[ $lb->get_active_id // -1 ] or return;
		if ($r->{act}) {
			if ($r->{act} eq 'text') {
				my $t = $self->ask(title => "Filter for $cur->{tracker}", answer => format_filter(\%f),
					question => "Filter, such as: label:bug status:qa milestone:\"v2.0\" assignee:me some words") // return;
				%f = %{ parse($t) };
				return $show->();
			}
			$result = $r->{act};
			return $w->loose_focus;
		}
		return if !$r->{key};
		if ($r->{key} eq 'order') {
			my $pick = $self->pick_order($order) or return;
			my $dir = $pick->{id} && $self->pick(title => "Sort by $pick->{name}",
				options => [ { id => 0, name => 'ascending' }, { id => 1, name => 'descending' } ]);
			return if $pick->{id} && !$dir;
			my $desc = $dir && $dir->{id};
			$order = $pick->{id} ? { column => $pick->{id}, desc => $desc } : undef;
		} elsif ($r->{key} eq 'group') {
			my $pick = $self->pick(title => 'Group items by', current => [ $group ? $column{$group}{name} : 'Nothing' ],
				options => [ { id => '', name => 'Nothing', full => 'one list' },
					map { +{ id => $_->{id}, name => $_->{name} } } grep { $_->{group} } @columns ]) or return;
			$group = $pick->{id};
		} else {
			$self->form_edit($r, \%f, $cur) or return;
		}
		$show->();
	};
	$lb->set_binding($act, @ENTER, ' ');
	$lb->set_binding(sub {
		my $r = $rows[ $lb->get_active_id // -1 ] or return;
		if ($r->{key} && $r->{key} eq 'order') { $order = undef }
		elsif ($r->{key} && $r->{key} eq 'group') { $group = '' }
		elsif ($r->{key}) { delete $f{ $r->{key} } }
		$show->();
	}, KEY_DC, KEY_BACKSPACE, "\x7f");
	$lb->set_binding(sub { $lb->{-ypos} = $#rows; $act->() }, '/');
	$lb->set_binding(sub { $w->loose_focus }, $ESC);
	$self->bind_mouse($lb, $act);
	$show->();
	$lb->focus;
	$w->modalfocus;
	$self->stop_job($job);
	$cui->delete('form');
	$self->refocus($from);
	return if !$result;
	$f{native} = $native if $native && !defined $f{native};
	my $same = !$o{new} && $self->{json}->encode(\%f) eq $self->{json}->encode({ map { $_ => $cur->{filter}{$_} } grep { $_ ne 'dropped' } keys %{ $cur->{filter} // {} } });
	$self->{cur} = { %$cur, filter => \%f, changed => $cur->{changed} || !$same, $o{new} ? (title => 'New view', row => undef) : () };
	$self->set_display(order => $order);
	$self->set_display(group => $group);
	$self->reload;
	$self->save_view if $result eq 'save';
}

# A field's value in the form, as parts.
sub form_value {
	my ($self, $r, $f, $order, $group) = @_;
	if ($r->{key} eq 'order') {
		return [ $order ? $column{ $order->{column} }{name} . ($order->{desc} ? ' ↓' : ' ↑') : 'status, then number' ];
	}
	return [ $group ? $column{$group}{name} : 'nothing' ] if $r->{key} eq 'group';
	my $v = $f->{ $r->{key} };
	my @v = ref $v ? @$v : defined $v ? $v : ();
	return [ $r->{key} eq 'state' ? 'opened' : 'any', $theme{dim} ], $r->{hint} ? [ "   $r->{hint}", $theme{dim} ] : () if !@v;
	return [ join ', ', @v ];
}

# Changes a field of the filter %$f with a picker, or by typing for text.
# Returns whether it changed.
sub form_edit {
	my ($self, $r, $f, $cur) = @_;
	my $key = $r->{key};
	if ($r->{kind} eq 'text') {
		my $v = $self->ask(title => $r->{name}, question => ucfirst($r->{hint}) . ':', answer => $f->{$key} // '') // return;
		$v =~ s/^\s+|\s+$//g;
		$v eq '' ? delete $f->{$key} : ($f->{$key} = $v);
		return 1;
	}
	my @names = $r->{choices} ? @{ $r->{choices} } : $self->form_options($r, $cur);
	my $other = { id => "\0other", name => 'Other...', full => 'type a value' };
	my @now = ref $f->{$key} ? @{ $f->{$key} } : defined $f->{$key} ? $f->{$key} : ();
	my %has = map { $_ => 1 } @names;
	my @opts = (map { +{ id => $_, name => $_ } } @{ $r->{extra} // [] }, @names, grep { !$has{$_} } @now);
	push @opts, $other if !$r->{choices};
	my $res = $self->pick(title => $r->{name}, options => \@opts, current => \@now, multi => $r->{kind} eq 'many') // return;
	my @picked = map { $_->{name} } ref $res eq 'ARRAY' ? @$res : $res;
	if (grep { $_ eq $other->{name} } @picked) {
		@picked = grep { $_ ne $other->{name} } @picked;
		my $v = $self->ask(title => $r->{name}, question => "$r->{name}:") // return;
		push @picked, $v if $v =~ /\S/;
	}
	if (!@picked) { delete $f->{$key} }
	elsif ($r->{kind} eq 'many') { $f->{$key} = \@picked }
	else { $f->{$key} = $picked[0] }
	return 1;
}

# The values to offer for a field: those in the loaded items, and the
# tracker's own list where it can give one without an item.
sub form_options {
	my ($self, $r, $cur) = @_;
	my %seen;
	my @items = @{ $self->{items} // [] };
	my @v = map { ref $_ ? @$_ : defined $_ && $_ ne '' ? $_ : () } map { $_->{ $r->{from} } } @items;
	my $what = { labels => 'labels', milestone => 'milestones', assignees => 'users', author => 'users' }->{ $r->{from} };
	if ($what) {
		my $b = $self->backend($cur->{tracker});
		my $key = "$cur->{tracker}\0$what";
		# Some trackers can only list these for an item; then the list's own values do.
		$self->{form_options}{$key} //= do {
			$self->{cui}->status('Loading...');
			my $list = eval { $b->$what({ tracker => $cur->{tracker}, project => $cur->{filter}{project} || $b->project }) };
			$self->{cui}->nostatus;
			[ map { $_->{name} } @{ $list // [] } ];
		};
		push @v, @{ $self->{form_options}{$key} };
	}
	return sort { lc $a cmp lc $b } grep { !$seen{$_}++ } @v;
}

# Opens an item by its number, in the current tracker, whether or not the list shows it.
sub go_to {
	my ($self) = @_;
	my $tracker = $self->{cur} && $self->{cur}{tracker} || $self->{tracker_names}[0];
	my $text = $self->ask(title => "Go to an item in $tracker",
		question => "Number, such as 2037, #2037, group/project#2037 or ABC-12") // return;
	my $f = parse($text);
	if (!defined $f->{number}) {
		$self->message("$text is not an item number.");
		return;
	}
	my $ref = ($f->{project} // '') . ($f->{number} =~ /^\d+$/ ? "#$f->{number}" : $f->{number});
	my @found;
	$self->guard(sub { @found = @{ $self->backend($tracker)->search($f) } }, "Finding $ref...") or return;
	return $self->message("No item $ref in $tracker.") if !@found;
	$_->{tracker} = $tracker for @found;
	my $item = @found > 1
		? $self->pick(title => "$ref is in more than one project", options => [
			map { +{ %$_, name => "$_->{project}$_->{ref}", full => $_->{title} } } @found ])
		: $found[0];
	return if !$item;
	$self->reveal($item);
	$self->open_item($item);
}

sub switch_tracker {
	my ($self) = @_;
	my $opts = [ map { { id => $_, name => $_, full => $self->{trackers}{$_}->project } } @{ $self->{tracker_names} } ];
	my $pick = $self->pick(title => 'Tracker', options => $opts) or return;
	$self->{cur} = { tracker => $pick->{id}, title => $pick->{id}, filter => {}, changed => 1 };
	$self->reload;
	$self->filter_form;
}

sub save_view {
	my ($self) = @_;
	my $cur = $self->{cur};
	if (!$cur || $cur->{starred}) {
		$self->message('Open a view or set a filter first.');
		return;
	}
	my $name = $self->ask(title => 'Save view', question => 'Name of the view:', answer => $cur->{title}) // return;
	return if $name !~ /\S/;
	my $b = $self->backend($cur->{tracker});
	my $remote = $b->can('save_view') != App::Tissues::Backend->can('save_view');
	my $where = 'local';
	if ($remote) {
		$where = $self->dialog(-title => 'Save view', -message => "Where should \"$name\" be saved?",
			-buttons => [ { -label => '< Here >', -value => 'local' },
				{ -label => "< On $cur->{tracker} >", -value => 'remote' },
				{ -label => '< Cancel >', -value => '' } ]) or return;
	}
	my %display = map { $_ => $self->display($_) } qw(order group column_order);
	$self->guard(sub {
		if ($where eq 'remote') {
			my $project = $cur->{filter}{project} || $b->project;
			$b->save_view($project, $name, $cur->{filter});
		} else {
			my $f = $cur->{filter};
			die "This view uses filters tissues can only keep on the tracker. Save it there instead.\n"
				if ref $f->{native};
			$self->{store}->add_view({ name => $name, tracker => $cur->{tracker}, filter => format_filter($f) });
		}
		$self->load_views;
		$cur->{title} = $name;
		# A view saved here opens as itself, keeping the sort and grouping it was saved with.
		if ($where ne 'remote') {
			($cur->{row}) = grep { ($_->{label} // '') eq "local:$name" } @{ $self->{vrows} };
			$self->set_display($_ => $display{$_}) for grep { defined $display{$_} } keys %display;
			$self->{store}->set(last_view => "local:$name");
			$self->mark_view;
		}
		$cur->{changed} = 0;
		$self->show_items;
		$self->message("Saved the view \"$name\"" . ($where eq 'remote' ? " on $cur->{tracker}." : '.'));
	}, 'Saving...');
}

sub delete_view {
	my ($self) = @_;
	my $row = $self->{vrows}[ $self->{views_lb}->get_active_id // -1 ] or return;
	return if !$row->{kind} || $row->{kind} eq 'starred';
	my $name = $row->{view}{name};
	my $where = $row->{kind} eq 'remote' ? " from $row->{tracker} for everyone it's shared with" : '';
	$self->dialog(-title => 'Delete view', -message => "Delete the view \"$name\"$where?",
		-buttons => [ 'yes', 'no' ]) or return;
	$self->guard(sub {
		$row->{kind} eq 'remote'
			? $self->backend($row->{tracker})->delete_view($row->{project}, $row->{view}{id})
			: $self->{store}->delete_view($name);
		$self->load_views;
		$self->message("Deleted the view \"$name\".");
	});
}

sub show_help {
	my ($self) = @_;
	$self->dialog(-title => 'Keys', -message => $help);
}

## The opened item

sub build_detail {
	my ($self) = @_;
	my $w = $self->{detail_win} = $self->{cui}->add('detail', 'Window', -title => 'Item');
	$self->{detail_view} = $w->add('text', 'App::Tissues::UI::Viewer', -y => 0, -padbottom => 2, -ipadleft => 1,
		-wrapping => 1, -title => 'Item', -text => '');
	$self->{rule_detail} = $w->add('rule', 'App::Tissues::UI::Rule', -y => -2, -height => 1);
	$self->{detail_footer} = $w->add('footer', 'App::Tissues::UI::Line', -y => -1, -width => -1, -text => '');
	$self->footer_keys;
	$self->bind_viewer($self->{detail_view}, sub { $self->{detail_item} },
		sub { $self->{detail_item} = undef; $self->{win}->focus; $self->{items_lb}->focus },
		sub { $self->guard(sub { $self->show_detail($self->{detail_item}) }, 'Loading...') });
	$self->{detail_view}->set_binding(sub { $self->{detail_item} = undef; $self->{win}->focus; $self->{items_lb}->focus }, 'q');
}

# Keys for a widget showing an item: $get gives the item, $back leaves, $reload loads it again.
sub bind_viewer {
	my ($self, $view, $get, $back, $reload) = @_;
	# Shift+Up and Shift+Down page, as in the lists.
	$view->set_binding('cursor-pageup', KEY_SR);
	$view->set_binding('cursor-pagedown', KEY_SF);
	$view->set_binding($back, $ESC, KEY_LEFT, KEY_BACKSPACE);
	$view->set_binding('loose-focus', "\t", KEY_BTAB);
	$view->set_binding($reload, 'r', "\cR", KEY_F(5));
	$self->bind_item_keys($view, $get);
	$self->bind_mouse($view);
}

# Opens an item: in the reading pane when it shows, otherwise full screen.
sub open_item {
	my ($self, $item) = @_;
	$item //= $self->current_item or return;
	if ($self->pane ne 'off') {
		$self->{pane_key} = $self->{store}->star_key($item);
		$self->show_in_pane($self->{details}{ $self->{pane_key} } // $item);
		delete $self->{pane_due};
		$self->load_pane;
		$self->{pane_view}->focus;
		return;
	}
	$self->guard(sub { $self->show_detail($item) }, "Loading $item->{ref}...") or return;
	$self->{detail_win}->focus;
	$self->{detail_view}->focus;
}

sub fetch {
	my ($self, $item) = @_;
	my $d = $self->backend($item->{tracker})->item($item);
	$d->{tracker} = $item->{tracker};
	return $d;
}

sub show_detail {
	my ($self, $item) = @_;
	my $d = $self->{detail_item} = $self->fetch($item);
	$self->{details}{ $self->{store}->star_key($d) } = $d;
	$self->render($self->{detail_view}, $d);
	$self->update_row($d);
}

# Shows an item in a viewer. Until its detail has loaded, a list item shows
# what the list knows.
sub render {
	my ($self, $view, $d) = @_;
	my $line = sub { sprintf "%-11s %s\n", "$_[0]:", $_[1] // '' };
	my $star = $self->{store}->is_starred($d);
	my $text = ($star ? '* ' : '') . "$d->{ref}  $d->{title}\n\n"
		. $line->(Project => "$d->{tracker}: $d->{project}")
		. $line->(Status => $d->{status})
		. $line->(State => $d->{state})
		. $line->(Milestone => $d->{milestone} // 'none')
		. $line->(Assignees => join(', ', @{ $d->{assignees} }) || 'none')
		. $line->(Labels => join(', ', @{ $d->{labels} }) || 'none')
			. ($d->{author} ? $line->(Author => join ', ', grep { $_ } $d->{author}, when($d->{created})) : '')
		. $line->(Updated => when($d->{updated}))
		. $line->(Link => $d->{url})
		. "\nDescription\n-----------\n" . (!defined $d->{description} ? 'Loading...' : $d->{description} =~ /\S/ ? $d->{description} : '(none)') . "\n"
		. ($d->{comments} ? "\nComments (" . @{ $d->{comments} } . ")\n------------\n"
			. join '', map { "\n$_->{author}, " . when($_->{created}) . ":\n$_->{body}\n" } @{ $d->{comments} } : '');
	$view->{-rules} = [
		[ qr/^(?:\* )?((?:#|[A-Z][A-Z0-9]*-)\d+)  /, 'yellow', 'bold' ],
		[ qr/^(?:\* )?(?:#|[A-Z][A-Z0-9]*-)\d+  (.+)/, 'default', 'bold' ],
		[ qr/^([A-Z][a-z]+:)\s/, $theme{dim} ],
		[ qr/^Status:\s+(.+)/, $self->status_colour($d->{status}) ],
		[ qr/^(?:Milestone|Assignees|Labels):\s+(none)\s*$/, $theme{dim} ],
		[ qr/^Link:\s+(\S+)/, 'blue', 'underline' ],
		(map { [ qr/^Labels:\s+(?:.*?, )?(\Q$_\E)(?=,|\s*$)/, $self->label_colour($d, $_) ] } @{ $d->{labels} // [] }),
		[ qr/^(\*) (?:#|[A-Z][A-Z0-9]*-)\d+  /, 'yellow', 'bold' ],
		[ qr/^(Description|Comments \(\d+\))\s*$/, 'yellow', 'bold' ],
		[ qr/^(-{5,})/, $theme{dim} ],
		[ qr/^(\S+), (\d{4}-\d\d-\d\d \d\d:\d\d):\s*$/, 'green', 'bold' ],
		[ qr/`[^`]+`/, 'magenta' ],
	];
	$view->title("$d->{ref} $d->{title}");
	$view->text($text);
	$view->intellidraw;
}

## The reading pane and the layout

sub pane { $_[0]{store}->get('pane') // 'off' }

sub show_in_pane {
	my ($self, $d) = @_;
	$self->{pane_item} = $d;
	$self->render($self->{pane_view}, $d);
}

# The pane follows the highlighted item: at once with what the list knows,
# then in full once the cursor has rested on it for a moment.
sub pane_follow {
	my ($self) = @_;
	return if $self->pane eq 'off';
	my $item = $self->current_item or do {
		$self->{pane_view}->text('Move to an item to see it here.') if !$self->{pane_item};
		return;
	};
	my $key = $self->{store}->star_key($item);
	return if ($self->{pane_key} // '') eq $key;
	$self->{pane_key} = $key;
	$self->show_in_pane($self->{details}{$key} // $item);
	$self->{pane_due} = Time::HiRes::time() + 0.3;
	$self->start_poll;
}

# Loads the pane's item in the background.
sub load_pane {
	my ($self) = @_;
	my $item = $self->{pane_item} or return;
	my $key = $self->{pane_key} // return;
	$self->stop_job($self->{pane_job});
	$self->{pane_job} = $self->background(sub { $_[0]->({ detail => $self->fetch($item) }) }, sub {
		my $msg = shift;
		return $self->message("$item->{ref}: " . $msg->{error} =~ s/\s+$//r) if $msg->{error};
		my $d = $self->{details}{$key} = $msg->{detail};
		$self->show_in_pane($d) if ($self->{pane_key} // '') eq $key;
	});
}

# Sizes the views sidebar, the items and the reading pane for the screen, with
# thin lines between them: the title bar and a line on top, a line and the
# footer below.
sub arrange {
	my ($self) = @_;
	my ($cols, $lines) = Term::ReadKey::GetTerminalSize();
	my ($top, $h) = (2, $lines - 4);
	my ($views, $items, $pane) = @{$self}{qw(views_lb items_lb pane_view)};
	my ($rv, $rp) = @{$self}{qw(rule_views rule_pane)};
	my $place = sub { my $w = shift; @$w{qw(-x -y -width -height)} = @_; $w->show };
	my $sidebar = $self->{store}->get('sidebar') // 1;
	my $sw = $sidebar ? $self->sidebar_width($cols) : 0;
	my $x = $sidebar ? $sw + 1 : 0;
	my $w = $cols - $x;
	my @joins;
	if ($sidebar) {
		$place->($views, 0, $top, $sw, $h);
		$place->($rv, $sw, $top, 1, $h);
		push @joins, $sw;
	} else {
		$_->hide for $views, $rv;
	}
	if ($self->pane eq 'below') {
		my $ih = $self->list_size($h);
		$place->($items, $x, $top, $w, $ih);
		$rp->{-vertical} = 0;
		$place->($rp, $x, $top + $ih, $w, 1);
		$place->($pane, $x, $top + $ih + 1, $w, $h - $ih - 1);
	} elsif ($self->pane eq 'beside') {
		my $iw = $self->list_size($w);
		$place->($items, $x, $top, $iw, $h);
		$rp->{-vertical} = 1;
		$place->($rp, $x + $iw, $top, 1, $h);
		$place->($pane, $x + $iw + 1, $top, $w - $iw - 1, $h);
		push @joins, $x + $iw;
	} else {
		$place->($items, $x, $top, $w, $h);
		$_->hide for $pane, $rp;
	}
	# Where the dividers are, for dragging them with the mouse.
	$self->{dividers} = { sidebar => $sidebar ? $sw : undef, top => $top, height => $h, x => $x,
		pane => $self->pane eq 'beside' ? $x + $self->list_size($w) : $self->pane eq 'below' ? $top + $self->list_size($h) : undef };
	$self->{rule_top}{-joins} = $self->{rule_bottom}{-joins} = \@joins;
	$self->{rule_bottom}{-y} = $lines - 2;
	# Hidden widgets still take the focus in Curses::UI unless they are made unfocusable.
	$views->focusable($sidebar ? 1 : 0);
	$pane->focusable($self->pane eq 'off' ? 0 : 1);
}

sub relayout {
	my ($self) = @_;
	$self->arrange;
	$self->{win}->layout;
	my $f = $self->{cui}->focus_path(-1);
	$self->{items_lb}->focus if $f->hidden;
	$self->{cui}->draw;
}

## Pane sizes

# The views' width: as chosen, within what the screen allows.
sub sidebar_width {
	my ($self, $cols) = @_;
	my $w = $self->{live}{sidebar_width} // $self->{store}->get('sidebar_width') // 28;
	return max(12, min($w, int($cols / 2)));
}

# The list's share of $room, the width or height it shares with the reading
# pane, as chosen for the pane's place, leaving each at least a few lines.
sub list_size {
	my ($self, $room) = @_;
	my $beside = $self->pane eq 'beside';
	my $key = $beside ? 'list_beside' : 'list_below';
	my $share = $self->{live}{$key} // $self->{store}->get($key) // ($beside ? 0.45 : 0.4);
	my $least = $beside ? 30 : 4;
	return max(min($least, $room - $least), min(int($room * $share + 0.5), $room - $least));
}

# Makes the views (sidebar) $cols columns wide, or the list take $n of the
# $room it shares with the reading pane.
sub set_sidebar_width {
	my ($self, $cols, $live) = @_;
	$self->set_size(sidebar_width => $cols, $live);
}

sub set_list_size {
	my ($self, $n, $room, $live) = @_;
	return if $room <= 0;
	$self->set_size(($self->pane eq 'beside' ? 'list_beside' : 'list_below') => $n / $room, $live);
}

# Sets a size and lays the screen out again. While dragging ($live) it is
# only kept in memory; it is saved when the mouse button is let go.
sub set_size {
	my ($self, $key, $value, $live) = @_;
	if ($live) { $self->{live}{$key} = $value }
	else { delete $self->{live}{$key}; $self->{store}->set($key => $value) }
	$self->relayout;
}

# [ and ] make the focused part smaller or larger: the views, the list or the
# reading pane.
sub resize_focused {
	my ($self, $step) = @_;
	my $d = $self->{dividers} or return;
	my $now = $self->{cui}->focus_path(-1);
	my ($cols) = Term::ReadKey::GetTerminalSize();
	my $beside = $self->pane eq 'beside';
	my $room = $beside ? $cols - $d->{x} : $d->{height};
	my $list = defined $d->{pane} ? $d->{pane} - ($beside ? $d->{x} : $d->{top}) : undef;
	my $by = $beside || !defined $d->{pane} ? 4 : 2;
	if ($now == $self->{views_lb}) {
		$self->set_sidebar_width($self->sidebar_width($cols) + $step * 4);
	} elsif ($now == $self->{pane_view} && defined $list) {
		$self->set_list_size($list - $step * $by, $room);
	} elsif (defined $list) {
		$self->set_list_size($list + $step * $by, $room);
	} elsif (defined $d->{sidebar}) {
		# No reading pane: the list grows into the views.
		$self->set_sidebar_width($self->sidebar_width($cols) - $step * 4);
	}
}

# Dragging a divider with the mouse: pressed on it, released where it goes.
# Returns true when the event was for a divider.
sub drag {
	my ($self, $e) = @_;
	my $d = $self->{dividers} or return;
	if ($e->{-bstate} & Curses::BUTTON1_PRESSED()) {
		my $in_height = $e->{-y} >= $d->{top} && $e->{-y} < $d->{top} + $d->{height};
		my $beside = $self->pane eq 'beside';
		$self->{dragging} = defined $d->{sidebar} && $e->{-x} == $d->{sidebar} && $in_height ? 'sidebar'
			: defined $d->{pane} && $beside && $e->{-x} == $d->{pane} && $in_height ? 'pane'
			: defined $d->{pane} && !$beside && $e->{-y} == $d->{pane} && $e->{-x} >= $d->{x} ? 'pane'
			: undef;
		return $self->{dragging};
	}
	my $what = $self->{dragging} or return;
	# While the button is held, the terminal reports each move; the line follows.
	my $done = $e->{-bstate} & Curses::BUTTON1_RELEASED();
	return 1 if !$done && !($e->{-bstate} & Curses::REPORT_MOUSE_POSITION());
	delete $self->{dragging} if $done;
	my ($cols) = Term::ReadKey::GetTerminalSize();
	if ($what eq 'sidebar') {
		$self->set_sidebar_width($e->{-x}, !$done);
	} elsif ($self->pane eq 'beside') {
		$self->set_list_size($e->{-x} - $d->{x}, $cols - $d->{x}, !$done);
	} else {
		$self->set_list_size($e->{-y} - $d->{top}, $d->{height}, !$done);
	}
	return 1;
	return;
}

# Asks the terminal to report mouse moves while a button is held (xterm's mode
# 1002), so a dragged line can follow the mouse. Turned off again on exit.
my $motion_on;
sub report_mouse_motion {
	my ($self, $on) = @_;
	return if !-t STDOUT || !$on == !$motion_on;
	Curses::mousemask(Curses::ALL_MOUSE_EVENTS() | ($on ? Curses::REPORT_MOUSE_POSITION() : 0), my $old = 0);
	syswrite STDOUT, $on ? "\e[?1002h" : "\e[?1002l";
	$motion_on = $on;
}
END { syswrite STDOUT, "\e[?1002l" if $motion_on }

# Tab and Shift+Tab move between the views, the items and the reading pane,
# skipping hidden ones. Curses::UI's own Tab can land on the title line.
sub next_focus {
	my ($self, $step) = @_;
	my @w = grep { !$_->hidden && $_->focusable } @{$self}{qw(views_lb items_lb pane_view)};
	my $now = $self->{cui}->focus_path(-1);
	my ($i) = grep { $w[$_] == $now } 0 .. $#w;
	my $next = @w && $w[ (($i // -1) + $step) % @w ];
	$next->focus if $next && $next != $now;
}

sub toggle_sidebar {
	my ($self) = @_;
	$self->{store}->set(sidebar => !($self->{store}->get('sidebar') // 1) ? 1 : 0);
	$self->relayout;
	$self->message($self->{store}->get('sidebar') ? 'Views shown.' : 'Views hidden. V shows them.');
}

# Off, below the items, beside them.
sub cycle_pane {
	my ($self) = @_;
	my %next = (off => 'below', below => 'beside', beside => 'off');
	$self->{store}->set(pane => $next{ $self->pane });
	delete $self->{pane_key};
	$self->relayout;
	$self->pane_follow;
	$self->message('Reading pane ' . ($self->pane eq 'off' ? 'off: Enter opens an item.' : $self->pane . ' the items. P changes it.'));
}


# When a list was loaded: the time today, the date and time before.
sub when_loaded {
	my ($t) = @_;
	POSIX::strftime(POSIX::strftime('%F', localtime) eq POSIX::strftime('%F', localtime $t) ? '%H:%M' : '%b %e %H:%M', localtime $t);
}

# A tracker's time in your time zone, with how long ago it was.
sub when { stamp(@_) }

# Shows an item's new values in the list after a change.
sub update_row {
	my ($self, $d) = @_;
	my $key = $self->{store}->star_key($d);
	for my $row (grep { $_->{item} } @{ $self->{rows} }) {
		next if $self->{store}->star_key($row->{item}) ne $key;
		$row->{item}{$_} = $d->{$_} for qw(title status state milestone assignees labels label_colours updated);
		%$row = (%$row, $self->item_row($row->{item}));
	}
	$self->{store}->refresh_stars($d);
	$self->set_rows($self->{items_lb}, $self->{rows});
}

# Runs a change, then shows the item as it is now.
sub changed {
	my ($self, $items, $what, $code) = @_;
	my @items = @$items;
	my (@failed, $done);
	for my $n (0 .. $#items) {
		my $item = $items[$n];
		$self->{cui}->status(@items > 1 ? sprintf('Saving %d of %d: %s...', $n + 1, scalar @items, $item->{ref}) : 'Saving...');
		my $ok = eval {
			$code->($item);
			my $d = $self->fetch($item);
			$self->{details}{ $self->{store}->star_key($d) } = $d;
			$self->update_row($d);
			$self->render($self->{detail_view}, $self->{detail_item} = $d)
				if $self->{detail_item} && $self->{store}->star_key($self->{detail_item}) eq $self->{store}->star_key($d);
			$self->show_in_pane($d) if ($self->{pane_key} // '') eq $self->{store}->star_key($d);
			1;
		};
		$ok ? $done++ : push @failed, "$item->{ref}: " . ($@ =~ s/\s+$//r);
	}
	$self->{cui}->nostatus;
	$self->{cui}->error(-title => 'Error', -message => (@items > 1 ? "Not changed:\n" : '') . join "\n", @failed) if @failed;
	$self->message((@items > 1 ? "$done of " . @items . ' items' : $items[0]{ref}) . ": $what.") if $done;
	return $done;
}

sub options {
	my ($self, $item, $what) = @_;
	my $list;
	$self->guard(sub { $list = $self->backend($item->{tracker})->$what($item) }, 'Loading...');
	return $list;
}

## Changing items
#
# Each change works on a list: the item, or the items selected with Space.

# What a change is about, for titles: "#2023" or "5 items".
sub refs { @_ > 2 ? (@_ - 1) . ' items' : $_[1]{ref} }

# Status, milestone, assignees and labels come from the project, so a change
# of several items needs them all in one project.
sub same_project {
	my ($self, @items) = @_;
	my %p = map { ($_->{tracker} // '') . "\0" . ($_->{project} // '') => 1 } @items;
	return 1 if keys %p == 1;
	$self->message('The selected items are in more than one project. Select items from one project for this.');
	return;
}

# The names on all of the items, and how many items have each name.
sub shared {
	my ($self, $field, @items) = @_;
	my %count;
	$count{$_}++ for map { @{ $_->{$field} // [] } } @items;
	return ([ grep { $count{$_} == @items } sort keys %count ], \%count);
}

sub change_status {
	my ($self, @items) = @_;
	$self->same_project(@items) or return;
	my $opts = $self->options($items[0], 'statuses') or return;
	my %now = map { $_->{status} // '' => 1 } @items;
	my $pick = $self->pick(title => 'Status of ' . $self->refs(@items),
		options => [ map { +{ %$_, colour => $self->status_colour($_->{name}) } } @$opts ],
		current => [ keys %now == 1 ? keys %now : () ]) or return;
	$self->changed(\@items, "status is $pick->{name}", sub { $self->backend($_[0]{tracker})->set_status($_[0], $pick) });
}

sub change_milestone {
	my ($self, @items) = @_;
	$self->same_project(@items) or return;
	my $opts = $self->options($items[0], 'milestones') or return;
	my $none = { id => undef, name => '(no milestone)' };
	my %now = map { $_->{milestone} // $none->{name} => 1 } @items;
	my $pick = $self->pick(title => 'Milestone of ' . $self->refs(@items), options => [ $none, @$opts ],
		current => [ keys %now == 1 ? keys %now : () ]) or return;
	$self->changed(\@items, $pick->{id} ? "milestone is $pick->{name}" : 'milestone removed',
		sub { $self->backend($_[0]{tracker})->set_milestone($_[0], $pick->{id} ? $pick : undef) });
}

# For several items, names on some of them say so, and stay as they are
# unless checked, which adds them to all.
sub pick_names {
	my ($self, $title, $field, $opts, @items) = @_;
	my ($all, $count) = $self->shared($field, @items);
	$_->{full} = join '  ', grep { $_ } $_->{full}, $count->{ $_->{name} } && $count->{ $_->{name} } < @items
		? "on $count->{ $_->{name} } of " . @items : () for @$opts;
	my $picks = $self->pick(title => "$title of " . $self->refs(@items), options => $opts, multi => 1, current => $all) or return;
	my %was = map { $_ => 1 } @$all;
	my %new = map { $_->{name} => 1 } @$picks;
	return ([ grep { !$was{ $_->{name} } } @$picks ], [ grep { $was{ $_->{name} } && !$new{ $_->{name} } } @$opts ]);
}

sub change_assignees {
	my ($self, @items) = @_;
	$self->same_project(@items) or return;
	my $opts = $self->options($items[0], 'users') or return;
	my ($add, $remove) = $self->pick_names('Assignees', 'assignees', $opts, @items) or return;
	return $self->message($self->refs(@items) . ': assignees unchanged.') if !@$add && !@$remove;
	my %by = map { $_->{name} => $_ } @$opts;
	my %drop = map { $_->{name} => 1 } @$remove;
	$self->changed(\@items, $self->what_changed($add, $remove), sub {
		my ($item) = @_;
		my %seen;
		my @keep = grep { !$seen{ $_->{name} }++ }
			(map { $by{$_} // { id => $item->{_assignee_ids}{$_}, name => $_ } } grep { !$drop{$_} } @{ $item->{assignees} }), @$add;
		$self->backend($item->{tracker})->set_assignees($item, \@keep);
	});
}

sub change_labels {
	my ($self, @items) = @_;
	$self->same_project(@items) or return;
	my $opts = $self->options($items[0], 'labels') or return;
	$_->{colour} = App::Tissues::UI::Paint::readable($_->{colour}) || undef for @$opts;
	my ($add, $remove) = $self->pick_names('Labels', 'labels', $opts, @items) or return;
	return $self->message($self->refs(@items) . ': labels unchanged.') if !@$add && !@$remove;
	$self->changed(\@items, $self->what_changed($add, $remove),
		sub { $self->backend($_[0]{tracker})->set_labels($_[0], $add, $remove) });
}

sub what_changed {
	my ($self, $add, $remove) = @_;
	join '; ', (@$add ? 'added ' . join(', ', map { $_->{name} } @$add) : ()),
		(@$remove ? 'removed ' . join(', ', map { $_->{name} } @$remove) : ());
}

# Closes the items, or reopens them if all are closed.
sub toggle_state {
	my ($self, @items) = @_;
	my @open = grep { ($_->{state} // '') ne 'closed' } @items;
	my $event = @open ? 'close' : 'reopen';
	my @do = @open ? @open : @items;
	$self->dialog(-title => ucfirst $event, -buttons => [ 'yes', 'no' ], -message => @do > 1
		? ucfirst("$event these " . @do . " items?\n\n") . join("\n", map { "$_->{ref} $_->{title}" } @do[ 0 .. ($#do > 9 ? 9 : $#do) ]) . (@do > 10 ? "\n..." : '')
		: ucfirst("$event $do[0]{ref} $do[0]{title}?")) or return;
	$self->changed(\@do, $event eq 'close' ? 'closed' : 'reopened', sub { $self->backend($_[0]{tracker})->set_state($_[0], $event) });
}

my $cut = '------------------------ Write the comment above this line. Leave it empty to cancel. ------------------------';

sub add_comment {
	my ($self, @items) = @_;
	my $refs = $self->refs(@items);
	my $tmp = File::Temp->new(SUFFIX => '.md');
	binmode $tmp, ':encoding(UTF-8)';
	print $tmp "\n\n$cut\n", map { "Comment on $_->{ref} $_->{title}\n$_->{url}\n" } @items;
	close $tmp;
	my $cui = $self->{cui};
	$cui->leave_curses;
	system $ENV{VISUAL} || $ENV{EDITOR} || 'nano', $tmp->filename;
	$cui->reset_curses;
	open my $fh, '<:encoding(UTF-8)', $tmp->filename or return $cui->error("$tmp: $!");
	my $text = do { local $/; <$fh> };
	$text =~ s/\Q$cut\E.*//s;
	$text =~ s/^\s+|\s+$//g;
	return $self->message("$refs: no comment added.") if $text eq '';
	my $preview = length $text > 400 ? substr($text, 0, 400) . '...' : $text;
	$self->dialog(-title => 'Add comment', -message => "Add this comment to $refs?\n\n$preview",
		-buttons => [ 'yes', 'no' ]) or return $self->message("$refs: no comment added.");
	$self->changed(\@items, 'comment added', sub { $self->backend($_[0]{tracker})->comment($_[0], $text) });
}

sub open_browser {
	my ($self, @items) = @_;
	return if @items > 5 && !$self->dialog(-title => 'Open in browser',
		-message => 'Open ' . @items . ' items in the browser?', -buttons => [ 'yes', 'no' ]);
	$self->browse($_->{url}, $_->{ref}) for @items;
	$self->message('Opened ' . @items . ' items in the browser.') if @items > 1;
}

# Opens the highlighted view on the web: a saved view on the tracker at its
# own page, a local one as the tracker's issue list with the same filter.
sub open_view_browser {
	my ($self) = @_;
	my $row = $self->{vrows}[ $self->{views_lb}->get_active_id // -1 ] or return;
	return $self->message('Starred items are only kept here; open one and press o.') if ($row->{kind} // '') eq 'starred';
	return if !$row->{kind};
	$self->guard(sub {
		my $url = $row->{kind} eq 'remote' ? $row->{view}{url}
			: $self->backend($row->{view}{tracker})->web_url(parse($row->{view}{filter}));
		$self->browse($url, $row->{view}{name});
	});
}

sub browse {
	my ($self, $url, $what) = @_;
	return $self->message("$what has no web page.") if !$url;
	# Twice forked, so the browser outlives us and leaves no zombie.
	my $pid = fork // return;
	if (!$pid) {
		fork and POSIX::_exit(0);
		open STDOUT, '>', '/dev/null';
		open STDERR, '>', '/dev/null';
		exec 'xdg-open', $url or POSIX::_exit(1);
	}
	waitpid $pid, 0;
	$self->message("Opened $what in the browser.");
}

# Stars the items, or unstars them if all are starred.
sub toggle_star {
	my ($self, @items) = @_;
	my $store = $self->{store};
	my $on = grep { !$store->is_starred($_) } @items;
	$store->toggle_star($_) for grep { !$store->is_starred($_) == !!$on } @items;
	$self->message($self->refs(@items) . ': ' . ($on ? 'starred.' : 'no longer starred.'));
	$self->update_row($_) for @items;
	$self->load_views(cached => 1);
	$self->render($self->{detail_view}, $self->{detail_item}) if $self->{detail_item};
	$self->show_in_pane($self->{pane_item}) if $self->{pane_item};
}

## Picking options

# Asks for a line of text. Enter answers, Esc cancels and returns undef.
sub ask {
	my ($self, %o) = @_;
	my $cui = $self->{cui};
	my $from = $cui->focus_path(-1);
	my @lines = split /\n/, $o{question};
	my $w = $cui->add('ask', 'Window', -border => 1, -title => $o{title}, -centered => 1,
		-width => ($COLS < 104 ? $COLS - 4 : 100), -height => @lines + 6);
	$w->add('question', 'Label', -x => 1, -y => 0, -width => -1, -text => $o{question});
	my $entry = $w->add('answer', 'TextEntry', -x => 1, -y => @lines + 1, -width => -1, -border => 1,
		-title => $o{title}, -text => $o{answer} // '', -pos => length($o{answer} // ''));
	$w->add('hint', 'Label', -x => 1, -y => -1, -width => -1, -text => 'Enter: OK  Esc: cancel  Ctrl+U: clear');
	my $answer;
	$entry->set_binding(sub { $answer = $entry->get; $w->loose_focus }, @ENTER);
	$entry->set_binding(sub { $w->loose_focus }, $ESC);
	$entry->set_binding(sub { $entry->text('') }, "\cU");
	$entry->focus;
	$w->modalfocus;
	$cui->delete('ask');
	$self->refocus($from);
	return $answer;
}


# A Curses::UI dialog, where Esc, y and n work too: Esc gives false, as a
# cancel would. Returns the value of the button pressed.
sub dialog {
	my ($self, %args) = @_;
	my $cui = $self->{cui};
	my $from = $cui->focus_path(-1);
	my $d = $cui->add('dialog', 'Dialog::Basic', %args);
	my $b = $d->getobj('buttons');
	my $cancel;
	$b->set_binding(sub { $cancel = 1; $d->loose_focus }, $ESC);
	my @labels = map { ref $_ ? $_->{-label} : $_ } @{ $args{-buttons} // [] };
	for my $key (qw(y n)) {
		my ($i) = grep { $labels[$_] =~ /^\W*$key/i } 0 .. $#labels or next;
		$b->set_binding(sub { $b->{-selected} = $i; $d->loose_focus }, $key);
	}
	$d->modalfocus;
	my $value = $cancel ? undef : $b->get;
	$cui->delete('dialog');
	$cui->draw;
	$self->refocus($from);
	return $value;
}

# A list to pick from. Typing filters it. With multi, Space checks and
# Enter saves the checked ones; otherwise Enter picks the highlighted one.
# Returns the option or options picked, or undef when cancelled.
sub pick {
	my ($self, %o) = @_;
	my $cui = $self->{cui};
	my $from = $cui->focus_path(-1);
	my %on = map { lc $_ => 1 } @{ $o{current} // [] };
	my $query = '';
	my @shown;
	my @spans;
	my $height = @{ $o{options} } + 5;
	my $w = $cui->add('picker', 'Window', -border => 1, -title => $o{title}, -centered => 1,
		-width => ($COLS < 74 ? $COLS - 4 : 70), -height => ($height > $LINES - 4 ? $LINES - 4 : $height));
	my $info = $w->add('info', 'Label', -y => 0, -width => -1);
	my $lb = $w->add('list', 'App::Tissues::UI::List', -spans => sub { $spans[ $_[0] ] }, -y => 1, -padbottom => 1, -vscrollbar => 1, -values => [], -labels => {});
	$lb->{-bindings} = {
			KEY_UP() => 'option-prev', KEY_DOWN() => 'option-next',
			KEY_PPAGE() => 'option-prevpage', KEY_NPAGE() => 'option-nextpage',
		KEY_SR() => 'option-prevpage', KEY_SF() => 'option-nextpage',
			KEY_HOME() => 'option-first', KEY_END() => 'option-last',
	};
	$w->add('hint', 'Label', -y => -1, -width => -1,
		-text => $o{reorder} ? 'Space: check  Shift+Up/Down: move  Enter: save  Esc: cancel'
			: $o{multi} ? 'Type to filter. Space: check  Enter: save  Esc: cancel' : 'Type to filter. Enter: choose  Esc: cancel');
	my $show = sub {
		my $pos = $lb->{-ypos} // 0;
		@shown = grep { index(lc join(' ', $_->{name}, $_->{full} // ''), lc $query) >= 0 } @{ $o{options} };
		$lb->values([ 0 .. $#shown ]);
		my @rows = map {
			my $on = $on{ lc $_->{name} };
			+{ $self->parts([ $o{multi} ? ($on ? '[x] ' : '[ ] ') : ($on ? '> ' : '  '), 'green', 'bold' ],
				[ $_->{name}, $_->{colour} // 'default' ], $_->{full} ? [ '  ' . $_->{full}, $theme{dim} ] : ()) }
		} @shown;
		@spans = map { $_->{spans} } @rows;
		$lb->labels({ map { $_ => $rows[$_]{text} } 0 .. $#rows });
		$lb->{-ypos} = $pos > $#shown ? 0 : $pos;
		$info->text($query eq '' ? 'Filter: (type to narrow the list)' : "Filter: $query" . (@shown ? '' : '  (nothing matches)'));
		$w->intellidraw;
	};
	# Start on the current value.
	my ($at) = grep { $on{ lc $o{options}[$_]{name} } } 0 .. $#{ $o{options} };
	$lb->{-ypos} = $at // 0;
	$show->();
	my $result;
	$self->bind_mouse($lb);
	$lb->set_binding(sub { $w->loose_focus }, $ESC);
	$lb->set_binding(sub {
		my $x = $shown[ $lb->get_active_id // -1 ];
		if ($o{multi}) {
			$result = [ grep { $on{ lc $_->{name} } } @{ $o{options} } ];
		} else {
			$result = $x or return;
		}
		$w->loose_focus;
	}, @ENTER);
	$lb->set_binding(sub { $query = substr $query, 0, -1; $show->() }, KEY_BACKSPACE, "\x7f", "\b");
	# With reorder, Shift+Up and Shift+Down move the highlighted option, while no filter is typed.
	if ($o{reorder}) {
		my $move = sub {
			my ($step) = @_;
			my $i = $lb->get_active_id;
			return if $query ne '' || !defined $i || $i + $step < 0 || $i + $step > $#{ $o{options} };
			@{ $o{options} }[ $i, $i + $step ] = @{ $o{options} }[ $i + $step, $i ];
			$lb->{-ypos} = $i + $step;
			$show->();
		};
		$lb->set_binding(sub { $move->(-1) }, KEY_SR);
		$lb->set_binding(sub { $move->(1) }, KEY_SF);
	}
	$lb->set_binding(sub { my (undef, $key) = @_;
		if ($key eq ' ' && $o{multi}) {
			my $x = $shown[ $lb->get_active_id // -1 ] or return;
			$on{ lc $x->{name} } = !$on{ lc $x->{name} };
		} elsif (length $key == 1 && $key =~ /[[:print:]]/) {
			$query .= $key;
			$lb->{-ypos} = 0;
		} else {
			return;
		}
		$show->();
	}, '');
	$lb->focus;
	$w->modalfocus;
	$cui->delete('picker');
	$self->refocus($from);
	return $result;
}

1;
