package LibPerlRs::Inspect;
use strict;
use warnings;

our $VERSION = '0.01_01';

require XSLoader;
XSLoader::load('LibPerlRs::Inspect', $VERSION);
$VERSION =~ tr/_//d;

require JSON::PP;

# Strings returned from the XS side carry the UTF8 flag (they are not byte
# strings), so use string-mode decode rather than decode_json
my $_json = JSON::PP->new;

sub op_names {
    my ($code) = @_;
    $_json->decode(op_names_json($code));
}

sub capture {
    my ($code) = @_;
    $_json->decode(capture_json($code));
}

# Truth table of the statements on source lines $start..$end of $code,
# treated as one block: routes leaving the block at its end are
# "fallthrough" outcomes. Dies when no statement touches the range.
sub analyze_logic_range {
    my ($code, $start, $end) = @_;
    $end = $start unless defined $end;
    $_json->decode(analyze_logic_range_json($code, $start, $end));
}

# The logic (truth table) of $code with options:
#   alias_modifies => 1   treat f($x) / $x->m (aliasing through @_) as a
#                         modification of $x, so conditions on $x before
#                         and after the call are kept apart
#   identity => 'strict'  (default) two sites are one condition when they
#                         test the same value: a reassignment of $x in
#                         between keeps them apart, and `defined($x = f())`
#                         is the same as a later `defined($x)`
#   identity => 'expr'    reassignments are ignored; an assignment is the
#                         expression it is written as, so
#                         `defined($x = a())` and `defined($x = b())` are
#                         two conditions but `$x >= 3` and a later `$x < 3`
#                         are one
#   identity => 'var'     reassignments are ignored and an assignment stands
#                         for its variable: `defined($x = a())`,
#                         `defined($x = b())` and `defined($x)` are one
#                         condition, shown as `defined($x)`
#   full_trace => 1       record every statement on a route: those before
#                         the first branch too, and the bodies of loops and
#                         eval blocks nested under a header statement (with
#                         `depth` and, for a statement inside a branch of the
#                         body, its own `when`)
sub analyze_logic_opts {
    my ($code, $opts) = @_;
    $opts ||= {};
    $_json->decode(analyze_logic_opts_json($code, _logic_opt_args($opts)));
}

