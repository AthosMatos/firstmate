Mode: omp extension background wake.

When this session owns supervision and away mode is not active:
1. Drain first with `bin/fm-wake-drain.sh`.
   After handling all emitted wakes and reconciling open decisions and unread status lines, run the exact `--ack-through` command printed as `WAKE_ACK_REQUIRED`; until then the work remains durable for idempotent re-handling after interruption.
2. Confirm the omp primary auto-loaded both project extensions from `.omp/extensions/` (omp needs no project-trust approval); if not, restart omp with `-e __FM_OMP_TURNEND_EXT__ -e __FM_OMP_EXT__` as an explicit-load fallback.
3. First cycle only: make the one required `fm_watch_arm_omp` call.
   Use `/fm-watch-arm-omp` only as a human-entered fallback.
   Never run `bin/fm-watch-arm.sh` through omp's bash tool because that foreground arm can wedge the agent and bypasses extension-owned cleanup.
4. If the extension says no live session holds the lock, run `bin/fm-session-start.sh` to reclaim the session lock, then call `fm_watch_arm_omp` again.
5. The extension starts `bin/fm-watch-arm.sh --restart`, keeps the child attached to the live omp process, and owns every later successor launch.
6. Session replacement or restart retires only the prior generation; call `fm_watch_arm_omp` once for the first cycle of the replacement session without restarting omp.
   The generation-owner contract lives in `.omp/extensions/fm-primary-omp-watch.ts`.
7. After an actionable child close, the extension rechecks session-lock ownership and verifies one successor before it delivers the follow-up wake; its bounded fallback is defined in `docs/watcher-continuity.md`.
8. Ordinary work, turn completion, and ordinary signal, stale, check, heartbeat, or other wake handling: do not call `fm_watch_arm_omp` again because continuity is extension-owned rather than model-memory-owned.
9. An unexpected child close enters bounded exponential retry, and an exhausted retry or lost session lock is surfaced as a watcher failure instead of disappearing.
10. Missing, failed, or unhealthy cycle only: if a later notification explicitly reports one of those repair conditions, drain queued wakes, inspect the failure text, call `fm_watch_arm_omp`, and restart omp with both extensions loaded if needed.
    A redundant call while the extension owns an arm child or scheduled retry is an ownership-based `watcher: unchanged` no-op, not an independent health claim.
11. Never use shell `&` for watcher supervision.
    The arm mechanism above is extension-owned, not a model tool call, but a manual recovery probe that backgrounds, pipes, or bundles the arm is denied automatically by the PreToolUse seatbelt (`bin/fm-arm-pretool-check.sh`, wired into the turn-end guard extension at `__FM_OMP_TURNEND_EXT__`).

The turn-end guard extension lives at `__FM_OMP_TURNEND_EXT__`.
The watcher extension lives at `__FM_OMP_EXT__`.
Both are tracked, project-local `.omp/extensions/*.ts` files that omp auto-discovers with no project-trust dialog (verified live, omp 18.0.11); `bin/fm-session-start.sh` reports when the running omp session has not loaded both required extensions.

Omp boundaries that differ from the Pi protocol (all verified live on omp 18.0.11, evidence in [`../verification/supervision.md`](../verification/supervision.md)):

- omp fires no `agent_settled` event, so the turn-end guard runs on `agent_end` after a bounded `ctx.isIdle()` recheck; idle flips only after the final agent_end handlers return.
- omp's `session_start` event carries no reason field, so every session open runs the full startup digest through the native run-tier adapter; that repeat is idempotent and lock-guarded rather than a lost helm.
- The Pi-only in-process supervision branch has no omp counterpart: every actionable wake, including fleet-wide heartbeat reviews, is delivered to this main conversation, and the per-actor branch lease rules do not apply on omp.
