#!/usr/bin/with-contenv bashio

# Keep strict-mode failures visible in the add-on log.
trap 'status=$?; printf "FATAL: internet-watchdog.sh line %s exited with status %s\n" "$LINENO" "$status" >&2; exit "$status"' ERR

# Automatic WAN discovery with no manual interface configuration.
# Never modify the AP interface, its IP address, its local route, or the INPUT table.
# Never restart hostapd or dnsmasq when the Internet route disappears.
# Only NAT/FORWARD rules tagged with RULE_COMMENT are managed here.

INTERFACE=$(bashio::config "interface")

# Add-on options with environment overrides and fallback defaults.
CHECK_INTERVAL_SOURCE="environment"
if [ -z "${CHECK_INTERVAL:-}" ]; then
    CHECK_INTERVAL="$(bashio::config 'check_interval')"
    CHECK_INTERVAL_SOURCE="HA option"
fi
if [ -z "$CHECK_INTERVAL" ]; then
    CHECK_INTERVAL="15"
    CHECK_INTERVAL_SOURCE="default"
fi

RECOVERY_INTERVAL_SOURCE="environment"
if [ -z "${RECOVERY_INTERVAL:-}" ]; then
    RECOVERY_INTERVAL="$(bashio::config 'recovery_interval')"
    RECOVERY_INTERVAL_SOURCE="HA option"
fi
if [ -z "$RECOVERY_INTERVAL" ]; then
    RECOVERY_INTERVAL="300"
    RECOVERY_INTERVAL_SOURCE="default"
fi

STATUS_INTERVAL_SOURCE="environment"
if [ -z "${STATUS_INTERVAL:-}" ]; then
    STATUS_INTERVAL="$(bashio::config 'status_interval')"
    STATUS_INTERVAL_SOURCE="HA option"
fi
if [ -z "$STATUS_INTERVAL" ]; then
    STATUS_INTERVAL="300"
    STATUS_INTERVAL_SOURCE="default"
fi

# Additional fork-specific settings, overridable through the container environment.
RULE_COMMENT="${RULE_COMMENT:-ap-addon-inet-watchdog}"
WAN_CACHE="${WAN_CACHE:-/data/wan-interface}"
WATCHDOG_STATUS_FILE="${WATCHDOG_STATUS_FILE:-/data/watchdog-status.json}"
CONNECTIVITY_FAILURE_THRESHOLD="${CONNECTIVITY_FAILURE_THRESHOLD:-3}"
CONNECTIVITY_TIMEOUT="${CONNECTIVITY_TIMEOUT:-5}"
CONNECTIVITY_TARGETS="${CONNECTIVITY_TARGETS:-https://www.gstatic.com/generate_204 https://www.cloudflare.com/cdn-cgi/trace}"

case "$CONNECTIVITY_FAILURE_THRESHOLD" in
    ''|*[!0-9]*|0) CONNECTIVITY_FAILURE_THRESHOLD=3 ;;
esac
case "$CONNECTIVITY_TIMEOUT" in
    ''|*[!0-9]*|0) CONNECTIVITY_TIMEOUT=5 ;;
esac
if [ -z "$CONNECTIVITY_TARGETS" ]; then
    CONNECTIVITY_TARGETS="https://www.gstatic.com/generate_204 https://www.cloudflare.com/cdn-cgi/trace"
fi

is_usable_wan_interface() {
    local candidate="$1"

    [ -n "$candidate" ] || return 1
    [ "$candidate" != "$INTERFACE" ] || return 1
    [ "$candidate" != "lo" ] || return 1
    ip link show "$candidate" >/dev/null 2>&1
}

has_wan_carrier() {
    local candidate="$1"
    local link_state=""

    is_usable_wan_interface "$candidate" || return 1
    link_state=$(ip -o link show "$candidate" 2>/dev/null) || return 1

    # A default route can remain stale after the router is powered off.
    # LOWER_UP and state UP ensure that the link has both carrier and admin state up.
    [[ "$link_state" == *"state UP"* && "$link_state" == *"LOWER_UP"* && "$link_state" != *"NO-CARRIER"* ]]
}

