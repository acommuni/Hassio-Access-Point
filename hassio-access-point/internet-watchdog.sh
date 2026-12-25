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

is_usable_wan_interface() {
    local candidate="$1"

    [ -n "$candidate" ] || return 1
    [ "$candidate" != "$INTERFACE" ] || return 1
    [ "$candidate" != "lo" ] || return 1
    ip link show "$candidate" >/dev/null 2>&1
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

    bashio::log.warning "No default route; trying to renew the automatically discovered WAN on $wan"

    # NetworkManager renews DHCP. The AP interface is excluded by is_usable_wan_interface.
    nmcli --wait 10 device disconnect "$wan" >/dev/null 2>&1 || disconnect_status=$?
    nmcli --wait 10 device connect "$wan" >/dev/null 2>&1 || connect_status=$?

    if [ "$disconnect_status" -eq 0 ] && [ "$connect_status" -eq 0 ]; then
        bashio::log.info "DHCP renewal commands completed on WAN $wan; waiting for the default route"
    else
        bashio::log.warning "DHCP renewal failed on WAN $wan (disconnect status $disconnect_status, connect status $connect_status)"
    fi

    return 0
}

main() {
    bashio::log.info "Internet watchdog configuration: check_interval=${CHECK_INTERVAL}s (source: ${CHECK_INTERVAL_SOURCE})"
    bashio::log.info "Internet watchdog configuration: recovery_interval=${RECOVERY_INTERVAL}s (source: ${RECOVERY_INTERVAL_SOURCE})"
    bashio::log.info "Internet watchdog configuration: status_interval=${STATUS_INTERVAL}s (source: ${STATUS_INTERVAL_SOURCE})"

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

        bashio::log.info "Client Internet access is disabled; Internet rules removed"
        return 0
    fi

    local active_wan=""
    local last_known_wan=""
    local detected_wan=""
    local recovery_wan=""
    local cached_wan=""
    local last_recovery=0
    local last_status=0
    local now=0
    local warned_no_wan=false

    bashio::log.info "Internet watchdog started with automatic WAN discovery; AP interface: $INTERFACE"

    while true; do
        detected_wan=$(get_default_route_interface || true)
        now=$(date +%s)

        if is_usable_wan_interface "$detected_wan"; then
            cached_wan=$(read_cached_wan_interface || true)
            if [ "$cached_wan" != "$detected_wan" ]; then
                save_cached_wan_interface "$detected_wan"
            fi
            last_known_wan="$detected_wan"
            warned_no_wan=false

            if [ -n "$active_wan" ] && [ "$active_wan" != "$detected_wan" ]; then
                remove_nat "$active_wan"
                active_wan=""
            fi

            # Checks are idempotent: missing rules are recreated.
            if add_nat "$detected_wan"; then
                if [ "$active_wan" != "$detected_wan" ]; then
                    bashio::log.info "Internet routing active via automatically discovered WAN $detected_wan"
                fi
                active_wan="$detected_wan"
            else
                bashio::log.warning "Unable to configure Internet routing via $detected_wan"
                active_wan=""
            fi
        else
            if [ -n "$active_wan" ]; then
                bashio::log.warning "Default route lost; keeping the Wi-Fi access point and local HA traffic active"
                remove_nat "$active_wan"
                active_wan=""
            fi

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
            if [ -n "$active_wan" ]; then
                bashio::log.info "Status: Internet routing active via WAN $active_wan; AP interface $INTERFACE was not modified"
            else
                bashio::log.info "Status: Internet routing inactive; AP interface $INTERFACE was not modified"
            fi
            last_status="$now"
        fi

        sleep "$CHECK_INTERVAL"
    done
}

main "$@"
