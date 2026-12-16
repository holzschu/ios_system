#!/bin/bash
# Run `man ls` with its pager in a tmux pane (a shell worker) of an installed
# a-Shell mini on an iOS Simulator, with the app's $HOME/tmp read-only as a
# worker sees it on a device. See tests/README.md, "mandoc pager in a worker".
# Do not run two copies against the same app: they share .profile and tmp.
set -euo pipefail
if [ "$#" -ne 1 ]; then
    echo 'usage: mandoc-worker-pager.sh SIMULATOR-UDID' >&2
    exit 64
fi
udid=$1 bundle=AsheKube.app.a-Shell-mini
data=$(xcrun simctl get_app_container "$udid" "$bundle" data)
documents=$data/Documents
profile=$documents/.profile
if [ -L "$profile" ]; then
    echo "mandoc-worker-pager.sh: $profile is a symlink; not touching it" >&2
    exit 1
fi
# terminate also fails when the app is not running, so check launchd instead.
stop_app() {
    xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        xcrun simctl spawn "$udid" launchctl list | grep -qF "UIKitApplication:$bundle[" || return 0
        sleep 1
    done
    echo "mandoc-worker-pager.sh: $bundle is still running" >&2
    return 1
}
# Stop the app before touching its files.
stop_app
tmp_mode=$(stat -f %Lp "$data/tmp")
saved=$(mktemp)
had_profile=no case_dir=
if [ -e "$profile" ]; then
    cp -p "$profile" "$saved"
    cmp -s "$profile" "$saved"
    had_profile=yes
fi
# Each step runs even if another fails; the backup stays if it cannot be restored.
restore() {
    local failed=0
    stop_app || failed=1
    if [ "$had_profile" = yes ]; then
        if ! cp -p "$saved" "$profile" || ! rm -f "$saved"; then
            echo "mandoc-worker-pager.sh: check $profile; backup kept at $saved" >&2
            failed=1
        fi
    else
        rm -f "$profile" "$saved" || failed=1
    fi
    chmod "$tmp_mode" "$data/tmp" || failed=1
    if [ -n "$case_dir" ]; then rm -rf "$case_dir" || failed=1; fi
    return "$failed"
}
trap 'restore || true' EXIT
case_dir=$(mktemp -d "$documents/mandoc-worker-pager-XXXXXX")
case_name=${case_dir##*/}
cat > "$case_dir/probe.sh" <<EOF
d=\$HOME/Documents/$case_name
echo "worker=\${ASHELL_WORKER_PID:-none}" > "\$d/result"
echo "tmpdir=\$TMPDIR" >> "\$d/result"
MANPAGER="sh \$d/pager.sh" man ls
echo "status=\$?" >> "\$d/result"
EOF
cat > "$case_dir/pager.sh" <<EOF
cp "\$1" "\$HOME/Documents/$case_name/page"
echo "pager_file=\$1" >> "\$HOME/Documents/$case_name/result"
EOF
cat > "$profile" <<EOF
tmux new-session -d -s $case_name "sh ~/Documents/$case_name/probe.sh; sleep 60"
sleep 15
tmux capture-pane -p -t $case_name > ~/Documents/$case_name/pane
echo done > ~/Documents/$case_name/done
EOF
chmod 555 "$data/tmp"
xcrun simctl launch "$udid" "$bundle" >/dev/null
for _ in $(seq 60); do [ -f "$case_dir/done" ] && break; sleep 1; done
cat "$case_dir/result" "$case_dir/pane" 2>/dev/null | grep -v '^$' || true
# The pager file must be in the worker's own TMPDIR (compared without trailing slashes).
tmpdir=$(sed -n 's/^tmpdir=//p' "$case_dir/result" 2>/dev/null | sed 's#/*$##' || true)
pager_dir=$(sed -n 's/^pager_file=//p' "$case_dir/result" 2>/dev/null | sed 's#/[^/]*$##; s#/*$##' || true)
passed=no
if grep -q '^worker=[0-9]' "$case_dir/result" 2>/dev/null && grep -qx 'status=0' "$case_dir/result" &&
    grep -q 'LS(1)' "$case_dir/page" 2>/dev/null && [ -n "$tmpdir" ] && [ "$pager_dir" = "$tmpdir" ]; then
    passed=yes
fi
trap - EXIT
restored=yes
restore || restored=no
if [ "$passed" = yes ] && [ "$restored" = yes ]; then
    echo MANDOC_WORKER_PAGER_PASS
else
    echo MANDOC_WORKER_PAGER_FAIL
    exit 1
fi
