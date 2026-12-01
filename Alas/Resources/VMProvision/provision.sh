#!/bin/sh
# Runs a project's worktree VM playbook inside the guest. Alas stages this file next to the
# playbook files and starts it through the guest helper. See
# docs/plans/2026-12-01-vm-playbook-provisioning-design.md.
#
#   provision.sh start   detach the run and return; the run writes ./log, then ./exit
#   provision.sh stop    end a started run and everything it started
#   provision.sh run     the run itself; start runs it under nohup
set -u
dir=$(cd "$(dirname "$0")" && pwd -P) || exit 1
. "$dir/run.env" || exit 1

start() {
    rm -f "$dir/exit" "$dir/exit.tmp"
    # The helper gives the start command a process group of its own. The detached run stays
    # in it, so stop can end the run with everything it started.
    ps -o pgid= -p $$ | tr -d ' ' >"$dir/pgid" || exit 1
    nohup /bin/sh "$dir/provision.sh" run </dev/null >"$dir/log" 2>&1 &
    exit 0
}

stop() {
    [ -s "$dir/pgid" ] || exit 0
    pgid=$(cat "$dir/pgid")
    kill -s TERM -- "-$pgid" 2>/dev/null || exit 0
    i=0
    while [ "$i" -lt 20 ] && kill -s 0 -- "-$pgid" 2>/dev/null; do
        sleep 0.1
        i=$((i + 1))
    done
    kill -s KILL -- "-$pgid" 2>/dev/null
    exit 0
}

install_runner() {
    [ -f "$root/venv/.alas-ready" ] && return 0
    echo "ALAS: installing Python $ALAS_PYTHON and ansible-core"
    rm -rf "$root/venv"
    mkdir -p "$root" || return 1
    cp "$dir/uv" "$root/uv" && chmod 755 "$root/uv" || return 1
    xattr -c "$root/uv" 2>/dev/null
    "$root/uv" venv --quiet --python "$ALAS_PYTHON" "$root/venv" || return 1
    "$root/uv" pip install --quiet --python "$root/venv/bin/python" --require-hashes --only-binary :all: \
        -r "$dir/requirements.txt" || return 1
    touch "$root/venv/.alas-ready"
}

run_playbook() {
    install_runner || return 1
    if [ -f "$dir/vm/requirements.yml" ]; then
        echo "ALAS: installing collections from requirements.yml"
        "$root/venv/bin/ansible-galaxy" collection install -r "$dir/vm/requirements.yml" \
            -p "$root/collections" || return 1
    fi
    printf 'localhost ansible_connection=local ansible_python_interpreter=%s\n' \
        "$root/venv/bin/python" >"$dir/inventory.ini" || return 1
    echo "ALAS: running $ALAS_ENTRY"
    cd "$dir/vm" || return 1
    "$root/venv/bin/ansible-playbook" -i "$dir/inventory.ini" -e "@$dir/alas-vars.json" "$ALAS_ENTRY"
}

run() {
    case "$ALAS_GUEST_OS" in
    macos)
        PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
        LANG=en_US.UTF-8 ;;
    *)
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        LANG=C.UTF-8 ;;
    esac
    LC_ALL=$LANG
    export PATH LANG LC_ALL
    export ANSIBLE_NOCOLOR=1 ANSIBLE_FORCE_COLOR=0 ANSIBLE_RETRY_FILES_ENABLED=0 PYTHONUNBUFFERED=1
    unset ANSIBLE_CONFIG
    # Ansible ignores an ansible.cfg in a world-writable cwd, which the share may look like.
    [ -f "$dir/vm/ansible.cfg" ] && export ANSIBLE_CONFIG="$dir/vm/ansible.cfg"
    root="${ALAS_STATE_DIR:-$HOME/.local/share/alas-provision}/$ALAS_RUNNER_ID"
    export UV_PYTHON_INSTALL_DIR="$root/python" UV_CACHE_DIR="$root/uv-cache"
    export UV_PYTHON_PREFERENCE=only-managed UV_NO_CONFIG=1
    export ANSIBLE_COLLECTIONS_PATH="$root/collections"
    run_playbook
    status=$?
    printf '%s\n' "$status" >"$dir/exit.tmp" && mv "$dir/exit.tmp" "$dir/exit"
}

case "${1:-}" in
start) start ;;
stop) stop ;;
run) run ;;
*) echo "usage: provision.sh start|stop|run" >&2; exit 2 ;;
esac
