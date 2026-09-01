#!/usr/bin/env bash
# Tests for the tracked omp primary watcher extension
# (.omp/extensions/fm-primary-omp-watch.ts).
#
# The omp extension is the port of the Pi watch bridge with the Pi-only branch
# dispatch and Calm rendering removed, so this suite pins the omp-specific
# surface: the fm_watch_arm_omp tool contract, ownership-based no-ops, the
# actionable-close successor + typed wake path, lock gating, and the loaded
# marker the supervision verdict reads.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-omp-watch-extension)
EXT="$ROOT/.omp/extensions/fm-primary-omp-watch.ts"
# Node 24 warns when these test-only dynamic imports load tracked ESM plugins
# from a clean checkout with no tracked .opencode/package.json; the warning is
# unrelated to plugin output, which the assertions intentionally require empty.
export NODE_NO_WARNINGS=1

# One owner for the readiness budget every unready-successor path can spend.
# The successor arm starts through a login shell, so the budget must outlast a
# cold login-shell start; keep it an order of magnitude over the ~200ms an
# idle login shell costs (mirrors the Pi suite's constant).
ARM_READY_TIMEOUT_MS=2000

install_omp_watch_extension_fixture() {
  local repo=$1
  mkdir -p "$repo/.omp/extensions/lib" "$repo/bin"
  cp "$EXT" "$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-operational-input.ts" "$repo/.omp/extensions/lib/fm-operational-input.ts"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  chmod +x "$repo/bin/fm-operational-input.sh"
}

test_omp_tool_metadata_and_result_shape() {
  local repo home plugin out status
  repo="$TMP_ROOT/omp-tool-result-root"
  home="$TMP_ROOT/omp-tool-result-home"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" node --input-type=module 2>&1 <<'EOF'
import { writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async () => {},
};
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (!tool) throw new Error("omp watch tool was not registered");
if (tool.label !== "Arm firstmate watcher") throw new Error(`unexpected label: ${tool.label}`);
if (tool.parameters?.type !== "object") throw new Error("tool parameters are not a plain object schema");
if (!tool.description.includes("first required omp watcher cycle")) throw new Error(`tool description omitted the first-cycle condition: ${tool.description}`);
if (!tool.description.includes("Never run bin/fm-watch-arm.sh through bash")) throw new Error(`tool description omitted the bash prohibition: ${tool.description}`);
const result = await tool.execute();
if (!Array.isArray(result.content) || result.content[0]?.type !== "text") {
  throw new Error(`invalid tool content: ${JSON.stringify(result)}`);
}
if (!result.content[0].text.includes("started omp extension arm child")) {
  throw new Error(`unexpected tool text: ${result.content[0].text}`);
}
if (!result.content[0].text.includes("future ordinary re-arms are automatic")) {
  throw new Error(`initial tool result omitted automatic continuation guidance: ${result.content[0].text}`);
}
if (!result.content[0].text.includes("only after a later notification says the cycle is missing, failed, or unhealthy")) {
  throw new Error(`initial tool result omitted the repair-only condition: ${result.content[0].text}`);
}
if (result.details?.ok !== true || result.details?.message !== result.content[0].text) {
  throw new Error(`invalid tool details: ${JSON.stringify(result.details)}`);
}
EOF
)
  status=$?
  expect_code 0 "$status" "omp custom tool must expose first-cycle or repair-only metadata and return the tool result shape"
  [ -z "$out" ] || fail "omp tool-result test printed output: $out"
  pass "omp custom tool exposes repair-only metadata and returns automatic-continuation guidance"
}

test_omp_redundant_tool_call_is_owned_noop() {
  local repo home plugin log stop out status
  repo="$TMP_ROOT/omp-redundant-tool-root"
  home="$TMP_ROOT/omp-redundant-tool-home"
  log="$TMP_ROOT/omp-redundant-tool.log"
  stop="$TMP_ROOT/omp-redundant-tool.stop"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --handling-delivered) exit 0 ;;
