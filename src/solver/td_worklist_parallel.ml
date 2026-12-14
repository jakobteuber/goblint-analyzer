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
  * - early ([td_worklist_parallel_<heuristic>]): before the state of the queried unknown is read, as in [td_parallel_base]
  *   (which reads the state once before adding infl, though; see [query]).
  *   Changes of the unknown during its own iteration then destabilize the reader, which
  *   costs about 30-50% more right-hand side evaluations on Concrat.
  * - late ([td_worklist_parallel_lateinfl_<heuristic>]): after the queried unknown has been solved, as in [td_worklist], followed by a
  *   check of its state, which repeats the query if the unknown was destabilized in
  *   between and is not being iterated.
  *
  * Deferring ([td_worklist_parallel_[lateinfl_]defer_<heuristic>]): a chosen root whose
  * last destabilizing task is still running (its root is [called] by it, see [called_by])
  * is put aside until that task has finished its iteration, as that task would likely
  * destabilize it again. The token chooses another root. The task then puts the deferred
  * roots back under [work_lock] and adds a token for each, before it awaits its tokens,
  * so no root is lost and termination is as above. With one domain, nothing is deferred.
  *
  * Contention statistics ("td_worklist_parallel contention: ..."): acquisitions of
  * [work_lock] and how many had to wait, tokens that found no root, chosen roots skipped
  * as stable or called, chosen roots whose destabilizing task was still running and how
  * many were deferred, CAS that succeeded and failed, and iterate retries (right-hand
  * sides evaluated again because a CAS at the end of iterate failed).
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

(** Whether roots are deferred while their destabilizing task is running, see the comment
    at the top. *)
module type DeferScheme = sig
  val defer: bool
end

module NoDefer: DeferScheme = struct let defer = false end
module Defer: DeferScheme = struct let defer = true end

(** @param P Whether infl is added early or late.
    @param D Whether roots are deferred while their destabilizing task is running.
    @param WL The heuristic that decides in which order the tasks are started. *)