internet_connectivity_ok() {
    local wan="$1"
    local target=""
    local -a targets=()

    read -r -a targets <<< "$CONNECTIVITY_TARGETS"
    for target in "${targets[@]}"; do
        # Any successful target proves IPv4 DNS, routing, and HTTPS connectivity via this WAN.
        if curl -fsS --ipv4 --interface "$wan" \
            --connect-timeout "$CONNECTIVITY_TIMEOUT" \
            --max-time "$CONNECTIVITY_TIMEOUT" \
            -o /dev/null "$target" 2>/dev/null; then
            return 0
        fi
    done

    return 1
}

write_watchdog_status() {
    local state="$1"
    local connected="$2"
    local wan="$3"
    local reason="$4"
    local updated="$5"
    local temporary_file="${WATCHDOG_STATUS_FILE}.tmp"

    # Telemetry is optional: a status write failure must never stop the watchdog.
    jq -n \
        --arg state "$state" \
        --arg connected "$connected" \
        --arg wan "$wan" \
        --arg reason "$reason" \
        --argjson updated "$updated" \
        '{
            state: $state,
            connected: ($connected == "ON"),
            wan: $wan,
            reason: $reason,
            updated: $updated
        }' > "$temporary_file" 2>/dev/null || return 0
    mv "$temporary_file" "$WATCHDOG_STATUS_FILE" 2>/dev/null || true
    return 0
}

get_default_route_interface() {
    ip -4 route show default 2>/dev/null | \
        awk '{ for (i = 1; i <= NF; i++) { if ($i == "dev") { print $(i + 1); exit } } }'
}

read_cached_wan_interface() {
    local cached=""

    [ -r "$WAN_CACHE" ] || return 1
    cached=$(head -n 1 "$WAN_CACHE" 2>/dev/null)
    is_usable_wan_interface "$cached" || return 1
    printf '%s\n' "$cached"
}

save_cached_wan_interface() {
    local wan="$1"

    [ -n "$wan" ] || return 0
    printf '%s\n' "$wan" > "${WAN_CACHE}.tmp" 2>/dev/null || return 0
    mv "${WAN_CACHE}.tmp" "$WAN_CACHE" 2>/dev/null || true
}

list_wan_candidates() {
    nmcli -t -f DEVICE,TYPE,STATE device status 2>/dev/null | \
        awk -F: -v ap="$INTERFACE" '
            {
                dev = $1
                type = $2
                state = $3

                if (dev == "" || dev == ap || dev == "lo") next
                if (dev ~ /^(docker|br-|veth|virbr|cni|flannel|tun|wg)/) next
                if (type != "ethernet" && type != "wifi" && type != "wlan") next
                if (state == "unmanaged") next

                print dev ":" state
            }
        '
}

discover_wan_interface() {
    local route_wan=""
    local cached_wan=""
    local entry=""
    local dev=""
    local state=""
    local -a candidates=()
    local -a active_candidates=()

    # 1. The default route is the most reliable source.
    route_wan=$(get_default_route_interface || true)
    if is_usable_wan_interface "$route_wan"; then
        printf '%s\n' "$route_wan"
        return 0
    fi

    mapfile -t candidates < <(list_wan_candidates)

    # 2. A single active interface unambiguously identifies the WAN.
    for entry in "${candidates[@]}"; do
        dev="${entry%%:*}"
        state="${entry##*:}"
        case "$state" in
            connected|connecting)
                active_candidates+=("$dev")
                ;;
        esac
    done

    if [ "${#active_candidates[@]}" -eq 1 ]; then
        printf '%s\n' "${active_candidates[0]}"
        return 0
    fi

    # 3. After a reboot with the router powered off, reuse the known WAN.
    cached_wan=$(read_cached_wan_interface || true)
    if [ -n "$cached_wan" ]; then
        printf '%s\n' "$cached_wan"
        return 0
    fi

    # 4. On first startup, a single Ethernet/Wi-Fi candidate is sufficient.
    if [ "${#candidates[@]}" -eq 1 ]; then
        printf '%s\n' "${candidates[0]%%:*}"
        return 0
    fi

    # With multiple inactive candidates, do not guess or reset all of them.
    return 1
}

