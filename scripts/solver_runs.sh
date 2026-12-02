#!/usr/bin/env bash
# Measure the work of solvers and compare their precision with one Goblint run per test and solver:
# the results of solver_work.sh and compare_solvers.sh together, with every analysis done only once.
# First, every test is run with every solver, saving the result (save_run). Then the saved results are compared
# (compare_runs, with the same counts as comparesolvers in compare_solvers.sh): one Goblint run per test and solver
# compares that solver's result with those of the solvers after it in SOLVERS, so that the comparisons of a test run in
# parallel too. The saved results of a test are deleted after its comparisons.
# Compared with compare_solvers.sh, which solves with all solvers in one process:
#   - only one result is in memory per run (and two in a comparison), not one per solver,
#   - the solvers of a test run in parallel, so that the wall time is not bounded by the sum over the solvers of the
#     largest test,
#   - each run has its own timeout, and a failed run only fails the pairs it is part of,
#   - repeated runs (e.g. the random orders) can be compared with only some of the solvers (COMPARE_LABELLED_WITH):
#     a comparison takes a fraction of a run (e.g. a quarter on Concrat's wrk), and their number grows with
#     the number of repeated runs times the number of solvers.
# Saved results cannot be compared if they contain Apron values (e.g. octagon, which the autotuner of the svcomp*
# configurations can enable), which cannot be marshalled. conf/multiple-gears.json does not use Apron.
#
# Usage: ./scripts/solver_runs.sh [group | task-directory | c-directory | file ...]
#   with the inputs as for solver_work.sh and compare_solvers.sh (default: all regression tests).
#
# Environment variables:
#   SOLVERS, RANDOM_RUNS, RANDOM_SEEDS  as for solver_work.sh (the first solver is the baseline of the report)
#   COMPARE_LABELLED_WITH  the solvers that repeated runs (solver#label) are compared with, e.g. "td_worklist_fifo td_simplified_ref"
#            (default: all). The other solvers are always compared pairwise, repeated runs of one solver never with each other.
#   JOBS     number of parallel Goblint runs (default: nproc).
#            On a laptop CPU with few performance cores, fewer jobs can be faster (more runs per hour).
#   TIMEOUT  seconds per run, i.e. per test and solver (default: 120)
#   COMPARE_TIMEOUT  seconds per comparison run, i.e. of one solver with all after it (default: 4 * TIMEOUT)
#   MEMORY_LIMIT  if set (e.g. 4G), each Goblint run gets at most this much memory (and no swap), in a systemd user scope;
#            a run that exceeds it is killed and counts as an error (exit 137 or 143 in resources.csv, without memory).
#            Without it, a run that takes all memory can bring down the whole benchmark (or the machine).
#   KEEP_RUNS  if set, keep the saved results in $OUT/saved (they can be large, e.g. 25 MB per run of Concrat's wrk)
#   DIFF     if set, the comparison logs also contain the values of the differing unknowns (see compare_solvers.sh)
#   OUT      output directory (default: tests/suite_result/solver_runs)
#   gobopt, GOBLINT, SVCOMP_CONF, SVCOMP_PROPERTY  as for solver_work.sh
#   ORDER    "size" (default): the largest tests (by file size) are started first, so that they do not run alone at the end;
#            "given": in the order of the arguments, e.g. the slowest first if known (file size is only a rough proxy).
#
# Output in $OUT: as of solver_work.sh (work.csv, work_runs.csv, report.txt) and of compare_solvers.sh
# (compare.csv, summary.txt; a pair's status is that of its failed run, if one failed, else that of the comparison),
# dataset.txt, and
#   resources.csv  one row per test and solver, and per test and comparison (solver "compare:<left solver>"):
#                  status, exit code, wall time in seconds and maximum resident memory in KB.
#                  The wall times are of parallel runs: use solver_timing.sh for timing.
#   logs/          Goblint's output per test and solver (<test>.<solver>.log) and comparison (<test>.compare.<solver>.log)
# If the script is interrupted, the rows written so far are in $OUT/rows; ASSEMBLE_ONLY=1 (with the same SOLVERS etc.)
# writes the output files from them.

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
source "$ROOT/scripts/solver_lib.sh"
init_solvers
init_common
init_report_solvers
TIMEOUT=${TIMEOUT:-120}
COMPARE_TIMEOUT=${COMPARE_TIMEOUT:-$((4 * TIMEOUT))}
OUT=$(realpath -m "${OUT:-$ROOT/tests/suite_result/solver_runs}")

# Prints the command prefix that limits the memory of a run to $MEMORY_LIMIT, if set.
memory_limit() {
  [ -n "${MEMORY_LIMIT:-}" ] && echo "systemd-run --user --scope --quiet -p MemoryMax=$MEMORY_LIMIT -p MemorySwapMax=0 --"
}