module Base (P: InflScheme) (D: DeferScheme) (WL: WorkListHeuristic) : DemandEqSolver =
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
        called_by: int;  (** The id of the task that solves it, if [called] *)
        top_level: bool; (** Unknown is the root of a solver task *)
        invalidations: int; (** How often the unknown has been destabilized *)
      }
      let default () = {
        value = S.Dom.bot ();
        infl = Htbl.create ~hashed_type:(module S.Var) ();
        called = false;
        called_by = -1;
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
      id: int; (** Unique among the tasks of one solve *)
      iterate_retries: int ref; (** rhs evaluated again after a failed CAS in iterate *)
    }

    (** Why a root was added: as a start unknown, by a create node in the task of a root,
        or by a destabilization from the task of a root (with the id of that task). *)
    type origin =
      | Start
      | Created_by of S.v
      | Destabilized_by of S.v * int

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
      let iterate_retries = Atomic.make 0 in
      let skipped_stable = Atomic.make 0 in
      let skipped_called = Atomic.make 0 in
      let next_task_id = Atomic.make 0 in
      (* Not under [work_lock]: the lock is not taken between setting the root of a task
         to called and iterating it, see [run_task]. *)
      let tasks_run = Atomic.make 0 in
      let late_infl = P.late_infl in

      (* Roots added since the last token started, see [add_task]. Lock-free. *)
      let inbox : added Saturn.Queue.t = Saturn.Queue.create () in

      (* Everything below up to [unlocked] is only accessed while holding [work_lock]:
         the work list, the data for the heuristics and the work-list statistics.
         It is only taken at the start and the end of a task (see [token] and [run_task]),
         never inside a right-hand side (see the comment at the top). *)
      let work_lock = GobMutex.create () in
      (* Contention statistics, see the comment at the top. *)
      let lock_acquisitions = ref 0 in
      let lock_contended = ref 0 in
      let tokens_empty = ref 0 in
      let chosen_destab_running = ref 0 in
      let deferred_roots = ref 0 in
      let locked f =
        if not (GobMutex.try_lock work_lock) then (
          GobMutex.lock work_lock;
          incr lock_contended
        );
        incr lock_acquisitions;
        Fun.protect ~finally:(fun () -> GobMutex.unlock work_lock) f
      in
      (* The root of the last destabilization of a waiting root, and the id of the task
         that destabilized it. *)
      let destabilizer : (S.v * int) HM.t = HM.create 10 in
      (* Deferred roots, by the id of the task they wait for, most recently deferred
         first. *)
      let deferred : (int, S.v list) Hashtbl.t = Hashtbl.create 10 in
      let depths : int HM.t = HM.create 10 in
      let costs : int HM.t = HM.create 10 in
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

      (** The data for the heuristic about root y. Only called while holding
          [work_lock]. *)
      let info y invalidations = {
        invalidations;
        depth =
          if Work.needs.need_depth then HM.find_default depths y 0 else 0;
        last_cost =
          if Work.needs.need_cost then HM.find_default costs y 0 else 0;
        last_run =
          if Work.needs.need_last_run then HM.find_default last_runs y 0 else 0;
      } in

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
           | Destabilized_by (r, _) ->
             if Work.needs.need_destabilizations then record_destabilization r y);
          (match origin with
           | Destabilized_by (r, t) -> HM.replace destabilizer y (r, t)
           | Start | Created_by _ -> HM.remove destabilizer y);
          track_add y;
          Work.add work y (info y added_invalidations);
          move_inbox ()
      in

      (** Put back the roots that were deferred until the task with id [t] has finished
          its iteration (see the comment at the top), in the order they were deferred.
          Only called while holding [work_lock]. Their [info] is looked up now, with the
          [invalidations] of now. Returns how many roots were put back: the caller must
          add as many tokens. *)
      let put_back_deferred t =
        match Hashtbl.find_option deferred t with
        | None -> 0
        | Some roots ->
          Hashtbl.remove deferred t;
          List.iter (fun y ->
              HM.replace waiting y ();
              Work.add work y (info y (Atomic.get (CM.find data y)).invalidations)
            ) (List.rev roots);
          List.length roots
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

      (** Run the task for the root the heuristic chooses, if any. In the defer variants,
          the roots it chooses whose destabilizing task is still running are deferred, and
          it chooses again. *)
      and token () =
        let chosen = locked (fun () ->
            move_inbox ();
            let rec choose () =
              match Work.choose work with
              | None ->
                incr tokens_empty;
                None
              | Some y ->
                (* The task that destabilized y last, if it is still running *)
                let running_destabilizer =
                  match HM.find_option destabilizer y with
                  | None -> None
                  | Some (r, t) ->
                    HM.remove destabilizer y;
                    let r_state = Atomic.get (CM.find data r) in
                    if r_state.called && r_state.called_by = t then Some t else None
                in
                match running_destabilizer with
                | Some t when D.defer ->
                  incr chosen_destab_running;
                  incr deferred_roots;
                  HM.remove waiting y;
                  Hashtbl.replace deferred t (y :: Hashtbl.find_default deferred t []);
                  choose ()
                | _ ->
                  if Option.is_some running_destabilizer then incr chosen_destab_running;
                  track_choose y;
                  Some y
            in
            choose ()
          )
        in
        Option.may run_task chosen

      (** Execute the task for y, i.e. solve y as the root of a new top-down iteration,
          unless y is stable or another task is iterating it. *)
      and run_task y =
        let id = Atomic.fetch_and_add next_task_id 1 in
        let y_atom = init y in
        let s = Atomic.get y_atom in
        if s.called || s.stable then (
          (* Skip, but y is a root from now on: if it is destabilized later, a task is
             added for it. If y is called, the task iterating it finishes it. *)
          if tracing then
            trace "thread_pool" "skipping task for %a (stable: %b, called: %b)"
              S.Var.pretty_trace y s.stable s.called;
          Atomic.incr (if s.called then skipped_called else skipped_stable);
          if not s.top_level
          && not (Atomic.compare_and_set y_atom s {s with top_level = true}) then
            run_task y
        )
        else if not (Atomic.compare_and_set y_atom s
                       {s with called = true; called_by = id; stable = true;
                               top_level = true}) then
          run_task y (* y changed in between, decide again *)
        else (
          if tracing then
            trace "thread_pool" "starting task to iterate %a" S.Var.pretty_trace y;
          (* No lock here: y is called from now on, and a task that waits for the lock
             may be suspended (until its domain has finished another task), during
             which no task iterates y. *)
          let run = Atomic.fetch_and_add tasks_run 1 + 1 in
          let task = {
            root = y; promises = ref []; rhs = ref 0; evals = ref 0; iterates = ref 0;
            late_retries = ref 0; id; iterate_retries = ref 0
          } in
          iterate task None y y_atom;
          (* y is no longer called by this task, so no more roots are deferred until it
             has finished (see the comment at the top). *)
          if D.defer || Work.needs.need_cost || Work.needs.need_last_run then (
            let put_back = locked (fun () ->
                (* [last_run] is recorded only now. The roots that this task added are
                   moved to the work list after it anyway with one domain, so they get
                   the same [info] as in td_worklist. *)
                if Work.needs.need_last_run then HM.replace last_runs y run;
                if Work.needs.need_cost then HM.replace costs y !(task.rhs);
                if D.defer then put_back_deferred task.id else 0
              )
            in
            for _ = 1 to put_back do
              task.promises := Threadpool.add_work pool token :: !(task.promises)
            done
          );
          ignore (Atomic.fetch_and_add rhs_evals !(task.rhs));
          ignore (Atomic.fetch_and_add eval_calls !(task.evals));
          ignore (Atomic.fetch_and_add iterate_calls !(task.iterates));
          ignore (Atomic.fetch_and_add late_retries !(task.late_retries));
          ignore (Atomic.fetch_and_add iterate_retries !(task.iterate_retries));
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
                add_task (Destabilized_by (task.root, task.id)) task.promises y;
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
                cas y_atom y_state
                  {y_state with stable = true; called = true; called_by = task.id};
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
                 then evaluated again.
                 The state is read again after adding infl (infl is the same table in every
                 state of y): with the state read before, y could be destabilized in between
                 and its infl drained without x, and x would take the stable branch and
                 return the value of an unstable y that nobody solves (td_parallel_base
                 reads it before). *)
              ignore @@ Htbl.try_add y_state.infl x ();
              let y_state = Atomic.get y_atom in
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
                cas y_atom y_state
                  {y_state with stable = true; called = true; called_by = task.id};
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
            with CasFailException ->
              incr task.iterate_retries;
              (iterate[@tailcall]) task orig x x_atom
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
          ) with CasFailException ->
            incr task.iterate_retries;
            (iterate[@tailcall]) task orig x x_atom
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
        !tasks_added !tasks_chosen (Atomic.get tasks_run) (HM.length roots_seen) !max_waiting
        !decisions
        (if !tasks_chosen = 0 then 0.
         else float_of_int !waiting_sum /. float_of_int !tasks_chosen)
        !order_bits;
      Logs.info "td_worklist_parallel: domains = %d, infl = %s, late retries = %d"
        nr_domains (if late_infl then "late" else "early") (Atomic.get late_retries);
      Logs.info
        "td_worklist_parallel contention: lock = %d, lock contended = %d, \
         empty tokens = %d, skipped stable = %d, skipped called = %d, \
         destab running = %d, deferred = %d, \
         cas success = %d, cas fail = %d, iterate retries = %d"
        !lock_acquisitions !lock_contended !tokens_empty
        (Atomic.get skipped_stable) (Atomic.get skipped_called)
        !chosen_destab_running !deferred_roots
        (cas_success ()) (cas_fail ()) (Atomic.get iterate_retries);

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
    let add prefix (module P: InflScheme) (module D: DeferScheme) =
      Selector.add_solver ("td_worklist_parallel_" ^ prefix ^ name,
        (module PostSolver.DemandEqIncrSolverFromDemandEqSolver (Base (P) (D) (WL))))
    in
    add "" (module Early) (module NoDefer);
    add "lateinfl_" (module Late) (module NoDefer);
    add "defer_" (module Early) (module Defer);
    add "lateinfl_defer_" (module Late) (module Defer)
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
