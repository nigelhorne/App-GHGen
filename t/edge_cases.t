#!/usr/bin/env perl

# Destructive, pathological and boundary tests for the public API of every
# App::GHGen module, driven by what the POD promises.
#
# Set EXTENDED_TESTING=1 for the large-payload tests.  No module reads the
# clock, so there is nothing here for TimeTravel to move.

use v5.36;
use strict;
use warnings;
use autodie;

use Capture::Tiny qw(capture_stdout);
use Cwd qw(getcwd);
use Errno qw(EMFILE ENOSPC);
use File::Temp qw(tempdir);
use Path::Tiny;
use Readonly;
use Test::Most;
use Test::Mockingbird;
use Test::Permissions qw(:revoke :guard);
use Test::Returns;
use Time::HiRes qw(time);
use YAML::XS qw(Load);

use App::GHGen::Analyzer qw(analyze_workflow find_workflows get_cache_suggestion);
use App::GHGen::CostEstimator ();
use App::GHGen::Detector qw(detect_project_type get_project_indicators);
use App::GHGen::Fixer qw(apply_fixes can_auto_fix fix_workflow);
use App::GHGen::Generator qw(generate_workflow parse_os_list parse_version_list list_workflow_types);
use App::GHGen::Interactive qw(prompt_yes_no prompt_choice prompt_multiselect prompt_text customize_workflow);
use App::GHGen::PerlCustomizer qw(detect_perl_requirements generate_custom_perl_workflow);
use App::GHGen::Reporter ();

Readonly my %config => (
	large_string   => 100 * 1024 * 1024,
	many_items     => 1_000_000,
	deep           => 10_000,
	regex_repeats  => 100_000,
	regex_seconds  => 1,
	max_percentage => 100,
	huge_number    => '9' x 400,
);

Readonly my @NOT_WORKFLOWS => ('', '~', 'hello', '0', '- a', "# only a comment\n");

# Run $code inside a new temporary directory, always coming back
sub in_tempdir($code) {
	my $orig = getcwd();
	my $dir = tempdir(CLEANUP => 1);
	chdir $dir;
	my $ok = eval { $code->(path($dir)); 1 };
	my $error = $@;
	chdir $orig;
	die $error unless $ok;
	return;
}

# Return the warnings raised by $code
sub warnings_from($code) {
	my @warnings;
	local $SIG{__WARN__} = sub { push @warnings, @_ };
	$code->();
	return @warnings;
}

sub no_warnings($code, $name) {
	my @warnings = warnings_from($code);
	is_deeply(\@warnings, [], "$name: no warnings");
	return;
}

# Call a prompt function with $input as STDIN; undef means end of file
sub answer($input, $code) {
	my $text = $input // '';
	local *STDIN;
	open STDIN, '<', \$text;
	my $result;
	capture_stdout { $result = $code->() };
	return $result;
}

sub workflow_with($step) {
	return { jobs => { build => { steps => [ $step ] } } };
}

# ---------------------------------------------------------------------------
# Analyzer
# Hostile inputs: a directory named like a workflow; a file where the
# workflows directory should be; empty and jobless workflows; circular data;
# action versions that merely start like an outdated one; a clobbered $_.
# ---------------------------------------------------------------------------

subtest 'find_workflows: only files, and nothing from a bad directory' => sub {
	in_tempdir(sub($dir) {
		is_deeply([ find_workflows() ], [], 'no .github at all');

		path('.github')->mkpath;
		path('.github/workflows')->spew('not a directory');
		is_deeply([ find_workflows() ], [], 'workflows is a plain file');

		path('.github/workflows')->remove;
		path('.github/workflows/dir.yml')->mkpath;
		path('.github/workflows/a b;$(x).yml')->spew('');
		path('.github/workflows/note.yml.bak')->spew('');
		is_deeply([ map { $_->basename } find_workflows() ], [ 'a b;$(x).yml' ],
			'directories and other suffixes are skipped');
	});
};

