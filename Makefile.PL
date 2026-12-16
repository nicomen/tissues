use strict;
use warnings;
use ExtUtils::MakeMaker;

WriteMakefile(
    NAME             => 'App::Tissues',
    AUTHOR           => 'Nicolas Mendoza <mendoza@pvv.ntnu.no>',
    VERSION_FROM     => 'lib/App/Tissues.pm',
    ABSTRACT         => 'Terminal UI for GitLab, GitHub and Jira issues',
    LICENSE          => 'artistic_2',
    MIN_PERL_VERSION => '5.014',
    EXE_FILES        => ['bin/tissues'],
    PREREQ_PM        => {
        'Curses'           => 0,
        'Curses::UI'       => '0.9609',
        'CPAN::Meta::YAML' => 0,
        'Time::Local'      => 0,
        'Digest::MD5'      => 0,
        'File::Temp'       => 0,
        'HTTP::Tiny'       => 0,
        'JSON::PP'         => 0,
        'List::Util'       => 0,
        'MIME::Base64'     => 0,
        'Term::ReadKey'    => 0,
        'Time::HiRes'      => 0,
        'URI::Escape'      => 0,
    },
    TEST_REQUIRES => {
        'Test::More' => '0.96',    # subtest
    },
    META_MERGE => {
        'meta-spec' => { version => 2 },
        prereqs     => {
            runtime => {
                recommends => {
                    'IO::Socket::SSL' => 0,    # HTTPS for GitLab and Jira
                },
            },
            develop => {
                requires => {
                    'App::SlimPacker' => 0,    # provides slimpack, used by `make fatpack`
                },
            },
        },
        resources => {
            repository => {
                type => 'git',
                url  => 'https://github.com/nicomen/tissues.git',
                web  => 'https://github.com/nicomen/tissues',
            },
            bugtracker => {
                web => 'https://github.com/nicomen/tissues/issues',
            },
        },
    },
);

package MY;
sub postamble {
    return <<'MAKE';
# Curses and Term::ReadKey are compiled, so they stay out of the bundle and
# must be installed. Curses::UI loads its widgets, and tissues its trackers, by
# name at run time, so all of them go in.
# Renaming is off: it breaks Curses::UI, see
# https://github.com/nicomen/App-SlimPacker/issues/2 and /issues/4.
fatpack: bin/tissues
	@# slimpack exits 0 even when tracing fails and then packs an incomplete
	@# script, so its stderr decides; a failed build leaves tissues alone
	@# it traces `tissues --version`, which writes no config
	slimpack --exclude Curses --exclude Term::ReadKey --include Curses::UI --include 'Curses::UI::*' --include URI::Escape --include 'App::Tissues::Backend::*' --no-rename-modules --no-rename-subs -o tissues.tmp -- bin/tissues --version 2> fatpack.err; status=$$?; cat fatpack.err >&2; \
	  if [ $$status -ne 0 ] || grep -Eq "compilation aborted|Can't locate" fatpack.err; then \
	    rm -f tissues.tmp fatpack.err; echo 'slimpack failed; tissues left unchanged' >&2; exit 1; \
	  fi; rm -f fatpack.err; mv tissues.tmp tissues; chmod +x tissues
	perl -0777 -i -pe 'my $$b = `git describe --always 2>/dev/null` || "dev"; $$b =~ s/\s+\z//; $$b .= "-dirty" if `git status --porcelain -- bin lib 2>/dev/null` =~ /\S/; s/\n/\nBEGIN{\$$main::TISSUES_BUILD=q{$$b}}\n/' tissues
	@echo "tissues is now fatpacked and stamped"

MAKE
}
