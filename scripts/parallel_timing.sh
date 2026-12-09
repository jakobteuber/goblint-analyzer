#!/usr/bin/env bash
# Measure the speedup of the parallel solvers: the wall time of the solve with 1 domain and with several domains,
# each configuration pinned to its own CPUs.
#
# Configurations are written solver@domains. By default, for each heuristic h in $HEURISTICS:
#   td_worklist_<h>@1                       the sequential work-list solver (baseline)
#   td_worklist_parallel_<h>@1, @d          the parallel work-list solver, for each d in $DOMAINS
# and td_parallel_base@1, @d (Kocal et al., immediate approach) as the reference.
# A configuration with d domains runs on the first d CPUs of $CPUS (taskset), so 1 domain runs on one core and
# d domains on d cores. All runs use the OCaml 5 build with domainslib (see ./make.sh setup_ocaml5 / ocaml5).
#
# Selection (as Kocal et al.): each input is first solved once with $SELECT_SOLVER (default td_simplified, the
# unmodified TD of their artifact) on the first CPU. Only inputs where it succeeds and the solve takes at least
# $SELECT_MIN seconds (default 5) are measured; inputs where it times out are left out, too.
#
# Measurement: $RUNS rounds; in each round, every selected input is run with every configuration, in a random order
# that differs between rounds (seeded with $SEED), so that slow drifts of the machine (temperature, background load)
# affect all configurations alike. Times are those of the "solve" timing section (the solver without the postsolver),
# printed with dbg.timing.enabled: wall time of the solve, and CPU time of the whole process during the solve
# (Unix.times, i.e. summed over all domains). With several domains, the order of the tasks differs between runs, and
# so does the amount of work: rhs (right-hand side evaluations) is recorded for each run, to tell speedup from less work.
#
# For reliable times, see the setup (turbo off, performance governor, CPUs reserved for the benchmark) in
# the comments at the end of this script. The state of the machine is written to $OUT/machine.txt and checked.
#
# Usage: ./scripts/parallel_timing.sh input ...
#   input: as for scripts/solver_timing.sh: C files with a PARAM line (e.g. concrat/*.c), directories of them,
#          or SV-COMP task definitions (*.yml, run with $SVCOMP_CONF, default conf/multiple-gears.json).
#
# Environment variables:
#   HEURISTICS  work-list heuristics (default: fifo), e.g. "fifo lifo least_recently_fired"
#   DOMAINS     domain counts besides 1 (default: 4), e.g. "2 4"
#   CONFIGS     the configurations instead of the default ones, e.g. "td_worklist_fifo@1 td_worklist_parallel_fifo@4"
#   CPUS        CPUs to run on, in the order they are used (default: 4-7, one cluster of E-cores on the i5-1235U)
#   RUNS        rounds (default: 10)
#   TIMEOUT     seconds per run (default: 1200, as Kocal et al.)
#   SELECT_SOLVER, SELECT_MIN  see Selection (defaults: td_simplified, 5)
#   SELECT=0    measure all inputs, without selection
#   SELECT_FROM a selection.csv of an earlier run: use its selected inputs (in the given order), without selection
#   SEED        seed of the random order of the configurations (default: 1)
#   DEADLINE    a time as understood by date -d, e.g. 08:00 (if it has already passed today, the next day's is meant):
#               a round is only started if it can be expected to end before (judging by the previous round), and no
#               run is started after it. Whole rounds keep the configurations comparable. The report is written anyway.
#   PRIORITY    with DEADLINE: groups of configurations, in order of interest, e.g. "a@4,b@4 c@4" (a group's
#               configurations are joined by commas). A round that cannot be expected to end before the deadline is
#               then run partially instead of not at all: group by group, each on all inputs (its configurations in a
#               random order per input), a group only if it can be expected to end before the deadline (judging by
#               its process wall times in round 1); groups that do not fit are skipped. No round follows it.
#   REPORT_ONLY=1  only print the report of the timing.csv in $OUT, e.g. after an interrupted run
#   OUT         output directory (default: tests/suite_result/parallel_timing)
#   GOBLINT     Goblint binary (default: ./goblint-ocaml5)
#   gobopt      extra Goblint options
#   OCAMLRUNPARAM  passed on as is; keep it the same for all runs that are compared (it is recorded in machine.txt)
#
# Output:
#   $OUT/machine.txt    state of the machine and of the build at the start
#   $OUT/selection.csv  input, status, solve wall time of $SELECT_SOLVER, selected (yes/no)
#   $OUT/timing.csv     input, config, solver, domains, cpus, round, status, solve cputime, solve walltime, rhs,
#                       process walltime, max RSS in KB. status: ok, timeout, killed (by the memory limit),
#                       verify (fixpoint not reached) or error
#   $OUT/report.txt     per input and configuration: runs, median wall time with quartiles, median CPU time,
#                       CPU/wall (effective parallelism), median rhs, wall time per 1000 rhs, and the speedups
#                       relative to the same solver with 1 domain and to the baseline; at the end the geometric
#                       means over the inputs on which both succeeded; also printed
#   $OUT/logs/          Goblint's output per input, configuration and round

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
source "$ROOT/scripts/solver_lib.sh"
GOBLINT=${GOBLINT:-$ROOT/goblint-ocaml5}
init_common
HEURISTICS=${HEURISTICS:-fifo}
DOMAINS=${DOMAINS:-4}
CPUS=${CPUS:-4-7}
RUNS=${RUNS:-10}
TIMEOUT=${TIMEOUT:-1200}
SELECT_SOLVER=${SELECT_SOLVER:-td_simplified}
SELECT_MIN=${SELECT_MIN:-5}
SELECT=${SELECT:-1}
SELECT_FROM=${SELECT_FROM:-}
SEED=${SEED:-1}
DEADLINE=${DEADLINE:-}
PRIORITY=${PRIORITY:-}
REPORT_ONLY=${REPORT_ONLY:-}
OUT=$(realpath -m "${OUT:-$ROOT/tests/suite_result/parallel_timing}")

