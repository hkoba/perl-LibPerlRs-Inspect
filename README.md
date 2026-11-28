# LibPerlRs::Inspect

Analyze a Perl subroutine reference (including anonymous subs returned
by `eval`) at the OP-tree level, powered by Rust. Part of the
`LibPerlRs::*` family built on
[libperl-rs](https://github.com/hkoba/libperl-rs), alongside
[`LibPerlRs::PartialEval`](https://github.com/hkoba/perl-LibPerlRs-PartialEval).
Reports:

- argument specification (signatures, `my (...) = @_`, `shift`/`pop`,
  `$_[n]` — min/max arity, parameter names, defaults)
- return-value / exception specification (`return` sites, implicit last
  expression, `die` / `Carp::croak`, `wantarray` use)
- truth tables for guard conditions, with `&&` / `||` / `!` / `//` / `?:`
  decomposed into atomic conditions (see "Truth tables" below)
- best-effort variable type facets with conflict detection
  (e.g. a hashref later used as an arrayref, with line numbers)
- lints (e.g. `my $x = EXPR if COND`)

```perl
use LibPerlRs::Inspect;

my $sub    = eval 'sub { my ($x) = @_; return unless $x; $x + 1 }';
my $report = LibPerlRs::Inspect::analyze($sub);   # native hashref
say $report->{args}{min_arity};

my $names = LibPerlRs::Inspect::op_names($sub);   # execution-order op names
```

The implementation is a Rust cargo workspace (`crates/`) built on
[libperl-rs](https://github.com/hkoba/libperl-rs); the XS glue is a
`cdylib` loaded via XSLoader like any other XS module.

## Truth tables

The `logic` section of the report describes every way a sub can finish.
Branch conditions and the boolean operators reachable from them, from a
`return` expression, or from the implicit final expression are broken
down into *atomic conditions* (`conds`), and each outcome is listed with
the conjunction of atom values that leads to it (`paths[].when`). With at
most 6 atoms the report also contains a full `table`, one row per truth
assignment, pointing at the first matching path.
`examples/truth_table.pl` renders that table:

```console
$ perl -Mblib examples/truth_table.pl 'sub { my ($a, $b, $c) = @_; return ($a && $b) || !$c }'
source: sub { my ($a, $b, $c) = @_; return ($a && $b) || !$c }

$a | $b | $c | outcome
---+----+----+--------
F  | F  | F  | #0 L1 return !$c
F  | F  | T  | #0 L1 return !$c
F  | T  | F  | #0 L1 return !$c
F  | T  | T  | #0 L1 return !$c
T  | F  | F  | #2 L1 return !$c
T  | F  | T  | #2 L1 return !$c
T  | T  | F  | #1 L1 return $b
T  | T  | T  | #1 L1 return $b

kinds: return = explicit return; die/croak/confess = exception; implicit = last evaluated expression (the sub's implicit return value)
```

The outcome column reads `#<path index> L<line> <kind> <expr>` (`-` when
no path matches the row). `implicit` is a path that ends without an
explicit `return`: the sub's value is the last expression evaluated on
it. As in Perl, `&&` and `||` yield the value of the operand that decided
them, so the outcome shows `$b`, not a boolean. The same atoms are
shared across an `if` / `elsif` chain, so `if ($x && !$y) {...} elsif
($x) {...} else {...}` gets a 4-row table with no unreachable rows.
Statements executed inside a branch arm before the outcome are listed
under the table as `paths with side effects` (they are also in the
report as `paths[].stmts`):

```console
$ perl -Mblib examples/truth_table.pl 'sub { my ($x) = @_; if ($x) { log_it("a"); note(); return 1 } "z" }'
...
$x | outcome
---+--------
F  | #1 L1 implicit "z"
T  | #0 L1 return 1

paths with side effects:
  #0 L1 return 1
      L1 log_it("a")
      L1 note()
```

Expressions are rendered by a small deparser that covers the ops seen in
practice (calls, `print` / `say` / `printf` with filehandles, string
interpolation, `grep` / `map`, anonymous hashes and lists, list
assignment, file tests, ...) and prints anything else as
`name(args, ...)`. Regex patterns are not captured, so a match renders as
`$x =~ m/.../`, and two different patterns on the same variable count as
one atom.

The corresponding report fragment (`analyze($sub)->{logic}`):

```perl
{
  conds => ['$a', '$b', '$c'],
  paths => [
    { kind => 'return', line => 1, exprs => ['!$c'], when => [{cond => 0, value => 0}], stmts => [] },
    { kind => 'return', line => 1, exprs => ['$b'],  when => [{cond => 0, value => 1}, {cond => 1, value => 1}], stmts => [] },
    { kind => 'return', line => 1, exprs => ['!$c'], when => [{cond => 0, value => 1}, {cond => 1, value => 0}], stmts => [] },
  ],
  table => [ { inputs => [0, 0, 0], path => 0 }, ... ],   # 2**3 rows
}
```

Each short-circuit route is its own path, so one `return` site can
appear several times; count return *sites* with the `returns` section
instead. Atoms are identified by their rendered text, so no semantic
implication (`$v > 10` implies `$v > 5`) is applied. Decomposition covers
guard conditions, single-expression `return`s and the implicit final
value; assignments, call arguments, `die` messages, loop conditions and
the `&&=` / `||=` / `//=` family stay opaque.

### Truth table of a line range

`analyze_logic_range($sub, $start, $end)` analyzes just the statements on
source lines `$start..$end` of the sub, as one block. Besides `return` /
`die` the block has a `fallthrough` outcome: the routes that reach the
end of the selected statements, each with the statements it executed.
Inside a loop body `next` / `last` / `redo` are outcomes as well. The
range is snapped to whole statements: a range touching a single `if`
without its header line analyzes the arm it lies in (`in_block_of` is the
`if`); otherwise the contiguous run of statements it touches is the block.
The result carries `logic` (as above), the `lines` actually covered,
`snapped`, `stmt_ids` (node ids in `capture()`) and `tail` (the block ends
the sub, so its last expression is `implicit` rather than `fallthrough`).

```perl
my $sub = eval "sub {\n my (\$x, \$y) = \@_;\n return 0 unless \$x;\n log_it();\n ... }";
my $r = LibPerlRs::Inspect::analyze_logic_range($sub, 3, 4);
# $r->{logic}{paths}: return 0 when !$x; fallthrough when $x (stmts: log_it())
```

## Module dependencies

`LibPerlRs::Inspect` also exposes building blocks for tools that look at
how modules depend on each other. They report facts about the running
interpreter; graphs and policies are up to the tool:

- `begin_capture($on)` / `begins()`: the BEGIN blocks of every file
  loaded while capture is on, with the `use` / `no` statement each was
  compiled from (`module`, `version`, `args`) recognized from the op tree
- `require_sites($coderef)`: the constant `require`s inside a sub
- `require_trace_start()` / `require_events()`: every `require` / `use`
  that runs, with its location, the files being loaded at that moment and
  a status; `in_progress` means the target is still compiling (the
  `require` closes a compile-time dependency cycle)
- `packages()` / `inheritance($pkg)`: the package list, `@ISA` and MRO

`LibPerlRs::Inspect::Deps` merges them into one edge list (`use` / `no` /
`require` / `parent` / `require_static`), either in-process or for a whole
program compiled with `perl -c`:

```console
$ perl -Mblib -MLibPerlRs::Inspect::Deps=deps.json -c -Ilib bin/app.pl
```

Two example tools are built on it. `examples/module_cycles.pl` finds
dependency cycles (strongly connected components) and flags the edges
followed while their target was still compiling:

```console
$ perl -Mblib examples/module_cycles.pl -- -It/lib-deps -e 'use Deps::A'
cycle 1: Deps::A, Deps::B
  Deps::A -> Deps::B  (use at t/lib-deps/Deps/A.pm line 3)
  Deps::B -> Deps::A  (use at t/lib-deps/Deps/B.pm line 3)  !! still compiling
```

It also explains each require that usually causes trouble, with the
chain of loads that led to it: a file compiled a second time (`reload`,
typically a module given as the main program and reached again through
a cycle, which redefines its subs) and a require of a module that is
still compiling:

```console
$ perl -Mblib examples/module_cycles.pl -- -It/lib-deps t/lib-deps/Cyc/Main.pm
compile failed:
  Subroutine early redefined at t/lib-deps/Cyc/Main.pm line 8.
  ...

reload: Cyc::Main (t/lib-deps/Cyc/Main.pm) is compiled a second time; it was compiled as the main program
  Cyc::Main (main program)
    -> Cyc::Gate  (parent at t/lib-deps/Cyc/Main.pm line 9)
    -> Cyc::Hub  (use at t/lib-deps/Cyc/Gate.pm line 4)
    -> Cyc::Router  (require at t/lib-deps/Cyc/Hub.pm line 3)
    -> Cyc::Main  (use at t/lib-deps/Cyc/Router.pm line 3)  !! reload
  Cyc::Main was compiled up to t/lib-deps/Cyc/Main.pm line 9 at that point
...
```

For both, it shows what the target package provided at that moment,
what it set up only later, and what a `use` asked for that it could not
provide yet. For example, a `use` without arguments that ran before the
target filled `@EXPORT` compiles fine but imports nothing:

```console
$ perl -Mblib examples/module_cycles.pl -- -It/lib-deps -e 'use Imp::Quiet'
still compiling: Imp::Listener requires Imp::Quiet (use at t/lib-deps/Imp/Listener.pm line 3)
  ...
  Imp::Quiet was compiled up to t/lib-deps/Imp/Quiet.pm line 6 at that point
  Imp::Quiet provided then: import Exporter::import; subs: import
  set up only later: @EXPORT (shout); subs: shout
  !! `use Imp::Quiet` imported nothing: @EXPORT was still empty (later: shout)
```

`examples/load_tree.pl` prints the loads as a tree, indented under the
file being compiled at each moment, marking failed loads, reloads and
requires of a module still compiling:

```console
$ perl -Mblib examples/load_tree.pl -- -It/lib-deps t/lib-deps/Cyc/Main.pm
note: the program is the module Cyc::Main; compiled as the main program it can
be loaded a second time. Try --module=Cyc::Main to load it as a module.
compile failed:
  ...

Cyc::Main
  use base  (t/lib-deps/Cyc/Main.pm line 9)
  parent Cyc::Gate  (t/lib-deps/Cyc/Main.pm line 9)  !! failed
    use subs  (t/lib-deps/Cyc/Gate.pm line 3)
    use Cyc::Hub  (t/lib-deps/Cyc/Gate.pm line 4)  !! failed
      parent Cyc::Hub  (t/lib-deps/Cyc/Hub.pm line 8)  (same file)
      require Cyc::Router  (t/lib-deps/Cyc/Hub.pm line 3)  !! failed
        use Cyc::Main  (t/lib-deps/Cyc/Router.pm line 3)  !! reload, failed
```

`examples/module_graph.pl` prints the graph in Graphviz DOT format.
All three take `--prefix=DIR` to keep only the modules under a directory
and `--module=NAME` to load a module (`-e 'use NAME'`) rather than
compile a file; `module_cycles.pl` and `module_graph.pl` take `--static`
to include the `require`s inside subs.

Known limits: `#line` directives change the file a dependency is
attributed to; code compiled by string eval, `require $var` and `use if`
are not resolved statically; modules loaded before tracing starts are not
traced themselves (edges to them are still recorded); `do FILE` is not
traced.

## perl-inspect CLI

`crates/inspect-cli` provides `perl-inspect`, a standalone binary with
its own embedded perl: it *compiles* the target (BEGIN/`use` run, the
main body does not — the same trust model as `perl -c`), walks the
symbol table, and prints a JSON report (`schema_version: 1`) of every
package/sub with a provenance tag (`file` / `imported` / `xs`), source
line ranges, and the argument-spec analysis for subs defined in the
target file (`--deep` embeds the full report: args / returns / logic /
types / lints). The report also reconstructs the file's own `use`
statements **with their import arguments** (`uses`, via BEGIN capture +
`B::Deparse::begin_is_use` — the technique shared with
`LibPerlRs::PartialEval`'s `compile_info`), plus the line numbers of
opaque `BEGIN` blocks (`opaque_begins`). Packages with a non-empty
`@ISA` carry `isa`, `linear_isa` (MRO order) and `mro`, and are listed
even when they define no subs; a top-level runtime `our @ISA = (...)` in
the compiled file itself is not seen, since its main body never runs.
Each analyzed sub also lists its `lexicals` (name, declarator, `my Foo
$x` type, declaring line and visible line range), and `file_lexicals`
lists those of the file's top level. A sub that was named somewhere
other than where it is listed (an import, a glob alias) carries its
`home` package and name. `--analyze-prefix=PATH`
(repeatable) also analyzes subs defined in other files under PATH, e.g.
`perl-inspect -Ilib --analyze-prefix=lib/ script.pl`.
`--passes=calls,lints,types,logic,returns` adds just those analyses to
each sub (next to `args`, in the form they have in the full report), to
the file's top level (`file_calls`, `file_lints`, …: the statements
outside any sub) and to each anonymous sub (`anon_subs` /
`file_anon_subs`, which also list the anonymous sub's `lexicals` and
`args`). `--args=preamble` infers argument specs from the leading
`my (...) = @_` / `shift` statements only, without the symbolic
execution.

Every analysis of a sub is bounded: the symbolic execution behind
`args` stops at a budget (and notes `"symexec budget exceeded"`), and a
truth table with more routes than it keeps is cut short with
`"truncated": true`. `tools/smoke-core.sh` runs `perl-inspect` over every
`.pm` of perl's privlib and fails on a file that times out (CI runs it).

```console
$ cargo build -p inspect-cli --release
$ ./target/release/perl-inspect lib/Foo.pm | jq '.packages."Foo".subs'
$ ./target/release/perl-inspect -e 'sub add { my ($x, $y) = @_; $x + $y }'
```

(Not yet staged by `make install`; for now it is a cargo-built
artifact.)

The report itself is built by the `crates/inspect-report` library, so
other Rust programs (e.g. an LSP worker) can link it directly and get the
same JSON from their own embedded interpreter:

```rust
let mut perl = libperl_rs::Perl::new();
inspect_report::prepare(&perl);                 // before parse: BEGIN capture for `uses`, require hook for `file_lexicals`
if perl.parse(&args, &envp) == 0 {              // compile only, never `run`
    let file = inspect_report::main_file(&perl).unwrap();
    let json = inspect_report::report(&perl, &file, &Default::default());
}
```

`report` is one-shot per interpreter (it loads `B::Deparse`); use a
throwaway interpreter, e.g. one per forked child.

## Build requirements

- Perl >= 5.42, built with development headers
  (`dnf install perl-devel` / `apt install libperl-dev`).
  Tested (CI) on perl 5.42 and 5.44, both threaded and non-threaded;
  the build adapts to the configuration of the perl that runs
  `Makefile.PL`. The capture golden files are kept per
  `<major.minor>-<threaded|nonthreaded>` under `t/golden/`; on a perl
  without a matching set, `t/10_capture_golden.t` is skipped.
- Rust toolchain with cargo >= 1.85 (edition 2024) — https://rustup.rs/
- libclang, required by bindgen (`dnf install clang-devel` /
  `apt install libclang-dev`)
- **Network access to crates.io at build time** (Rust dependencies are
  fetched by cargo; see "Offline builds" below)

Linux is the supported platform for now. macOS is untested: perl expects
loadable modules in `.bundle` format there, which rustc does not emit
directly (a re-link step would be needed).

`perl Makefile.PL` checks these requirements and, when one is missing,
says so and stops without writing a Makefile. The operating system and
libclang checks are heuristics; `LIBPERLRS_INSPECT_FORCE=1` skips them
(or point `LIBCLANG_PATH` at the directory holding `libclang.so`).

## Installation

```console
$ perl Makefile.PL
$ make
$ make test
$ make install
```

The Rust parts are built with `cargo --locked` against the bundled
`Cargo.lock` for reproducibility, linking against the perl that ran
`Makefile.PL` (the `PERL` environment variable is passed down to the
cargo build scripts).

`make install` only copies the staged files out of `blib/` — it never
invokes cargo, so `sudo make install` runs no build as root. Build and
test as a normal user first (`make && make test`); `make install`
refuses to run if nothing is staged or if `blib/` holds a debug build.

### Offline builds

Vendor the Rust dependencies once while online, then point cargo at the
vendor directory:

```console
$ cargo vendor vendor/
$ mkdir -p .cargo && cat > .cargo/config.toml <<'EOT'
[source.crates-io]
replace-with = "vendored-sources"
[source.vendored-sources]
directory = "vendor"
EOT
$ perl Makefile.PL && make CARGO_BUILD_FLAGS='--locked --offline'
```

## Development

```console
$ perl Makefile.PL
$ make debug                    # dev profile: much faster cargo builds
$ prove -b t/
$ ./test.zsh                    # the same, as a one-shot wrapper
$ UPDATE_GOLDEN=1 prove -b t/   # regenerate t/golden/*.json snapshots
```

Plain `make` (and `make test`) always builds the release profile;
`make debug` stages a dev-profile build into `blib/` for fast
iteration. Run plain `make` again before `make install` — the install
guard rejects a debug-staged `blib/`.

Releases are made with `./publish.tcl` (see its header): it checks the
versions and the MANIFEST, builds and tests the unpacked dist, inspects
the tarball, uploads it with `cpan-upload`, then tags and pushes.
`./publish.tcl -step '1 2 3 4 5'` is a rehearsal that stops before the
upload; the version and `Changes` are edited by hand beforehand.

`make clean` (and `make realclean`) also runs `cargo clean`, removing
`target/` — the next build is a full rebuild including bindgen. This
also covers switching to a different perl (stale bindgen output is not
yet re-keyed by interpreter path).

## License

This library is free software; you can redistribute it and/or modify it
under the same terms as Perl itself.
