package App::Tissues;
use strict;
use warnings;

our $VERSION = '0.1.0';

# `make fatpack` stamps $main::TISSUES_BUILD (git describe) into the bundle;
# main:: survives the packer's package renaming where a package var would not.
sub version_string {
	no warnings 'once';
	return $VERSION . ' (' . ($main::TISSUES_BUILD // 'dev') . ')';
}

1;

__END__

=encoding utf8

=head1 NAME

App::Tissues - terminal UI for GitLab, GitHub and Jira issues

=head1 DESCRIPTION

App::Tissues implements the L<tissues> command: a terminal UI for finding,
bookmarking and changing issues on GitLab, GitHub and Jira.

See L<tissues> for usage, keys and configuration.

=head1 AUTHOR

Nicolas Mendoza E<lt>mendoza@pvv.ntnu.noE<gt>

=head1 LICENSE

This software is licensed under the Artistic License 2.0.

=cut
