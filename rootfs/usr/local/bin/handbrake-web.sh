#!/usr/bin/env bash
# Usage: handbrake-web.sh <pre-session|post-config>
#
# Maps jlesage's WEB_* variables onto what the LinuxServer Selkies base already
# provides, instead of reimplementing a file manager, a terminal, a clipboard
# bridge or an auth layer:
#
#   WEB_FILE_MANAGER*  -> FILE_MANAGER_PATH, SELKIES_FILE_TRANSFERS and the
#                         sidebar's file panel
#   WEB_TERMINAL*      -> DISABLE_TERMINALS and a window manager keybind
#   WEB_NOTIFICATION   -> a themed dunstrc (dunst itself is started by
#                         /defaults/autostart, inside the desktop session)
#
# Not mapped, because the base already covers them and a second variable for
# the same job would only add a way to get it wrong:
#   WEB_AUDIO                 -> PulseAudio + SELKIES_AUDIO_ENABLED, on by default
#   WEB_HOST_CLIPBOARD_SYNC   -> SELKIES_CLIPBOARD_ENABLED, on by default
#   WEB_AUTHENTICATION*       -> CUSTOM_USER / PASSWORD
#   SECURE_CONNECTION         -> HTTPS on 3001, always
#   ENABLE_CJK_FONT           -> fonts-noto-cjk, always installed
#
# Two phases, both ordered before svc-selkies:
#
#   pre-session   runs from init-handbrake-web and sets the environment Selkies
#                 reads when it starts: FILE_MANAGER_PATH is the one folder the
#                 sidebar browses and uploads to and /api/files/ lists, and an
#                 empty SELKIES_FILE_TRANSFERS turns both off.
#   post-config   runs from init-handbrake-web-post after init-handbrake, which
#                 puts a fresh /etc/xdg/openbox/rc.xml in place, and adds the
#                 terminal keybind to it.
#
# All logging goes to stderr because resolve_allowed() prints its result on
# stdout.
set -u

log() { echo "[handbrake-web] $*" >&2; }

truthy() {
    case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
        1|true|yes|on) return 0 ;;
        *) return 1 ;;
    esac
}

set_env() {
    mkdir -p /run/s6/container_environment
    printf '%s' "$2" > "/run/s6/container_environment/$1"
}

SYS_RC_XML="/etc/xdg/openbox/rc.xml"
USER_RC_XML="/config/.config/openbox/rc.xml"
TERMINAL_LAUNCHER="/usr/local/bin/handbrake-terminal.sh"

# Paths the file manager never publishes. /config holds the WebUI's TLS private
# key at /config/ssl/cert.key, which anyone reaching the port could download;
# the rest are the container's own internals. Subdirectories such as
# /config/hooks stay allowed, only these exact paths are refused.
FORBIDDEN_PATHS="/ /bin /boot /config /dev /etc /lib /lib64 /proc /root /run /sbin /sys /usr /var"

