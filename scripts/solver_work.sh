#!/usr/bin/env bash
# Report how much work solvers do on the regression tests, measured by the number of calls to eval and iterate
# and the number of right-hand side evaluations
# (logged as "solver work: eval = ..., iterate = ..., rhs = ..." by td_simplified_ref, td_worklist and td_parallel_base).
# scripts/solver_runs.sh does the same and also compares the precision (as compare_solvers.sh) with the same runs.
# Right-hand side evaluations are the most comparable between solvers: td_simplified_ref also calls iterate on stable unknowns,
# where it returns immediately, while the other solvers only iterate unstable ones.
#
# Usage: ./scripts/solver_work.sh [group | task-directory | c-directory | file ...]
#   group:          regression test group directories to restrict to, e.g. 04-mutex (default: all of tests/regression)
#   task-directory: a directory with SV-COMP task definitions (*.yml), e.g. sv-benchmarks/c/pthread.
#                   Each task is run with $SVCOMP_CONF, the task's data model and the property $SVCOMP_PROPERTY.
#                   The SV-COMP 2023 concurrency tasks can be downloaded (into the gitignored sv-benchmarks/) with:
#                     git clone --depth 1 --branch svcomp23 --filter=blob:none --sparse \
#                       https://gitlab.com/sosy-lab/benchmarking/sv-benchmarks.git sv-benchmarks
#                     git -C sv-benchmarks sparse-checkout set c/properties c/pthread c/pthread-atomic c/pthread-ext \
#                       c/pthread-wmm c/pthread-lit c/ldv-races c/ldv-linux-3.14-races c/pthread-complex \
#                       c/pthread-driver-races c/pthread-C-DAC c/pthread-divine c/pthread-nondet c/goblint-regression \
#                       c/weaver c/pthread-deagle
#   c-directory:    a directory with C files, each analyzed with its PARAM line, e.g. concrat (see scripts/setup_concrat.sh)
#   file:           a single C file (with its PARAM line) or SV-COMP task (*.yml)
#
# Environment variables:
#   SOLVERS  solvers to run (from those above), the first one is the baseline of the report
#            (default: DEFAULT_SOLVERS in scripts/solver_lib.sh)
#            A solver can be given several times with a label after #, to run it repeatedly; for td_worklist_random,
#            the label is the seed. Per test, these runs are aggregated into the best and the worst one by rhs
#            (e.g. td_worklist_random#best and td_worklist_random#worst), which are reported as if they were solvers:
#            they show how much can be gained or lost by the order alone, and become more pronounced with more runs.
#            The worst run of a test is a failed one (timeout, error) if any run failed, the best one only if all failed.
#   RANDOM_RUNS   number of random orders: td_worklist_random#1 ... are added to SOLVERS (default: 5)
#   RANDOM_SEEDS  the seeds of the random orders instead (default: 1 ... RANDOM_RUNS)
#   JOBS     number of parallel Goblint runs (default: nproc)
#   TIMEOUT  seconds per run, i.e. per test and solver (default: 120)
#   OUT      output directory (default: tests/suite_result/solver_work)
#   gobopt   extra Goblint options, appended after the test's PARAM
#   GOBLINT  Goblint binary (default: ./goblint)
#   SVCOMP_CONF      configuration for SV-COMP tasks (default: conf/multiple-gears.json, the configuration of Kocal et al., see scripts/setup_concrat.sh;
#                    conf/svcomp23.json was the default before)
#   SVCOMP_PROPERTY  property file for SV-COMP tasks, relative to the task directory (default: ../properties/no-data-race.prp)
#   REPORT_ONLY      if set, run nothing: only rewrite $OUT/report.txt from the existing $OUT/work.csv, e.g. after adding the
#                    rows of further solvers or to change the baseline (the first of SOLVERS). SOLVERS must name the solvers
#                    of work.csv, with RANDOM_RUNS/RANDOM_SEEDS as in the run.
#
# Output:
#   $OUT/work.csv     one row per test and solver: status (ok, timeout, error), eval and iterate calls, right-hand side evaluations;
#                     with the labelled runs replaced by their best and worst run
#   $OUT/work_runs.csv  as work.csv, but with every labelled run, if there were any
#   $OUT/report.txt   totals per solver and the comparison with the baseline, also printed at the end
#   $OUT/dataset.txt  description of the inputs, for the plots
#   $OUT/logs/        Goblint's output per test and solver

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
source "$ROOT/scripts/solver_lib.sh"
init_solvers
init_common
init_report_solvers
TIMEOUT=${TIMEOUT:-120}
OUT=$(realpath -m "${OUT:-$ROOT/tests/suite_result/solver_work}")

if [ -z "${REPORT_ONLY:-}" ]; then
rm -rf "$OUT"
mkdir -p "$OUT/logs" "$OUT/rows" "$OUT/goblint-dirs"
discover_tests "$@"

echo "Running ${#SOLVERS[@]} solver(s) on ${#TESTS[@]} tests with $JOBS jobs, results in $OUT"

# Runs one test with one solver and writes one CSV row.
# Arguments: test file, solver
run_one() {
  local file=$1 solver=$2
  local log status work
  task_params "$file"
  log="$OUT/logs/$group-$test.$solver.log"

  # PARAMs may refer to files relative to the test, so run in the test's directory (as update_suite.rb does).
  (cd "$(dirname "$file")" &&
    eval timeout "$TIMEOUT" "$GOBLINT" "$input" "$params" \
      $(solver_args "$solver") \
      --set goblint-dir "'$OUT/goblint-dirs/$group-$test.$solver'" "${gobopt:-}") > "$log" 2>&1
  local exit_code=$?
  rm -rf "$OUT/goblint-dirs/$group-$test.$solver"

  work=$(work_fields "$log")
  if [ $exit_code -eq 124 ]; then
    status=timeout
  elif [ $exit_code -ne 0 ] || [ -z "$work" ]; then
    status=error
  else
    status=ok
  fi
  [ $status = ok ] || work=$WORK_FAILED
  echo "$id,$solver,$status,$work" > "$OUT/rows/$group-$test.$solver.csv"
}
export -f run_one
export OUT TIMEOUT GOBLINT SVCOMP_CONF SVCOMP_PROPERTY
export gobopt="${gobopt:-}"

for f in "${TESTS[@]}"; do
  for solver in "${SOLVERS[@]}"; do
    echo "$f $solver"
  done
done | xargs -P "$JOBS" -L 1 bash -c 'run_one "$@"' _

rmdir "$OUT/goblint-dirs" 2>/dev/null

{
  echo "$WORK_HEADER"
  find "$OUT/rows" -name "*.csv" -exec cat {} + | sort
} > "$OUT/work_runs.csv"
rm -rf "$OUT/rows"

work_best_worst

fi

work_report
