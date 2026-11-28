#!/usr/bin/tclsh
# publish.tcl -- release procedure of the LibPerlRs-Inspect CPAN distribution
# (modeled on libperl-rs/publish.tcl)
#
# usage: ./publish.tcl [-n] [-step '1 2 ...'] [-cargotest] [-yes]
#
#   -n          dry run: print the commands instead of running them. The
#               read-only checks (git state, versions, MANIFEST) still run.
#   -step LIST  run only these steps. Steps 1-5 touch nothing outside this
#               directory, so `./publish.tcl -step '1 2 3 4 5'` is a full
#               rehearsal; step 6 uploads and step 7 tags and pushes.
#
# The version is NOT bumped here. Before running, by hand:
#   - set $VERSION in lib/LibPerlRs/Inspect.pm and lib/LibPerlRs/Inspect/Deps.pm
#     (a developer release has an underscore: 0.01_01; the stable release
#     after 0.01_01 is 0.02, since 0.01_01 sorts above 0.01)
#   - add the entry for that version at the top of Changes
#   - commit
#
# What is specific to this distribution:
#
# 1. MANIFEST is maintained by hand (`make manifest`) and went stale once:
#    a dist built from it lacked Rust sources and could not compile.
#    STEP 3 fails on any difference between MANIFEST and the tree.
# 2. The real build is cargo. STEP 4 (`make disttest`) builds the unpacked
#    dist from scratch, which is what proves the tarball is complete.
# 3. kwalitee (STEP 5) honors the MANIFEST.SKIP shipped in the dist: a
#    pattern there that matches META.yml / META.json makes it report them
#    as missing.
# 4. The upload (STEP 6) is `cpan-upload`, which reads ~/.pause (it may be
#    gpg-encrypted). A PAUSE file name can never be reused, even after the
#    file is deleted: a failed release needs a new version.

#----------------------------------------
# my librun
package require cmdline

proc RUN args {
    puts "# $args"
    if {$::opts(n)} return
    # Send the output to stdout unless a redirection is given (only at the end)
    if {[lindex $args end-1] ni {">" ">@" ">>"}} {
        lappend args >@ stdout
    }
    =RUN {*}$args
}

proc =RUN args {
    exec -ignorestderr {*}$args 2>@ stderr
}

# Use ** to make a Tcl command itself subject to the dry run
proc ** args {
    puts "# $args"
    if {$::opts(n)} return
    {*}$args
}
#----------------------------------------

proc readModuleVersion {pmFn} {
    =RUN perl -nle {
        /^our \$VERSION = '([^']+)';/ and print $1 and ++$ok and last;
        END {exit 1 if not $ok}
    } $pmFn
}

# The version of the first entry of Changes
proc readChangesVersion {fn} {
    =RUN perl -nle {
        /^(\d\S*)\s/ and print $1 and ++$ok and last;
        END {exit 1 if not $ok}
    } $fn
}

proc confirm {msg} {
    if {$::opts(yes) || $::opts(n)} { return 1 }
    puts -nonewline "$msg \[y/N] "
    flush stdout
    if {[gets stdin ans] < 0} { return 0 }
    string match -nocase y* [string trim $ans]
}

#----------------------------------------

array set ::opts [cmdline::getoptions ::argv {
    {n "dry-run"}
    {step.arg "" "Run only specific steps"}
    {cargotest "also run `cargo test --workspace` in step 4"}
    {yes "skip the confirmation prompt before the upload"}
}]