subtest 'analyze_workflow: empty, hostile and circular input' => sub {
	for my $workflow ({}, { jobs => {} }, { jobs => undef }, { on => undef, jobs => {} }) {
		no_warnings(sub { my @issues = analyze_workflow($workflow, '') }, 'empty workflow');
	}

	my $circular = workflow_with({ run => 'npm ci' });
	$circular->{self} = $circular;
	lives_ok { my @issues = analyze_workflow($circular, 'x.yml') } 'circular structure';

	dies_ok { my @issues = analyze_workflow(\*STDOUT, 'x.yml') } 'typeglob is refused';
	dies_ok { my @issues = analyze_workflow('hello', 'x.yml') } 'string is refused';

	local $_ = 'sentinel';
	my @issues = analyze_workflow(workflow_with({ uses => 'a/b@main' }), 'x.yml');
	is($_, 'sentinel', '$_ is left alone');
	returns_ok($issues[0], { type => 'hashref' }, 'issue is a hashref');
};

subtest 'analyze_workflow does not modify its argument' => sub {
	my $workflow = { on => 'push', jobs => { a => {} } };
	my @issues = analyze_workflow($workflow, 'x.yml');
	is_deeply($workflow, { on => 'push', jobs => { a => {} } }, 'unchanged');
};

subtest 'an outdated version is not a prefix of a newer one' => sub {
	# Regression: "@v3" also matched "@v30", which --fix then downgraded
	for my $uses ('actions/checkout@v30', 'actions/cache@v40', 'actions/checkout@v20') {
		my $workflow = workflow_with({ uses => $uses });
		is_deeply([ App::GHGen::Analyzer::find_outdated_actions($workflow) ], [], "$uses is not flagged");

		apply_fixes($workflow, [ { type => 'maintenance', message => 'outdated action' } ]);
		is($workflow->{jobs}{build}{steps}[0]{uses}, $uses, "$uses is not rewritten");
	}

	my @found = App::GHGen::Analyzer::find_outdated_actions(workflow_with({ uses => 'actions/checkout@v3.1.0' }));
	is(scalar @found, 1, 'a point release of an old major is still flagged');
};

# ---------------------------------------------------------------------------
# CostEstimator
# Hostile inputs: no workflows; a tiny workflow with every saving at once;
# thousands of repeated issues; a matrix that is not a mapping; upstream
# loader returning nothing.
# ---------------------------------------------------------------------------

subtest 'estimate_current_usage: nothing to estimate' => sub {
	my $usage = App::GHGen::CostEstimator::estimate_current_usage([]);
	is($usage->{total_minutes}, 0, 'no minutes');
	is($usage->{monthly_cost}, 0, 'no cost');
	returns_ok($usage, { type => 'hashref' });
	is(App::GHGen::CostEstimator::estimate_current_usage(undef)->{total_minutes}, 0, 'undef list');
};

subtest 'savings can never exceed what is used' => sub {
	# Regression: a small workflow gave "475%" and a negative "after" figure
	in_tempdir(sub($dir) {
		path('w.yml')->spew("on: release\njobs:\n  a:\n    steps: []\n");
		my @files = (path('w.yml'));
		my $used = App::GHGen::CostEstimator::estimate_current_usage(\@files)->{total_minutes};

		my @issues = (
			{ type => 'performance', message => 'No dependency caching' },
			{ type => 'cost', message => 'concurrency' },
			{ type => 'cost', message => 'triggers' },
		) x 100;
		my $savings = App::GHGen::CostEstimator::estimate_savings(\@issues, \@files);

		cmp_ok($savings->{percentage}, '<=', $config{max_percentage}, 'percentage');
		cmp_ok($savings->{minutes}, '<=', $used, 'minutes');
		diag explain $savings if $ENV{TEST_VERBOSE};
	});
};

subtest 'estimate_workflow_cost: odd shapes' => sub {
	for my $on (undef, [], {}, '', $config{huge_number}) {
		no_warnings(sub {
			App::GHGen::CostEstimator::estimate_workflow_cost({ on => $on, jobs => {} }, 'x')
		}, 'odd trigger');
	}

	for my $matrix ('${{ fromJson(x) }}', [], 0) {
		lives_ok {
			App::GHGen::CostEstimator::estimate_workflow_cost(
				{ jobs => { a => { strategy => { matrix => $matrix } } } }, 'x')
		} 'matrix that cannot be counted';
	}
};

