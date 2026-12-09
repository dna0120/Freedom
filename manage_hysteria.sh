#!/bin/bash

if [[ "${BASH_VERSINFO[0]}" -lt 4 ]]; then
    echo "ERROR: Bash >= 4.0 required (current: ${BASH_VERSION})" >&2; exit 1
fi

# ==============================================================================
# Hysteria2 peer management
# Author: @dna0120
# Version: 5.24.0
# Repository: https://github.com/dna0120/Freedom
# ==============================================================================

SCRIPT_VERSION="5.24.0"
set -o pipefail
HY2_DIR="/root/hysteria"
HY2_CONFIG_FILE="$HY2_DIR/hy2setup_cfg.init"
HY2_CLIENTS_DIR="$HY2_DIR/clients"
HY2_SERVER_YAML="/etc/hysteria/config.yaml"
HY2_BIN="/usr/local/bin/hysteria"
COMMON_SCRIPT_PATH="$HY2_DIR/hysteria_common.sh"
LOG_FILE="$HY2_DIR/manage_hysteria.log"
NO_COLOR=0
AUTO_YES=0
COMMAND=""
CLIENT_NAME=""
SB_UP=""
SB_DOWN=""
SB_MTU=""
SB_ALL=0

_manage_cleaned=0
_manage_cleanup() {
    [[ "$_manage_cleaned" -eq 1 ]] && return 0
    _manage_cleaned=1
    type _hy2_cleanup &>/dev/null && _hy2_cleanup
}
_manage_on_signal() {
    _manage_cleanup
    exit "$1"
}
trap _manage_cleanup EXIT
trap '_manage_on_signal 130' INT
trap '_manage_on_signal 143' TERM

log_msg() {
    local type="$1" msg="$2"
    local ts entry color_start="" color_end=""
    ts=$(date +'%F %T')
    entry="[$ts] $type: $msg"
    if [[ "$NO_COLOR" -eq 0 ]]; then
        color_end="\033[0m"
        case "$type" in
            INFO)  color_start="\033[0;32m" ;;
            WARN)  color_start="\033[0;33m" ;;
            ERROR) color_start="\033[1;31m" ;;
            *)     color_start=""; color_end="" ;;
        esac
    fi
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
    echo "$entry" >> "$LOG_FILE" 2>/dev/null || true
    if [[ "$type" == "ERROR" || "$type" == "WARN" ]]; then
        printf "${color_start}%s${color_end}\n" "$entry" >&2
    else
        printf "${color_start}%s${color_end}\n" "$entry"
    fi
}
log() { log_msg INFO "$1"; }
log_warn() { log_msg WARN "$1"; }
log_error() { log_msg ERROR "$1"; }
die() { log_error "$1"; exit 1; }

usage() {
    cat <<EOF
Usage: sudo bash manage_hysteria.sh <command> [args]

Commands:
  add <name>       Add a Hysteria2 client (userpass)
  list             List clients
  remove <name>    Revoke a client
  singbox <name|--all>  Export sing-box JSON config
  bandwidth [--down=<client-dl-mbps>] [--up=<client-ul-mbps>]
                   Set server Brutal cap (0=unlimited; immediate, no client re-import)
  status|check     Show Hysteria2 status
  reconfigure      Re-apply server config

Options:
  --up=<mbps>      Client upload / sing-box Brutal upload Mbps
  --down=<mbps>    Client download / sing-box Brutal download Mbps
  --mtu=<bytes>    sing-box TUN MTU 1280-1500 (default: 1350)
  --all            Export sing-box config for all clients
  -y, --yes        Skip confirmations
  --no-color       Disable colors
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        add|list|remove|singbox|bandwidth|status|check|reconfigure)
            COMMAND="$1" ;;
        --up=*) SB_UP="${1#*=}" ;;
        --down=*) SB_DOWN="${1#*=}" ;;
        --mtu=*) SB_MTU="${1#*=}" ;;
        --all) SB_ALL=1 ;;
        --yes|-y) AUTO_YES=1 ;;
        --no-color) NO_COLOR=1 ;;
        --help|-h) usage; exit 0 ;;
        -*)
            echo "Unknown option: $1" >&2
            usage
            exit 1 ;;
        *)
            if [[ -z "$CLIENT_NAME" ]]; then
                CLIENT_NAME="$1"
            else
                echo "Unexpected argument: $1" >&2
                exit 1
            fi
            ;;
    esac
    shift
done

[[ -n "$COMMAND" ]] || { usage; exit 1; }
if [[ "$(id -u)" -ne 0 ]]; then
    die "Run as root (sudo bash $0)."
fi

if [[ ! -f "$COMMON_SCRIPT_PATH" ]]; then
    die "hysteria_common.sh not found at $COMMON_SCRIPT_PATH"
fi
# shellcheck source=/dev/null
source "$COMMON_SCRIPT_PATH"

