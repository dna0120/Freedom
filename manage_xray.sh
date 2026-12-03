#!/bin/bash

if [[ "${BASH_VERSINFO[0]}" -lt 4 ]]; then
    echo "ERROR: Bash >= 4.0 required (current: ${BASH_VERSION})" >&2; exit 1
fi

# ==============================================================================
# Xray (VLESS + REALITY / CDN) peer management
# Author: @dna0120
# Version: 5.23.0
# Repository: https://github.com/dna0120/Freedom
# ==============================================================================

SCRIPT_VERSION="5.23.0"
set -o pipefail
XRAY_DIR="/root/xray"
XRAY_CONFIG_FILE="$XRAY_DIR/xraysetup_cfg.init"
XRAY_CLIENTS_DIR="$XRAY_DIR/clients"
XRAY_CONF_JSON="/usr/local/etc/xray/config.json"
XRAY_BIN="/usr/local/bin/xray"
COMMON_SCRIPT_PATH="$XRAY_DIR/xray_common.sh"
LOG_FILE="$XRAY_DIR/manage_xray.log"
NO_COLOR=0
AUTO_YES=0
COMMAND=""
CLIENT_NAME=""
CLIENT_PROTO="vision"
SB_MTU=""
SB_ALL=0

_manage_cleaned=0
_manage_cleanup() {
    [[ "$_manage_cleaned" -eq 1 ]] && return 0
    _manage_cleaned=1
    type _xray_cleanup &>/dev/null && _xray_cleanup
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
Usage: sudo bash manage_xray.sh <command> [args]

Commands:
  add <name> [--proto=vision|xhttp|grpc|cdn-xhttp|cdn-grpc]
  list
  remove <name>
  singbox <name|--all> [--mtu=<bytes>]
  status|check
  check-sni
  discover-sni   # Reality-SNI-Finder nearby scan → verify → candidate pool
  add-sni <hostname>
  reconfigure

Options:
  --mtu=<bytes> sing-box TUN MTU 1280-1500 (optional)
  --all         Export sing-box config for all compatible clients
  -y, --yes     Skip confirmations
  --no-color    Disable colors
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        add|list|remove|singbox|status|check|check-sni|discover-sni|add-sni|reconfigure)
            COMMAND="$1" ;;
        --proto=*) CLIENT_PROTO="${1#*=}" ;;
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
    die "xray_common.sh not found at $COMMON_SCRIPT_PATH"
fi
# shellcheck source=/dev/null
source "$COMMON_SCRIPT_PATH"