subtest 'estimate_current_usage: the loader fails' => sub {
	mock 'App::GHGen::CostEstimator::LoadFile' => sub { die "unexpected EOF\n" };
	throws_ok { App::GHGen::CostEstimator::estimate_current_usage([ path('x.yml') ]) }
		qr/\Aunexpected EOF$/, 'the error reaches the caller';

	for my $nothing ('', 0, 'text') {
		mock 'App::GHGen::CostEstimator::LoadFile' => sub { $nothing };
		dies_ok { App::GHGen::CostEstimator::estimate_current_usage([ path('x.yml') ]) }
			"a loader returning '$nothing' does not give a bogus estimate";
	}
	restore_all();
};

# ---------------------------------------------------------------------------
# Detector
# Hostile inputs: lib and t that are files; dangling symlinks; an empty
# directory; unknown types that are false in Perl ("" and "0"); references.
# ---------------------------------------------------------------------------

subtest 'detect_project_type: files where directories are expected' => sub {
	in_tempdir(sub($dir) {
		is(scalar detect_project_type(), undef, 'empty directory, scalar context');
		is_deeply([ detect_project_type() ], [], 'empty directory, list context');

		path($_)->spew('') for qw(lib t src target node_modules);
		lives_ok { my @found = detect_project_type() } 'plain files named like directories';
	});
};

subtest 'detect_project_type: dangling symlinks' => sub {
	plan skip_all => 'no symlinks' if $^O eq 'MSWin32';

	in_tempdir(sub($dir) {
		symlink 'nowhere', $_ for qw(lib t cpanfile);
		is(scalar detect_project_type(), undef, 'nothing detected');
	});
};

subtest 'get_project_indicators: unknown types' => sub {
	for my $type ('', '0', 'PERL', '../perl', 'perl;id', "perl\n", \'perl') {
		is(scalar get_project_indicators($type), undef, 'unknown type gives undef');
	}
	returns_ok(get_project_indicators(), { type => 'hashref' }, 'no argument');
	returns_ok(get_project_indicators(undef), { type => 'hashref' }, 'undef');
};

# ---------------------------------------------------------------------------
# Fixer
# Hostile inputs: issues with missing keys; files that are empty, hold only a
# comment or a scalar or a list; a loader that returns nothing; no file
# descriptors; disk full on write; a read-only file.
# ---------------------------------------------------------------------------

Readonly my @FIX_ALL => (
	{ type => 'security', message => 'permissions' },
	{ type => 'cost', message => 'concurrency' },
);

subtest 'can_auto_fix and apply_fixes: incomplete issues' => sub {
	for my $issue ({}, { type => undef }, { type => '' }, { type => 'COST' }) {
		no_warnings(sub { is(can_auto_fix($issue), 0, 'not fixable') }, 'can_auto_fix');
	}
	no_warnings(sub { is(apply_fixes({}, [ { type => 'cost' } ]), 0, 'no message') }, 'apply_fixes');
	is(apply_fixes({}, []), 0, 'no issues');
	is(apply_fixes({}, undef), 0, 'undef issue list');
};

subtest 'fix_workflow leaves a file that is not a workflow alone' => sub {
	# Regression: an empty or comment-only file was overwritten with "--- ~"
	for my $content (@NOT_WORKFLOWS) {
		in_tempdir(sub($dir) {
			path('w.yml')->spew_raw($content);
			my $fixed = eval { fix_workflow('w.yml', [ @FIX_ALL ]) };
			is($@, '', 'no error');
			is($fixed, 0, 'nothing fixed');
			is(path('w.yml')->slurp_raw, $content, 'file untouched');
		});
	}
};

subtest 'fix_workflow: upstream failures' => sub {
	my $dumped = 0;
	mock 'App::GHGen::Fixer::DumpFile' => sub { $dumped++ };
	for my $nothing (undef, 0, '') {
		mock 'App::GHGen::Fixer::LoadFile' => sub { $nothing };
		is(fix_workflow('w.yml', [ @FIX_ALL ]), 0, 'loader gave nothing');
	}
	is($dumped, 0, 'nothing written');

	mock 'App::GHGen::Fixer::LoadFile' => sub { local $! = EMFILE; die "open: $!\n" };
	throws_ok { fix_workflow('w.yml', [ @FIX_ALL ]) } qr/\Aopen: /, 'out of file descriptors';
	is($dumped, 0, 'still nothing written');

	mock 'App::GHGen::Fixer::LoadFile' => sub { +{ jobs => {} } };
	mock 'App::GHGen::Fixer::DumpFile' => sub { local $! = ENOSPC; die "write: $!\n" };
	throws_ok { fix_workflow('w.yml', [ @FIX_ALL ]) } qr/\Awrite: /, 'disk full is reported';
	restore_all();
};

