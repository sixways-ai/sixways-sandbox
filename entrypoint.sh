#!/bin/bash
set -euo pipefail

# Fixed system PATH for the root phase. The image ENV PATH may list directories
# under /home/sandbox, which the agent can write; root must never resolve a
# command through them. Binaries below are also called by absolute path.
SIXWAYS_SYSTEM_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
if [[ "${EUID}" -eq 0 ]]; then
    export PATH="${SIXWAYS_SYSTEM_PATH}"
fi

# The in-container sshd was retired (SixWays #560). "ssh into the sandbox" is
# now served by the governed SSH bridge in the SixWays daemon, and the agent is
# reached over `docker exec`, so this image ships no sshd, host keys, or
# AUTHORIZED_KEY handling.
#
# SixWays launches agents by overriding this entrypoint with a root bootstrap
# that prepares mounts and then drops to uid 1000. Standalone use does not need
# that bootstrap, so make the safe identity the default without adding a USER
# directive that would break the endpoint-owned launch path.
if [[ $# -eq 0 ]]; then
    set -- sleep infinity
fi

if [[ "${EUID}" -eq 0 ]]; then
    # Root phase. /home/sandbox is a persistent volume the agent can write, so
    # nothing under it may be reachable through PATH or through a symlink here.
    # PATH was fixed to system directories at the top of this script.
    home=/home/sandbox

    # Create each directory and chown it without following symlinks. A target
    # (or any parent below $home) that is a symlink is skipped, so a link
    # planted in the volume cannot redirect root's mkdir or chown elsewhere.
    # chown is never recursive here: the image creates these directories
    # sandbox-owned, so only the top-level entries need repair.
    safe_dir() {
        local target="$1" cur="$home" part
        local -a parts
        IFS=/ read -r -a parts <<<"${target#"${home}"/}"
        if [[ -L "${home}" ]]; then
            echo "[sixways] refusing symlinked ${home}" >&2
            return 0
        fi
        for part in "${parts[@]}"; do
            cur="${cur}/${part}"
            if [[ -L "${cur}" ]]; then
                echo "[sixways] skipping symlinked path ${cur}" >&2
                return 0
            fi
            if [[ ! -e "${cur}" ]]; then
                /usr/bin/mkdir "${cur}"
            fi
            if [[ ! -d "${cur}" ]]; then
                echo "[sixways] skipping non-directory ${cur}" >&2
                return 0
            fi
            /usr/bin/chown -h sandbox:sandbox "${cur}"
        done
    }

    /usr/bin/chown -h sandbox:sandbox "${home}"
    for dir in .npm .npm-global .local .local/bin .cache .cache/pip \
        .cargo .cargo/registry; do
        safe_dir "${home}/${dir}"
    done

    # After the drop the sandbox user needs the agent install directories on
    # PATH. They go after the system directories so a planted binary cannot
    # shadow a system tool. The agent CLIs have no system twin, so they are
    # still found.
    printf -v command ' %q' "$@"
    exec /usr/bin/su -s /bin/bash sandbox -c \
        "export HOME=/home/sandbox USER=sandbox LOGNAME=sandbox PATH=${SIXWAYS_SYSTEM_PATH}:/home/sandbox/.npm-global/bin:/home/sandbox/.local/bin; exec${command}"
fi

exec "$@"