esac
printf 'arm\n' >> "${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$FM_STOP_FILE" ]; do sleep 0.02; done
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_STOP_FILE="$stop" node --input-type=module 2>&1 <<'EOF'
import { existsSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async () => {},
};
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
const initial = await tool.execute();
if (!initial.content[0]?.text.includes("started omp extension arm child")) {
  throw new Error(`initial call did not start the arm child: ${initial.content[0]?.text}`);
}
const redundant = await tool.execute();
if (!redundant.content[0]?.text.includes("omp extension already owns an arm child; no manual re-arm needed")) {
  throw new Error(`redundant call omitted ownership-based no-op guidance: ${redundant.content[0]?.text}`);
}
if (/^watcher: healthy\b/.test(redundant.content[0]?.text)) {
  throw new Error(`redundant call overclaimed independent health: ${redundant.content[0]?.text}`);
}
for (let i = 0; i < 100 && !existsSync(process.env.FM_ARM_LOG); i += 1) {
  await new Promise((resolve) => setTimeout(resolve, 10));
}
if (!existsSync(process.env.FM_ARM_LOG)) throw new Error("the arm child never ran");
writeFileSync(process.env.FM_STOP_FILE, "stop\n");
EOF
)
  status=$?
  expect_code 0 "$status" "omp redundant tool call must stay an ownership-based no-op"
  [ -z "$out" ] || fail "omp redundant tool test printed output: $out"
  [ "$(wc -l < "$log" | tr -d '[:space:]')" = 1 ] \
    || fail "redundant tool call spawned another arm: $(cat "$log")"
  pass "omp redundant tool call is an ownership-based no-op that never re-arms"
}

test_omp_actionable_close_arms_successsor_and_wakes_once() {
  local repo home plugin log stop out status
  repo="$TMP_ROOT/omp-actionable-root"
  home="$TMP_ROOT/omp-actionable-home"
  log="$TMP_ROOT/omp-actionable.log"
  stop="$TMP_ROOT/omp-actionable.stop"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  # First arm closes actionable (signal:); every later invocation is the
  # successor, which reports readiness with the recovery generation and parks
  # until the stop file. --handling-delivered confirms the wake handoff.
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --handling-delivered) exit 0 ;;
  --restart)
    if [ ! -f "${FM_FIRST_ARM_DONE:-}" ]; then
      : > "${FM_FIRST_ARM_DONE:?}"
      printf 'signal: crew test-signal\n'
      exit 0
    fi
    printf 'arm\n' >> "${FM_ARM_LOG:?}"
    printf 'watcher: started pid=%s (beacon fresh) recovery-generation=test-gen-1\n' "$$"
    trap 'exit 0' TERM INT
    while [ ! -e "$FM_STOP_FILE" ]; do sleep 0.02; done
    ;;
esac
exit 0
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_STOP_FILE="$stop" FM_FIRST_ARM_DONE="$TMP_ROOT/omp-actionable-first" FM_OMP_ARM_READY_TIMEOUT_MS="$ARM_READY_TIMEOUT_MS" node --input-type=module 2>&1 <<'EOF'
import { existsSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
let prompt = "";
let followUp = false;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async (message, options) => {
    prompt = message;
    followUp = options?.deliverAs === "followUp";
  },
};
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
const initial = await tool.execute();
if (!initial.content[0]?.text.includes("started omp extension arm child")) {
  throw new Error(`initial call did not start the arm child: ${initial.content[0]?.text}`);
}
for (let i = 0; i < 250 && !prompt; i += 1) {
  await new Promise((resolve) => setTimeout(resolve, 20));
}
if (!prompt.startsWith("\u2063FIRSTMATE_OP: v1 watcher: ")) {
  throw new Error(`untyped operational follow-up: ${prompt}`);
}
if (!followUp) throw new Error("the actionable wake was not delivered as a follow-up");
if (!prompt.includes("signal: crew test-signal")) {
  throw new Error(`the actionable reason was not delivered: ${prompt}`);
}
if (!existsSync(process.env.FM_ARM_LOG)) throw new Error("no successor arm was started before the wake");
writeFileSync(process.env.FM_STOP_FILE, "stop\n");
EOF
)
  status=$?
  expect_code 0 "$status" "omp actionable close must restore continuity before delivering one typed wake"
  [ -z "$out" ] || fail "omp actionable-close test printed output: $out"
  [ "$(wc -l < "$log" | tr -d '[:space:]')" = 1 ] \
    || fail "expected exactly one successor arm, saw: $(cat "$log")"
  pass "omp actionable close arms one successor and delivers exactly one typed follow-up wake"
}