subtest 'fix_workflow: missing and read-only files' => sub {
	in_tempdir(sub($dir) {
		dies_ok { fix_workflow('absent.yml', [ @FIX_ALL ]) } 'missing file';

		path('w.yml')->spew_raw("jobs: {}\n");
		SKIP: {
			skip_unless_can_revoke('write', 2, "$dir");
			with_revoked(write => "$dir/w.yml", sub {
				dies_ok { fix_workflow('w.yml', [ @FIX_ALL ]) } 'read-only file';
				is(path('w.yml')->slurp_raw, "jobs: {}\n", 'content kept');
			});
		}
	});
};

# ---------------------------------------------------------------------------
# Generator
# Hostile inputs: undef, empty and unknown types; versions and OS names that
# try to break out of YAML, including non-ASCII letters and digits.
# ---------------------------------------------------------------------------

subtest 'generate_workflow: unknown types give undef quietly' => sub {
	for my $type (undef, '', '0', '../perl', 'perl;id', [], \*STDOUT) {
		no_warnings(sub { is(scalar generate_workflow($type), undef, 'undef') }, 'generate_workflow');
	}
};

subtest 'generate_workflow: versions that could break the YAML' => sub {
	for my $bad ("1'\nx: y", 'a b', '', "20\n", "\x{663}", "\x{e9}", '1:2', '$(id)') {
		throws_ok { generate_workflow('node', { versions => [ $bad ] }) }
			qr/\AInvalid version '\Q$bad\E' for --versions at /, 'refused';
	}
	throws_ok { generate_workflow('node', { versions => [ undef ] }) }
		qr/\AInvalid version 'undef' for --versions at /, 'undef entry';
	ok(Load(generate_workflow('node', { versions => [] })), 'empty list means the default');
};

subtest 'the list parsers reject empty and hostile text' => sub {
	for my $empty (undef, '', ',', " , \t,") {
		no_warnings(sub {
			throws_ok { parse_version_list($empty) }
				qr/\A--versions requires at least one version at /, 'no version';
			throws_ok { parse_os_list($empty) }
				qr/\A--os requires at least one operating system at /, 'no OS';
		}, 'parsers');
	}

	for my $bad ('linux;id', 'ubuntu-', "windows-\x{e9}", '../macos') {
		throws_ok { parse_os_list($bad) } qr/\AUnknown OS '/, 'unknown OS';
	}

	is_deeply(parse_version_list('0,0'), [ '0' ], '"0" is a version, listed once');
	returns_ok({ list_workflow_types() }, { type => 'hashref' });
};

# ---------------------------------------------------------------------------
# Interactive
# Hostile inputs: end of file on STDIN; padded, out-of-range, repeated and
# huge numbers; empty choice lists; a default of "0"; an undefined type.
# ---------------------------------------------------------------------------

subtest 'prompts treat end of file as an empty answer' => sub {
	no_warnings(sub {
		is(answer(undef, sub { prompt_yes_no('q') }), 1, 'yes_no');
		is(answer(undef, sub { prompt_yes_no('q', 'n') }), 0, 'yes_no, default n');
		is(answer(undef, sub { prompt_choice('q', [ 'a' ]) }), 0, 'choice');
		is_deeply(answer(undef, sub { prompt_multiselect('q', [ 'a' ], [ 'a' ]) }), [ 'a' ], 'multiselect');
		is(answer(undef, sub { prompt_text('q', 'd') }), 'd', 'text');
	}, 'end of file');
};

subtest 'prompt_choice: boundaries' => sub {
	for my $input ("0\n", "3\n", "-1\n", "1.5\n", "$config{huge_number}\n", "\$(id)\n") {
		is(answer($input, sub { prompt_choice('q', [ 'a', 'b' ], 1) }), 1, 'out of range gives the default');
	}
	is(answer("1\n", sub { prompt_choice('q', [], 0) }), 0, 'no choices');
};