sub _logic_opt_args {
    my ($opts) = @_;
    ($opts->{alias_modifies} ? 1 : 0, $opts->{identity} // 'strict', $opts->{full_trace} ? 1 : 0);
}

# analyze_logic_range with the options of analyze_logic_opts.
sub analyze_logic_range_opts {
    my ($code, $start, $end, $opts) = @_;
    $end = $start unless defined $end;
    $opts ||= {};
    $_json->decode(analyze_logic_range_opts_json($code, $start, $end, _logic_opt_args($opts)));
}

# Findings for a call site (an element of analyze($caller)->{calls})
# against the argument spec of its callee (analyze($callee)->{args}):
# a list of {kind => too_few|too_many|unknown_key|missing_key|note,
# message => ...}. $callee_is_method: the call passes an invocant that is
# not among its args (implied for a method call).
sub check_call {
    my ($spec, $call, $callee_is_method) = @_;
    my $enc = JSON::PP->new->canonical;
    $_json->decode(check_call_json($enc->encode($spec), $enc->encode($call), $callee_is_method ? 1 : 0));
}

# analyze() returns a native hashref directly from the XS side (no JSON round trip).
# Use analyze_json() if you want the JSON string.

# The `use` statement a BEGIN block was compiled from, as text: undef for
# a BEGIN that is not of use form, "" for a hint-bit pragma (strict,
# warnings, feature, ...). Loads B::Deparse on first use, which itself
# runs BEGIN blocks and loads modules: call it after collecting begins().
my $_deparse;
sub begin_stmt {
    my ($code) = @_;
    $_deparse ||= do {
        require B;
        require B::Deparse;
        B::Deparse->new;
    };
    my $stmt = $_deparse->begin_is_use(B::svref_2object($code));
    $stmt =~ s/\n\z// if defined $stmt;
    $stmt;
}

1;
__END__

=head1 NAME

LibPerlRs::Inspect - analyze a subroutine reference at the OP tree level

=head1 SYNOPSIS

    use LibPerlRs::Inspect;

    my $sub    = eval 'sub { my ($x) = @_; return unless $x; $x + 1 }';
    my $report = LibPerlRs::Inspect::analyze($sub);
    print $report->{args}{min_arity}, "\n";

    # truth table of the guard conditions
    my $logic = $report->{logic};
    print "$_\n" for @{ $logic->{conds} };

    # execution-order op names
    my $names = LibPerlRs::Inspect::op_names($sub);

=head1 DESCRIPTION

LibPerlRs::Inspect analyzes a compiled subroutine (a code reference,
including an anonymous sub returned by C<eval>) by reading its OP tree.
The sub is never called. The analysis is written in Rust on top of
L<libperl-rs|https://github.com/hkoba/libperl-rs>; the XS part is a Rust
C<cdylib> loaded through L<XSLoader>.

Nothing is exported: call the functions by their full name.

All results are best effort. They describe what can be read off the OP
tree of one sub; code compiled by a string C<eval> at run time is not
seen.

=head1 FUNCTIONS

=head2 analyze

    my $report = LibPerlRs::Inspect::analyze($coderef);

Runs every analysis and returns a hashref with these sections:

=over 4

=item args

The argument specification, inferred from signatures,
C<my (...) = @_>, C<shift> / C<pop>, C<$_[n]> and the uses of the
unpacked variables: C<min_arity>, C<max_arity> (undef when unbounded),
C<params> (positional parameters: C<name>, C<index>, C<line>, C<source>,
C<conditional>), C<named> (keys of an options hash: C<key>, C<via>,
C<required>), C<invocant_guess>, C<style>, C<checks> (argument count
checks such as C<croak ... unless @_ == 2>), C<forwards> (calls that
pass C<@_> on) and C<notes>.

=item returns

C<returns> lists the return sites (C<kind> is C<return>, C<empty> or
C<implicit> for the last evaluated expression; C<exprs>; C<line>),
C<throws> lists the exceptions (C<via> C<die> / C<croak> / ...,
C<message>, C<line>), and C<uses_wantarray> tells whether the sub looks
at its calling context.

=item logic

The truth table of the sub, see L</"TRUTH TABLES">.

=item types

C<vars>: for each lexical with evidence, the C<facets> it was used as
(e.g. C<ARRAYref>, C<HASHref>) with the C<evidence> (C<line>, C<why>).
A variable with conflicting facets, such as a hashref later dereferenced
as an array, shows both.

=item lints

C<lints>: findings such as C<my $x = EXPR if COND>, each with C<id>,
C<severity>, C<line> and C<message>.

=item calls

The call sites in the sub: C<kind>, C<callee>, C<line>, the rendered
C<args> with their C<shape>, and C<argc> (C<min> / C<max>).
See L</check_call>.

=back

=head2 analyze_json

    my $json = LibPerlRs::Inspect::analyze_json($coderef);

The same report as a JSON string.

=head2 analyze_with_helpers

    my $report = LibPerlRs::Inspect::analyze_with_helpers($coderef, 'My::Util::parse_args');

L</analyze> whose C<args> section looks through the argument helpers
named in the second argument (package-qualified sub names, comma
separated): a sub that hands C<@_> to such a helper gets the argument
specification the helper implies. Subs of the helper's own package that
it calls are followed too.

=head2 analyze_logic_opts

    my $logic = LibPerlRs::Inspect::analyze_logic_opts($coderef, \%opts);

The C<logic> section alone, with options:

=over 4

=item alias_modifies => 1

Treat C<f($x)> and C<< $x->m >> (aliasing through C<@_>) as a
modification of C<$x>, so conditions on C<$x> before and after the call
are kept apart.

=item identity => 'strict' | 'expr' | 'var'

When two tests count as the same condition. C<strict> (the default): when
they test the same value; a reassignment of C<$x> in between keeps them
apart, and C<defined($x = f())> is the same as a later C<defined($x)>.
C<expr>: reassignments are ignored and an assignment is the expression it
is written as. C<var>: reassignments are ignored and an assignment stands
for its variable.

=item full_trace => 1

Record every statement on a route: those before the first branch too,
and the bodies of loops and C<eval> blocks.

=back

=head2 analyze_logic_range

    my $r = LibPerlRs::Inspect::analyze_logic_range($coderef, $start, $end);

The truth table of the statements on source lines C<$start..$end> of the
sub (C<$end> defaults to C<$start>), treated as one block. Besides
C<return> / C<die>, the block has a C<fallthrough> outcome for the routes
that reach its end, and inside a loop body C<next> / C<last> / C<redo>
are outcomes as well. The range is snapped to whole statements. The
result has C<logic> (as in L</analyze>), the C<lines> actually covered,
C<snapped>, C<stmt_ids>, C<tail> and, when the range lies in one arm of
an C<if>, C<in_block_of>. Dies when no statement touches the range.

=head2 analyze_logic_range_opts

    my $r = LibPerlRs::Inspect::analyze_logic_range_opts($coderef, $start, $end, \%opts);

L</analyze_logic_range> with the options of L</analyze_logic_opts>.

=head2 check_call

    my $callee = LibPerlRs::Inspect::analyze(\&callee);
    my $caller = LibPerlRs::Inspect::analyze(\&caller);
    my $findings = LibPerlRs::Inspect::check_call(
        $callee->{args}, $caller->{calls}[0], $callee_is_method);

Checks one call site against the argument specification of its callee
and returns an arrayref of C<< { kind, message } >>, where C<kind> is
C<too_few>, C<too_many>, C<unknown_key>, C<missing_key> or C<note>.
Pass a true C<$callee_is_method> when the call passes an invocant that
is not among its arguments (implied for a method call).

=head2 capture

    my $ir = LibPerlRs::Inspect::capture($coderef);

The raw OP tree of the sub as a data structure (C<file>, C<lines>,
C<package>, C<pad>, C<root>, ...), the input of all the analyses.
C<capture_json> returns it as a JSON string. Its shape follows perl's
optree and so differs between perl versions and between threaded and
non-threaded builds.

=head2 op_names

    my $names = LibPerlRs::Inspect::op_names($coderef);

Arrayref of the op names of the sub in execution order.
C<op_names_json> returns it as a JSON string.

=head2 dump_optree

    print LibPerlRs::Inspect::dump_optree($coderef);

A human-readable dump of the OP tree, for debugging.

=head1 TRUTH TABLES

The C<logic> section describes every way a sub can finish. Branch
conditions and the boolean operators reachable from them, from a
C<return> expression, or from the implicit final expression are broken
down into atomic conditions, and each outcome is listed with the
conjunction of condition values that leads to it:

    # sub { my ($a, $b, $c) = @_; return ($a && $b) || !$c }
    {
      conds => ['$a', '$b', '$c'],
      paths => [
        { kind => 'return', line => 1, exprs => ['!$c'],
          when => [{cond => 0, value => 0}], stmts => [] },
        { kind => 'return', line => 1, exprs => ['$b'],
          when => [{cond => 0, value => 1}, {cond => 1, value => 1}], stmts => [] },
        { kind => 'return', line => 1, exprs => ['!$c'],
          when => [{cond => 0, value => 1}, {cond => 1, value => 0}], stmts => [] },
      ],
      table => [ { inputs => [0, 0, 0], path => 0 }, ... ],   # 2**3 rows
    }

C<kind> is C<return>, C<implicit> (the path ends without an explicit
C<return>; the value is the last expression evaluated on it) or an
exception (C<die>, C<croak>, ...). C<stmts> are the statements executed
on the path before the outcome. With at most 6 conditions there is a
full C<table>, one row per truth assignment, pointing at the first
matching path. A table with more routes than the analysis keeps is cut
short and marked C<truncated>.

As in Perl, C<&&> and C<||> yield the operand that decided them. Each
short-circuit route is its own path, so one C<return> site can appear
several times. No semantic implication between conditions (C<< $v > 10 >>
implies C<< $v > 5 >>) is applied. Regex patterns are not captured: a
match renders as C<$x =~ m/.../>. Assignments, call arguments, C<die>
messages, loop conditions and the C<&&=> / C<||=> / C<//=> family are not
decomposed.

F<examples/truth_table.pl> in the distribution prints the table.

=head1 DEPENDENCY PRIMITIVES

Building blocks for tools that inspect module dependencies (dependency
graphs, cycle detection, class hierarchies). They report facts about the
running interpreter; building a graph out of them is left to the caller.
See C<examples/> for complete tools.

=over 4

=item begin_capture($on)

Turn BEGIN capture (C<PL_savebegin>) on or off. BEGIN blocks that run
while it is on, including the ones C<use> compiles into, are kept instead
of being freed. Turn it on before loading the code to inspect:

    BEGIN { LibPerlRs::Inspect::begin_capture(1) }
    require My::App;

=item begins()

Arrayref of the BEGIN blocks saved while capture was on, in the order
they ran, from every file (modules loaded transitively included):

    {
        file     => 'lib/My/App.pm',  # CvFILE of the BEGIN
        line     => 3,                # its first statement
        code     => CODE,             # the BEGIN itself
        kind     => 'use',            # use / no / opaque
        module   => 'File::Basename', # use / no only
        version  => '2',              # use Foo VERSION
        args     => ['basename'],     # import / unimport arguments
        requires => [ ... ],          # require_sites() of the BEGIN
    }

C<args> is missing when C<import> is not called (C<use Foo ()>) or an
argument is not a constant. An C<opaque> BEGIN is a hand-written
C<BEGIN { ... }>; its C<requires> still lists any C<require> in it.
A C<use> that closes a dependency cycle is listed too, although the
C<require> it performs is a no-op (the file is already in C<%INC>).

=item require_sites($coderef)

Arrayref of the C<require> ops of a sub, each
C<< { line, file, module } >> (C<file> is the C<%INC> key, C<module> is
set for C<*.pm> files), C<< { line, version } >> for C<require VERSION>,
or C<< { line, dynamic => 1 } >> for C<require $var>. A C<require> inside
a string eval is not visible.

=item begin_stmt($code)

The C<use> statement text of a BEGIN (C<B::Deparse::begin_is_use>): undef
for an opaque BEGIN, C<""> for a hint-bit pragma such as C<strict>. Loads
B::Deparse on first call.

=item require_trace_start()

Start recording every C<require> (and so every C<use>) executed from now
on, clearing the events recorded so far. Only C<require> ops compiled
after this call are seen, so start before loading the code to inspect
(C<BEGIN { LibPerlRs::Inspect::require_trace_start() }>, or from a module
loaded with C<-M>).

=item require_trace_stop()

Stop recording. The events are kept.

=item require_events()

Arrayref of the recorded requires, in the order they ran:

    {
        name      => 'My/Util.pm',      # the %INC key
        module    => 'My::Util',        # for *.pm files
        from_file => 'lib/My/App.pm',   # where the require / use is
        from_line => 4,
        status    => 'load',            # see below
        stack     => ['My/App.pm'],     # files being loaded, outermost first
        path      => 'lib/My/Util.pm',  # load only: the file to be read
        reload_of => 'bin/app.pl',      # load only, see below
        snapshot  => { ... },           # in_progress / reload, see below
    }

C<status> is C<load> (not yet loaded: loading starts), C<cached> (already
loaded, nothing happens), C<in_progress> (in C<%INC> but still being
loaded: the require closes a compile-time dependency cycle, and the target
module is only partly defined at this point) or C<failed> (an earlier load
failed). C<require VERSION> is not recorded, nor is C<do FILE>.

For a C<load>, C<path> is the file perl will read, found by searching
C<@INC> again (C<@INC> hooks are skipped). C<reload_of> is set when that
file has been compiled already: to C<$0> when it is the main program (a
module compiled as the main program is not in C<%INC> under its module
name, so a dependency cycle leading back to it compiles it a second
time), or to the other C<%INC> key it was loaded under. Files are
compared by canonical path.

For C<in_progress> and reloads, C<snapshot> records what the target
package (named after the C<*.pm> file) provided at that moment, which is
what the requiring side gets to see:

    {
        package   => 'My::Util',
        subs      => ['import'],          # defined so far, imported ones too
        import    => 'Exporter::import',  # what ->import resolves to, or undef
        isa       => [],
        export    => [],                  # @EXPORT
        export_ok => [],                  # @EXPORT_OK
    }

=item packages()

List of every package reachable from C<main::>.

=item inheritance($package)

C<< { isa => [...], linear_isa => [...], mro => 'dfs' | 'c3' } >> for a
package with a non-empty C<@ISA>, otherwise undef. C<linear_isa> is the
method resolution order, the package itself first.

=back

Known limits: C<#line> directives change the file a BEGIN is attributed
to; code compiled by string eval, C<require $var> and C<use if> are not
resolved statically.

=head1 BUILD REQUIREMENTS

Perl 5.42 or later with its development headers, a Rust toolchain
(cargo E<gt>= 1.85), libclang (for bindgen) and network access to
crates.io at build time. Only Linux is supported for now. See F<README.md>
in the distribution for details, including offline builds.

=head1 SEE ALSO

L<LibPerlRs::Inspect::Deps>, L<B>, L<B::Concise>, L<B::Deparse>

L<https://github.com/hkoba/perl-LibPerlRs-Inspect>

=head1 AUTHOR

KOBAYASI, Hiroaki

=head1 LICENSE

This library is free software; you can redistribute it and/or modify it
under the same terms as Perl itself.

=cut