test_omp_missing_lock_refuses_arm() {
  local repo home plugin out status
  repo="$TMP_ROOT/omp-missing-lock-root"
  home="$TMP_ROOT/omp-missing-lock-home"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";

let tool = null;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async () => {},
};
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
const result = await tool.execute();
if (result.details?.ok !== false) throw new Error(`missing lock armed anyway: ${JSON.stringify(result.details)}`);
if (!result.content[0].text.includes("no live session holds the lock")) {
  throw new Error(`unexpected refusal text: ${result.content[0].text}`);
}
if (!result.content[0].text.includes("bin/fm-session-start.sh")) {
  throw new Error(`refusal omitted the reclaim step: ${result.content[0].text}`);
}
EOF
)
  status=$?
  expect_code 0 "$status" "omp arm must refuse without a live session lock"
  [ -z "$out" ] || fail "omp missing-lock test printed output: $out"
  pass "omp arm refuses and points at session-start when no lock is held"
}

test_omp_other_session_lock_is_read_only() {
  local repo home plugin out status
  repo="$TMP_ROOT/omp-other-lock-root"
  home="$TMP_ROOT/omp-other-lock-home"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  printf '1\n' > "$home/state/.lock"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";

let tool = null;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async () => {},
};
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
const result = await tool.execute();
if (result.details?.ok !== false) throw new Error(`another session's lock armed anyway: ${JSON.stringify(result.details)}`);
if (!result.content[0].text.includes("read-only")) {
  throw new Error(`unexpected refusal text: ${result.content[0].text}`);
}
EOF
)
  status=$?
  expect_code 0 "$status" "omp arm must stay read-only under another session's lock"
  [ -z "$out" ] || fail "omp other-lock test printed output: $out"
  pass "omp arm reports read-only when another firstmate session holds the lock"
}

test_omp_extension_writes_loaded_marker() {
  local repo home plugin marker out status
  repo="$TMP_ROOT/omp-marker-root"
  home="$TMP_ROOT/omp-marker-home"
  marker="$home/state/.omp-watch-extension-loaded"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" node --input-type=module 2>&1 <<'EOF'
import { readFileSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";

const pi = {
  on() {},
  registerCommand() {},
  registerTool() {},
  sendUserMessage: async () => {},
};
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
const marker = readFileSync(`${process.env.FM_HOME}/state/.omp-watch-extension-loaded`, "utf8");
const [version, pid] = marker.trim().split("\n");
const expected = `sha256:${createHash("sha256").update(readFileSync(process.env.PLUGIN)).digest("hex")}`;
if (version !== expected) throw new Error(`marker version mismatch: ${version} vs ${expected}`);
if (pid !== String(process.pid)) throw new Error(`marker pid mismatch: ${pid}`);
EOF
)
  status=$?
  expect_code 0 "$status" "omp watch extension must record its build and session pid"
  [ -z "$out" ] || fail "omp marker test printed output: $out"
  [ -f "$marker" ] || fail "the loaded marker was not written"
  pass "omp watch extension writes the version-and-pid loaded marker"
}

test_omp_tool_metadata_and_result_shape
test_omp_redundant_tool_call_is_owned_noop
test_omp_actionable_close_arms_successsor_and_wakes_once
test_omp_missing_lock_refuses_arm
test_omp_other_session_lock_is_read_only
test_omp_extension_writes_loaded_marker
