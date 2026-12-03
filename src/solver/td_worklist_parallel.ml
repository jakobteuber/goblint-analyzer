(** Parallel top-down solver with side effects and a shared work list of solver tasks
    ([td_worklist_parallel]). *)

(** The solver core (state of the unknowns, [query], [side], [iterate], [destabilize]) is
  * that of [td_parallel_base], the immediate approach of Kocal et al.: all unknowns are
  * kept in one concurrent hashmap of atomic records, which are updated with
  * compare-and-swap. The order of the tasks is that of [td_worklist]: the roots of the
  * tasks wait in a work list, and a [Td_worklist.WorkListHeuristic] decides which one
  * runs next.
  *
  * Scheduling with tokens: adding a root [y] puts [y] into the inbox and adds one token
  * to the thread pool. A token moves the inbox into the work list, takes whichever root
  * the heuristic chooses at that moment (not necessarily [y]), runs its task, and then
  * awaits the tokens that this task added. So the thread pool only decides when a token
  * runs, the heuristic decides which root it runs.
  * Termination is that of [td_parallel_base]: tokens are only added from inside a running
  * token (or from the top level), and a token finishes only after the tokens it added,
  * so when the top-level [await_all] returns, no token runs or waits. Every add adds a
  * token, and every token empties the inbox and then removes at most one root from the
  * work list; a token that finds both empty was not needed, so then both are empty too.
  * This also holds for heuristics that keep only one copy of a waiting root.
  *
  * No lock inside right-hand sides: roots are added from inside right-hand sides
  * ([create], and [side] via [destabilize]), where the analysis has Timing frames open
  * and domain-local flags set (AnalysisState). Adding only pushes to the inbox, a
  * lock-free queue, so a right-hand side never waits, as in [td_parallel_base].
  * The work list and the data of the heuristics are only accessed under [work_lock],
  * which is taken at the start and end of tasks, outside of any right-hand side. There,
  * a task that waits for the lock can be suspended (GobMutex with domainslib) and resumed
  * on another domain without harm. Inside a right-hand side, that would interleave the
  * Timing frames of two tasks on one domain, or pop frames on a domain that does not have
  * them.
  *
  * When infl is added (see [query]), each heuristic has a solver for both schemes:
  * - early ([td_worklist_parallel_<heuristic>]): before the state of the queried unknown is read, as in [td_parallel_base].
  *   Changes of the unknown during its own iteration then destabilize the reader, which
  *   costs about 30-50% more right-hand side evaluations on Concrat.
  * - late ([td_worklist_parallel_lateinfl_<heuristic>]): after the queried unknown has been solved, as in [td_worklist], followed by a
  *   check of its state, which repeats the query if the unknown was destabilized in
  *   between and is not being iterated.
  *
  * With one domain (or without domainslib, with the LIFO mock of the thread pool), tokens
  * run one after another, so the tasks run in the order of [td_worklist] with the same
  * heuristic. Remaining differences to [td_worklist]:
  * - With early infl, more right-hand sides are evaluated (see above).
  * - infl is a hash table, which destabilization walks in hash order, while [td_worklist]
  *   walks a set in the order of [S.Var.compare]. So roots that one destabilization adds
  *   enter the work list in a different order. With late infl and the infl of
  *   [destabilize] sorted by [S.Var.compare], the solver evaluates the same right-hand sides
  *   and makes the same work-list choices as [td_worklist] (checked on Concrat).
  * - A chosen root that is being iterated in another task is skipped (as in
  *   [td_parallel_base]).
  *
  * Differences to [td_parallel_base]:
  * - A root that is already stable is skipped instead of iterated again (as in
  *   [td_worklist]).
  * - There is no [unknowns_with_running_jobs]; duplicates are handled by the work list
  *   or skipped as stable. This avoids a lost task in [td_parallel_base]: if a root is
  *   destabilized after its task has set [called = false] but before it is removed from
  *   [unknowns_with_running_jobs], no new task is created for it.
  *
  * Options:
  * - solvers.td3.parallel_domains: number of domains
  *   (0: [Domain.recommended_domain_count], -1: the value of jobs).
  * - solvers.td3.parallel_hashmap: as for [td_parallel_base].
*)