remove_nat() {
    local wan="$1"
    [ -n "$wan" ] || return 0

    iptables-nft -t nat -D POSTROUTING -o "$wan" -j MASQUERADE \
        -m comment --comment "$RULE_COMMENT" 2>/dev/null || true

    iptables-nft -D FORWARD -i "$INTERFACE" -o "$wan" -j ACCEPT \
        -m comment --comment "$RULE_COMMENT" 2>/dev/null || true

    iptables-nft -D FORWARD -i "$wan" -o "$INTERFACE" \
        -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT \
        -m comment --comment "$RULE_COMMENT" 2>/dev/null || true
}

add_nat() {
    local wan="$1"

    is_usable_wan_interface "$wan" || return 1

    if [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" != "1" ]; then
        if ! sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1; then
            bashio::log.warning "Unable to enable IPv4 forwarding"
            return 1
        fi
    fi

    iptables-nft -t nat -C POSTROUTING -o "$wan" -j MASQUERADE \
        -m comment --comment "$RULE_COMMENT" 2>/dev/null || \
    iptables-nft -t nat -A POSTROUTING -o "$wan" -j MASQUERADE \
        -m comment --comment "$RULE_COMMENT" 2>/dev/null || {
        bashio::log.warning "Unable to configure MASQUERADE on WAN $wan"
        return 1
    }

    iptables-nft -C FORWARD -i "$INTERFACE" -o "$wan" -j ACCEPT \
        -m comment --comment "$RULE_COMMENT" 2>/dev/null || \
    iptables-nft -A FORWARD -i "$INTERFACE" -o "$wan" -j ACCEPT \
        -m comment --comment "$RULE_COMMENT" 2>/dev/null || {
        bashio::log.warning "Unable to allow forwarding from $INTERFACE to WAN $wan"
        return 1
    }

    iptables-nft -C FORWARD -i "$wan" -o "$INTERFACE" \
        -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT \
        -m comment --comment "$RULE_COMMENT" 2>/dev/null || \
    iptables-nft -A FORWARD -i "$wan" -o "$INTERFACE" \
        -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT \
        -m comment --comment "$RULE_COMMENT" 2>/dev/null || {
        bashio::log.warning "Unable to allow return forwarding from WAN $wan to $INTERFACE"
        return 1
    }
}

recover_wan() {
    local wan="$1"
    local disconnect_status=0
    local connect_status=0

    is_usable_wan_interface "$wan" || return 0

    if ! has_wan_carrier "$wan"; then
        bashio::log.warning "WAN $wan has no carrier; waiting for the router or link instead of resetting NetworkManager"
        return 0
    fi

    bashio::log.warning "WAN connectivity is down; trying to renew the automatically discovered WAN on $wan"

    # NetworkManager renews DHCP. The AP interface is excluded by is_usable_wan_interface.
    nmcli --wait 10 device disconnect "$wan" >/dev/null 2>&1 || disconnect_status=$?
    nmcli --wait 10 device connect "$wan" >/dev/null 2>&1 || connect_status=$?

    if [ "$disconnect_status" -eq 0 ] && [ "$connect_status" -eq 0 ]; then
        bashio::log.info "DHCP renewal commands completed on WAN $wan; waiting for Internet connectivity"
    else
        bashio::log.warning "DHCP renewal failed on WAN $wan (disconnect status $disconnect_status, connect status $connect_status)"
    fi

    return 0
}

main() {
    bashio::log.info "Internet watchdog configuration: check_interval=${CHECK_INTERVAL}s (source: ${CHECK_INTERVAL_SOURCE})"
    bashio::log.info "Internet watchdog configuration: recovery_interval=${RECOVERY_INTERVAL}s (source: ${RECOVERY_INTERVAL_SOURCE})"
    bashio::log.info "Internet watchdog configuration: status_interval=${STATUS_INTERVAL}s (source: ${STATUS_INTERVAL_SOURCE})"
    bashio::log.info "Internet watchdog configuration: connectivity_failure_threshold=${CONNECTIVITY_FAILURE_THRESHOLD}, connectivity_timeout=${CONNECTIVITY_TIMEOUT}s"
    bashio::log.info "Internet watchdog connectivity targets: $CONNECTIVITY_TARGETS"

    if ! bashio::config.true "client_internet_access"; then
        local disabled_wan=""
        local cached_wan=""

        # One-time cleanup of legacy rules without affecting the local network.
        disabled_wan=$(get_default_route_interface || true)
        if is_usable_wan_interface "$disabled_wan"; then
            remove_nat "$disabled_wan"
        fi

        cached_wan=$(read_cached_wan_interface || true)
        if [ -n "$cached_wan" ] && [ "$cached_wan" != "$disabled_wan" ]; then
            remove_nat "$cached_wan"
        fi

        write_watchdog_status "disabled" "OFF" "$disabled_wan" "Client Internet access is disabled" "$(date +%s)"
        bashio::log.info "Client Internet access is disabled; Internet rules removed"
        return 0
    fi

    local active_wan=""
    local last_known_wan=""
    local detected_wan=""
    local recovery_wan=""
    local cached_wan=""
    local failure_reason=""
    local last_failure_reason=""
    local last_recovery=0
    local last_status=0
    local now=0
    local connectivity_failures=0
    local wan_healthy=false
    local degraded=false
    local internet_down=false
    local warned_no_wan=false
    local status_state="unknown"
    local status_connected="OFF"
    local status_wan=""
    local status_reason=""

    bashio::log.info "Internet watchdog started with automatic WAN discovery; AP interface: $INTERFACE"
    write_watchdog_status "unknown" "OFF" "" "Watchdog starting" "$(date +%s)"

    while true; do
        detected_wan=$(get_default_route_interface || true)
        now=$(date +%s)
        wan_healthy=false
        degraded=false
        failure_reason=""
        recovery_wan=""

        if is_usable_wan_interface "$detected_wan"; then
            cached_wan=$(read_cached_wan_interface || true)
            if [ "$cached_wan" != "$detected_wan" ]; then
                save_cached_wan_interface "$detected_wan"
            fi
            if [ -n "$last_known_wan" ] && [ "$last_known_wan" != "$detected_wan" ]; then
                connectivity_failures=0
            fi
            last_known_wan="$detected_wan"
            warned_no_wan=false

            if ! has_wan_carrier "$detected_wan"; then
                failure_reason="WAN $detected_wan has no carrier"
                connectivity_failures=0
            elif internet_connectivity_ok "$detected_wan"; then
                wan_healthy=true
                connectivity_failures=0
            else
                connectivity_failures=$((connectivity_failures + 1))
                if [ "$connectivity_failures" -lt "$CONNECTIVITY_FAILURE_THRESHOLD" ]; then
                    degraded=true
                    failure_reason="Internet connectivity check failed on WAN $detected_wan ($connectivity_failures/$CONNECTIVITY_FAILURE_THRESHOLD consecutive failures)"
                else
                    failure_reason="Internet connectivity unavailable via WAN $detected_wan after $connectivity_failures consecutive failures"
                fi
            fi
        else
            failure_reason="Default route lost"
            connectivity_failures=0
        fi

        if [ "$wan_healthy" = true ]; then
            if [ -n "$active_wan" ] && [ "$active_wan" != "$detected_wan" ]; then
                remove_nat "$active_wan"
                active_wan=""
            fi

            # Checks are idempotent: missing rules are recreated only after connectivity returns.
            if add_nat "$detected_wan"; then
                if [ "$internet_down" = true ]; then
                    bashio::log.info "Internet connectivity restored via WAN $detected_wan; routing rules recreated"
                elif [ "$active_wan" != "$detected_wan" ]; then
                    bashio::log.info "Internet routing active via automatically discovered WAN $detected_wan; carrier, default route, and HTTPS verified"
                fi
                active_wan="$detected_wan"
                internet_down=false
                last_failure_reason=""
            else
                wan_healthy=false
                failure_reason="Unable to configure Internet routing via $detected_wan"
            fi
        fi

        if [ "$degraded" = true ]; then
            bashio::log.warning "$failure_reason; keeping the AP active and waiting before changing WAN routes"
        elif [ "$wan_healthy" = false ]; then
            if [ "$internet_down" = false ] || [ -n "$active_wan" ]; then
                bashio::log.warning "$failure_reason; keeping the Wi-Fi access point and local HA traffic active"
            fi
            internet_down=true
            last_failure_reason="$failure_reason"

            if [ -n "$active_wan" ]; then
                remove_nat "$active_wan"
            fi
            if is_usable_wan_interface "$detected_wan" && [ "$detected_wan" != "$active_wan" ]; then
                remove_nat "$detected_wan"
            fi
            active_wan=""

            recovery_wan=$(discover_wan_interface || true)
            if [ -z "$recovery_wan" ] && is_usable_wan_interface "$last_known_wan"; then
                recovery_wan="$last_known_wan"
            fi

            if [ -n "$recovery_wan" ]; then
                last_known_wan="$recovery_wan"
                warned_no_wan=false

                if [ $((now - last_recovery)) -ge "$RECOVERY_INTERVAL" ]; then
                    recover_wan "$recovery_wan"
                    last_recovery="$now"
                fi
            elif [ "$warned_no_wan" = false ]; then
                bashio::log.warning "No unambiguous WAN interface detected yet; keeping the AP active and retrying automatically"
                warned_no_wan=true
            fi
        fi

        if [ $((now - last_status)) -ge "$STATUS_INTERVAL" ]; then
            if [ -n "$active_wan" ] && [ "$degraded" = true ]; then
                bashio::log.info "Status: Internet routing via WAN $active_wan is degraded ($connectivity_failures/$CONNECTIVITY_FAILURE_THRESHOLD failures); AP interface $INTERFACE was not modified"
            elif [ -n "$active_wan" ]; then
                bashio::log.info "Status: Internet connectivity and routing active via WAN $active_wan; carrier, default route, and HTTPS verified; AP interface $INTERFACE was not modified"
            elif [ "$degraded" = true ]; then
                bashio::log.info "Status: Internet connectivity degraded ($failure_reason); AP interface $INTERFACE was not modified"
            elif [ "$internet_down" = true ]; then
                bashio::log.info "Status: Internet routing inactive ($last_failure_reason); AP interface $INTERFACE was not modified"
            else
                bashio::log.info "Status: Internet routing inactive; AP interface $INTERFACE was not modified"
            fi
            last_status="$now"
        fi

        status_state="unknown"
        status_connected="OFF"
        status_wan="$detected_wan"
        status_reason="$failure_reason"
        if [ -n "$active_wan" ]; then
            status_wan="$active_wan"
            status_connected="ON"
            if [ "$degraded" = true ]; then
                status_state="degraded"
            else
                status_state="online"
                status_reason="Carrier, default route, and HTTPS verified"
            fi
        elif [ "$internet_down" = true ]; then
            status_state="offline"
            status_reason="$last_failure_reason"
            if [ -z "$status_wan" ]; then
                status_wan="$last_known_wan"
            fi
        elif [ "$degraded" = true ]; then
            status_state="degraded"
        elif [ -z "$status_reason" ]; then
            status_reason="Waiting for WAN status"
        fi
        write_watchdog_status "$status_state" "$status_connected" "$status_wan" "$status_reason" "$now"

        sleep "$CHECK_INTERVAL"
    done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
