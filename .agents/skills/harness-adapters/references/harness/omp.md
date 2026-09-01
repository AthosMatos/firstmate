# omp (Oh My Pi)

Verified on 2026-09-01 with omp 18.0.11 (homebrew, `/opt/homebrew/bin/omp`, native arm64 binary) unless a fact gives another version.
omp is a Pi-derived coding agent: it exposes the same extension API surface as Pi under different package names, so the tracked `.omp/extensions/*.ts` files keep local structural types instead of importing Pi's packages.

## Operating facts

| Fact | Value |
|---|---|
| Busy state | The Firstmate-owned extension's `agent_start` marks busy and `agent_end`, confirmed by a bounded `ctx.isIdle()` recheck, marks idle; omp reports idle only after its final `agent_end` handlers return, and fires no `agent_settled` at all. |
| Exit command | `/quit`. |
| Interrupt | Single Escape. |
| Skill invocation | No separate verified form beyond normal command behavior; use natural language when the exact command is uncertain. |
| Model flag | `--model <model>` (fuzzy match). |
| Effort flag | `--thinking <off\|minimal\|low\|medium\|high\|xhigh\|max\|auto>`; firstmate maps low..max as for Pi. |
| Model discovery | Run `omp models [search]`. |

omp has no permission system beyond its own approval modes, so workers are always autonomous.
`bin/fm-spawn.sh --help` owns the executable-pinning mechanics; omp is resolved from PATH once like the Pi family and has no `--tui-mode` flag.

Keep the instructions as one positional argument, exactly as for Pi.

omp discovers project-local extensions from `.omp/extensions/*.ts` with no project-trust dialog, so a fresh worktree needs no trust interaction.
It also sets BOTH `OMPCODE=1` and the Claude-compatible `CLAUDECODE=1` for children; `bin/fm-harness.sh` tests OMPCODE first, and `bin/fm-spawn.sh` clears a foreign OMPCODE at every other harness's launch boundary.

## Worker turn-end extension

`bin/fm-spawn.sh` keeps the worker turn-end extension in `state/<task-id>.omp-ext.ts`, outside the worktree, mirroring the Pi family's placement.
The extension listens for omp's `turn_end` event for the watcher's wake notification and uses `agent_start` plus the `agent_end`-with-`isIdle()`-recheck pair for semantic busy state, because omp fires no `agent_settled`.

## Primary integration

The primary integration was verified live on 2026-09-01 against a real interactive omp 18.0.11 TUI in a throwaway home.
`.omp/extensions/fm-primary-turnend-guard.ts` runs the guard on `agent_end` after a bounded `ctx.isIdle()` recheck (omp's idle flips only after the final agent_end handlers) and uses `pi.sendUserMessage(..., { deliverAs: "followUp" })` to force one guarded follow-up when `bin/fm-turnend-guard.sh` returns 2, exactly like Pi's passive adapter.
The same file wires both PreToolUse seatbelts over `tool_call` with `--command`; returning `{block: true, reason}` prevents execution, verified live against a real bash-arm attempt (`[watcher-nested]` deny observed).

The primary watcher protocol requires `.omp/extensions/fm-primary-omp-watch.ts`.
The engine auto-discovers both tracked project-local extensions with no trust dialog.
The model arms through the `fm_watch_arm_omp` tool, never through a foreground shell arm; `/fm-watch-arm-omp` is the human-entered fallback, verified live.
The tool result and clean-exit fallback are owned by `docs/supervision-protocols/omp.md`.
`bin/fm-session-start.sh` reports when the live omp session has not loaded both extensions and names the `-e` explicit-load fallback.

When a secondmate is launched on omp, `bin/fm-spawn.sh --secondmate` launches the resolved executable with both `-e .omp/extensions/fm-primary-turnend-guard.ts` and `-e .omp/extensions/fm-primary-omp-watch.ts`.
Both files already exist in the secondmate home's git worktree.

## Boundaries that differ from Pi

- No `agent_settled` event: the turn-end guard and busy state run on `agent_end` plus the bounded `isIdle()` recheck.
- `session_start` carries no reason field, so every session open runs the full startup digest; the repeat is lock-guarded and idempotent, the same shape as Cursor's source-free open.
- `/compact` fires `session_compact` and the re-emit digest reaches model context (verified live), so compaction coverage matches Pi's.
- The Pi-only in-process supervision branch has no omp counterpart: every actionable wake, including heartbeat reviews, goes to the main conversation.