# Runs Goblint in the test's directory (PARAMs may refer to files relative to the test, as in update_suite.rb),
# with timeout and memory limit, and writes "exit code,seconds,max. resident KB" to the file given.
# Arguments: test file, timeout, file for the resources, Goblint arguments (evaluated, as the PARAMs need)
measured() {
  local file=$1 timeout=$2 resources=$3 code start rss
  shift 3
  start=$(date +%s.%N)
  (cd "$(dirname "$file")" &&
    eval $(memory_limit) /usr/bin/time -f "%M" -o "'$resources.time'" timeout "$timeout" "$GOBLINT" "$@")
  code=$?
  # The time is measured here, so that it is also known if the memory limit killed /usr/bin/time with the run.
  # GNU time prepends a line if the command failed, the last line is the format.
  rss=$(tail -n 1 "$resources.time" 2>/dev/null | grep -E '^[0-9]+$')
  echo "$code,$(awk -v s="$start" -v e="$(date +%s.%N)" 'BEGIN { printf "%.2f", e - s }'),${rss:-}" > "$resources"
  rm -f "$resources.time"
  return $code
}

# Status of a run from its exit code: ok, timeout or error.
run_status() {
  if [ "$1" -eq 124 ]; then echo timeout; elif [ "$1" -ne 0 ]; then echo error; else echo ok; fi
}

