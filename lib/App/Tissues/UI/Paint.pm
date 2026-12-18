package App::Tissues::UI::Paint;
# Colours for parts of a line. Curses::UI only colours whole widgets, so these
# widgets draw as usual and then recolour spans of what they drew.
# A span is [x, length, colour, attribute...], where attributes are bold, dim
# and underline. Colours carry no meaning of their own: the text says it all.
#
# A colour is a name (red, green, yellow, blue, magenta, cyan, white, black,
# grey, default) or #rrggbb, which becomes the nearest colour the terminal has.
use strict;
use warnings;
use utf8;
use Curses qw(A_BOLD A_DIM A_UNDERLINE A_REVERSE A_NORMAL COLOR_PAIR doupdate);
use Exporter 'import';

our @EXPORT_OK = qw(paint);

# The colours of the app's own parts.
our %theme = (
	accent => '#61afef',    # keys, the app name, the selection bar
	dim => '#5c6370',       # secondary text, column names, lines
	selection => '#2c313c', # behind the highlighted row
	heading => '#e5c07b',   # group headings
);

my %attr = (bold => A_BOLD, dim => A_DIM, underline => A_UNDERLINE, reverse => A_REVERSE);

# The 16 basic colours as xterm shows them, for terminals with no more.
my @basic = ([0, 0, 0], [205, 0, 0], [0, 205, 0], [205, 205, 0], [0, 0, 238], [205, 0, 205], [0, 205, 205], [229, 229, 229],
	[127, 127, 127], [255, 0, 0], [0, 255, 0], [255, 255, 0], [92, 92, 255], [255, 0, 255], [0, 255, 255], [255, 255, 255]);

# The terminal colour nearest to an RGB colour, of $count colours. With 256, only the
# fixed cube and greys are used, since themes change the first 16.
sub nearest {
	my ($count, @rgb) = @_;
	my @can;
	if ($count >= 256) {
		my @level = (0, 95, 135, 175, 215, 255);
		push @can, map { [ $_, @level[ int(($_ - 16) / 36), int(($_ - 16) / 6) % 6, ($_ - 16) % 6 ] ] } 16 .. 231;
		push @can, map { [ $_, (8 + 10 * ($_ - 232)) x 3 ] } 232 .. 255;
	} else {
		push @can, map { [ $_, @{ $basic[$_] } ] } 0 .. ($count >= 16 ? 15 : 7);
	}
	my ($best) = sort { $a->[1] <=> $b->[1] }
		map { [ $_->[0], ($_->[1] - $rgb[0]) ** 2 + ($_->[2] - $rgb[1]) ** 2 + ($_->[3] - $rgb[2]) ** 2 ] } @can;
	return $best->[0];
}

