#!/usr/bin/env bash
# Bounded native ACL + real process-group regressions, including Git Bash noacl.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=bin/fm-pr-lib.sh
. "$ROOT/bin/fm-pr-lib.sh"
# shellcheck source=bin/fm-check-lib.sh
. "$ROOT/bin/fm-check-lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-private-records)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
H="$TMP_ROOT/home"
mkdir -p "$H/state"
fm_test_track_procevent_home "$H" "$FM_PROCEVENT_CLAIM_ROOT"
export FM_HOME="$H" FM_STATE_OVERRIDE="$H/state"
# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"
# shellcheck source=bin/fm-procevent-lib.sh
. "$ROOT/bin/fm-procevent-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"
file="$TMP_ROOT/private record 'quoted'"
printf 'private\n' > "$file"
device=$(fm_pr_file_device "$TMP_ROOT")
fm_pr_private_file_secure 600 "$file"
for mask in 022 077; do
  (umask "$mask"; fm_pr_private_file_valid "$file" 600 "$device") || fail "private file rejected under $mask"
done

if fm_pr_windows_permissions; then
  # Native ACL mutations, not chmod/stat stubs. Exercise paths with spaces and
  # quotes without interpolating a pathname into PowerShell source text.
  export FM_TEST_ACL_PATH
  FM_TEST_ACL_PATH=$(cygpath -w "$file")
  mutate_acl() {
    powershell.exe -NoProfile -NonInteractive -Command \
      "\$ErrorActionPreference='Stop'; \$p=\$env:FM_TEST_ACL_PATH; \$a=[System.IO.File]::GetAccessControl(\$p,[System.Security.AccessControl.AccessControlSections]::Access); $1; [System.IO.File]::SetAccessControl(\$p,\$a)" </dev/null
  }
  rejected_both() {
    local mask
    for mask in 022 077; do
      if (umask "$mask"; fm_pr_private_file_valid "$file" 600 "$device") 2>/dev/null; then
        fail "$1 accepted under $mask"
      fi
    done
  }
  mutate_acl "\$s=New-Object System.Security.Principal.SecurityIdentifier('S-1-1-0'); \$a.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(\$s,'Read','Allow')))"
  rejected_both 'Everyone read grant'
  fm_pr_private_file_secure 600 "$file"
  mutate_acl "\$s=New-Object System.Security.Principal.SecurityIdentifier('S-1-5-11'); \$a.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(\$s,'Modify','Allow')))"
  rejected_both 'Authenticated Users modify grant'
  fm_pr_private_file_secure 600 "$file"
  mutate_acl "\$s=[System.Security.Principal.WindowsIdentity]::GetCurrent().User; \$a.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(\$s,'Write','Deny')))"
  rejected_both 'deny ACE'
  fm_pr_private_file_secure 600 "$file"
  mutate_acl "\$s=New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18'); \$a.PurgeAccessRules(\$s)"
  rejected_both 'missing trusted principal'
  fm_pr_private_file_secure 600 "$file"
  mutate_acl '$a.SetAccessRuleProtection($false,$true)'
  rejected_both 'inherited permissions'
  fm_pr_private_file_secure 600 "$file"
else
  chmod 644 "$file"
  if fm_pr_private_file_valid "$file" 600 "$device"; then fail 'public mode accepted'; fi
  fm_pr_private_file_secure 600 "$file"
fi
ln "$file" "$TMP_ROOT/link"
if fm_pr_private_file_valid "$file" 600 "$device"; then fail 'hard-linked record accepted'; fi
rm -f "$TMP_ROOT/link"

# Custom check publication and snapshot validation use the same ACL authority.
printf '#!/usr/bin/env bash\nexit 0\n' > "$H/state/sample.check.sh"
fm_pr_private_file_secure 700 "$H/state/sample.check.sh"
(umask 022; FM_HOME="$H" bash "$ROOT/bin/fm-check-register.sh" sample)
for mask in 022 077; do
  (umask "$mask"; fm_custom_check_registered "$H/state" sample)
done
fm_custom_check_snapshot_prepare "$H/state" sample
fm_pr_private_file_valid "$FM_CUSTOM_CHECK_SNAPSHOT" 600 "$(fm_pr_file_device "$H/state")"
fm_custom_check_snapshot_cleanup

