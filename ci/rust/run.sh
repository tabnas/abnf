#!/usr/bin/env bash
# Rust port gate. Kept in one script so local and hosted validation cannot
# quietly drift apart: .github/workflows/rust.yml runs this file, and so can
# you. `make test-rs` is the fast inner loop; this is the full gate.
#
# Every dependency comes from crates.io, at the version rs/Cargo.lock
# records: the engine (`tabnas-parser`) and the shared BNF-family compiler
# (`tabnas-bnf`), and for the tests the fixture runner (`tabnas-support`).
# No checkout beside this one is read. The crate is built and tested
# against what a consumer of it gets.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT/rs"

# Run through the MSRV toolchain when one is available. The workflow
# installs it explicitly, but a contributor running this script gets
# whatever `cargo` is on their PATH -- and a newer toolchain accepts code
# and formatting that the MSRV rejects, so the "local and hosted cannot
# drift" claim this script exists for would hold everywhere except the
# compiler version. Loud rather than silent when the toolchain is absent,
# because a quiet fallback is the drift.
# `rustup` treats `1.85` and `1.85.1` as DISTINCT versioned channels. A
# machine carrying only `1.85.1-x86_64-unknown-linux-gnu` satisfies the
# MSRV and matches the check below, but `cargo +1.85` on it does not run
# that toolchain: it resolves the `1.85` channel, finds it absent, and
# tries to DOWNLOAD it -- which fails outright for an offline
# contributor and silently installs a second toolchain for everyone
# else. So capture the full name of the toolchain that matched and run
# Cargo through that name, never through the `major.minor` prefix that
# only happened to match it.
MSRV=$(awk -F'"' '/^rust-version = /{print $2; exit}' Cargo.toml)
CARGO=(cargo)
if [[ -n "$MSRV" ]]; then
  MSRV_RE=$(printf '%s' "$MSRV" | sed 's/\./\\./g')
  TOOLCHAIN=""
  if command -v rustup >/dev/null 2>&1; then
    # `rustup toolchain list` marks the active one with a parenthetical
    # suffix, so take the first field. The pattern anchors the version
    # and requires a separator after it, so `1.85` does not match
    # `1.850`; either `1.85-<host>` or `1.85.<patch>-<host>` satisfies
    # the MSRV, and the first listed wins.
    #
    # `|| true` because NO MATCH IS THE NORMAL CASE this block exists to
    # handle. `grep` exits 1 when it matches nothing, `set -o pipefail`
    # makes that the pipeline's status, and `set -e` then kills the
    # whole script on the assignment -- silently, with status 1, before
    # the warning below ever prints. That is what a contributor without
    # the MSRV toolchain saw: a gate that exits 1 and says nothing.
    TOOLCHAIN=$(rustup toolchain list 2>/dev/null \
      | awk '{print $1}' \
      | grep -E "^${MSRV_RE}([.-]|$)" \
      | head -n 1) || true
  fi
  if [[ -n "$TOOLCHAIN" ]]; then
    CARGO=(cargo "+$TOOLCHAIN")
  else
    echo "warning: MSRV $MSRV is not installed; running on $(rustc --version 2>/dev/null)" >&2
    echo "         install it with: rustup toolchain install $MSRV" >&2
    echo "         a newer toolchain can accept what $MSRV rejects" >&2
  fi
fi

# The conformance suite reads the third-party corpus and FAILS when it
# is absent, never skips, so the fetch happens before the tests rather
# than inside them. The script is idempotent and pins exact commits, so
# a second run is a no-op. The suite fetches it too, as a fallback for
# anyone running cargo directly.
if [[ ! -d "$ROOT/test/abnf-corpus" ]]; then
  ( cd "$ROOT" && sh test/fetch-abnf-corpus.sh )
fi

# rs/tests/divergence_test.rs measures the CANONICAL half of every
# DIVERGENCE.md entry by running node over ts/dist/abnf.js, so that an
# entry which closes from the TypeScript side fails as loudly as one
# that closes from the Rust side. That build is not committed and this
# gate does not produce it. Say plainly when it is missing and turn the
# canonical half off, rather than failing a Rust gate on a TypeScript
# build it never asked for -- loud, for the same reason the MSRV
# fallback above is loud, because a quiet fallback is the drift.
#
# `${ABNF_CANONICAL:-}` and never `$ABNF_CANONICAL`: `set -u` aborts on an
# unset name, and UNSET IS THE NORMAL CASE here. That is the same way the
# MSRV block above once died -- a line that cannot fail, failing, taking
# the whole gate with it and printing nothing. The `else` arm prints on a
# green run for the same reason: "the canonical half ran" has to be
# visible, because the only alternative is inferring it from silence.
if [[ "off" == "${ABNF_CANONICAL:-}" ]]; then
  echo "warning: ABNF_CANONICAL=off arrived from the environment" >&2
  echo "         THE CANONICAL HALF OF EVERY DIVERGENCE.md ENTRY IS NOT MEASURED" >&2
  echo "         in this run, and nothing below will say so again." >&2
elif ! command -v node >/dev/null 2>&1 || [[ ! -f "$ROOT/ts/dist/abnf.js" ]]; then
  echo "warning: the canonical TypeScript is not runnable here" >&2
  echo "         (needs node and $ROOT/ts/dist/abnf.js)" >&2
  echo "         THE CANONICAL HALF OF EVERY DIVERGENCE.md ENTRY IS NOT MEASURED" >&2
  echo "         in this run: rs/tests/divergence_test.rs pins only the Rust side," >&2
  echo "         so a divergence that closes in ts/ will not be reported." >&2
  echo "         Build it with: (cd ts && npm install && npm run build)" >&2
  export ABNF_CANONICAL=off
else
  echo "the canonical TypeScript is runnable: both halves of every"
  echo "DIVERGENCE.md entry are measured in this run."
fi

# `--locked` on every command that resolves. The committed rs/Cargo.lock is
# the resolution this gate tests, and cargo refuses to run where it would
# have to change it: a version bump, or a dependency added, removed or
# moved, without its lock fails here rather than passing on a lock the
# runner rewrote. Moving a dependency to a newer release is a commit of
# rs/Cargo.toml and rs/Cargo.lock together, never a side effect of a run.
"${CARGO[@]}" fmt --check
"${CARGO[@]}" build --locked --all-targets
"${CARGO[@]}" test --locked --all-targets
# `--all-targets` does NOT include doctests -- cargo documents the selector
# as "Test all targets (does not include doctests)" -- so a broken example
# in the crate docs (and the README, which is doctested) passes a gate
# that only runs it.
"${CARGO[@]}" test --locked --doc
"${CARGO[@]}" clippy --locked --all-targets --all-features -- -D warnings