# A colour that reads well on a dark background: a dark #rrggbb is lightened
# until it does. Names and other colours are left as they are.
sub readable {
	my ($colour) = @_;
	my @rgb = ($colour // '') =~ /^#(..)(..)(..)$/ or return $colour;
	@rgb = map { hex } @rgb;
	my $light = sub { (0.2126 * $_[0] + 0.7152 * $_[1] + 0.0722 * $_[2]) / 255 };
	@rgb = map { $_ + (255 - $_) * 0.2 } @rgb while $light->(@rgb) < 0.2;
	return sprintf '#%02x%02x%02x', @rgb;
}

sub pair {
	my ($fg, $bg) = map { $_ // 'default' } @_;
	my $co = $Curses::UI::color_object or return 0;
	# Bright black, where the terminal has it, reads as grey.
	$co->{cmap}{grey} //= $Curses::COLORS >= 16 ? 8 : -1;
	$co->{cmap}{$_} //= nearest($Curses::COLORS, map { hex } /^#(..)(..)(..)$/) for grep { /^#[0-9a-f]{6}$/i } $fg, $bg;
	return $co->get_color_pair($fg, $bg);
}

# Recolours spans on row $y of $scr, on background $bg if given. $extra is
# added to every span's attributes.
sub paint {
	my ($scr, $y, $spans, $extra, $bg) = @_;
	for my $s (@$spans) {
		my ($x, $len, $colour, @attrs) = @$s;
		next if $len <= 0;
		my $a = $extra // A_NORMAL;
		$a |= $attr{$_} for @attrs;
		$scr->chgat($y, $x, $len, $a, $Curses::UI::color_support ? pair($colour, $bg) : 0, 0);
	}
}

package App::Tissues::UI::List;
# A Listbox that colours each row with the spans -spans returns for its index.
use parent -norequire, 'Curses::UI::Listbox';
use Curses qw(A_REVERSE doupdate);
BEGIN { require Curses::UI::Listbox }
# Curses::UI loads a widget class from its file unless it is in %INC already.
$INC{'App/Tissues/UI/List.pm'} = __FILE__;

# -xoffset scrolls the rows sideways: that many columns are left out on the left.
sub getlabel {
	my ($this, $i) = @_;
	my $label = $this->SUPER::getlabel($i);
	my $off = $this->{-xoffset} // 0;
	return $off < length $label ? substr($label, $off) : '';
}

# Listbox makes itself focusable whenever it gets rows; a hidden list must stay
# out of the way, or Left and Tab move to it and it draws over what is shown.
sub values {
	my ($this, @args) = @_;
	my @r = $this->SUPER::values(@args);
	$this->focusable(0) if @args && $this->hidden;
	return wantarray ? @r : $r[0];
}

# Rows too long for the list end in … rather than Curses::UI's $.
sub text_chop {
	my ($this, $text, $max) = @_;
	return length $text > $max ? substr($text, 0, $max - 1) . '…' : $text;
}

# Scrolls sideways by $step columns; returns false when already at the left edge.
sub scroll_x {
	my ($this, $step) = @_;
	my $off = $this->{-xoffset} // 0;
	return 0 if $step < 0 && !$off;
	my ($widest) = sort { $b <=> $a } map { length $this->SUPER::getlabel($_) } 0 .. $#{ $this->{-values} };
	my $max = ($widest // 0) - $this->canvaswidth + 1;
	$off += $step;
	$off = $max if $off > $max;
	$off = 0 if $off < 0;
	$this->{-xoffset} = $off;
	$this->intellidraw;
	return 1;
}

# Moves spans $off columns left and $x0 right, cut to the $width columns shown,
# so colours never reach the border.
sub shift_spans {
	my ($spans, $off, $width, $x0) = @_;
	map {
		my ($x, $len, @style) = @$_;
		$x -= $off;
		($len, $x) = ($len + $x, 0) if $x < 0;
		$len = $width - $x if $x + $len > $width;
		[ $x + ($x0 // 0), $len, @style ];
	} @$spans;
}

sub draw {
	my ($this, $no_doupdate) = @_;
	$this->SUPER::draw(1) or return $this;
	my $spans = $this->{-spans};
	if ($spans && @{ $this->{-values} }) {
		my $last = $this->{-yscrpos} + $this->canvasheight - 1;
		$last = $this->{-max_selected} if $last > $this->{-max_selected};
		for my $i ($this->{-yscrpos} .. $last) {
			my $active = $i == $this->{-ypos} && $this->{-focus};
			my $y = $i - $this->{-yscrpos};
			my $w = $this->canvaswidth;
			my @shifted = shift_spans($spans->($i, $w) // [], $this->{-xoffset} // 0, $w);
			if (!$active) {
				App::Tissues::UI::Paint::paint($this->{-canvasscr}, $y, \@shifted);
				next;
			}
			# The highlighted row: a soft background, and with -bar a bar on its left.
			my $bg = $App::Tissues::UI::Paint::theme{selection};
			App::Tissues::UI::Paint::paint($this->{-canvasscr}, $y, [ [ 0, $w, 'default' ], @shifted ], undef, $bg);
			if ($this->{-bar}) {
				$this->{-canvasscr}->addstring($y, 0, '▌');
				App::Tissues::UI::Paint::paint($this->{-canvasscr}, $y, [ [ 0, 1, $App::Tissues::UI::Paint::theme{accent} ] ], undef, $bg);
			}
		}
		# Painting moves the cursor; put it back on the active row for screen readers.
		$this->{-canvasscr}->move($this->{-ypos} - $this->{-yscrpos}, $this->canvaswidth - 1);
		$this->{-canvasscr}->noutrefresh;
	}
	# -header, a callback giving [text, spans], is drawn in the row -ipadtop leaves above the rows.
	if (my $h = $this->{-header}) {
		my ($text, $spans) = @{ $h->() };
		# Without a border window, the row belongs to the window the list is in.
		my $b = $this->{-border} ? 1 : 0;
		my ($scr, $y0, $x0) = $this->{-borderscr} ? ($this->{-borderscr}, $b, $b)
			: ($this->{-parent}{-canvasscr}, $this->{-sy} - $this->{-ipadtop}, $this->{-sx});
		my $w = $this->canvaswidth;
		my $off = $this->{-xoffset} // 0;
		$scr->addstring($y0, $x0, sprintf '%-*.*s', $w, $w, $off < length $text ? substr($text, $off) : '');
		App::Tissues::UI::Paint::paint($scr, $y0, [ shift_spans($spans, $off, $w, $x0) ]);
		# Back to the active row, for screen readers.
		$this->{-canvasscr}->move($this->{-ypos} - $this->{-yscrpos}, $w - 1);
		$scr->noutrefresh;
		$this->{-canvasscr}->noutrefresh;
	}
	doupdate() unless $no_doupdate;
	return $this;
}

package App::Tissues::UI::Viewer;
# A TextViewer that colours what it shows with -rules: [regex, colour, attribute...].
# A regex with groups colours the groups, one without colours the whole match.
# Lines that match -fill go on as a thin line to the right edge.
# Text can be selected with the mouse: -selection holds the two ends, each
# [line, column] in -scr_lines, and shows reversed.
use parent -norequire, 'Curses::UI::TextViewer';
use Curses qw(doupdate);
BEGIN { require Curses::UI::TextViewer }
$INC{'App/Tissues/UI/Viewer.pm'} = __FILE__;
use List::Util qw(min max);

# Scrolls by $n lines, up when $n is negative: in one step, and without
# the beep TextViewer gives at either end.
sub scroll_by {
	my ($this, $n) = @_;
	my $max = max(0, @{ $this->{-scr_lines} // [] } - $this->canvasheight);
	my $to = min($max, max(0, $this->{-yscrpos} + $n));
	return if $to == $this->{-yscrpos};
	$this->{-yscrpos} = $this->{-ypos} = $to;
	$this->intellidraw;
}

# New text clears the selection, which pointed into the old.
sub text {
	my $this = shift;
	delete $this->{-selection} if defined $_[0];
	return $this->SUPER::text(@_);
}

# The selection's ends, first one first, or nothing.
sub selection {
	my ($this) = @_;
	my $s = $this->{-selection} or return;
	return sort { $a->[0] <=> $b->[0] || $a->[1] <=> $b->[1] } @$s;
}

# The [line, column] in -scr_lines at screen position $x, $y, or nothing when
# that is outside the text. With $clamp, a position outside gives the
# nearest one inside.
sub text_at {
	my ($this, $x, $y, $clamp) = @_;
	my $scr = $this->{-canvasscr} or return;
	my $lines = $this->{-scr_lines} or return;
	return if !@$lines;
	$scr->getbegyx(my $top, my $left);
	my ($row, $col) = ($y - $top, $x - $left);
	my ($h, $w) = ($this->canvasheight, $this->canvaswidth);
	return if !$clamp && ($row < 0 || $col < 0 || $row >= $h || $col >= $w);
	($row, $col) = (0, 0) if $row < 0;
	($row, $col) = ($h - 1, $w - 1) if $row >= $h;
	$col = 0 if $col < 0;
	$col = $w - 1 if $col >= $w;
	my $i = $row + $this->{-yscrpos};
	($i, $col) = ($#$lines, $w - 1) if $i > $#$lines;
	return [ $i, $col ];
}

# The selected text, lines joined as they were before wrapping.
sub selected_text {
	my ($this) = @_;
	my @s = $this->selection or return;
	my $text = '';
	for my $i ($s[0][0] .. $s[1][0]) {
		my $line = $this->{-scr_lines}[$i] // next;
		my $from = $i == $s[0][0] ? $s[0][1] : 0;
		my $to = $i == $s[1][0] ? $s[1][1] + 1 : length $line;
		$text .= substr $line, $from, $to - $from if $from < length $line;
	}
	$text =~ s/[ \t]+$//mg;
	return $text;
}

sub draw {
	my ($this, $no_doupdate) = @_;
	$this->SUPER::draw(1) or return $this;
	my $scr = $this->{-canvasscr};
	my $width = $this->canvaswidth;
	if (my $fill = $this->{-fill}) {
		for my $y (0 .. $this->canvasheight - 1) {
			my $line = $this->{-scr_lines}[ $y + $this->{-yscrpos} ] // next;
			$line =~ $fill or next;
			my $x = length($line =~ s/\s+\z//r) + 1;
			$scr->addstring($y, $x, "\x{2500}" x ($width - $x)) if $x < $width;
		}
	}
	if (my $rules = $this->{-rules}) {
		for my $y (0 .. $this->canvasheight - 1) {
			my $line = $scr->instring($y, 0) // '';
			my @spans;
			for my $r (@$rules) {
				my ($re, @style) = @$r;
				while ($line =~ /$re/g) {
					my @g = grep { defined $-[$_] } 1 .. $#-;
					push @spans, map { [ $-[$_], $+[$_] - $-[$_], @style ] } @g ? @g : 0;
					last if !@g && $+[0] == $-[0];
				}
			}
			App::Tissues::UI::Paint::paint($scr, $y, \@spans);
		}
	}
	if (my @s = $this->selection) {
		for my $y (0 .. $this->canvasheight - 1) {
			my $i = $y + $this->{-yscrpos};
			next if $i < $s[0][0] || $i > $s[1][0];
			my $from = $i == $s[0][0] ? $s[0][1] : 0;
			my $len = length(($this->{-scr_lines}[$i] // '') =~ s/\n\z//r);
			my $to = min($i == $s[1][0] ? $s[1][1] + 1 : $len, $len, $width);
			App::Tissues::UI::Paint::paint($scr, $y, [ [ $from, $to - $from, 'default', 'reverse' ] ]);
		}
	}
	$scr->noutrefresh;
	doupdate() unless $no_doupdate;
	return $this;
}


package App::Tissues::UI::Root;
# Curses::UI with -on_layout, run before each layout, and -after_layout, after
# it, as when the terminal is resized, so the app can size its panes for the
# screen.
use parent -norequire, 'Curses::UI';

sub layout {
	my ($this, @args) = @_;
	$this->{-on_layout}->() if $this->{-on_layout};
	# Curses::UI leaves curses and starts it again to learn the new size, and
	# the shell shows through for a moment. Telling curses the size keeps it on.
	no warnings qw(redefine once);
	local (*Curses::UI::endwin, *Curses::UI::initscr) = (sub { }, sub { }) if $Curses::UI::initialized;
	if ($Curses::UI::initialized) {
		my ($cols, $lines) = Term::ReadKey::GetTerminalSize();
		Curses::resizeterm($lines, $cols);
		# Repaint the whole screen next time: some terminals keep what was there,
		# such as the "too small" message, where curses thinks it drew nothing.
		Curses::clearok(Curses::curscr(), 1);
	}
	my $r = $this->SUPER::layout(@args);
	$this->{-after_layout}->() if $this->{-after_layout};
	return $r;
}

# While the screen is too small, Curses::UI runs no timers and waits for a key
# or a resize. A missed resize would leave the "too small" message up, so it
# tries the layout again twice a second until the screen fits.
sub do_one_event {
	my ($this, @args) = @_;
	return $this->SUPER::do_one_event(@args) if !$Curses::UI::screen_too_small;
	local $this->{-read_timeout} = 0.5;
	my $r = $this->SUPER::do_one_event(@args);
	$this->layout if $Curses::UI::screen_too_small;
	return $r;
}

# As Curses::UI's, but -on_mouse sees each event first and can keep it, when
# no dialog is open: tissues uses it to drag the lines between panes.
sub handle_mouse_event {
	my ($this, $object) = @_;
	$object //= $this;
	my $raw = 0;
	Curses::getmouse($raw);
	my ($id, $x, $y, $z, $bstate) = unpack 'sx2i3l', $raw;
	my %e = (-id => $id, -x => $x, -y => $y, -bstate => $bstate);
	return if $object == $this && $this->{-on_mouse} && $this->{-on_mouse}->(\%e);
	for my $o (reverse @{ $this->object_at_xy($object, $x, $y) }) {
		my $r = $o->event_mouse(\%e);
		last if defined $r && $r ne 'DELEGATE';
	}
}


package App::Tissues::UI::Line;
# A Label coloured with -spans, as App::Tissues::UI::List colours its rows.
use parent -norequire, 'Curses::UI::Label';
use Curses qw(doupdate);
BEGIN { require Curses::UI::Label }
$INC{'App/Tissues/UI/Line.pm'} = __FILE__;

sub draw {
	my ($this, $no_doupdate) = @_;
	$this->SUPER::draw(1) or return $this;
	App::Tissues::UI::Paint::paint($this->{-canvasscr}, 0,
		[ App::Tissues::UI::List::shift_spans($this->{-spans} // [], 0, $this->canvaswidth) ]);
	$this->{-canvasscr}->noutrefresh;
	doupdate() unless $no_doupdate;
	return $this;
}

package App::Tissues::UI::Rule;
# A thin line between panes: across, or down with -vertical. On a line across,
# -joins are the columns where lines down meet it, drawn as -join (┬ or ┴).
# -text, if set, shows at its right end, as on a status line.
use parent -norequire, 'Curses::UI::Widget';
use Curses qw(doupdate);
BEGIN { require Curses::UI::Widget }
$INC{'App/Tissues/UI/Rule.pm'} = __FILE__;

sub new {
	my ($class, %args) = @_;
	return $class->SUPER::new(%args, -focusable => 0);
}

sub draw {
	my ($this, $no_doupdate) = @_;
	$this->SUPER::draw(1) or return $this;
	my $scr = $this->{-canvasscr};
	my ($w, $h) = ($this->canvaswidth, $this->canvasheight);
	my $dim = $App::Tissues::UI::Paint::theme{dim};
	if ($this->{-vertical}) {
		for my $y (0 .. $h - 1) {
			$scr->addstring($y, 0, '│');
			App::Tissues::UI::Paint::paint($scr, $y, [ [ 0, 1, $dim ] ]);
		}
	} else {
		$scr->addstring(0, 0, '─' x $w);
		$scr->addstring(0, $_, $this->{-join} // '┼') for grep { $_ < $w } @{ $this->{-joins} // [] };
		App::Tissues::UI::Paint::paint($scr, 0, [ [ 0, $w, $dim ] ]);
		if (defined $this->{-text} && $this->{-text} ne '' && $w > 6) {
			my $t = ' ' . $this->{-text} . ' ';
			$t = substr($t, 0, $w - 5) . '… ' if length $t > $w - 3;
			my $x = $w - length($t) - 2;
			$scr->addstring(0, $x, $t);
			App::Tissues::UI::Paint::paint($scr, 0, [ [ $x, length $t, 'default', 'bold' ] ]);
		}
	}
	$scr->noutrefresh;
	doupdate() unless $no_doupdate;
	return $this;
}

1;