# Publication's locked primitive is safe here: this fixture has no concurrent
# callers or runners. Verify the resulting record, not the shell's stat view.
publication="$TMP_ROOT/publication-state"
mkdir "$publication"
(umask 022; fm_procevent_registration_publish_locked "$publication" when sample bash -c 'exit 0')
for mask in 022 077; do
  (umask "$mask"; fm_pr_private_file_valid "$(fm_procevent_registry_dir "$publication")/sample.source" 600 "$(fm_pr_file_device "$publication")")
done

# Exercise the actual production launch boundary and its group namespace even
# on Windows hosts without permission to create the locks' native symlinks.
cat > "$TMP_ROOT/group.sh" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$$" > "$1"
[ "$FM_PROCEVENT_RUNNER_GROUP" = "$$" ] || exit 12
sleep 60 &
printf '%s\n' "$!" > "$2"
wait
SH
fm_procevent_isolate_process wait bash "$TMP_ROOT/group.sh" "$TMP_ROOT/group.pid" "$TMP_ROOT/group-child.pid" &
launcher=$!
group=''
cleanup_group() {
  if [ -n "$group" ] && [ "$(fm_procevent_process_group "$group" 2>/dev/null || true)" = "$group" ]; then
    kill -KILL -"$group" 2>/dev/null || true
  fi
  fm_test_cleanup
}
trap cleanup_group EXIT
for _ in $(seq 1 100); do
  [ ! -s "$TMP_ROOT/group-child.pid" ] || break
  sleep 0.1
done
[ -s "$TMP_ROOT/group-child.pid" ] || fail 'isolated process did not start'
group=$(< "$TMP_ROOT/group.pid")
group_child=$(< "$TMP_ROOT/group-child.pid")
[ "$group" != "$$" ] || fail 'launcher reused caller'
[ "$(fm_procevent_process_group "$group")" = "$group" ] || fail 'runner is not its group leader'
[ "$(fm_procevent_process_group "$group_child")" = "$group" ] || fail 'child not in runner group'
identity=$(fm_pid_identity "$group")
fm_procevent_pid_state "$group" "$identity" || fail 'runner ownership cannot be proved'
if fm_procevent_pid_state "$group" wrong-identity; then fail 'wrong runner identity accepted'; fi
if fm_procevent_process_group 999999999 2>/dev/null; then fail 'absent process has a group'; fi
kill -TERM -"$group"
wait "$launcher" 2>/dev/null || true
for _ in $(seq 1 50); do
  kill -0 "$group_child" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$group_child" 2>/dev/null; then fail 'group stop left child alive'; fi
group=''
printf 'native private-record ACL and real runner group checks passed\n'

# Native symlink permission is independent of ACL and process-group support.
# MSYS ln -s may silently copy directories, making the existing lock algorithm
# spin forever. Do not disguise that unrelated platform limitation as a pass.
mkdir "$TMP_ROOT/link-owner"
ln -s "$TMP_ROOT/link-owner" "$TMP_ROOT/lock-link"
if [ ! -L "$TMP_ROOT/lock-link" ]; then
  printf 'SKIP: full when arm/stop requires native directory symlinks; ln -s copied on this host\n'
  exit 0
fi

# A false condition leaves a live runner and its real blocked child to stop.
# This covers launch leadership, identity, group signalling, and claim cleanup
# together, rather than merely testing a replacement ps parser.
cat > "$TMP_ROOT/condition.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" > "$1"
sleep 60
exit 1
SH
fm_run_timed 90 env FM_HOME="$H" bash "$ROOT/bin/fm-procevent-when.sh" arm private-test --interval 0.1 \
  --condition bash "$TMP_ROOT/condition.sh" "$TMP_ROOT/child.pid" \
  --action bash -c 'exit 0'
for _ in $(seq 1 100); do
  [ ! -s "$TMP_ROOT/child.pid" ] || break
  sleep 0.1
done
[ -s "$TMP_ROOT/child.pid" ] || fail 'runner never launched its condition child'
child=$(< "$TMP_ROOT/child.pid")
kill -0 "$child" || fail 'condition exited before stop test'
fm_run_timed 90 env FM_HOME="$H" bash "$ROOT/bin/fm-procevent.sh" stop when-private-test
for _ in $(seq 1 50); do
  kill -0 "$child" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$child" 2>/dev/null; then fail 'stop left the condition child alive'; fi
printf 'all private-record ACL and runner ownership tests passed\n'
