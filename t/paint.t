use strict;
use warnings;
use Test::More;
use App::Tissues::UI::Paint;

is(App::Tissues::UI::Paint::nearest(256, 0x61, 0xaf, 0xef), 75, 'a colour in the 256-colour cube');
is(App::Tissues::UI::Paint::nearest(256, 0x5c, 0x63, 0x70), 241, 'a grey');
is(App::Tissues::UI::Paint::nearest(8, 250, 10, 10), 1, 'red with 8 colours');
is(App::Tissues::UI::Paint::readable('#ff0000'), '#ff0000', 'a light colour stays');
my ($r, $g, $b) = map { hex } App::Tissues::UI::Paint::readable('#000040') =~ /^#(..)(..)(..)$/;
cmp_ok(0.2126 * $r + 0.7152 * $g + 0.0722 * $b, '>=', 0.2 * 255, 'a dark colour gets lighter');
is(App::Tissues::UI::Paint::readable('red'), 'red', 'names stay');

done_testing;
