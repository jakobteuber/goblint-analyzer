# Shared parts of compare_solvers.sh, solver_work.sh and solver_timing.sh, sourced by them.

# The work-list heuristics of td_worklist, and td_simplified_ref (no work list) as the baseline.
DEFAULT_SOLVERS="td_simplified_ref td_worklist_lifo td_worklist_fifo td_worklist_most_invalidated td_worklist_least_invalidated td_worklist_shallowest_created td_worklist_deepest_created td_worklist_cheapest_first td_worklist_costliest_first td_worklist_destabilizers_first td_worklist_destabilizers_last td_worklist_least_recently_fired td_worklist_most_recently_fired"

# Sets the array SOLVERS from $SOLVERS (default: $DEFAULT_SOLVERS) and adds the random runs:
# td_worklist_random#<seed> for each seed in $RANDOM_SEEDS (default: 1 ... $RANDOM_RUNS; RANDOM_RUNS default: 5).
# With a fixed seed, a random run is the same order in every script and every repetition.
init_solvers() {
  SOLVERS=(${SOLVERS:-$DEFAULT_SOLVERS})
  RANDOM_RUNS=${RANDOM_RUNS:-5}
  RANDOM_SEEDS=${RANDOM_SEEDS:-$(seq -s " " 1 "$RANDOM_RUNS")}
  RANDOM_RUNS=$(wc -w <<< "$RANDOM_SEEDS")
  local seed
  for seed in $RANDOM_SEEDS; do
    SOLVERS+=("td_worklist_random#$seed")
  done
}

