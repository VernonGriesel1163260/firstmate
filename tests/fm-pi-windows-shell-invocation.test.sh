#!/usr/bin/env bash
# Native-Windows Pi extension regression for invoking tracked Bash owners through bash.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/tests/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-pi-windows-shell-invocation)

if [ "$(node -p 'process.platform')" != win32 ]; then
  echo "skip: native Windows Node required"
  exit 0
fi

# Exercise the real Bash owners too: stub-only invocation checks cannot catch
# a native BASH_SOURCE path selecting the caller's directory for sibling libs.
# Use an unrelated directory containing spaces and a private operational home.
home="$TMP_ROOT/native path home"
caller="$TMP_ROOT/unrelated caller"
mkdir -p "$home/state" "$home/config" "$caller"
export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config"

native_outcomes=$(cygpath -w "$ROOT/bin/fm-branch-outcome.sh")
# Usage loads the real libraries without exercising the unrelated symlink lock,
# which is unavailable on Windows hosts where ln -s falls back to a copy.
out=$( ( cd "$caller" && bash "$native_outcomes" --help ) 2>&1)
expect_code 2 "$?" "real outcome reader invoked through a native Windows path"
case "$out" in
  'usage: fm-branch-outcome.sh '*) ;;
  *) fail "native Windows outcome reader did not reach argument handling: $out" ;;
esac
pass "real outcome reader resolves sibling libraries outside the caller directory"

for library in \
  fm-wake-lib.sh fm-classify-lib.sh fm-dod-lib.sh fm-external-review-lib.sh \
  fm-lease-lib.sh fm-parent-channel-lib.sh fm-agent-process-lib.sh \
  fm-session-lock-lib.sh fm-tmux-lib.sh backends/herdr.sh; do
  native_library=$(cygpath -w "$ROOT/bin/$library")
  # shellcheck disable=SC2016 # source path is the child shell's first argument
  out=$( ( cd "$caller" && bash -eu -c '. "$1"' bash "$native_library" ) 2>&1)
  expect_code 0 "$?" "native Windows sourcing of $library"
  [ -z "$out" ] || fail "native sourcing of $library printed diagnostics: $out"
done
pass "audited sibling-library consumers accept native Windows source paths"

native_reconcile=$(cygpath -w "$ROOT/bin/fm-inactive-reconcile.sh")
out=$( ( cd "$caller" && bash "$native_reconcile" --help ) 2>&1)
expect_code 0 "$?" "native Windows invocation of inactive reconciliation help"

project="$TMP_ROOT/project"
mkdir -p "$project/.pi/extensions/lib" "$project/bin" "$project/state"
cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$project/.pi/extensions/"
cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" \
  "$ROOT/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$project/.pi/extensions/lib/"

cat >"$project/bin/fm-sessionstart-run.sh" <<'SH'
#!/usr/bin/env bash
printf 'sessionstart:%s\n' "$*" >> "$FM_WINDOWS_SHELL_LOG"
SH
cat >"$project/bin/fm-cd-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
printf 'cd:%s\n' "$*" >> "$FM_WINDOWS_SHELL_LOG"
SH
cat >"$project/bin/fm-arm-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm:%s\n' "$*" >> "$FM_WINDOWS_SHELL_LOG"
SH
cat >"$project/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
printf 'turnend:%s\n' "$*" >> "$FM_WINDOWS_SHELL_LOG"
SH
cat >"$project/bin/fm-operational-input.sh" <<'SH'
#!/usr/bin/env bash
printf 'operational:%s\n' "$*" >> "$FM_WINDOWS_SHELL_LOG"
input=$(cat)
if [ "$1" = encode ]; then
  printf 'encoded:%s:%s\n' "$2" "$input"
else
  printf 'not-operational\n'
fi
SH
chmod +x "$project/bin/"*.sh

log="$project/state/calls"
out=$(EXT="$project/.pi/extensions/fm-primary-turnend-guard.ts" \
  FM_HOME="$project" FM_ROOT_OVERRIDE="$project" FM_WINDOWS_SHELL_LOG="$log" \
  FM_OPERATIONAL_INPUT_SCRIPT="$project/bin/fm-operational-input.sh" \
  node --input-type=module 2>&1 <<'JS'
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const handlers = new Map();
const pi = {
  on(event, handler) { handlers.set(event, handler); },
  sendMessage() {},
};
const extension = await import(`${pathToFileURL(process.env.EXT).href}?windows=${Date.now()}`);
extension.default(pi);
const ctx = { sessionManager: { getSessionId: () => "windows-test" } };
handlers.get("session_start")({ reason: "startup" }, ctx);
await handlers.get("before_agent_start")({}, ctx);
await handlers.get("tool_call")({ type: "tool_call", toolName: "bash", input: { command: "printf test" } });
await handlers.get("agent_settled")({}, ctx);
const operational = await import(`${new URL("./lib/fm-operational-input.ts", pathToFileURL(process.env.EXT)).href}?windows=${Date.now()}`);
operational.classifyFirstmateOperationalText("probe");
let asyncInvocation;
const encoded = await operational.encodeFirstmateOperationalInputWith(
  (command, args, { input }) => {
    asyncInvocation = { command, args: [...args], input };
    return new Promise((resolve, reject) => {
      const child = spawn(command, args, { stdio: ["pipe", "pipe", "ignore"] });
      let stdout = "";
      child.stdout.on("data", (chunk) => { stdout += chunk; });
      child.on("error", reject);
      child.on("close", (status) => resolve({ status, stdout }));
      child.stdin.end(input);
    });
  },
  "branch-outcome",
  "branch result",
);
if (encoded !== "encoded:branch-outcome:branch result\n") {
  throw new Error(`unexpected encoded branch outcome: ${encoded}`);
}
if (
  asyncInvocation.command !== "bash" ||
  asyncInvocation.args.join("\0") !== [
    process.env.FM_OPERATIONAL_INPUT_SCRIPT,
    "encode",
    "branch-outcome",
  ].join("\0") ||
  asyncInvocation.input !== "branch result"
) {
  throw new Error(`unexpected async invocation: ${JSON.stringify(asyncInvocation)}`);
}
const calls = readFileSync(process.env.FM_WINDOWS_SHELL_LOG, "utf8");
for (const expected of [
  "sessionstart:--source startup --pi-prerequisite",
  "cd:--command printf test",
  "arm:--command printf test",
  "turnend:",
  "operational:classify",
  "operational:encode branch-outcome",
]) {
  if (!calls.includes(expected)) throw new Error(`missing ${expected} in:\n${calls}`);
}
JS
)
status=$?
expect_code 0 "$status" "native-Windows Pi shell seams"
[ -z "$out" ] || fail "native-Windows Pi shell seam test printed output: $out"
pass "Pi session-start, pre-tool, turn-end, and operational-input seams invoke Bash owners on native Windows"