open Batteries
open Goblint_constraint.ConstrSys
open Goblint_constraint.SolverTypes
open Goblint_parallel
open Saturn
open Messages
open Td_worklist

(** When infl is added, see [query] and the comment at the top. *)
module type InflScheme = sig
  val late_infl: bool
end

module Early: InflScheme = struct let late_infl = false end
module Late: InflScheme = struct let late_infl = true end

(** @param P Whether infl is added early or late.
    @param WL The heuristic that decides in which order the tasks are started. *)
module Base (P: InflScheme) (WL: WorkListHeuristic) : DemandEqSolver =
  functor (S: DemandEqConstrSys) ->
  functor (HM: Hashtbl.S with type key = S.v) ->
  struct
    open SolverBox.Warrow (S.Dom)
    open ParallelStats.ParallelSolverStats
    module Work = WL (S.Var)

    exception CasFailException

    (* Same as [Atomic.compare_and_set] but raises an exception on failure. *)
    let cas r seen v =
      if Atomic.compare_and_set r seen v then
        cas_success_event ()
      else (
        cas_fail_event ();
        raise CasFailException
      )

    (** State for each unknown and a default factory. *)
    module DefaultState = struct
      type t = {
        value: S.Dom.t;
        infl: (S.Var.t, unit) Htbl.t;  (** Unknowns influenced by this unknown *)
        wpoint: bool;    (** Unknown is a widening point *)
        stable: bool;
        (** Unknown is stable, i.e. its value is known unless its dependencies change *)
        called: bool;    (** Unknown is currently being solved by any task *)
        top_level: bool; (** Unknown is the root of a solver task *)
        invalidations: int; (** How often the unknown has been destabilized *)
      }
      let default () = {
        value = S.Dom.bot ();
        infl = Htbl.create ~hashed_type:(module S.Var) ();
        called = false;
        stable = false;
        wpoint = false;
        top_level = false;
        invalidations = 0;
      }
      let show s =
        Printf.sprintf
          "{value: %s; infl: %d; wpoint: %b; stable: %b; called: %b; top_level: %b; \
           invalidations: %d}"
          (S.Dom.show s.value) (Htbl.length s.infl) s.wpoint s.stable s.called
          s.top_level s.invalidations
    end

    (** A running task: its root and what it has done so far.
        Only the domain that runs the task accesses it. *)
    type task = {
      root: S.v;
      promises: unit Threadpool.promise list ref; (** Tokens added by this task *)
      rhs: int ref;     (** Right-hand side evaluations *)
      evals: int ref;   (** Calls to query *)
      iterates: int ref; (** Calls to iterate *)
      late_retries: int ref; (** Queries repeated by the check of late infl *)
    }

    (** Why a root was added: as a start unknown, by a create node in the task of a root,
        or by a destabilization from the task of a root. *)
    type origin =
      | Start
      | Created_by of S.v
      | Destabilized_by of S.v

    (** A root that was added, waiting in the inbox until a token moves it to the work
        list. *)
    type added = {
      added_root: S.v;
      origin: origin;
      added_invalidations: int; (** [invalidations] of the root when it was added *)
    }

    let solve st vs =
      solver_start_event ();
      let (module CM) =
        Data.choose_impl (GobConfig.get_string "solvers.td3.parallel_hashmap")
      in
      let module CM = struct
        include CM (S.Var) (DefaultState) (HM)
      end in
      let nr_domains =
        match GobConfig.get_int "solvers.td3.parallel_domains" with
        | -1 ->
          let jobs = GobConfig.get_int "jobs" in
          if jobs <= 0 then Domain.recommended_domain_count () else jobs
        | n when n <= 0 -> Domain.recommended_domain_count ()
        | n -> n
      in
      (* The argument of Threadpool.create is the number of additional domains,
         hence -1. *)
      let pool = Threadpool.create (nr_domains - 1) in

      let data = CM.create () in
      let init x = fst (CM.find_create data x) in

      (* Totals over all tasks, added once per task (see [task]) to avoid contention.
         Logged at the end, in the format that scripts/solver_work.sh parses. *)
      let eval_calls = Atomic.make 0 in
      let iterate_calls = Atomic.make 0 in
      let rhs_evals = Atomic.make 0 in
      let late_retries = Atomic.make 0 in
      let late_infl = P.late_infl in

      (* Roots added since the last token started, see [add_task]. Lock-free. *)
      let inbox : added Saturn.Queue.t = Saturn.Queue.create () in

      (* Everything below up to [unlocked] is only accessed while holding [work_lock]:
         the work list, the data for the heuristics and the work-list statistics.
         It is only taken at the start and the end of a task (see [token] and [run_task]),
         never inside a right-hand side (see the comment at the top). *)
      let work_lock = GobMutex.create () in
      let locked f =
        GobMutex.lock work_lock;
        Fun.protect ~finally:(fun () -> GobMutex.unlock work_lock) f
      in
      let depths : int HM.t = HM.create 10 in
      let costs : int HM.t = HM.create 10 in
      let tasks_run = ref 0 in
      let last_runs : int HM.t = HM.create 10 in
      let destabs : int HM.t HM.t = HM.create 10 in
      let destabilizations r r' =
        match HM.find_option destabs r with
        | Some counts -> HM.find_default counts r' 0
        | None -> 0
      in
      let record_destabilization r y =
        if not (S.Var.equal r y) then (
          let counts = match HM.find_option destabs r with
            | Some counts -> counts
            | None -> let counts = HM.create 10 in HM.replace destabs r counts; counts
          in
          HM.replace counts y (HM.find_default counts y 0 + 1)
        )
      in
      let record_depth y d =
        match HM.find_option depths y with
        | Some d' when d' <= d -> ()
        | _ -> HM.replace depths y d
      in
      let work = Work.create { destabilizations } in
      (* Work-list statistics, as in td_worklist *)
      let waiting : unit HM.t = HM.create 10 in
      let roots_seen : unit HM.t = HM.create 10 in
      let tasks_added = ref 0 in
      let tasks_chosen = ref 0 in
      let max_waiting = ref 0 in
      let decisions = ref 0 in
      let waiting_sum = ref 0 in
      let order_bits = ref 0. in
      let track_add y =
        incr tasks_added;
        HM.replace roots_seen y ();
        HM.replace waiting y ();
        max_waiting := max !max_waiting (HM.length waiting)
      in
      let track_choose y =
        let n = max 1 (HM.length waiting) in
        incr tasks_chosen;
        if n >= 2 then incr decisions;
        waiting_sum := !waiting_sum + n;
        order_bits := !order_bits +. log (float_of_int n) /. log 2.;
        HM.remove waiting y
      in
      (* unlocked *)

      let eq task x get set create =
        if tracing then trace "eq" "eq %a" S.Var.pretty_trace x;
        match S.system x with
        | None -> S.Dom.bot ()
        | Some f -> incr task.rhs; f get set create
      in

      let is_global x = S.system x = None in

      (** Move the roots from the inbox to the work list, in the order they were added.
          Only called while holding [work_lock]. The data that the heuristic gets about a
          root ([info]) is looked up now, except for [invalidations], which is that of
          when it was added, as in td_worklist. With one domain, roots are only moved
          after the task that added them, which changes no [info] of another root, so the
          heuristic gets the same data as in td_worklist. The exception is a root that
          creates itself: its [last_cost] is then already that of the task that added
          it. *)
      let rec move_inbox () =
        match Saturn.Queue.pop_opt inbox with
        | None -> ()
        | Some {added_root = y; origin; added_invalidations} ->
          (match origin with
           | Start ->
             if Work.needs.need_depth then record_depth y 0
           | Created_by p ->
             if Work.needs.need_depth then
               record_depth y (HM.find_default depths p 0 + 1)
           | Destabilized_by r ->
             if Work.needs.need_destabilizations then record_destabilization r y);
          let info = {
            invalidations = added_invalidations;
            depth =
              if Work.needs.need_depth then HM.find_default depths y 0 else 0;
            last_cost =
              if Work.needs.need_cost then HM.find_default costs y 0 else 0;
            last_run =
              if Work.needs.need_last_run then HM.find_default last_runs y 0 else 0;
          } in
          track_add y;
          Work.add work y info;
          move_inbox ()
      in

      (** Add a task for y: put y into the inbox and add a token to the thread pool.
          Called from inside right-hand sides, so it must not take [work_lock].
          @param promises Where the promise of the token goes:
                          the tokens of the current task. *)
      let rec add_task origin promises y =
        if tracing then trace "create" "add_task %a" S.Var.pretty_trace y;
        let added_invalidations = (Atomic.get (init y)).invalidations in
        (* Before adding the token, so that the token finds y. *)
        Saturn.Queue.push inbox {added_root = y; origin; added_invalidations};
        promises := Threadpool.add_work pool token :: !promises

      (** Run the task for the root the heuristic chooses, if any. *)
      and token () =
        let chosen = locked (fun () ->
            move_inbox ();
            let c = Work.choose work in
            Option.may track_choose c;
            c
          )
        in
        Option.may run_task chosen

      (** Execute the task for y, i.e. solve y as the root of a new top-down iteration,
          unless y is stable or another task is iterating it. *)
      and run_task y =
        let y_atom = init y in
        let s = Atomic.get y_atom in
        if s.called || s.stable then (
          (* Skip, but y is a root from now on: if it is destabilized later, a task is
             added for it. If y is called, the task iterating it finishes it. *)
          if tracing then
            trace "thread_pool" "skipping task for %a (stable: %b, called: %b)"
              S.Var.pretty_trace y s.stable s.called;
          if not s.top_level
          && not (Atomic.compare_and_set y_atom s {s with top_level = true}) then
            run_task y
        )
        else if not (Atomic.compare_and_set y_atom s
                       {s with called = true; stable = true; top_level = true}) then
          run_task y (* y changed in between, decide again *)
        else (
          if tracing then
            trace "thread_pool" "starting task to iterate %a" S.Var.pretty_trace y;
          if Work.needs.need_last_run then
            locked (fun () -> incr tasks_run; HM.replace last_runs y !tasks_run)
          else
            locked (fun () -> incr tasks_run);
          let task = {
            root = y; promises = ref []; rhs = ref 0; evals = ref 0; iterates = ref 0;
            late_retries = ref 0
          } in
          iterate task None y y_atom;
          if Work.needs.need_cost then
            locked (fun () -> HM.replace costs y !(task.rhs));
          ignore (Atomic.fetch_and_add rhs_evals !(task.rhs));
          ignore (Atomic.fetch_and_add eval_calls !(task.evals));
          ignore (Atomic.fetch_and_add iterate_calls !(task.iterates));
          ignore (Atomic.fetch_and_add late_retries !(task.late_retries));
          Threadpool.await_all pool !(task.promises)
        )

      (** Destabilizes the unknowns in outer_w and their infl recursively.
          If an unknown is the root of a task and not being iterated,
          a task is added for it. *)
      and destabilize task outer_w =
        let rec destab_single y =
          try (
            let y_atom = CM.find data y in
            let y_state = Atomic.get y_atom in
            let invalidations = y_state.invalidations + 1 in
            if not y_state.stable then
              ()
            else if y_state.called then (
              (* If y is called, we do not need to destabilize its infl,
                 as it will happen after the value change anyway. *)
              cas y_atom y_state {y_state with stable = false; invalidations};
              if tracing then
                trace "destab" "stable remove %a (top_level:%b, called:%b)"
                  S.Var.pretty_trace y y_state.top_level y_state.called
            ) else (
              let inner_w = y_state.infl in
              cas y_atom y_state {y_state with stable = false; invalidations};
              if tracing then
                trace "destab" "stable remove %a (top_level:%b, called:%b)"
                  S.Var.pretty_trace y y_state.top_level y_state.called;
              if y_state.top_level then
                add_task (Destabilized_by task.root) task.promises y;
              destabilize task inner_w
            )
          ) with CasFailException -> destab_single y
        in
        Htbl.remove_all outer_w |> Seq.map fst |> Seq.iter destab_single

      (** Iterates to solve for x (invoked from query to orig if present).
          @param task The running task.
          @param x_atom The state of x, to avoid lookups. *)
      and iterate task orig x x_atom = (* ~(inner) solve in td3 *)

        (** Get the value for y, triggering an iteration if necessary, and performing a
            lookup otherwise. If anything changes in between, the query is repeated;
            the failed attempt has no effect. *)
        let rec query x y = (* ~eval in td3 *)
          try (
            let y_atom = init y in
            let y_state = Atomic.get y_atom in
            if tracing then
              trace "query" "entering query for %a; stable %b; called %b"
                S.Var.pretty_trace y y_state.stable y_state.called;
            if late_infl then (
              (* Late (td_worklist_parallel_lateinfl_<heuristic>), as in td_worklist: solve y
                 first, then add x to infl of y, then read the state of y again.
                 Changes of y during its own iteration happen before x is in infl, so they
                 do not destabilize x. Every change of y after infl was added destabilizes x,
                 so the value read afterwards may be returned if y is stable, or called
                 (being iterated: its iteration destabilizes x if the value still changes).
                 If y was destabilized in between and is not called, nobody would iterate it
                 again for x, so the query is repeated, which iterates y. *)
              if y_state.called then
                cas y_atom y_state {y_state with wpoint = true}
              else if y_state.stable then
                ()
              else if is_global y then
                cas y_atom y_state {y_state with stable = true}
              else (
                cas y_atom y_state {y_state with stable = true; called = true};
                iterate task (Some x) y y_atom
              );
              ignore @@ Htbl.try_add (Atomic.get y_atom).infl x ();
              let s = Atomic.get y_atom in
              if s.stable || s.called then
                s.value
              else (
                if tracing then
                  trace "query" "query again for destabilized %a" S.Var.pretty_trace y;
                incr task.late_retries;
                query x y
              )
            ) else (
              (* Early (td_worklist_parallel_<heuristic>), as in td_parallel_base
                 (Kocal et al.): infl is added before the state of y is read, so every
                 change of y after this point destabilizes x, and x cannot keep a value
                 computed from an old value of y. But the changes of y during its own
                 iteration (e.g. from bot to its first value) also destabilize x, which is
                 then evaluated again. *)
              ignore @@ Htbl.try_add y_state.infl x ();
              if y_state.called then (
                cas y_atom y_state {y_state with wpoint = true};
                y_state.value
              )
              else if y_state.stable then
                (Atomic.get y_atom).value
              else if is_global y then (
                cas y_atom y_state {y_state with stable = true};
                y_state.value
              ) else (
                cas y_atom y_state {y_state with stable = true; called = true};
                iterate task (Some x) y y_atom;
                (Atomic.get y_atom).value
              )
            )
          ) with CasFailException -> query x y
        in

        (** Apply a side effect to y. *)
        let rec side x y d =
          assert (is_global y);
          try (
            let y_atom = init y in
            let s = Atomic.get y_atom in
            if tracing then
              trace "side" "side to %a from %a" S.Var.pretty_trace y S.Var.pretty_trace x;
            let old = s.value in
            if not (S.Dom.leq d old) then (
              (* As in td_parallel_base, globals are always widened. *)
              let widen a b =
                if tracing then trace "sidew" "side widen %a" S.Var.pretty_trace y;
                S.Dom.widen a (S.Dom.join a b)
              in
              let w = s.infl in
              let new_s = {s with value = widen old d; stable = true} in
              cas y_atom s new_s;
              if tracing then
                trace "update" "side update %a with \n\t%a"
                  S.Var.pretty_trace y S.Dom.pretty new_s.value;
              destabilize task w
            )
          ) with CasFailException -> side x y d
        in

        (** Handle create nodes: add a task for y. *)
        let create x y =
          if tracing then
            trace "create" "create from td_worklist_parallel was executed from %a on %a"
              S.Var.pretty_trace x S.Var.pretty_trace y;
          add_task (Created_by task.root) task.promises y
        in

        (* beginning of iteration to update the value for x *)
        incr task.iterates;
        assert (not @@ is_global x);
        let x_state = Atomic.get x_atom in
        if tracing then
          trace "iter" "iterate %a, stable: %b, wpoint: %b"
            S.Var.pretty_trace x x_state.stable x_state.wpoint;
        (* if x becomes a wpoint during eq,
           checking this will delay widening until next iterate *)
        let x_is_widening_point = x_state.wpoint in
        (* Counted here instead of in query,
           as query repeats itself after a failed CAS. *)
        let counted_query x y = incr task.evals; query x y in
        let value_from_rhs = eq task x (counted_query x) (side x) (create x) in
        let x_state = Atomic.get x_atom in
        let old_value = x_state.value in
        let new_value = (* value after box operator (if wp: widening) *)
          if not x_is_widening_point then
            value_from_rhs
          else (
            if tracing then trace "wpoint" "box widening %a" S.Var.pretty_trace x;
            box old_value value_from_rhs)
        in
        if S.Dom.equal new_value old_value then (
          if x_state.stable then (
            Option.may (fun z -> ignore @@ Htbl.try_add x_state.infl z ()) orig;
            let x_state_new = {x_state with called = false; wpoint = false} in
            try cas x_atom x_state x_state_new
            with CasFailException -> (iterate[@tailcall]) task orig x x_atom
          ) else (
            (* x destabilized itself during its rhs *)
            ignore @@ Atomic.compare_and_set x_atom x_state {x_state with stable = true};
            if tracing then
              trace "iter" "iterate still unstable %a" S.Var.pretty_trace x;
            (iterate[@tailcall]) task orig x x_atom
          )
        ) else (
          (* value has changed *)
          if tracing then
            trace "update" "iterate update %a with \n\t%a"
              S.Var.pretty_trace x S.Dom.pretty new_value;
          let x_state_new = {x_state with value = new_value} in
          try (
            cas x_atom x_state x_state_new;
            destabilize task x_state.infl;
            let rec finalize () =
              let x_state = Atomic.get x_atom in
              if x_state.stable then (
                Option.may (fun z -> ignore @@ Htbl.try_add x_state.infl z ()) orig;
                try cas x_atom x_state {x_state with called = false}
                with CasFailException -> (finalize[@tailcall]) ()
              ) else (
                (* Without the exception, so that the call to iterate stays a tail call *)
                if Atomic.compare_and_set x_atom x_state {x_state with stable = true}
                then (
                  if tracing then trace "iter" "iterate changed %a" S.Var.pretty_trace x;
                  (iterate[@tailcall]) task orig x x_atom
                ) else
                  (finalize[@tailcall]) ()
              )
            in
            finalize ()
          ) with CasFailException -> (iterate[@tailcall]) task orig x x_atom
        )
      in

      let set_start (x, d) =
        let x_atom = init x in
        let s = Atomic.get x_atom in
        Atomic.set x_atom {s with value = d; stable = true}
      in

      (* beginning of main solve *)
      List.iter set_start st;
      List.iter (fun x -> ignore @@ init x) vs;
      (* If we have multiple start variables vs, we might solve v1, then while solving v2
         we side some global which v1 depends on with a new value.
         Then v1 is no longer stable and we have to solve it again. *)
      let i = ref 0 in
      let rec solver () =
        incr i;
        let unstable_vs =
          List.filter (fun v -> not (Atomic.get @@ CM.find data v).stable) vs
        in
        if unstable_vs <> [] then (
          if Logs.Level.should_log Debug then (
            if !i = 1 then Logs.newline ();
            Logs.debug "Unstable solver start vars in %d. phase:" !i;
            List.iter (fun v -> Logs.debug "\t%a" S.Var.pretty_trace v) unstable_vs;
            Logs.newline ();
            flush_all ();
          );
          List.iter (fun x ->
              if tracing then trace "multivar" "solving for %a" S.Var.pretty_trace x;
              Threadpool.run pool (fun () ->
                  let promises = ref [] in
                  add_task Start promises x;
                  Threadpool.await_all pool !promises
                )
            ) unstable_vs;
          solver ()
        )
      in
      (* With domainslib, the timing tree is not synchronized between domains. *)
      Timing.wrap "solve" solver ();
      Threadpool.finished_with pool;
      solver_end_event ();
      Logs.info "solver work: eval = %d, iterate = %d, rhs = %d"
        (Atomic.get eval_calls) (Atomic.get iterate_calls) (Atomic.get rhs_evals);
      Logs.info
        "solver work list: added = %d, chosen = %d, run = %d, roots = %d, \
         max waiting = %d, decisions = %d, mean waiting = %.3f, order bits = %.1f"
        !tasks_added !tasks_chosen !tasks_run (HM.length roots_seen) !max_waiting
        !decisions
        (if !tasks_chosen = 0 then 0.
         else float_of_int !waiting_sum /. float_of_int !tasks_chosen)
        !order_bits;
      Logs.info "td_worklist_parallel: domains = %d, infl = %s, late retries = %d"
        nr_domains (if late_infl then "late" else "early") (Atomic.get late_retries);

      let data_ht = CM.to_hashtbl data in
      if GobConfig.get_bool "dbg.print_wpoints" then (
        Logs.newline ();
        Logs.debug "Widening points:";
        HM.iter (fun k (s: DefaultState.t) ->
            if s.wpoint then Logs.debug "%a" S.Var.pretty_trace k
          ) data_ht;
        Logs.newline ();
      );
      print_stats ();
      HM.map (fun _ (s: DefaultState.t) -> s.value) data_ht
  end

let () =
  let register_solver (name, (module WL: WorkListHeuristic)) = 
    Selector.add_solver ("td_worklist_parallel_" ^ name,
        (module PostSolver.DemandEqIncrSolverFromDemandEqSolver (Base (Early) (WL))));
      Selector.add_solver ("td_worklist_parallel_lateinfl_" ^ name,
        (module PostSolver.DemandEqIncrSolverFromDemandEqSolver (Base (Late) (WL))))
  in
  List.iter register_solver [
    "lifo", (module Lifo);
    "fifo", (module Fifo);
    "random", (module Random);
    "most_invalidated", (module MostInvalidated);
    "least_invalidated", (module LeastInvalidated);
    "shallowest_created", (module ShallowestCreated);
    "deepest_created", (module DeepestCreated);
    "cheapest_first", (module CheapestFirst);
    "costliest_first", (module CostliestFirst);
    "destabilizers_first", (module DestabilizersFirst);
    "destabilizers_last", (module DestabilizersLast);
    "least_recently_fired", (module LeastRecentlyFired);
    "most_recently_fired", (module MostRecentlyFired);
  ]