# Whether the pair of solvers (in the order of SOLVERS) is compared.
wanted() {
  compared "$1" "$2" || return 1
  [[ $1 == *#* && $2 == *#* ]] && return 1
  [ -z "${COMPARE_LABELLED_WITH:-}" ] && return 0
  local other
  if [[ $1 == *#* ]]; then other=$2; elif [[ $2 == *#* ]]; then other=$1; else return 0; fi
  [[ " $COMPARE_LABELLED_WITH " == *" $other "* ]]
}

# Runs one test with one solver, saving the result, and writes its rows.
# Arguments: test file, solver
run_one() {
  local file=$1 solver=$2
  local log saved status work code
  task_params "$file"
  log="$OUT/logs/$group-$test.$solver.log"
  saved="$OUT/saved/$group-$test"
  mkdir -p "$saved"

  measured "$file" "$TIMEOUT" "$saved/$solver.resources" "$input" "$params" $(solver_args "$solver") \
    --set save_run "'$saved/$solver'" \
    --set goblint-dir "'$OUT/goblint-dirs/$group-$test.$solver'" "${gobopt:-}" > "$log" 2>&1
  code=$?
  rm -rf "$OUT/goblint-dirs/$group-$test.$solver"

  work=$(work_fields "$log")
  status=$(run_status $code)
  if [ $status = ok ] && { [ -z "$work" ] || [ ! -e "$saved/$solver/solver.marshalled" ]; }; then
    status=error
  fi
  if [ $status != ok ]; then
    work=$WORK_FAILED
    rm -rf "${saved:?}/$solver"
  fi
  echo "$id,$solver,$status,$work" > "$OUT/rows/work/$group-$test.$solver.csv"
  echo "$id,$solver,$status,$(cat "$saved/$solver.resources")" > "$OUT/rows/resources/$group-$test.$solver.csv"
  rm -f "$saved/$solver.resources"
}

# Compares the saved result of one solver of a test with those of the solvers after it in SOLVERS (the wanted pairs),
# and writes one row per pair. The last comparison of a test deletes its saved results.
# Arguments: test file, index of the solver in SOLVERS
compare_one() {
  local file=$1 i=$2
  local saved log solvers left right=() j k=0 rows=() list code status compare_status=ok done
  task_params "$file"
  saved="$OUT/saved/$group-$test"
  read -ra solvers <<< "$SOLVER_LIST"
  left=${solvers[i]}
  log="$OUT/logs/$group-$test.compare.$left.log"
  run_status_of() { cut -d, -f3 "$OUT/rows/work/$group-$test.$1.csv"; }

  if [ "$(run_status_of "$left")" = ok ]; then
    for ((j = i + 1; j < ${#solvers[@]}; j++)); do
      wanted "$left" "${solvers[j]}" && [ "$(run_status_of "${solvers[j]}")" = ok ] && right+=("${solvers[j]}")
    done
  fi
  if [ ${#right[@]} -gt 0 ]; then
    list=$(printf "'$saved/%s'," "$left" "${right[@]}")
    list="[${list%,}]"
    measured "$file" "$COMPARE_TIMEOUT" "$saved/compare.$left.resources" "$input" "$params" \
      --set compare_runs "\"$list\"" --enable dbg.compare_runs.first \
      --enable dbg.compare_runs.globsys --disable dbg.compare_runs.eqsys \
      $([ -n "${DIFF:-}" ] && echo --enable dbg.compare_runs.diff) \
      --set goblint-dir "'$OUT/goblint-dirs/$group-$test.compare.$left'" "${gobopt:-}" > "$log" 2>&1
    code=$?
    rm -rf "$OUT/goblint-dirs/$group-$test.compare.$left"
    mapfile -t rows < <(compare_counts "$log")
    compare_status=$(run_status $code)
    [ $compare_status = ok ] && [ ${#rows[@]} -ne ${#right[@]} ] && compare_status=error
    echo "$id,compare:$left,$compare_status,$(cat "$saved/compare.$left.resources")" > "$OUT/rows/resources/$group-$test.compare.$left.csv"
    rm -f "$saved/compare.$left.resources"
  fi

  for ((j = i + 1; j < ${#solvers[@]}; j++)); do
    wanted "$left" "${solvers[j]}" || continue
    local a b
    a=$(run_status_of "$left"); b=$(run_status_of "${solvers[j]}")
    if [ "$a" = timeout ] || [ "$b" = timeout ]; then
      status=timeout
    elif [ "$a" != ok ] || [ "$b" != ok ]; then
      status=error
    else
      status=$compare_status
    fi
    if [ $status = ok ]; then
      echo "$id,$left,${solvers[j]},ok,${rows[k]}"
    else
      echo "$id,$left,${solvers[j]},$status,,,,,,,,,,,,,,"
    fi
    # rows has one line per compared pair of successful runs.
    [ "$a" = ok ] && [ "$b" = ok ] && k=$((k + 1))
  done > "$OUT/rows/compare/$group-$test.$left.csv"

  # Count the finished comparisons of the test; the last one deletes the saved results.
  done=$(flock "$saved.lock" bash -c 'n=$(($(cat "$1" 2>/dev/null || echo 0) + 1)); echo $n > "$1"; echo $n' _ "$saved.count")
  if [ "$done" -eq "$N_SOLVERS" ]; then
    rm -f "$saved.lock" "$saved.count"
    [ -n "${KEEP_RUNS:-}" ] || rm -rf "$saved"
  fi
}
export -f run_one compare_one measured memory_limit run_status wanted
export OUT TIMEOUT COMPARE_TIMEOUT GOBLINT SVCOMP_CONF SVCOMP_PROPERTY
export SOLVER_LIST="${SOLVERS[*]}" N_SOLVERS=${#SOLVERS[@]}
export gobopt="${gobopt:-}" DIFF="${DIFF:-}" MEMORY_LIMIT="${MEMORY_LIMIT:-}" KEEP_RUNS="${KEEP_RUNS:-}"
export COMPARE_LABELLED_WITH="${COMPARE_LABELLED_WITH:-}"

if [ -z "${ASSEMBLE_ONLY:-}" ]; then
  rm -rf "$OUT"
  mkdir -p "$OUT/logs" "$OUT/rows/work" "$OUT/rows/resources" "$OUT/rows/compare" "$OUT/saved" "$OUT/goblint-dirs"
  discover_tests "$@"
  # Largest first, unless ORDER=given.
  if [ "${ORDER:-size}" != given ]; then
    mapfile -t TESTS < <(for f in "${TESTS[@]}"; do echo "$(stat -c %s "$f") $f"; done | sort -rn | cut -d " " -f 2-)
  fi

  echo "Running ${#SOLVERS[@]} solver(s) on ${#TESTS[@]} tests with $JOBS jobs, results in $OUT"
  for f in "${TESTS[@]}"; do
    for solver in "${SOLVERS[@]}"; do
      echo "$f $solver"
    done
  done | xargs -P "$JOBS" -L 1 bash -c 'run_one "$@"' _

  echo "Comparing the results"
  for f in "${TESTS[@]}"; do
    for ((i = 0; i < ${#SOLVERS[@]}; i++)); do
      echo "$f $i"
    done
  done | xargs -P "$JOBS" -L 1 bash -c 'compare_one "$@"' _

  rmdir "$OUT/goblint-dirs" 2>/dev/null
  [ -n "$KEEP_RUNS" ] || rmdir "$OUT/saved" 2>/dev/null
fi

{
  echo "$WORK_HEADER"
  find "$OUT/rows/work" -name "*.csv" -exec cat {} + | sort
} > "$OUT/work_runs.csv"
{
  echo "test,solver,status,exit,seconds,max_rss_kb"
  find "$OUT/rows/resources" -name "*.csv" -exec cat {} + | sort
} > "$OUT/resources.csv"
{
  echo "$COMPARE_HEADER"
  find "$OUT/rows/compare" -name "*.csv" -exec cat {} + | sort
} > "$OUT/compare.csv"
[ -n "${ASSEMBLE_ONLY:-}" ] || rm -rf "$OUT/rows"

work_best_worst
work_report
echo
compare_summary