# Reject anything that could break out of a shell word. Glob characters are
# rejected too: the published folder is used as a case pattern when denied
# paths are matched against it, where a "*" would silently over-match.
safe_path() {
    case "$1" in
        "")  return 1 ;;
        /*)  : ;;
        *)   return 1 ;;
    esac
    case "$1" in
        *[\"\\\$\;\{\}\#\`\'\*\?\[\]]*) return 1 ;;
    esac
    # $'\n' rather than $(printf '\n'): command substitution strips the
    # newline, and *""* would then match every path.
    case "$1" in
        *$'\n'*) return 1 ;;
    esac
    return 0
}

forbidden() {
    local p="${1%/}" f
    [ -z "${p}" ] && p="/"
    for f in ${FORBIDDEN_PATHS}; do
        [ "${p}" = "${f}" ] && return 0
    done
    return 1
}

# Prints one absolute, existing, permitted directory per line.
resolve_allowed() {
    local setting="${WEB_FILE_MANAGER_ALLOWED_PATHS:-AUTO}"
    local list="" p i max
    if [ "${setting}" = "AUTO" ]; then
        max="${AUTOMATED_CONVERSION_MAX_WATCH_FOLDERS:-5}"
        case "${max}" in ''|*[!0-9]*) max=5 ;; esac
        [ "${max}" -lt 1 ] && max=1
        for (( i = 1; i <= max; i++ )); do
            if [ "${i}" -eq 1 ]; then
                list="${list}/watch"$'\n'
            else
                list="${list}/watch${i}"$'\n'
            fi
        done
        if [ "${AUTOMATED_CONVERSION_WATCH_DIR:-AUTO}" != "AUTO" ]; then
            list="${list}${AUTOMATED_CONVERSION_WATCH_DIR}"$'\n'
        fi
        list="${list}${AUTOMATED_CONVERSION_OUTPUT_DIR:-/output}"$'\n'
        list="${list}/output"$'\n'
        list="${list}/storage"$'\n'
    else
        # Comma-separated, so paths may contain spaces. Never split on IFS here.
        list="$(printf '%s' "${setting}" | tr ',' '\n')"$'\n'
    fi

    printf '%s' "${list}" | while IFS= read -r p; do
        p="${p%/}"
        [ -n "${p}" ] || continue
        if ! safe_path "${p}"; then
            log "WARNING: ignoring allowed path '${p}': not absolute, or it contains a character that is unsafe in a path setting"
            continue
        fi
        if forbidden "${p}"; then
            log "REFUSED allowed path '${p}': publishing it would expose container internals."
            log "        /config in particular holds the WebUI TLS private key (/config/ssl/cert.key)."
            log "        Point WEB_FILE_MANAGER_ALLOWED_PATHS at data mounts such as /output, /watch or /storage."
            continue
        fi
        [ -d "${p}" ] || continue
        printf '%s\n' "${p}"
    done | awk '!seen[$0]++'
}

# Selkies serves exactly one folder and refuses a symlink that leads out of it,
# so the allowed paths cannot be combined under one root. The first one the
# container user can write is published, which under AUTO is /watch: upload a
# video in the browser and the watch-folder daemon converts it.
pick_root() {
    local p
    while IFS= read -r p; do
        [ -n "${p}" ] || continue
        if s6-setuidgid abc /usr/bin/test -w "${p}" 2>/dev/null; then
            printf '%s' "${p}"
            return 0
        fi
    done < <(resolve_allowed)
    printf '%s' "/config/Desktop"
}

# Prints the first denied path that lies inside the published folder, or that
# contains it. Selkies has no way to hide part of its folder.
denied_conflict() {
    local root="$1" d
    while IFS= read -r d; do
        d="${d%/}"
        [ -n "${d}" ] || continue
        if ! safe_path "${d}"; then
            log "WARNING: ignoring denied path '${d}': not absolute, or unsafe characters"
            continue
        fi
        case "${d}/" in
            "${root}"/*) printf '%s' "${d}"; return 0 ;;
        esac
        case "${root}/" in
            "${d}"/*) printf '%s' "${d}"; return 0 ;;
        esac
    # printf '%s\n' because `while read` drops a last line without a newline,
    # which would lose a single denied path.
    done < <(printf '%s\n' "${WEB_FILE_MANAGER_DENIED_PATHS:-}" | tr ',' '\n')
    return 1
}

file_manager_off() {
    # An empty SELKIES_FILE_TRANSFERS turns off Selkies' upload, download and
    # /api/files/, and SELKIES_UI_SIDEBAR_SHOW_FILES=false hides the sidebar panel.
    set_env SELKIES_FILE_TRANSFERS ""
    set_env SELKIES_UI_SIDEBAR_SHOW_FILES "false"
}

write_dunstrc() {
    local dir="/config/.config/dunst" bg fg frame
    case "$(printf '%s' "${HANDBRAKE_THEME:-dark}" | tr '[:upper:]' '[:lower:]')" in
        light|adwaita) bg="#ffffff"; fg="#1f2328"; frame="#c9ccd1" ;;
        *)             bg="#242424"; fg="#e3e3e3"; frame="#3d3d3d" ;;
    esac
    mkdir -p "${dir}"
    cat > "${dir}/dunstrc" <<EOF
# Written by handbrake-web.sh on every container start, do not edit.
# Colours follow HANDBRAKE_THEME so a notification never flashes a white box
# across a dark desktop.
[global]
    monitor = 0
    follow = none
    width = 440
    height = 200
    origin = top-right
    offset = 24x24
    frame_width = 1
    frame_color = "${frame}"
    separator_color = frame
    font = DejaVu Sans 10
    markup = full
    format = "<b>%s</b>\n%b"
    icon_position = left
    max_icon_size = 48
    corner_radius = 8
    ignore_newline = no

[urgency_low]
    background = "${bg}"
    foreground = "${fg}"
    timeout = 6

[urgency_normal]
    background = "${bg}"
    foreground = "${fg}"
    timeout = 8

[urgency_critical]
    background = "${bg}"
    foreground = "${fg}"
    frame_color = "#e01b24"
    timeout = 0
EOF
    chown -R abc:abc "${dir}" 2>/dev/null || true
}

phase_pre_session() {
    mkdir -p /run/handbrake

    # The desktop session runs as abc and writes its DISPLAY and D-Bus address
    # here (see /defaults/autostart) so the root-supervised watch daemon can send
    # notifications into it. /run/handbrake is root-owned, so the file has to be
    # created with abc ownership up front.
    install -o abc -g abc -m 0644 /dev/null /run/handbrake/session-env 2>/dev/null \
        || : > /run/handbrake/session-env

    if truthy "${WEB_FILE_MANAGER:-1}"; then
        local root conflict others
        root="$(pick_root)"
        if conflict="$(denied_conflict "${root}")"; then
            file_manager_off
            log "ERROR: file manager OFF: the denied path ${conflict} overlaps the published folder ${root},"
            log "       and Selkies cannot hide part of it. Remove it from WEB_FILE_MANAGER_DENIED_PATHS"
            log "       or put a different folder first in WEB_FILE_MANAGER_ALLOWED_PATHS."
        else
            set_env FILE_MANAGER_PATH "${root}"
            log "file manager: ON, the sidebar and /api/files/ serve ${root}"
            others="$(resolve_allowed 2>/dev/null | grep -vxF -- "${root}" | paste -sd ' ' -)"
            [ -z "${others}" ] || log "file manager: not published, Selkies serves a single folder: ${others}"
        fi
    else
        file_manager_off
        log "file manager: OFF (WEB_FILE_MANAGER=${WEB_FILE_MANAGER:-1})"
    fi

    if [ -n "${DISABLE_TERMINALS+x}" ]; then
        log "terminal: DISABLE_TERMINALS is set explicitly ('${DISABLE_TERMINALS}'), so WEB_TERMINAL is ignored"
    elif truthy "${WEB_TERMINAL:-0}"; then
        set_env DISABLE_TERMINALS "false"
        log "terminal: ON, press Ctrl+Alt+T on the web desktop (shell ${WEB_TERMINAL_SHELL_PATH:-/bin/bash})"
    else
        set_env DISABLE_TERMINALS "true"
        log "terminal: OFF (WEB_TERMINAL=0), the base chmods every terminal binary to 0000"
    fi

    if truthy "${WEB_NOTIFICATION:-0}"; then
        write_dunstrc
        log "notifications: ON, conversion results are shown on the web desktop"
    else
        log "notifications: OFF (WEB_NOTIFICATION=0)"
    fi
}

apply_terminal_keybind() {
    # An rc.xml under /config that carries the keybind comes from older images.
    # The window manager prefers the user's file over the system one, so it
    # would hide the ghb rule init-handbrake installs.
    if [ -f "${USER_RC_XML}" ] && grep -qF "${TERMINAL_LAUNCHER}" "${USER_RC_XML}" 2>/dev/null; then
        rm -f -- "${USER_RC_XML}"
        log "removed the terminal keybind copy an earlier release left in ${USER_RC_XML}"
    fi

    truthy "${WEB_TERMINAL:-0}" || return 0

    if [ ! -f "${SYS_RC_XML}" ]; then
        log "WARNING: ${SYS_RC_XML} is missing, no terminal keybind installed"
        return 0
    fi

    # <default/> keeps the window manager's own keybinds next to this one.
    sed -i "s|<default/>|<default/>\n    <keybind key=\"C-A-t\"><action name=\"Execute\"><command>${TERMINAL_LAUNCHER}</command></action></keybind>|" \
        "${SYS_RC_XML}"
    if grep -qF "${TERMINAL_LAUNCHER}" "${SYS_RC_XML}"; then
        log "terminal keybind installed: Ctrl+Alt+T -> ${TERMINAL_LAUNCHER}"
    else
        log "WARNING: no <default/> element in ${SYS_RC_XML}, terminal keybind not installed"
    fi
}

case "${1:-}" in
    pre-session) phase_pre_session ;;
    post-config) apply_terminal_keybind ;;
    *)
        echo "[handbrake-web] usage: handbrake-web.sh <pre-session|post-config>" >&2
        exit 2
        ;;
esac
exit 0
