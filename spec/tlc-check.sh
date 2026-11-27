#!/usr/bin/env bash
# Model-check every config in tlc-matrix.txt with TLC and compare the
# verdict with the expected one. The verdict comes from TLC's exit code:
# 0 = no error, 12 = invariant violated, 13 = property violated (an action
# property such as [][x' >= x]_x counts as safety, anything else under
# PROPERTIES as liveness). Any other exit code -- parse error, "successor
# state is not completely specified", missing cfg, crash -- fails the run.
#
# usage: spec/tlc-check.sh /path/to/tla2tools.jar
set -u
cd "$(dirname "$0")"
jar=${1:?usage: tlc-check.sh /path/to/tla2tools.jar}
meta=$(mktemp -d)
trap 'rm -rf "${meta:?}"' EXIT
fail=0
while read -r cfg module expect prop; do
  case "$cfg" in '' | '#'*) continue ;; esac
  out=$(java -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers 1 -deadlock \
    -metadir "$meta/$cfg" -config "$cfg.cfg" "$module.tla" 2>&1)
  code=$?
  case $code in
    0) got=pass ;;
    12) got=safety ;;
    13) if grep -Eq "Action property [A-Za-z0-9_]+ is violated" <<<"$out"; then
          got=safety
        else
          got=liveness
        fi ;;
    *) got="error(exit $code)" ;;
  esac
  if [ "$got" = safety ] && [ -n "${prop:-}" ] &&
    ! grep -Eq "(Invariant|Action property) $prop is violated" <<<"$out"; then
    got="safety (not $prop)"
  fi
  if [ "$got" = "$expect" ]; then
    echo "ok    $cfg: $got${prop:+ $prop}"
  else
    echo "FAIL  $cfg: expected $expect${prop:+ $prop}, got $got"
    tail -n 25 <<<"$out"
    fail=1
  fi
done <tlc-matrix.txt
# Newer TLC builds drop trace-exploration specs next to the model.
rm -f ./*_TTrace_*.tla ./*_TTrace_*.bin
exit $fail