DEADLINE_EPOCH=
if [ -n "$DEADLINE" ]; then
  DEADLINE_EPOCH=$(date -d "$DEADLINE" +%s) || { echo "Cannot parse DEADLINE=$DEADLINE" >&2; exit 1; }
  [ "$DEADLINE_EPOCH" -gt "$(date +%s)" ] || DEADLINE_EPOCH=$(date -d "$DEADLINE tomorrow" +%s)
  echo "Deadline: $(date -d "@$DEADLINE_EPOCH")"
fi

if [ $# -eq 0 ] && [ -z "$SELECT_FROM" ] && [ -z "$REPORT_ONLY" ]; then
  echo "Usage: $0 input ..." >&2
  exit 1
fi

# The CPUs as an array, ranges expanded.
CPU_LIST=()
for part in ${CPUS//,/ }; do
  if [[ $part == *-* ]]; then
    CPU_LIST+=($(seq "${part%-*}" "${part#*-}"))
  else
    CPU_LIST+=("$part")
  fi
done

# The first n CPUs, comma-separated.
cpus_for() {
  local n=$1
  if [ "$n" -gt ${#CPU_LIST[@]} ]; then
    echo "$n domains, but only ${#CPU_LIST[@]} CPUs in CPUS=$CPUS" >&2
    exit 1
  fi
  local IFS=,
  echo "${CPU_LIST[*]:0:$n}"
}

if [ -n "${CONFIGS:-}" ]; then
  CONFIG_LIST=($CONFIGS)
else
  CONFIG_LIST=()
  for h in $HEURISTICS; do
    CONFIG_LIST+=("td_worklist_$h@1" "td_worklist_parallel_$h@1")
    for d in $DOMAINS; do CONFIG_LIST+=("td_worklist_parallel_$h@$d"); done
  done
  CONFIG_LIST+=("td_parallel_base@1")
  for d in $DOMAINS; do CONFIG_LIST+=("td_parallel_base@$d"); done
fi
for config in "${CONFIG_LIST[@]}"; do
  [[ $config == *@* ]] || { echo "Configuration $config is not of the form solver@domains" >&2; exit 1; }
  cpus_for "${config#*@}" > /dev/null || exit 1
done
BASE=${CONFIG_LIST[0]}
for config in ${PRIORITY//,/ }; do
  [[ " ${CONFIG_LIST[*]} " == *" $config "* ]] || { echo "PRIORITY: $config is not one of the configurations" >&2; exit 1; }
done

# Prints the report of $OUT/timing.csv and writes it to $OUT/report.txt.
# Medians and quartiles are robust against single slow runs.
report() {
awk -F, -v configs="${CONFIG_LIST[*]}" -v base="$BASE" '
BEGIN { n = split(configs, C, " ") }
NR > 1 {
  if (!($1 in seen)) { seen[$1] = 1; inputs[++m] = $1 }
  if ($7 == "ok") { k = ++cnt[$1, $2]; w[$1, $2, k] = $9; c[$1, $2, k] = $8; r[$1, $2, k] = $10 }
  else bad[$1, $2] = bad[$1, $2] " " $7
}
# Sorts a[1..k] in place.
function sort(a, k,   x, y, tmp) {
  for (x = 2; x <= k; x++) for (y = x; y > 1 && a[y - 1] > a[y]; y--) { tmp = a[y]; a[y] = a[y - 1]; a[y - 1] = tmp }
}
# Quantile q (0..1) of the sorted a[1..k], linearly interpolated.
function quantile(a, k, q,   p, i) {
  if (k == 0) return ""
  p = 1 + (k - 1) * q; i = int(p)
  return i >= k ? a[k] : a[i] + (p - i) * (a[i + 1] - a[i])
}
# Sets the quartiles of field f (w, c or r) of input i and config s in Q1, MED, Q3.
function stats(f, i, s,   a, j, k) {
  k = cnt[i, s]
  for (j = 1; j <= k; j++) a[j] = (f == "w" ? w[i, s, j] : f == "c" ? c[i, s, j] : r[i, s, j])
  sort(a, k)
  Q1 = quantile(a, k, 0.25); MED = quantile(a, k, 0.5); Q3 = quantile(a, k, 0.75)
}
END {
  for (j = 1; j <= m; j++) {
    i = inputs[j]
    print i
    printf "  %-38s %4s %9s %19s %9s %6s %10s %10s %8s %8s\n", "config", "runs", "wall", "(q1 .. q3)", "cpu", "cpu/w", "rhs", "s/1000rhs", "vs. @1", "vs. base"
    for (k = 1; k <= n; k++) {
      s = C[k]
      if (!cnt[i, s]) { printf "  %-38s %4d failed:%s\n", s, 0, bad[i, s]; continue }
      stats("w", i, s); mw = MED; q1 = Q1; q3 = Q3; med_w[i, s] = mw
      stats("c", i, s); mc = MED
      stats("r", i, s); mr = MED
      one = s; sub(/@[0-9]+$/, "@1", one)
      printf "  %-38s %4d %8.2fs (%7.2fs ..%7.2fs) %8.2fs %6.2f %10s %10s", s, cnt[i, s], mw, q1, q3, mc, (mw > 0 ? mc / mw : 0), mr, (mr > 0 ? sprintf("%.4f", 1000 * mw / mr) : "")
      printf " %8s", (one != s && cnt[i, one]) ? sprintf("%.2fx", med_w[i, one] / mw) : ""
      printf " %8s", (s != base && cnt[i, base]) ? sprintf("%.2fx", med_w[i, base] / mw) : ""
      if (bad[i, s] != "") printf "  (not ok:%s)", bad[i, s]
      print ""
    }
    print ""
  }
  # Geometric means of the speedups over the inputs where both configurations succeeded.
  print "Geometric mean of speedups (median wall times), over the inputs where both succeeded:"
  for (k = 1; k <= n; k++) {
    s = C[k]
    one = s; sub(/@[0-9]+$/, "@1", one)
    for (t = 1; t <= 2; t++) {
      ref = (t == 1 ? one : base)
      if (ref == s) continue
      sum = 0; num = 0
      for (j = 1; j <= m; j++) {
        i = inputs[j]
        if (med_w[i, s] > 0 && med_w[i, ref] > 0) { sum += log(med_w[i, ref] / med_w[i, s]); num++ }
      }
      if (num > 0) printf "  %-38s vs. %-34s %.2fx  (%d inputs)\n", s, ref, exp(sum / num), num
    }
  }
}' "$OUT/timing.csv" | tee "$OUT/report.txt"
}

if [ -n "$REPORT_ONLY" ]; then
  report
  exit 0
fi

# The CPUs must be usable by this process (e.g. inside the reserved slice, see the end of this script).
if ! taskset -c "$(cpus_for ${#CPU_LIST[@]})" true 2> /dev/null; then
  echo "Cannot run on CPUs $CPUS (allowed here: $(grep -oP 'Cpus_allowed_list:\s*\K.*' /proc/self/status))." >&2
  exit 1
fi

rm -rf "$OUT"
mkdir -p "$OUT/logs"

# State of the machine. Warnings are printed and kept in machine.txt.
check_machine() {
  local warn=() cpu gov epp version
  {
    echo "date: $(date -Iseconds)"
    echo "kernel: $(uname -r)"
    echo "cpu: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | sed 's/^ //')"
    echo "CPUS: $CPUS (${CPU_LIST[*]})"
    echo "allowed CPUs of this process: $(grep -oP 'Cpus_allowed_list:\s*\K.*' /proc/self/status)"
    echo "no_turbo: $(cat /sys/devices/system/cpu/intel_pstate/no_turbo 2> /dev/null || echo '?')"
    echo "platform_profile: $(cat /sys/firmware/acpi/platform_profile 2> /dev/null || echo '?')"
    echo "on AC: $(cat /sys/class/power_supply/A*/online 2> /dev/null | head -n 1 || echo '?')"
    for cpu in "${CPU_LIST[@]}"; do
      echo "cpu$cpu: governor $(cat /sys/devices/system/cpu/cpu$cpu/cpufreq/scaling_governor 2> /dev/null)," \
        "epp $(cat /sys/devices/system/cpu/cpu$cpu/cpufreq/energy_performance_preference 2> /dev/null)," \
        "min $(cat /sys/devices/system/cpu/cpu$cpu/cpufreq/scaling_min_freq 2> /dev/null)," \
        "max $(cat /sys/devices/system/cpu/cpu$cpu/cpufreq/scaling_max_freq 2> /dev/null) kHz"
    done
    echo "load average: $(cut -d' ' -f1-3 /proc/loadavg)"
    echo "OCAMLRUNPARAM: ${OCAMLRUNPARAM:-}"
    echo "GOBLINT: $GOBLINT"
    "$GOBLINT" --version 2>&1 | sed 's/^/  /'
    echo "git: $(git -C "$ROOT" describe --all --long --dirty 2> /dev/null)"
    echo "configs: ${CONFIG_LIST[*]}"
    echo "PRIORITY: $PRIORITY"
    echo "RUNS=$RUNS TIMEOUT=$TIMEOUT SELECT=$SELECT SELECT_SOLVER=$SELECT_SOLVER SELECT_MIN=$SELECT_MIN SEED=$SEED gobopt=${gobopt:-}"
  } > "$OUT/machine.txt"
  version=$("$GOBLINT" --version 2>&1 | grep -oP 'OCaml version:\s*\K[0-9]+')
  [ "$version" = 5 ] || warn+=("$GOBLINT is not an OCaml 5 build (no domainslib): several domains would run sequentially")
  [ "$(cat /sys/devices/system/cpu/intel_pstate/no_turbo 2> /dev/null)" = 1 ] || warn+=("turbo is on: clock rates vary with load and temperature")
  for cpu in "${CPU_LIST[@]}"; do
    gov=$(cat /sys/devices/system/cpu/cpu$cpu/cpufreq/scaling_governor 2> /dev/null)
    [ "$gov" = performance ] || { warn+=("governor of cpu$cpu is '$gov', not performance: clock rate may drop between runs"); break; }
  done
  awk '{ exit !($1 > 1.0) }' /proc/loadavg && warn+=("load average $(cut -d' ' -f1 /proc/loadavg) > 1: other processes are running")
  [ "$(cat /sys/class/power_supply/A*/online 2> /dev/null | head -n 1)" = 0 ] && warn+=("on battery")
  for w in "${warn[@]}"; do
    echo "warning: $w" | tee -a "$OUT/machine.txt" >&2
  done
}
check_machine

# Runs Goblint on $file (see task_params) with solver $1 and $2 domains, writes the log to $3 and sets
# status, cputime, walltime, rhs, process_wall, max_rss.
run_goblint() {
  local solver=$1 domains=$2 log=$3 cpus exit_code times
  cpus=$(cpus_for "$domains")
  # Run in the input's directory, as the property file of SV-COMP tasks and PARAMs of regression tests are relative to it.
  # taskset, time and timeout are inherited by Goblint and its domains.
  (cd "$(dirname "$file")" &&
    eval taskset -c "$cpus" /usr/bin/time -f "'%e %M'" -o "'$log.time'" timeout -k 60 "$TIMEOUT" "$GOBLINT" "$input" "$params" \
      --set solver "$solver" --set solvers.td3.parallel_domains "$domains" --enable dbg.timing.enabled \
      --set goblint-dir "'$OUT/goblint-dir'" "${gobopt:-}") > "$log" 2>&1
  exit_code=$?
  # The section is printed as: name, CPU time, wall time, allocated memory, count.
  times=$(grep -oP "^\s+solve\s+\K[0-9.]+s\s+[0-9.]+s" "$log" | head -n 1 | sed 's/s\s\+/,/; s/s$//')
  rhs=$(grep -oP "solver work: .*rhs = \K[0-9]+" "$log" | head -n 1)
  read -r process_wall max_rss < <(tail -n 1 "$log.time" 2> /dev/null | grep -E '^[0-9.]+ [0-9]+$' || echo ", ")
  rm -f "$log.time"
  # 137: killed with SIGKILL, by timeout -k after the timeout, or by the memory limit (MemoryMax) before.
  if [ $exit_code -eq 124 ] || { [ $exit_code -eq 137 ] && awk -v t="${process_wall:-0}" -v m="$TIMEOUT" 'BEGIN { exit !(t + 0 >= m) }'; }; then
    status=timeout
  elif [ $exit_code -eq 137 ]; then
    status=killed
  elif grep -q "Fixpoint not reached" "$log"; then
    status=verify
  elif [ $exit_code -ne 0 ] || [ -z "$times" ]; then
    status=error
  else
    status=ok
  fi
  [ $status = ok ] || times=","
  cputime=${times%,*}
  walltime=${times#*,}
}

# Selection
if [ -n "$SELECT_FROM" ]; then
  INPUTS=($(awk -F, 'NR > 1 && $4 == "yes" { print $1 }' "$SELECT_FROM"))
  cp "$SELECT_FROM" "$OUT/selection.csv"
  echo "Inputs selected in $SELECT_FROM: ${#INPUTS[@]}"
else
  discover_tests "$@"
  INPUTS=()
  echo "input,status,walltime,selected" > "$OUT/selection.csv"
  for file in "${TESTS[@]}"; do
    if [ "$SELECT" = 0 ]; then
      INPUTS+=("$file")
      echo "$file,,,yes" >> "$OUT/selection.csv"
      continue
    fi
    task_params "$file"
    run_goblint "$SELECT_SOLVER" 1 "$OUT/logs/$test.select.log"
    selected=no
    if [ $status = ok ] && awk -v t="$walltime" -v m="$SELECT_MIN" 'BEGIN { exit !(t >= m) }'; then
      selected=yes
      INPUTS+=("$file")
    fi
    echo "$file,$status,$walltime,$selected" >> "$OUT/selection.csv"
    echo "select  $test  $SELECT_SOLVER  $status ${walltime:+${walltime}s}  -> $selected"
  done
  echo "Selected ${#INPUTS[@]} of ${#TESTS[@]} inputs (solve with $SELECT_SOLVER >= ${SELECT_MIN}s)"
fi
names=()
for file in "${INPUTS[@]}"; do names+=("$(basename "${file%.*}")"); done
echo "${names[*]} (${#INPUTS[@]} inputs)" > "$OUT/dataset.txt"
[ ${#INPUTS[@]} -gt 0 ] || exit 0

# Measurement
CSV="$OUT/timing.csv"
echo "input,config,solver,domains,cpus,round,status,cputime,walltime,rhs,process_wall,max_rss_kb" > "$CSV"
echo "Running ${#CONFIG_LIST[@]} configurations $RUNS times on ${#INPUTS[@]} inputs, results in $OUT"
past_deadline() {
  [ -n "$DEADLINE_EPOCH" ] && [ "$(date +%s)" -ge "$DEADLINE_EPOCH" ]
}
# Prints the arguments in a random order, the same for the same round and input ($test) and a different one otherwise.
shuffle() {
  local round=$1
  shift
  printf '%s\n' "$@" | awk -v seed="$SEED$round$(cksum <<< "$test" | cut -d' ' -f1)" \
    'BEGIN { srand(seed % 2147483647) } { print rand() "\t" $0 }' | sort -n | cut -f2
}
# Runs configuration $1 in round $2 on $file (see task_params) and appends the result to the CSV.
run_config() {
  local config=$1 round=$2 solver domains
  solver=${config%@*}
  domains=${config#*@}
  run_goblint "$solver" "$domains" "$OUT/logs/$test.$config.$round.log"
  echo "$test,$config,$solver,$domains,$(cpus_for "$domains" | tr , ' '),$round,$status,$cputime,$walltime,$rhs,$process_wall,$max_rss" >> "$CSV"
  echo "$(date +%H:%M) round $round/$RUNS  $test  $config  $status ${walltime:+${walltime}s} ${rhs:+rhs=$rhs}"
}
# Runs round $1 partially: the groups of $PRIORITY that can be expected to end before the deadline (see PRIORITY).
partial_round() {
  # (Not named group: task_params sets that.)
  local round=$1 prio_group configs est done_groups=()
  echo "Round $round cannot be expected to end before the deadline: running the groups of PRIORITY that fit"
  for prio_group in $PRIORITY; do
    configs=(${prio_group//,/ })
    # Expected duration: the process wall times of the group's configurations in round 1 (timeouts and failed
    # runs without a time count as $TIMEOUT).
    est=$(awk -F, -v g=",$prio_group," -v t="$TIMEOUT" \
      'NR > 1 && $6 == 1 && index(g, "," $2 ",") { s += ($11 == "" ? t : $11) } END { printf "%d", s + 0.5 }' "$CSV")
    if [ "$est" -eq 0 ]; then
      echo "Skipping $prio_group: no runs in round 1"
      continue
    fi
    if [ $(($(date +%s) + est)) -gt "$DEADLINE_EPOCH" ]; then
      echo "Skipping $prio_group: it took ${est}s in round 1, which would end after the deadline"
      continue
    fi
    echo "$(date +%H:%M) round $round: group $prio_group (${est}s in round 1)"
    for file in "${INPUTS[@]}"; do
      task_params "$file"
      for config in $(shuffle "$round" "${configs[@]}"); do
        if past_deadline; then
          echo "Deadline reached during group $prio_group: stopping, this group is incomplete"
          echo "Partial round $round: complete groups: ${done_groups[*]:-none}" | tee -a "$OUT/machine.txt"
          return
        fi
        run_config "$config" "$round"
      done
    done
    done_groups+=("$prio_group")
  done
  echo "Partial round $round: complete groups: ${done_groups[*]:-none}" | tee -a "$OUT/machine.txt"
}
last_round=0
rounds_done=0
for round in $(seq 1 "$RUNS"); do
  # Only start a round that can be expected to end before the deadline, judging by the previous one.
  if [ -n "$DEADLINE_EPOCH" ] && [ "$round" -gt 1 ] && [ $(($(date +%s) + last_round)) -gt "$DEADLINE_EPOCH" ]; then
    echo "Not starting round $round as a whole: the last round took ${last_round}s, which would end after the deadline"
    [ -n "$PRIORITY" ] && partial_round "$round"
    break
  fi
  round_start=$(date +%s)
  for file in "${INPUTS[@]}"; do
    task_params "$file"
    # A different random order of the configurations in each round and for each input.
    for config in $(shuffle "$round" "${CONFIG_LIST[@]}"); do
      if past_deadline; then
        echo "Deadline reached during round $round: stopping, this round is incomplete"
        break 3
      fi
      run_config "$config" "$round"
    done
  done
  last_round=$(($(date +%s) - round_start))
  rounds_done=$round
  echo "Round $round done in ${last_round}s"
done
echo "Complete rounds: $rounds_done of $RUNS" | tee -a "$OUT/machine.txt"
rm -rf "$OUT/goblint-dir"

echo
report

# Setup for reliable times on the i5-1235U laptop (2 P-cores with hyperthreading: CPUs 0-3; 8 E-cores in two
# clusters: CPUs 4-7 and 8-11). Needs root; all settings are undone by a reboot or by the commands further below.
#
#   # tuned (Fedora; profile powersave) and tuned-ppd manage governor, EPP and turbo, and may change them at any
#   # time (e.g. on AC/battery changes): stop them during the benchmark.
#   sudo systemctl stop tuned-ppd tuned
#   # Clock rate: turbo off (base clock, independent of temperature), performance governor (no down-clocking).
#   echo 1 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo
#   sudo cpupower frequency-set -g performance
#   # Reserve CPUs 4-7: move everything else to the other CPUs.
#   sudo systemctl set-property --runtime user.slice AllowedCPUs=0-3,8-11
#   sudo systemctl set-property --runtime system.slice AllowedCPUs=0-3,8-11
#   sudo systemctl set-property --runtime init.scope AllowedCPUs=0-3,8-11
#   # Keep the laptop awake (also with the lid closed) while the benchmark runs:
#   sudo systemd-run --unit=goblint-bench-awake --collect \
#     systemd-inhibit --what=sleep:idle:handle-lid-switch --who=goblint-bench --why="benchmark" sleep 14h
#   # Run the benchmark in the background, in its own slice on CPUs 4-7, as the own user, with a memory limit (no swap).
#   # OOMPolicy=continue: a run killed by the memory limit must not stop the whole benchmark (default: stop).
#   sudo systemd-run --unit=goblint-bench --slice=bench.slice --collect \
#     -p AllowedCPUs=4-7 -p MemoryMax=8G -p MemorySwapMax=0 -p OOMPolicy=continue \
#     --uid="$(id -u)" --gid="$(id -g)" --same-dir -E HOME="$HOME" -E PATH="$PATH" \
#     bash -c 'exec env RUNS=10 DEADLINE=07:45 OUT=tests/suite_result/parallel_timing_concrat \
#       ./scripts/parallel_timing.sh concrat/{stud,pingfs}.c > tests/suite_result/parallel_timing_concrat.log 2>&1'
#   # Follow it with: tail -f tests/suite_result/parallel_timing_concrat.log; stop it with: sudo systemctl stop goblint-bench
#
# Undo:
#   sudo systemctl stop goblint-bench-awake
#   sudo systemctl set-property --runtime user.slice AllowedCPUs=
#   sudo systemctl set-property --runtime system.slice AllowedCPUs=
#   sudo systemctl set-property --runtime init.scope AllowedCPUs=
#   sudo cpupower frequency-set -g powersave
#   sudo systemctl start tuned tuned-ppd     # restores its profile (governor, EPP, turbo)