subtest 'prompt_multiselect: a selection is a subset' => sub {
	is_deeply(answer("2,2 2\n", sub { prompt_multiselect('q', [ 'a', 'b' ]) }), [ 'b' ], 'no repeats');
	is_deeply(answer(" all \n", sub { prompt_multiselect('q', [ 'a', 'b' ]) }), [ 'a', 'b' ], 'padded "all"');
	is_deeply(answer("9,x\n", sub { prompt_multiselect('q', [ 'a' ], [ 'a' ]) }), [ 'a' ], 'nothing valid');
};

subtest 'prompt_text returns the trimmed line' => sub {
	is(answer("  main  \n", sub { prompt_text('q') }), 'main', 'trimmed');
	is(answer("   \n", sub { prompt_text('q', 'd') }), 'd', 'blank is empty');
	is(answer("0\n", sub { prompt_text('q', 'd') }), '0', '"0" is an answer');
	is(answer("\n", sub { prompt_text('q', '0') }), '0', '"0" is a default');
};

subtest 'customize_workflow: unknown types' => sub {
	for my $type (undef, '', 'cobol', '../perl') {
		no_warnings(sub {
			is_deeply(answer('', sub { customize_workflow($type) }), {}, 'empty hash');
		}, 'customize_workflow');
	}
};

# ---------------------------------------------------------------------------
# PerlCustomizer
# Hostile inputs: versions, OS labels and timeouts that would inject into or
# break the YAML; an impossible version range; the "=>" and quoted-key
# spellings; directories, devices, bad UTF-8 and failures in place of the
# dependency files.
# ---------------------------------------------------------------------------

subtest 'generate_custom_perl_workflow refuses values that break the YAML' => sub {
	my $inject = "5.36\"\n  evil: true";
	throws_ok { generate_custom_perl_workflow({ perl_versions => [ $inject ] }) }
		qr/\AInvalid Perl version '/, 'perl_versions';
	for my $key (qw(min_perl_version max_perl_version)) {
		throws_ok { generate_custom_perl_workflow({ $key => 'abc' }) }
			qr/\AInvalid Perl version 'abc' at /, $key;
	}
	throws_ok { generate_custom_perl_workflow({ os => [ "x\n  evil: true" ] }) }
		qr/\AInvalid OS label '/, 'os';
	for my $timeout (0, -1, '', 'soon', "1\nevil: true", 1.5) {
		throws_ok { generate_custom_perl_workflow({ timeout => $timeout }) }
			qr/\AInvalid timeout '/, 'timeout';
	}
	throws_ok { generate_custom_perl_workflow({ min_perl_version => '5.42', max_perl_version => '5.36' }) }
		qr/\ANo Perl versions between 5\.42 and 5\.36 at /, 'impossible range';
};

subtest 'generate_custom_perl_workflow: empty lists mean the default' => sub {
	my $default = generate_custom_perl_workflow();
	is(generate_custom_perl_workflow({ os => [] }), $default, 'os');
	is(generate_custom_perl_workflow({ perl_versions => [] }), $default, 'perl_versions');
	ok(Load($default), 'and it is YAML');
};

subtest 'detect_perl_requirements: common spellings of the version' => sub {
	my %files = (
		'cpanfile'    => [ "requires 'perl', '5.036';", "requires 'perl' => '5.036';", 'requires "perl", 5.036;' ],
		'Makefile.PL' => [ "MIN_PERL_VERSION => '5.036',", "'MIN_PERL_VERSION' => 5.036," ],
		'Build.PL'    => [ "requires => { perl => '5.036' }," ],
		'dist.ini'    => [ "[Prereqs]\nperl = 5.036" ],
	);
	for my $file (sort keys %files) {
		for my $text (@{ $files{$file} }) {
			in_tempdir(sub($dir) {
				path($file)->spew("$text\n");
				is(detect_perl_requirements()->{min_version}, '5.036', "$file: $text");
			});
		}
	}
};