case "$COMMAND" in
    add)
        [[ -n "$CLIENT_NAME" ]] || die "Usage: manage_hysteria.sh add <name>"
        [[ -n "$SB_UP" ]] && export HY2_SINGBOX_UP_MBPS="$SB_UP"
        [[ -n "$SB_DOWN" ]] && export HY2_SINGBOX_DOWN_MBPS="$SB_DOWN"
        [[ -n "$SB_MTU" ]] && export HY2_SINGBOX_MTU="$SB_MTU"
        mkdir -p "$HY2_CLIENTS_DIR"
        exec 9>"$HY2_DIR/.hy2_config.lock"
        flock -w 60 9 || die "Could not lock $HY2_DIR/.hy2_config.lock"
        # Not through a pipeline: that hides a failing hy2_add_client behind
        # grep's exit status. The link is already stored in the .url file.
        hy2_add_client "$CLIENT_NAME" >/dev/null \
            || die "Failed to add client '$CLIENT_NAME'"
        link="$(tr -d '\r\n' < "$HY2_CLIENTS_DIR/${CLIENT_NAME}.url" 2>/dev/null)"
        [[ -n "$link" ]] || die "Failed to add client '$CLIENT_NAME'"
        flock -u 9
        echo ""
        echo "User: $(awk -F= '/HY2_CLIENT_USER/{print $2}' "$HY2_CLIENTS_DIR/${CLIENT_NAME}.meta")"
        echo "YAML: $HY2_CLIENTS_DIR/${CLIENT_NAME}.yaml"
        [[ -f "$HY2_CLIENTS_DIR/${CLIENT_NAME}-singbox.json" ]] \
            && echo "sing-box: $HY2_CLIENTS_DIR/${CLIENT_NAME}-singbox.json"
        echo "Link:"
        echo "$link"
        echo ""
        if command -v qrencode >/dev/null 2>&1; then
            echo "$link" | qrencode -t ansiutf8 -l L || true
            echo "$link" | qrencode -t png -o "$HY2_CLIENTS_DIR/${CLIENT_NAME}.png" 2>/dev/null || true
            [[ -f "$HY2_CLIENTS_DIR/${CLIENT_NAME}.png" ]] && echo "QR image: $HY2_CLIENTS_DIR/${CLIENT_NAME}.png"
        fi
        ;;
    list)
        echo "NAME            USER"
        echo "--------------  ---------------"
        hy2_list_clients | while IFS=$'\t' read -r n u; do
            printf '%-14s  %s\n' "$n" "$u"
        done
        ;;
    remove)
        [[ -n "$CLIENT_NAME" ]] || die "Usage: manage_hysteria.sh remove <name>"
        if [[ "$AUTO_YES" -eq 0 ]]; then
            read -rp "Revoke Hysteria2 client '$CLIENT_NAME'? [y/N]: " confirm < /dev/tty
            [[ "$confirm" =~ ^[Yy] ]] || { echo "Cancelled."; exit 1; }
        fi
        exec 9>"$HY2_DIR/.hy2_config.lock"
        flock -w 60 9 || die "Could not lock $HY2_DIR/.hy2_config.lock"
        hy2_remove_client "$CLIENT_NAME" || die "Failed to revoke '$CLIENT_NAME'"
        flock -u 9
        log "Revoked Hysteria2 client '$CLIENT_NAME'"
        ;;
    singbox)
        hy2_load_config || die "Hysteria2 is not configured"
        up_val="${SB_UP:-$(hy2_default_singbox_up)}"
        down_val="${SB_DOWN:-$(hy2_default_singbox_down)}"
        mtu_val="${SB_MTU:-${HY2_SINGBOX_MTU:-1350}}"
        if [[ "$SB_ALL" -eq 1 || "$CLIENT_NAME" == "all" ]]; then
            count=0
            shopt -s nullglob
            for f in "$HY2_CLIENTS_DIR"/*.meta; do
                cname="$(basename "$f" .meta)"
                out_path="$(hy2_export_singbox "$cname" "$up_val" "$down_val" "$mtu_val")" \
                    || die "Failed to export sing-box config for '$cname'"
                echo "sing-box: $out_path"
                count=$((count + 1))
            done
            shopt -u nullglob
            [[ "$count" -gt 0 ]] || die "No Hysteria2 clients found."
        else
            [[ -n "$CLIENT_NAME" ]] || die "Usage: manage_hysteria.sh singbox <name|--all> [--up=30] [--down=80] [--mtu=1350]"
            out_path="$(hy2_export_singbox "$CLIENT_NAME" "$up_val" "$down_val" "$mtu_val")" \
                || die "Failed to export sing-box config for '$CLIENT_NAME'"
            echo "sing-box: $out_path"
        fi
        ;;
    bandwidth)
        if [[ -z "$SB_UP" && -z "$SB_DOWN" ]]; then
            die "Usage: manage_hysteria.sh bandwidth [--down=<client-dl-mbps>] [--up=<client-ul-mbps>] (0=unlimited)"
        fi
        mkdir -p "$HY2_CLIENTS_DIR"
        exec 9>"$HY2_DIR/.hy2_config.lock"
        flock -w 60 9 || die "Could not lock $HY2_DIR/.hy2_config.lock"
        hy2_set_bandwidth "$SB_UP" "$SB_DOWN" || die "Failed to apply bandwidth settings"
        flock -u 9
        dl_msg="unlimited"; ul_msg="unlimited"
        [[ "${HY2_SERVER_UP_MBPS:-0}" =~ ^[1-9][0-9]*$ ]] && dl_msg="${HY2_SERVER_UP_MBPS} Mbps"
        [[ "${HY2_SERVER_DOWN_MBPS:-0}" =~ ^[1-9][0-9]*$ ]] && ul_msg="${HY2_SERVER_DOWN_MBPS} Mbps"
        log "Hysteria2 bandwidth cap applied: client DL=${dl_msg} / client UL=${ul_msg} (server up=${HY2_SERVER_UP_MBPS:-0}, down=${HY2_SERVER_DOWN_MBPS:-0})."
        ;;
    status|check)
        hy2_status
        ;;
    reconfigure)
        hy2_load_config || die "Hysteria2 is not configured"
        exec 9>"$HY2_DIR/.hy2_config.lock"
        flock -w 60 9 || die "Could not lock $HY2_DIR/.hy2_config.lock"
        hy2_apply_config || die "Failed to apply Hysteria2 config"
        flock -u 9
        log "Hysteria2 config re-applied."
        ;;
    *)
        usage
        exit 1
        ;;
esac
exit 0