# Prints the Goblint options for a solver as given in SOLVERS: the name before the # and,
# for td_worklist_random, the seed after it. For other solvers, the label after # only distinguishes repeated runs.
solver_args() {
  local solver=$1 name=${1%%#*} args
  args="--set solver $name"
  if [ "$name" = td_worklist_random ] && [[ $solver == *#* ]]; then
    args+=" --set solvers.td_worklist.random_seed ${solver#*#}"
  fi
  echo "$args"
}

# Sets the array TESTS from the arguments: regression test groups (default: all), directories with SV-COMP tasks (*.yml),
# other directories with C files (each *.c is a test with its PARAM line, e.g. concrat, see scripts/setup_concrat.sh),
# or single files (*.c or *.yml).
# Regression tests are discovered like update_suite.rb does: files NN-*.c, without SKIP (or kernel, if the headers are missing) in the first line.
# Also writes a one-line description of the inputs to $OUT/dataset.txt, used as the dataset name in the plots.
discover_tests() {
  local groups=("$@") group f svcomp=() regression=() cdirs=() single=0
  [ ${#groups[@]} -gt 0 ] || groups=($(ls "$ROOT/tests/regression"))
  TESTS=()
  for group in "${groups[@]}"; do
    if [ -f "$group" ] && [[ $group == *.c || $group == *.yml ]]; then
      TESTS+=("$(realpath "$group")")
      single=$((single + 1))
      continue
    fi
    if [ -d "$group" ] && compgen -G "$group/*.yml" > /dev/null; then
      for f in "$group"/*.yml; do
        TESTS+=("$(realpath "$f")")
      done
      svcomp+=("$(basename "$group")")
      continue
    fi
    if [ -d "$group" ] && compgen -G "$group/*.c" > /dev/null; then
      for f in "$group"/*.c; do
        TESTS+=("$(realpath "$f")")
      done
      cdirs+=("$(basename "$(realpath "$group")")")
      continue
    fi
    regression+=("$group")
    for f in "$ROOT"/tests/regression/"$group"/[0-9][0-9]-*.c; do
      [ -e "$f" ] || continue
      first=$(head -n 1 "$f")
      [[ $first == *SKIP* ]] && continue
      [[ $first == *kernel* && ! -e "$ROOT/linux-headers" ]] && continue
      TESTS+=("$f")
    done
  done
  local desc=""
  if [ ${#regression[@]} -gt 0 ]; then
    if [ $# -eq 0 ]; then desc="regression tests"; else desc="regression tests ${regression[*]}"; fi
  fi
  [ ${#svcomp[@]} -gt 0 ] && desc="${desc:+$desc, }SV-COMP ${svcomp[*]}"
  [ ${#cdirs[@]} -gt 0 ] && desc="${desc:+$desc, }${cdirs[*]}"
  [ $single -gt 0 ] && desc="${desc:+$desc, }$single single files"
  echo "$desc (${#TESTS[@]} tests)" > "$OUT/dataset.txt"
}

# Sets group, test, id, input and params for a test file: a regression test with its PARAM line,
# or an SV-COMP task (*.yml), whose input file is analyzed with $SVCOMP_CONF, the task's data model and $SVCOMP_PROPERTY.
task_params() {
  local file=$1 arch
  group=$(basename "$(dirname "$file")")
  if [[ $file == *.yml ]]; then
    test=$(basename "$file" .yml)
    input=$(grep -oP "^input_files: *'?\K[^' ]+" "$file" | head -n 1)
    arch=32bit
    grep -q "data_model: *LP64" "$file" && arch=64bit
    params="--conf $SVCOMP_CONF --set ana.specification $SVCOMP_PROPERTY --set exp.architecture $arch"
  else
    test=$(basename "$file" .c)
    input=$(basename "$file")
    params=$(head -n 1 "$file" | grep -oP "PARAM: \K.*")
  fi
  id="$group/$test"
}

# Common settings; ROOT must be set by the script.
init_common() {
  JOBS=${JOBS:-$(nproc)}
  GOBLINT=$(realpath "${GOBLINT:-$ROOT/goblint}")
  SVCOMP_CONF=$(realpath "${SVCOMP_CONF:-$ROOT/conf/multiple-gears.json}")
  SVCOMP_PROPERTY=${SVCOMP_PROPERTY:-../properties/no-data-race.prp}
  if [ ! -x "$GOBLINT" ]; then
    echo "Goblint not found at $GOBLINT, build it with ./make.sh nat first." >&2
    exit 1
  fi
}

# Sets REPORT_SOLVERS, the solvers of work.csv and the report: as SOLVERS, but labelled runs of a solver are replaced
# by its best and worst run (e.g. td_worklist_random#best and td_worklist_random#worst); and LABELLED_RUNS, the number of
# labelled runs per solver.
init_report_solvers() {
  REPORT_SOLVERS=()
  declare -gA LABELLED_RUNS=()
  local solver
  for solver in "${SOLVERS[@]}"; do
    if [[ $solver == *#* ]]; then
      solver=${solver%%#*}
      LABELLED_RUNS[$solver]=$((${LABELLED_RUNS[$solver]:-0} + 1))
      [[ " ${REPORT_SOLVERS[*]} " == *" $solver#best "* ]] || REPORT_SOLVERS+=("$solver#best" "$solver#worst")
    else
      REPORT_SOLVERS+=("$solver")
    fi
  done
}

# Writes $OUT/work.csv from $OUT/work_runs.csv (one row per test and solver: $WORK_HEADER):
# the labelled runs of each solver and test are replaced by the best and the worst one.
work_best_worst() {
  # The whole row of the chosen run is kept, so that eval, iterate and rhs are from the same run.
  awk -F, -v OFS=, '
  NR == 1 { print; next }
  $2 !~ /#/ { print; next }
  {
    solver = $2; sub(/#.*/, "", solver); k = $1 SUBSEP solver; keys[k] = 1
    if ($3 == "ok") {
      if (!(k in best) || $6 + 0 < best_rhs[k]) { best[k] = $0; best_rhs[k] = $6 + 0 }
      if (!(k in failed) && (!(k in worst) || $6 + 0 > worst_rhs[k])) { worst[k] = $0; worst_rhs[k] = $6 + 0 }
    } else if (!(k in failed)) {
      failed[k] = $0; worst[k] = $0
    }
  }
  function emit(row, solver) { $0 = row; $2 = solver; print }
  END {
    for (k in keys) {
      split(k, p, SUBSEP)
      emit(k in best ? best[k] : failed[k], p[2] "#best")
      emit(worst[k], p[2] "#worst")
    }
  }' "$OUT/work_runs.csv" | { read -r header; echo "$header"; sort; } > "$OUT/work.csv"
  # Without labelled runs, work_runs.csv is the same as work.csv.
  cmp -s "$OUT/work.csv" "$OUT/work_runs.csv" && rm "$OUT/work_runs.csv"
}

# Writes the report on $OUT/work.csv to $OUT/report.txt and prints it. Uses REPORT_SOLVERS and LABELLED_RUNS.
# The report only uses tests on which all solvers succeeded, so that the totals are comparable.
work_report() {
{
  local solver seeds
  for solver in "${!LABELLED_RUNS[@]}"; do
    seeds=""
    [ "$solver" = td_worklist_random ] && seeds=" (seeds $RANDOM_SEEDS)"
    echo "$solver#best and $solver#worst: per test, the best and the worst of ${LABELLED_RUNS[$solver]} runs of $solver$seeds by rhs"
  done
awk -F, -v solvers="${REPORT_SOLVERS[*]}" '
BEGIN { n = split(solvers, S, " "); base = S[1]; M[1] = "rhs"; M[2] = "eval+iter" }
NR > 1 {
  tests[$1] = 1
  status[$1, $2] = $3
  ev[$1, $2] = $4; it[$1, $2] = $5; rhs[$1, $2] = $6
  if ($3 != "ok") failed[$2]++
}
# Value of metric m for test t and solver s.
function work(m, t, s) { return m == "rhs" ? rhs[t, s] : ev[t, s] + it[t, s] }
END {
  for (t in tests) {
    all_ok = 1
    for (i = 1; i <= n; i++) if (status[t, S[i]] != "ok") all_ok = 0
    if (!all_ok) continue
    common++
    for (i = 1; i <= n; i++) {
      s = S[i]
      sum_ev[s] += ev[t, s]; sum_it[s] += it[t, s]; sum_rhs[s] += rhs[t, s]
      if (i == 1) continue
      for (j = 1; j <= 2; j++) {
        m = M[j]; w = work(m, t, s); b = work(m, t, base)
        if (b > 0 && w > 0) { log_ratio[m, s] += log(w / b); ratios[m, s]++ }
        if (w < b) less[m, s]++; else if (w > b) more[m, s]++; else same[m, s]++
        d = w - b
        if (!((m, s) in max_d) || d > max_d[m, s]) { max_d[m, s] = d; max_t[m, s] = t }
        if (!((m, s) in min_d) || d < min_d[m, s]) { min_d[m, s] = d; min_t[m, s] = t }
      }
    }
  }
  printf "Tests on which all solvers succeeded: %d\n", common
  for (i = 1; i <= n; i++) if (failed[S[i]] > 0) printf "  %s failed (error/timeout) on %d test(s)\n", S[i], failed[S[i]]
  print ""
  printf "%-34s %12s %10s %12s %12s %12s %10s\n", "solver", "rhs", "vs. base", "eval", "iterate", "eval+iter", "vs. base"
  for (i = 1; i <= n; i++) {
    s = S[i]
    total = sum_ev[s] + sum_it[s]; btotal = sum_ev[base] + sum_it[base]
    printf "%-34s %12d %9.1f%% %12d %12d %12d %9.1f%%\n", s, sum_rhs[s], (sum_rhs[base] > 0 ? 100 * sum_rhs[s] / sum_rhs[base] : 0), sum_ev[s], sum_it[s], total, (btotal > 0 ? 100 * total / btotal : 0)
  }
  for (j = 1; j <= 2; j++) {
    m = M[j]
    print ""
    printf "Per test, %s compared with the baseline %s:\n", m, base
    for (i = 2; i <= n; i++) {
      s = S[i]
      printf "  %s: less on %d, same on %d, more on %d tests; geometric mean of ratio %.3f\n", s, less[m, s], same[m, s], more[m, s], (ratios[m, s] > 0 ? exp(log_ratio[m, s] / ratios[m, s]) : 1)
      printf "    largest increase: %+d (%s), largest decrease: %+d (%s)\n", max_d[m, s], max_t[m, s], min_d[m, s], min_t[m, s]
    }
  }
}' "$OUT/work.csv"
} | tee "$OUT/report.txt"
}

# Whether Goblint's comparesolvers compares the two solvers (given as in SOLVERS):
# not if both are labelled runs of the same solver, as in control.ml.
compared() {
  ! [[ $1 == *#* && $2 == *#* && ${1%%#*} == "${2%%#*}" ]]
}

# Prints, for a log of Goblint's comparesolvers or compare_runs, one line per compared pair (in the order of the comparisons)
# with 14 numbers: globals, locals (equal, left, right, incomparable) and locals_ctx (also missing in right and left).
compare_counts() {
  perl -ne '
    @n = () if /Comparing GlobConstrSys precision of/;
    if (/^\[Info\] (globals|locals|locals_ctx):/) { push @n, /= (\d+)/g; print join(",", @n), "\n" if @n == 14 }
  ' "$1"
}

# Header of work_runs.csv and work.csv, and the work columns of a failed run (all empty).
# The work-list columns (logged as "solver work list: ..." by td_worklist) are empty for other solvers:
#   tasks_added   tasks added to the work list, tasks_chosen  tasks taken from it, tasks_run  of these, those whose
#   root was not stable (the others are skipped), roots  distinct roots of tasks, max_waiting  most roots waiting at once,
#   decisions  choices among at least two waiting roots, mean_waiting  roots waiting per choice,
#   order_bits  sum of log2(waiting roots) over the choices (log2 of the number of possible choice sequences, roughly).
WORK_HEADER="test,solver,status,eval,iterate,rhs,tasks_added,tasks_chosen,tasks_run,roots,max_waiting,decisions,mean_waiting,order_bits"
WORK_FAILED=",,,,,,,,,,"

# Prints the work columns of a run (eval to order_bits) from its log, nothing if it has no "solver work" line.
work_fields() {
  local work list
  work=$(grep -oP "^\[Info\] solver work: eval = \K[0-9]+, iterate = [0-9]+, rhs = [0-9]+" "$1" | head -n 1 | sed 's/, [a-z]* = /,/g')
  [ -n "$work" ] || return 0
  list=$(grep -oP "^\[Info\] solver work list: added = \K.*" "$1" | head -n 1 | sed -E 's/, [a-z ]+ = /,/g')
  echo "$work,${list:-,,,,,,,}"
}

COMPARE_HEADER="test,left,right,status,globals_equal,globals_left,globals_right,globals_incomparable,locals_equal,locals_left,locals_right,locals_incomparable,ctx_equal,ctx_left,ctx_right,ctx_incomparable,ctx_missing_in_right,ctx_missing_in_left"

# Writes the summary of $OUT/compare.csv per pair of SOLVERS to $OUT/summary.txt and prints it.
# A test counts as "left more precise" if left is more precise for at least one unknown, etc.
compare_summary() {
awk -F, -v solvers="${SOLVERS[*]}" 'NR > 1 {
  pair = $2 " vs " $3
  total[pair]++
  if ($4 != "ok") { failed[pair]++; failed_list[pair] = failed_list[pair] "\n    " $1 " (" $4 ")"; next }
  l = $6 + $10 + $14
  r = $7 + $11 + $15
  inc = $8 + $12 + $16
  miss = $17 + $18
  if (l + r + inc + miss == 0) { same[pair]++; next }
  if (l > 0) left[pair]++
  if (r > 0) right[pair]++
  if (inc > 0) incomparable[pair]++
  if (miss > 0) missing[pair]++
  diff_list[pair] = diff_list[pair] sprintf("\n    %-60s globals %s/%s/%s locals %s/%s/%s ctx %s/%s/%s missing %s/%s", $1, $6, $7, $8, $10, $11, $12, $14, $15, $16, $17, $18)
}
END {
  n = split(solvers, S, " ")
  printf "%-70s %6s %6s %9s %6s %6s %6s %6s\n", "pair (left vs right)", "tests", "failed", "identical", "left", "right", "incomp", "missing"
  for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) {
    pair = S[i] " vs " S[j]
    if (!(pair in total)) continue  # not compared (repeated runs of one solver)
    order[++m] = pair
    printf "%-70s %6d %6d %9d %6d %6d %6d %6d\n", pair, total[pair], failed[pair], same[pair], left[pair], right[pair], incomparable[pair], missing[pair]
  }
  print ""
  print "left/right: tests where that solver is more precise for at least one unknown; incomp: incomparable for at least one;"
  print "missing: contexts missing in one of the results."
  for (k = 1; k <= m; k++) {
    pair = order[k]
    if (diff_list[pair] == "" && failed_list[pair] == "") continue
    print ""
    print pair ":"
    if (diff_list[pair] != "") print "  differing tests (left/right/incomparable per category; missing in right/left):" diff_list[pair]
    if (failed_list[pair] != "") print "  failed tests:" failed_list[pair]
  }
}' "$OUT/compare.csv" | tee "$OUT/summary.txt"
}

export -f solver_args task_params compared compare_counts work_fields
export WORK_FAILED
