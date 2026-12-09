open Batteries
open GobConfig
open Goblint_constraint.ConstrSys

module ParallelSolverStats = 
struct
  open Messages

  (* The counters are per domain: counting an event only writes to the record of the
     current domain, instead of to an atomic that every domain writes (each CAS of the
     solvers is counted, so a shared counter would itself be a point of contention and
     distort the timing). The records of all domains are summed when the stats are
     printed. *)
  type counters = {
    mutable cas_success: int;
    mutable cas_fail: int;
    mutable nr_iterations: int;
  }

  (* The records of all domains that have counted something. *)
  let all_counters : counters list Atomic.t = Atomic.make []

  let rec register c =
    let l = Atomic.get all_counters in
    if not (Atomic.compare_and_set all_counters l (c :: l)) then register c

  let counters_key = Domain.DLS.new_key (fun () ->
      let c = {cas_success = 0; cas_fail = 0; nr_iterations = 0} in
      register c;
      c
    )

  let counters () = Domain.DLS.get counters_key

  let sum f = List.fold_left (fun acc c -> acc + f c) 0 (Atomic.get all_counters)

  let cas_success () = sum (fun c -> c.cas_success)
  let cas_fail () = sum (fun c -> c.cas_fail)
  let nr_iterations () = sum (fun c -> c.nr_iterations)

  let start_time = ref 0.
  let end_time = ref 0.

  (* Called before the solver starts its domains, so no domain counts meanwhile. *)
  let solver_start_event () =
    start_time := Unix.gettimeofday ();
    List.iter (fun c ->
        c.cas_success <- 0;
        c.cas_fail <- 0;
        c.nr_iterations <- 0
      ) (Atomic.get all_counters)

  let solver_end_event () =
    end_time := Unix.gettimeofday ()

  let start_iterate_event _job_id =
    let c = counters () in
    c.nr_iterations <- c.nr_iterations + 1

  let cas_success_event () =
    let c = counters () in
    c.cas_success <- c.cas_success + 1

  let cas_fail_event () =
    let c = counters () in
    c.cas_fail <- c.cas_fail + 1

  let print_stats () =
    if tracing then trace "sol_stats" "Cas success: %d" (cas_success ());
    if tracing then trace "sol_stats" "Cas fail: %d" (cas_fail ());

    let duration = !end_time -. !start_time in
    if tracing then trace "sol_stats" "Solver duration: %.2f" duration;

    if tracing then trace "sol_stats" "Iterations: %d" (nr_iterations ());

end

