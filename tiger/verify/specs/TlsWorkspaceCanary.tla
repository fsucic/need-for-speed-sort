---- MODULE TlsWorkspaceCanary ----
\* Formal model of mixed-type C ABI TLS workspace layout transitions, canary verification,
\* and mutually exclusive ScratchMem union views (`tiger/src/nfss_tiger.zig:592-652`).
\*
\* Promise:
\*   1. Across arbitrary sequences of mixed-type C ABI calls (`init_thread`, `sort_u64`,
\*      `sort_i64`, `sort_u32`, `sort_f64`) on a thread, canaries are NEVER read at the
\*      wrong layout offset (catches Astra's v8 single-bool `tls_ws_ready` bug).
\*   2. Every active sort phase owns at most one ScratchMem union member (`full`, `leaf`, `dup`).
\*   3. Every call eventually finishes cleanly with canaries intact.
EXTENDS Naturals

CONSTANTS
  UseLayoutTag, \* TRUE = v9 `tls_ws_layout_tag: u8`; FALSE = v8 broken `tls_ws_ready: bool`
  MaxCalls      \* bound on number of C ABI calls per thread

ASSUME UseLayoutTag \in BOOLEAN /\ MaxCalls >= 2

Types == {"u64", "i64", "u32", "f64"}

LayoutTagOf(t) == IF t = "u32" THEN 2 ELSE 1
LayoutNameOf(t) == IF t = "u32" THEN "tag32" ELSE "tag64"

VARIABLES
  mem_layout,     \* "uninit" | "tag64" | "tag32": where canary_mid / canary_tail actually live in bytes
  tls_tag,        \* 0 | 1 | 2 (`tls_ws_layout_tag`)
  tls_ready,      \* BOOLEAN (v8 legacy flag when UseLayoutTag = FALSE)
  active_type,    \* "none" | "u64" | "i64" | "u32" | "f64"
  active_scratch, \* "none" | "full" | "leaf" | "dup"
  calls,          \* 0..MaxCalls
  abort_hit       \* TRUE if assertCanariesIntact() read uninitialized/misaligned canary offsets

vars == <<mem_layout, tls_tag, tls_ready, active_type, active_scratch, calls, abort_hit>>

Init ==
  /\ mem_layout = "uninit"
  /\ tls_tag = 0
  /\ tls_ready = FALSE
  /\ active_type = "none"
  /\ active_scratch = "none"
  /\ calls = 0
  /\ abort_hit = FALSE

\* Models `nfss_tiger_init_thread()` (`nfss_tiger.zig:624-628`)
InitThread ==
  /\ ~abort_hit
  /\ active_type = "none"
  /\ calls < MaxCalls
  /\ calls' = calls + 1
  /\ IF UseLayoutTag
     THEN IF tls_tag /= 1
          THEN \* Verify outgoing layout canaries (if any), then init 64-bit layout canaries
               /\ abort_hit' = (tls_tag = 2 /\ mem_layout /= "tag32")
               /\ mem_layout' = "tag64"
               /\ tls_tag' = 1
               /\ UNCHANGED <<tls_ready, active_type, active_scratch>>
          ELSE /\ abort_hit' = (mem_layout /= "tag64")
               /\ UNCHANGED <<mem_layout, tls_tag, tls_ready, active_type, active_scratch>>
     ELSE IF ~tls_ready
          THEN /\ mem_layout' = "tag64"
               /\ tls_ready' = TRUE
               /\ UNCHANGED <<tls_tag, active_type, active_scratch, abort_hit>>
          ELSE /\ abort_hit' = (mem_layout /= "tag64")
               /\ UNCHANGED <<mem_layout, tls_tag, tls_ready, active_type, active_scratch>>

\* Models `nfss_tiger_sort_{u64,i64,u32,f64}` -> `getTlsWorkspace(S)` -> entry `ws.assertCanariesIntact()`
\* (`nfss_tiger.zig:603-652, 119-120`)
BeginSort(t) ==
  /\ t \in Types
  /\ ~abort_hit
  /\ active_type = "none"
  /\ active_scratch = "none"
  /\ calls < MaxCalls
  /\ calls' = calls + 1
  /\ LET wantTag == LayoutTagOf(t)
         wantMem == LayoutNameOf(t)
     IN IF UseLayoutTag
        THEN IF tls_tag /= wantTag
             THEN \* Outgoing layout check + re-init canaries for new layout
                  LET outBad == \/ (tls_tag = 1 /\ mem_layout /= "tag64")
                                \/ (tls_tag = 2 /\ mem_layout /= "tag32")
                  IN /\ abort_hit' = outBad
                     /\ mem_layout' = wantMem
                     /\ tls_tag' = wantTag
                     /\ active_type' = IF outBad THEN "none" ELSE t
                     /\ UNCHANGED <<tls_ready, active_scratch>>
             ELSE LET inBad == (mem_layout /= wantMem)
                  IN /\ abort_hit' = inBad
                     /\ active_type' = IF inBad THEN "none" ELSE t
                     /\ UNCHANGED <<mem_layout, tls_tag, tls_ready, active_scratch>>
        ELSE IF ~tls_ready
             THEN /\ mem_layout' = wantMem
                  /\ tls_ready' = TRUE
                  /\ active_type' = t
                  /\ UNCHANGED <<tls_tag, active_scratch, abort_hit>>
             ELSE \* Broken v8 path: skips re-init, immediately reads wantMem canary offsets!
                  LET inBad == (mem_layout /= wantMem)
                  IN /\ abort_hit' = inBad
                     /\ active_type' = IF inBad THEN "none" ELSE t
                     /\ UNCHANGED <<mem_layout, tls_tag, tls_ready, active_scratch>>

\* Models acquiring one exclusive ScratchMem union view during `sortWithWorkspace`
AcquireScratch(view) ==
  /\ ~abort_hit
  /\ active_type /= "none"
  /\ active_scratch = "none"
  /\ view \in {"full", "leaf", "dup"}
  /\ active_scratch' = view
  /\ UNCHANGED <<mem_layout, tls_tag, tls_ready, active_type, calls, abort_hit>>

\* Models releasing the active ScratchMem union view before switching phases or exiting
ReleaseScratch ==
  /\ ~abort_hit
  /\ active_type /= "none"
  /\ active_scratch /= "none"
  /\ active_scratch' = "none"
  /\ UNCHANGED <<mem_layout, tls_tag, tls_ready, active_type, calls, abort_hit>>

\* Models exit `ws.assertCanariesIntact()` at end of `sortWithWorkspace` (`nfss_tiger.zig:140`)
EndSort ==
  /\ ~abort_hit
  /\ active_type /= "none"
  /\ active_scratch = "none"
  /\ abort_hit' = (mem_layout /= LayoutNameOf(active_type))
  /\ active_type' = "none"
  /\ UNCHANGED <<mem_layout, tls_tag, tls_ready, active_scratch, calls>>

DoneStutter ==
  /\ (abort_hit \/ (calls = MaxCalls /\ active_type = "none"))
  /\ UNCHANGED vars

Next ==
  \/ InitThread
  \/ \E t \in Types : BeginSort(t)
  \/ \E v \in {"full", "leaf", "dup"} : AcquireScratch(v)
  \/ ReleaseScratch
  \/ EndSort
  \/ DoneStutter

Spec ==
  /\ Init
  /\ [][Next]_vars
  /\ WF_vars(ReleaseScratch)
  /\ SF_vars(EndSort)

\* --- Properties ---

TypeOK ==
  /\ mem_layout \in {"uninit", "tag64", "tag32"}
  /\ tls_tag \in {0, 1, 2}
  /\ tls_ready \in BOOLEAN
  /\ active_type \in Types \cup {"none"}
  /\ active_scratch \in {"none", "full", "leaf", "dup"}
  /\ calls \in 0..MaxCalls
  /\ abort_hit \in BOOLEAN

NeverAbortsOnValidCalls == ~abort_hit

CanariesMatchActiveType ==
  active_type /= "none" => mem_layout = LayoutNameOf(active_type)

IdleMeansNoActiveScratch ==
  active_type = "none" => active_scratch = "none"

EventuallyIdle == [](active_type /= "none" => <>(active_type = "none"))
====
