#!/usr/bin/env bash
# Compare the precision of solvers pairwise on the regression tests or SV-COMP tasks.
# One Goblint run per test solves with every solver once and compares all pairs of results (Goblint's comparesolvers),
# except pairs of repeated runs of one solver (e.g. two random orders td_worklist_random#1 and #2).
# So the number of analyses grows linearly with the number of solvers; only the comparisons, which are cheap, grow quadratically.
# All solvers run with warnings, so the race and deadlock globals are compared like all others
# (with comparesolver, the second solver ran without warnings, so they had to be excluded).
# scripts/solver_runs.sh does the same with one process per test and solver, saving the results and comparing them afterwards
# (save_run, compare_runs), which needs less memory and also measures the work; but it does not work with the svcomp*
# configurations: their autotuner can enable the octagon domain, whose (Apron) values cannot be marshalled.
# If one solver fails on a test (error, timeout), no pair of that test is compared.
#
# Usage: ./scripts/compare_solvers.sh [group | task-directory | c-directory | file ...]
#   group:          regression test group directories to restrict to, e.g. 04-mutex (default: all of tests/regression)
#   task-directory: a directory with SV-COMP task definitions (*.yml), e.g. sv-benchmarks/c/pthread,
#                   see scripts/solver_work.sh for downloading them.
#                   Each task is run with $SVCOMP_CONF, the task's data model and the property $SVCOMP_PROPERTY.
#   c-directory:    a directory with C files, each analyzed with its PARAM line, e.g. concrat (see scripts/setup_concrat.sh)
#   file:           a single C file (with its PARAM line) or SV-COMP task (*.yml)
#
# Environment variables:
#   SOLVERS  solvers to compare, every pair is compared once (default: DEFAULT_SOLVERS in scripts/solver_lib.sh)
#            A solver can be given several times with a label after #; for td_worklist_random, the label is the seed.
#            Runs of the same solver with different labels are not compared with each other.
#   RANDOM_RUNS   number of random orders: td_worklist_random#1 ... are added to SOLVERS (default: 5)
#   RANDOM_SEEDS  the seeds of the random orders instead (default: 1 ... RANDOM_RUNS)
#   DIFF     if set (e.g. DIFF=1), the logs also contain the values of the differing unknowns (dbg.compare_runs.diff).
#            Off by default: the values are only for inspection by hand, and with them the logs grow to many GB
#            (a value is the whole state of all analyses, printed per pair of solvers); the counts are the same either way.
#   JOBS     number of tests analyzed in parallel; the solvers of one test run one after another (default: nproc)
#   TIMEOUT  seconds per solver: the run of a test gets TIMEOUT times the number of solvers (default: 120)
#   OUT      output directory (default: tests/suite_result/compare_solvers)
#   gobopt   extra Goblint options, appended after the test's PARAM
#   GOBLINT  Goblint binary (default: ./goblint)
#   SVCOMP_CONF      configuration for SV-COMP tasks (default: conf/multiple-gears.json, the configuration of Kocal et al., see scripts/setup_concrat.sh;
#                    conf/svcomp23.json was the default before)
#   SVCOMP_PROPERTY  property file for SV-COMP tasks, relative to the task directory (default: ../properties/no-data-race.prp)
#
# Output:
#   $OUT/compare.csv   one row per test and pair; "left" is the solver that comes first in SOLVERS, "right" the other one.
#                      status: ok, timeout or error (of the run of the test).
#                      For each of globals, locals (contexts joined per node) and locals_ctx (per node and context):
#                      the number of unknowns that are equal, more precise using left, more precise using right, incomparable;
#                      for locals_ctx also the unknowns missing in one of the results.
#   $OUT/summary.txt   per pair: counts of tests, and the differing tests; also printed at the end
#   $OUT/dataset.txt   description of the inputs, for the plots
#   $OUT/logs/         Goblint's output per test, with DIFF also the differing values

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
source "$ROOT/scripts/solver_lib.sh"
init_solvers
init_common
TIMEOUT=${TIMEOUT:-120}
OUT=$(realpath -m "${OUT:-$ROOT/tests/suite_result/compare_solvers}")

rm -rf "$OUT"
mkdir -p "$OUT/logs" "$OUT/rows" "$OUT/goblint-dirs"
discover_tests "$@"

n=${#SOLVERS[@]}
n_pairs=0
for ((a = 0; a < n; a++)); do
  for ((b = a + 1; b < n; b++)); do
    compared "${SOLVERS[a]}" "${SOLVERS[b]}" && n_pairs=$((n_pairs + 1))
  done
done
echo "Comparing $n solvers ($n_pairs pairs) on ${#TESTS[@]} tests with $JOBS jobs, results in $OUT"

# Analyzes one test with all solvers, compares the results and writes one CSV row per pair.
# Arguments: test file
run_test() {
  local file=$1
  local solvers others list log code status i j k=0 rows=()
  read -ra solvers <<< "$SOLVER_LIST"
  task_params "$file"
  log="$OUT/logs/$group-$test.log"
  others=("${solvers[@]:1}")
  list=$(printf "'%s'," "${others[@]}")
  list="[${list%,}]"

  # PARAMs may refer to files relative to the test, so run in the test's directory (as update_suite.rb does).
  (cd "$(dirname "$file")" &&
    eval timeout "$((TIMEOUT * ${#solvers[@]}))" "$GOBLINT" "$input" "$params" $(solver_args "${solvers[0]}") \
      --set comparesolvers "\"$list\"" $([ -n "${DIFF:-}" ] && echo --enable dbg.compare_runs.diff) \
      --set goblint-dir "'$OUT/goblint-dirs/$group-$test'" "${gobopt:-}") > "$log" 2>&1
  code=$?
  rm -rf "$OUT/goblint-dirs/$group-$test"

  mapfile -t rows < <(compare_counts "$log")
  local pairs=0
  for ((i = 0; i < ${#solvers[@]}; i++)); do
    for ((j = i + 1; j < ${#solvers[@]}; j++)); do
      compared "${solvers[i]}" "${solvers[j]}" && pairs=$((pairs + 1))
    done
  done
  if [ $code -eq 124 ]; then
    status=timeout
  elif [ $code -ne 0 ] || [ ${#rows[@]} -ne $pairs ]; then
    status=error
  else
    status=ok
  fi
  for ((i = 0; i < ${#solvers[@]}; i++)); do
    for ((j = i + 1; j < ${#solvers[@]}; j++)); do
      compared "${solvers[i]}" "${solvers[j]}" || continue
      if [ $status = ok ]; then
        echo "$id,${solvers[i]},${solvers[j]},ok,${rows[k]}"
      else
        echo "$id,${solvers[i]},${solvers[j]},$status,,,,,,,,,,,,,,"
      fi
      k=$((k + 1))
    done
  done > "$OUT/rows/$group-$test.csv"
}
export -f run_test
export OUT TIMEOUT GOBLINT SVCOMP_CONF SVCOMP_PROPERTY
export SOLVER_LIST="${SOLVERS[*]}"
export gobopt="${gobopt:-}" DIFF="${DIFF:-}"

printf "%s\n" "${TESTS[@]}" | xargs -P "$JOBS" -I {} bash -c 'run_test "$@"' _ {}

rmdir "$OUT/goblint-dirs" 2>/dev/null

{
  echo "$COMPARE_HEADER"
  find "$OUT/rows" -name "*.csv" -exec cat {} + | sort
} > "$OUT/compare.csv"
rm -rf "$OUT/rows"

compare_summary
