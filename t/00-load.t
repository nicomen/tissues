use strict;
use warnings;
use Test::More;

my @modules = qw(
	App::Tissues App::Tissues::Filter App::Tissues::Store App::Tissues::Backend
	App::Tissues::Backend::GitLab App::Tissues::Backend::GitHub App::Tissues::Backend::Jira
	App::Tissues::UI::Paint App::Tissues::UI
);
require_ok($_) for @modules;
like(App::Tissues::version_string(), qr/^\d+\.\d+\.\d+ \(/, 'version string');

done_testing;