subtest 'detect_perl_requirements: things that are not readable text' => sub {
	in_tempdir(sub($dir) {
		path($_)->mkpath for qw(cpanfile Makefile.PL);
		my $reqs = eval { detect_perl_requirements() };
		is($@, '', 'directories do not kill it');
		ok(!$reqs->{has_cpanfile}, 'a directory is not a cpanfile');
	});

	in_tempdir(sub($dir) {
		path('cpanfile')->spew_raw("\xff\xfe\x00\nrequires 'perl', '5.036';\n");
		no_warnings(sub {
			is(detect_perl_requirements()->{min_version}, '5.036', 'invalid UTF-8');
		}, 'invalid UTF-8');
	});

	SKIP: {
		skip 'no character devices', 1 unless -c '/dev/urandom';
		in_tempdir(sub($dir) {
			symlink '/dev/urandom', 'cpanfile';
			ok(!detect_perl_requirements()->{has_cpanfile}, 'an endless device is not read');
		});
	}
};

subtest 'detect_perl_requirements: out of file descriptors' => sub {
	in_tempdir(sub($dir) {
		path('cpanfile')->spew('');
		mock 'Path::Tiny::slurp_raw' => sub { die "open: too many files\n" };
		throws_ok { detect_perl_requirements() } qr/\Aopen: too many files$/, 'reported';
		restore_all();
		lives_ok { detect_perl_requirements() } 'and it recovers';
	});
};

subtest 'a long, nearly matching cpanfile is scanned quickly' => sub {
	in_tempdir(sub($dir) {
		path('cpanfile')->spew('requires ' . (' ' x $config{regex_repeats}) . "'perl'" x 2);
		path('Makefile.PL')->spew('MIN_PERL_VERSION' . (' ' x $config{regex_repeats}));
		my $start = time;
		detect_perl_requirements();
		cmp_ok(time - $start, '<', $config{regex_seconds}, 'no runaway backtracking');
	});
};

subtest 'Generator copes when detection returns nothing' => sub {
	mock 'App::GHGen::Generator::detect_perl_requirements' => sub { return };
	ok(Load(generate_workflow('perl')), 'still valid YAML');
	restore_all();
};

# ---------------------------------------------------------------------------
# Reporter
# Hostile inputs: empty lists, unknown types and severities, undef lists.
# ---------------------------------------------------------------------------

subtest 'Reporter: empty and unknown input' => sub {
	like(App::GHGen::Reporter::generate_github_comment([]), qr/No issues found!/, 'no issues');
	returns_ok(App::GHGen::Reporter::generate_markdown_report([]), { type => 'string' });
	is_deeply(App::GHGen::Reporter::estimate_savings([]), { minutes => 0, cost => 0 }, 'no savings');

	my $odd = [ { type => 'nonsense', severity => 'nonsense', message => '' } ];
	no_warnings(sub {
		App::GHGen::Reporter::generate_github_comment($odd);
		App::GHGen::Reporter::generate_markdown_report($odd);
	}, 'unknown type and severity');

	dies_ok { App::GHGen::Reporter::generate_markdown_report(undef) } 'undef is refused';
};

subtest 'Reporter headings are characters, as the POD says' => sub {
	local $TODO = 'Reporter has no "use utf8", so non-ASCII messages would be double encoded';
	like(App::GHGen::Reporter::generate_github_comment([]), qr/\A## \x{1F50D}/, 'U+1F50D');
};

# ---------------------------------------------------------------------------
# Very large payloads.  The POD documents no size limits, so these assert
# only that the work finishes and the answer is right.
# ---------------------------------------------------------------------------

subtest 'large payloads' => sub {
	plan skip_all => 'set EXTENDED_TESTING=1' unless $ENV{EXTENDED_TESTING};

	is(length get_cache_suggestion({ jobs => { a => { steps => [ { run => 'x' x $config{large_string} } ] } } }) > 0, 1, '100MB run');

	my $steps = [ ({ uses => 'a/b@main' }) x $config{many_items} ];
	my @issues = analyze_workflow({ jobs => { a => { steps => $steps } } }, 'x');
	like($issues[1]{message}, qr/\AFound $config{many_items} action/, 'a million steps');

	my $deep = {};
	$deep = { next => $deep } for 1 .. $config{deep};
	lives_ok { my @found = analyze_workflow({ jobs => {}, deep => $deep }, 'x') } 'deep nesting';

	is(scalar @{ parse_version_list(join ',', 1 .. $config{many_items}) }, $config{many_items}, 'a million versions');
};

restore_all();

done_testing();