proc STEP {n message command} {
    if {$::opts(step) ne "" && $n ni $::opts(step)} return
    puts "# ($n) $message"
    if {[catch {uplevel #0 $command} err]} {
        puts stderr "ERROR in step $n: $err"
        exit 1
    }
}

#----------------------------------------

cd [file dirname [file normalize [info script]]]

set ::distName   LibPerlRs-Inspect
set ::version    [readModuleVersion lib/LibPerlRs/Inspect.pm]
set ::tag        v$::version
set ::tarball    $::distName-$::version.tar.gz
set ::isDev      [string match *_* $::version]
set ::lastTag    [=RUN git tag -l v* --sort=-v:refname | head -1]

puts "# $::distName $::version ([expr {$::isDev ? {developer release} : {stable release}}],\
 previous tag: [expr {$::lastTag eq {} ? {none} : $::lastTag}])"

STEP 1 "preconditions (clean tree / main / up to date / tag is new)" {
    if {[=RUN git status --porcelain --untracked-files=no] ne ""} {
        error "the working tree is not clean (commit first)"
    }
    if {[=RUN git branch --show-current] ne "main"} {
        error "not on the main branch"
    }

    RUN git pull --ff-only

    if {[=RUN git tag -l $::tag] ne ""} {
        error "tag $::tag exists already: bump the version\
 (a PAUSE file name cannot be reused)"
    }
}

STEP 2 "version consistency (Inspect.pm / Deps.pm / Changes)" {
    set depsVersion [readModuleVersion lib/LibPerlRs/Inspect/Deps.pm]
    if {$depsVersion ne $::version} {
        error "lib/LibPerlRs/Inspect/Deps.pm has version $depsVersion,\
 lib/LibPerlRs/Inspect.pm has $::version"
    }
    set changesVersion [readChangesVersion Changes]
    if {$changesVersion ne $::version} {
        error "the first entry of Changes is $changesVersion, not $::version"
    }
    puts "# version $::version OK"
}

STEP 3 "MANIFEST matches the tree" {
    # `make distcheck` only prints the differences; fail on them here.
    # Read-only, so it runs in a dry run too.
    =RUN perl -MExtUtils::Manifest=fullcheck -e {
        my ($missing, $extra) = fullcheck();
        exit 1 if @$missing or @$extra;
    } >@ stdout
    puts "# MANIFEST OK"
}

STEP 4 "build and test the unpacked dist (make disttest)" {
    RUN perl Makefile.PL
    RUN make disttest
    if {$::opts(cargotest)} {
        # PERL pins libperl-config to the perl that ran Makefile.PL
        RUN env PERL=[=RUN perl -e {print $^X}] cargo test --workspace --locked
    }
}

STEP 5 "make the tarball and inspect it (contents / kwalitee)" {
    ** file delete $::tarball
    RUN perl Makefile.PL
    RUN make dist

    if {![file exists $::tarball]} {
        if {!$::opts(n)} {
            error "$::tarball was not created"
        }
        puts "# (dry run: no tarball to inspect)"
    } else {
        set files {}
        foreach f [split [=RUN tar tzf $::tarball] \n] {
            lappend files [regsub "^$::distName-$::version/" $f {}]
        }

        # Needed by the build on the user's side, or by PAUSE / MetaCPAN
        foreach need {
            Makefile.PL MANIFEST META.json META.yml
            Changes LICENSE README.md
            Cargo.toml Cargo.lock
            crates/inspect-xs/Cargo.toml crates/inspect-xs/src/lib.rs
            crates/inspect-core/src/lib.rs crates/inspect-capture/src/lib.rs
            lib/LibPerlRs/Inspect.pm lib/LibPerlRs/Inspect/Deps.pm
        } {
            if {$need ni $files} {
                error "$::tarball lacks $need"
            }
        }

        # Development-only files
        foreach f $files {
            foreach banned {
                publish.tcl test.zsh .releaserc .gitignore
                docs/* tools/* target/* blib/* .github/* .claude/*
            } {
                if {[string match $banned $f]} {
                    error "$::tarball contains $f (check MANIFEST.SKIP)"
                }
            }
        }
        puts "# $::tarball contents OK ([llength $files] entries)"

        if {[auto_execok cpants_lint.pl] eq ""} {
            puts "# cpants_lint.pl is not installed: kwalitee check skipped\
 (cpanm App::CPANTS::Lint)"
        } else {
            set report [=RUN cpants_lint.pl $::tarball]
            puts $report
            if {[string match "*Failed core Kwalitee*" $report]} {
                error "core kwalitee metrics failed"
            }
        }
    }
}

STEP 6 "upload to PAUSE (cpan-upload)" {
    if {![file exists $::tarball] && !$::opts(n)} {
        error "$::tarball does not exist (run step 5 first)"
    }
    if {![confirm "Upload $::tarball to PAUSE\
 ([expr {$::isDev ? {developer release, not indexed} : {STABLE release}}])?"]} {
        error "aborted"
    }
    RUN cpan-upload $::tarball
}

STEP 7 "afterwards (tag + push)" {
    RUN git tag -a $::tag -m "Release $::version"
    RUN git push
    RUN git push origin $::tag

    puts "# Next, by hand:"
    puts "#   - wait for the PAUSE mails (upload received; indexer report for a stable release)"
    puts "#   - watch the CPAN Testers results: NA where cargo / libclang is missing"
    puts "#     or the OS is not Linux is expected, FAIL is not"
    if {$::isDev} {
        puts "#   - the stable release after $::version must sort above it (e.g. 0.01_01 -> 0.02)"
    }
}