case "$COMMAND" in
    add)
        [[ -n "$CLIENT_NAME" ]] || die "Usage: manage_xray.sh add <name> [--proto=...]"
        case "$CLIENT_PROTO" in
            vision|1) CLIENT_PROTO="vision" ;;
            xhttp|2) CLIENT_PROTO="xhttp" ;;
            grpc|3) CLIENT_PROTO="grpc" ;;
            cdn-xhttp|4) CLIENT_PROTO="cdn-xhttp" ;;
            cdn-grpc|5) CLIENT_PROTO="cdn-grpc" ;;
            *) die "Invalid --proto='$CLIENT_PROTO' (vision|xhttp|grpc|cdn-xhttp|cdn-grpc)" ;;
        esac
        [[ -n "$SB_MTU" ]] && export XRAY_SINGBOX_MTU="$SB_MTU"
        mkdir -p "$XRAY_CLIENTS_DIR"
        exec 9>"$XRAY_DIR/.xray_config.lock"
        flock -w 60 9 || die "Could not lock $XRAY_DIR/.xray_config.lock"
        # Do not run xray_add_client on the left side of a pipeline: that puts
        # config rendering/restart in a subshell and can leave the persisted
        # server config without the newly-created client. The URL is already
        # written atomically to the client's .url file.
        xray_add_client "$CLIENT_NAME" "$CLIENT_PROTO" >/dev/null \
            || die "Failed to add client '$CLIENT_NAME'"
        link="$(tr -d '\r\n' < "$XRAY_CLIENTS_DIR/${CLIENT_NAME}.url" 2>/dev/null)"
        [[ -n "$link" ]] || die "Failed to add client '$CLIENT_NAME'"
        flock -u 9
        echo ""
        echo "Protocol: $CLIENT_PROTO"
        echo "UUID:     $(awk -F= '/XRAY_CLIENT_UUID/{print $2}' "$XRAY_CLIENTS_DIR/${CLIENT_NAME}.meta")"
        echo "JSON:     $XRAY_CLIENTS_DIR/${CLIENT_NAME}.json"
        if [[ -f "$XRAY_CLIENTS_DIR/${CLIENT_NAME}-singbox.json" ]]; then
            echo "sing-box: $XRAY_CLIENTS_DIR/${CLIENT_NAME}-singbox.json"
        elif [[ "$CLIENT_PROTO" == "xhttp" || "$CLIENT_PROTO" == "cdn-xhttp" ]]; then
            echo "sing-box: skipped ($CLIENT_PROTO is not supported by sing-box)"
        fi
        echo "Link:"
        echo "$link"
        echo ""
        if command -v qrencode >/dev/null 2>&1; then
            echo "$link" | qrencode -t ansiutf8 -l L || true
            echo "$link" | qrencode -t png -o "$XRAY_CLIENTS_DIR/${CLIENT_NAME}.png" 2>/dev/null || true
            [[ -f "$XRAY_CLIENTS_DIR/${CLIENT_NAME}.png" ]] && echo "QR image: $XRAY_CLIENTS_DIR/${CLIENT_NAME}.png"
        fi
        ;;
    list)
        echo "NAME            PROTO       UUID"
        echo "--------------  ----------  ------------------------------------"
        xray_list_clients | while IFS=$'\t' read -r n p u; do
            printf '%-14s  %-10s  %s\n' "$n" "$p" "$u"
        done
        ;;
    remove)
        [[ -n "$CLIENT_NAME" ]] || die "Usage: manage_xray.sh remove <name>"
        if [[ "$AUTO_YES" -eq 0 ]]; then
            read -rp "Revoke Xray client '$CLIENT_NAME'? [y/N]: " confirm < /dev/tty
            [[ "$confirm" =~ ^[Yy] ]] || { echo "Cancelled."; exit 1; }
        fi
        exec 9>"$XRAY_DIR/.xray_config.lock"
        flock -w 60 9 || die "Could not lock $XRAY_DIR/.xray_config.lock"
        xray_remove_client "$CLIENT_NAME" || die "Failed to revoke '$CLIENT_NAME'"
        flock -u 9
        log "Revoked Xray client '$CLIENT_NAME'"
        ;;
    singbox)
        xray_load_config || die "Xray is not configured"
        if [[ "$SB_ALL" -eq 1 || "$CLIENT_NAME" == "all" ]]; then
            total=0
            exported=0
            shopt -s nullglob
            for f in "$XRAY_CLIENTS_DIR"/*.meta; do
                total=$((total + 1))
                cname="$(basename "$f" .meta)"
                rc=0
                out_path="$(xray_export_singbox "$cname" "${SB_MTU:-}")" || rc=$?
                if [[ "$rc" -eq 0 ]]; then
                    echo "sing-box: $out_path"
                    exported=$((exported + 1))
                elif [[ "$rc" -ne 2 ]]; then
                    die "Failed to export sing-box config for '$cname'"
                fi
            done
            shopt -u nullglob
            [[ "$total" -gt 0 ]] || die "No Xray clients found."
            echo "Exported $exported sing-box config(s) out of $total client(s)."
        else
            [[ -n "$CLIENT_NAME" ]] || die "Usage: manage_xray.sh singbox <name|--all> [--mtu=<bytes>]"
            rc=0
            out_path="$(xray_export_singbox "$CLIENT_NAME" "${SB_MTU:-}")" || rc=$?
            if [[ "$rc" -eq 0 ]]; then
                echo "sing-box: $out_path"
            elif [[ "$rc" -eq 2 ]]; then
                exit 2
            else
                die "Failed to export sing-box config for '$CLIENT_NAME'"
            fi
        fi
        ;;
    status|check)
        xray_status
        ;;
    check-sni)
        xray_scan_destinations
        ;;
    discover-sni)
        xray_discover_nearby_sni
        ;;
    add-sni)
        [[ -n "$CLIENT_NAME" ]] || die "Usage: manage_xray.sh add-sni <hostname>"
        xray_add_sni_candidate "$CLIENT_NAME"
        ;;
    reconfigure)
        xray_load_config || die "Xray is not configured"
        exec 9>"$XRAY_DIR/.xray_config.lock"
        flock -w 60 9 || die "Could not lock $XRAY_DIR/.xray_config.lock"
        xray_apply_config || die "Failed to apply Xray config"
        flock -u 9
        log "Xray config re-applied."
        ;;
    *)
        usage
        exit 1
        ;;
esac
exit 0
