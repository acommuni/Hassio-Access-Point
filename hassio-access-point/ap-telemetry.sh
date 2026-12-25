#!/usr/bin/with-contenv bashio

# Optional MQTT telemetry. This process must never be required for the AP to run.
trap 'status=$?; printf "FATAL: ap-telemetry.sh line %s exited with status %s\n" "$LINENO" "$status" >&2; exit "$status"' ERR

INTERFACE="${INTERFACE:-}"
ADDON_NAME="${ADDON_NAME:-Hass.io Access Point Watchdog}"
# run.sh passes the PID as the first argument because with-contenv clears
# inline environment assignments. Keep the environment as a manual fallback.
AP_HOSTAPD_PID="${1:-${AP_HOSTAPD_PID:-}}"
METRICS_INTERVAL="${METRICS_INTERVAL:-}"
CHECK_INTERVAL="${CHECK_INTERVAL:-}"
MQTT_HOST="${MQTT_HOST:-}"
MQTT_PORT="${MQTT_PORT:-}"
MQTT_USERNAME="${MQTT_USERNAME:-}"
MQTT_PASSWORD="${MQTT_PASSWORD:-}"
MQTT_DISCOVERY_PREFIX="${MQTT_DISCOVERY_PREFIX:-}"
MQTT_BASE_TOPIC="${MQTT_BASE_TOPIC:-hassio-access-point-watchdog}"
MQTT_PUBLISH_TIMEOUT="${MQTT_PUBLISH_TIMEOUT:-10}"
WATCHDOG_STATUS_FILE="${WATCHDOG_STATUS_FILE:-/data/watchdog-status.json}"
DNSMASQ_CONFIG_FILE="${DNSMASQ_CONFIG_FILE:-/dnsmasq.conf}"
SYSFS_NET_ROOT="${SYSFS_NET_ROOT:-/sys/class/net}"
PROCFS_ROOT="${PROCFS_ROOT:-/proc}"

DEVICE_ID="hassio_access_point_watchdog"
AVAILABILITY_TOPIC="${MQTT_BASE_TOPIC}/availability"
EXPIRE_AFTER=90
WATCHDOG_STALE_AFTER=75
MQTT_SOURCE=""
MQTT_CONFIGURED=false
DISCOVERY_PUBLISHED=false
MQTT_FAILURE_REPORTED=false
MQTT_WAIT_REPORTED=false
PUBLISH_FAILED=false
DEVICE_JSON=""
RATE_RX_KBPS=""
RATE_TX_KBPS=""
INTERNET_STATE="unknown"
INTERNET_CONNECTED="OFF"
INTERNET_REASON="No watchdog status available"
INTERNET_UPDATED=0
WAN_INTERFACE=""
AP_ACTIVE="OFF"
AP_STATIONS_WARNING_REPORTED=false
AP_DIAGNOSTICS_TOTAL=4
AP_DIAGNOSTICS_REMAINING=$AP_DIAGNOSTICS_TOTAL
AP_DIAGNOSTICS_CYCLE=0
HOSTAPD_PID_ALIVE="missing"
HOSTAPD_DETECTION_SOURCE="none"
HOSTAPD_PROCESS_PATH=""

declare -a MQTT_ARGS=()
declare -A PREV_INTERFACE=()
declare -A PREV_RX=()
declare -A PREV_TX=()
declare -A PREV_TIME=()

term_handler() {
    trap - ERR
    if [ "$MQTT_CONFIGURED" = true ]; then
        mqtt_pub "$AVAILABILITY_TOPIC" "offline" true || true
    fi
    exit 0
}
trap 'term_handler' SIGTERM SIGINT

load_configuration() {
    if [ -z "$INTERFACE" ]; then
        INTERFACE=$(bashio::config 'interface')
    fi
    if [ -z "$METRICS_INTERVAL" ]; then
        METRICS_INTERVAL=$(bashio::config 'metrics_interval')
    fi
    if [ -z "$CHECK_INTERVAL" ]; then
        CHECK_INTERVAL=$(bashio::config 'check_interval')
    fi
    if [ -z "$MQTT_PORT" ]; then
        MQTT_PORT=$(bashio::config 'mqtt_port')
    fi
    if [ -z "$MQTT_DISCOVERY_PREFIX" ]; then
        MQTT_DISCOVERY_PREFIX=$(bashio::config 'mqtt_discovery_prefix')
    fi
    if [ -z "$MQTT_HOST" ]; then
        MQTT_HOST=$(bashio::config 'mqtt_host')
    fi
    if [ -z "$MQTT_USERNAME" ]; then
        MQTT_USERNAME=$(bashio::config 'mqtt_username')
    fi
    if [ -z "$MQTT_PASSWORD" ]; then
        MQTT_PASSWORD=$(bashio::config 'mqtt_password')
    fi

    METRICS_INTERVAL="${METRICS_INTERVAL:-30}"
    CHECK_INTERVAL="${CHECK_INTERVAL:-15}"
    MQTT_PORT="${MQTT_PORT:-1883}"
    MQTT_DISCOVERY_PREFIX="${MQTT_DISCOVERY_PREFIX:-homeassistant}"

    case "$METRICS_INTERVAL" in
        ''|*[!0-9]*|0) METRICS_INTERVAL=30 ;;
    esac
    case "$CHECK_INTERVAL" in
        ''|*[!0-9]*|0) CHECK_INTERVAL=15 ;;
    esac
    case "$MQTT_PORT" in
        ''|*[!0-9]*|0) MQTT_PORT=1883 ;;
    esac
    case "$MQTT_PUBLISH_TIMEOUT" in
        ''|*[!0-9]*|0) MQTT_PUBLISH_TIMEOUT=10 ;;
    esac

    MQTT_DISCOVERY_PREFIX="${MQTT_DISCOVERY_PREFIX%/}"
    MQTT_BASE_TOPIC="${MQTT_BASE_TOPIC#/}"
    MQTT_BASE_TOPIC="${MQTT_BASE_TOPIC%/}"
    AVAILABILITY_TOPIC="${MQTT_BASE_TOPIC}/availability"
    EXPIRE_AFTER=$((METRICS_INTERVAL * 3))
    WATCHDOG_STALE_AFTER=$((CHECK_INTERVAL * 3 + 30))
}

configure_mqtt() {
    if [ -z "$MQTT_HOST" ] || [ "$MQTT_SOURCE" = "Supervisor MQTT service" ]; then
        if declare -F bashio::services.available >/dev/null && bashio::services.available 'mqtt'; then
            MQTT_HOST=$(bashio::services mqtt 'host')
            MQTT_PORT=$(bashio::services mqtt 'port')
            MQTT_USERNAME=$(bashio::services mqtt 'username')
            MQTT_PASSWORD=$(bashio::services mqtt 'password')
            MQTT_SOURCE="Supervisor MQTT service"
        fi
    elif [ -z "$MQTT_SOURCE" ]; then
        MQTT_SOURCE="manual configuration"
    fi

    [ -n "$MQTT_HOST" ] || return 1
    if [ -z "$MQTT_SOURCE" ]; then
        MQTT_SOURCE="Supervisor MQTT service"
    fi

    MQTT_ARGS=(-h "$MQTT_HOST" -p "$MQTT_PORT" -q 1 -V mqttv311)
    if [ -n "$MQTT_USERNAME" ]; then
        MQTT_ARGS+=(-u "$MQTT_USERNAME")
    fi
    if [ -n "$MQTT_PASSWORD" ]; then
        MQTT_ARGS+=(-P "$MQTT_PASSWORD")
    fi

    MQTT_CONFIGURED=true
    DISCOVERY_PUBLISHED=false
    bashio::log.info "MQTT telemetry configured via $MQTT_SOURCE on $MQTT_HOST:$MQTT_PORT"
    return 0
}

mqtt_pub() {
    local topic="$1"
    local payload="$2"
    local retain="${3:-true}"
    local -a args=("${MQTT_ARGS[@]}" -t "$topic" -m "$payload")

    if [ "$retain" = true ]; then
        args+=(-r)
    fi
    timeout "$MQTT_PUBLISH_TIMEOUT" mosquitto_pub "${args[@]}" >/dev/null 2>&1
}

report_mqtt_failure() {
    if [ "$MQTT_FAILURE_REPORTED" = false ]; then
        bashio::log.warning "$1"
        MQTT_FAILURE_REPORTED=true
    fi
}

publish_metric() {
    local topic="$1"
    local payload="$2"

    # Discovery and availability are retained, but measurements are not:
    # Home Assistant recommends against replaying expired retained sensor states.
    if ! mqtt_pub "$topic" "$payload" false; then
        PUBLISH_FAILED=true
        return 1
    fi
    return 0
}

publish_discovery_config() {
    local component="$1"
    local object_id="$2"
    local name="$3"
    local state_topic="$4"
    local extra="$5"
    local payload=""

    payload=$(jq -n \
        --arg name "$name" \
        --arg unique_id "${DEVICE_ID}_${object_id}" \
        --arg state_topic "$state_topic" \
        --arg availability_topic "$AVAILABILITY_TOPIC" \
        --argjson expire_after "$EXPIRE_AFTER" \
        --argjson device "$DEVICE_JSON" \
        --argjson extra "$extra" \
        '{
            name: $name,
            unique_id: $unique_id,
            state_topic: $state_topic,
            availability_topic: $availability_topic,
            payload_available: "online",
            payload_not_available: "offline",
            expire_after: $expire_after,
            device: $device
        } + $extra') || return 1

    mqtt_pub "${MQTT_DISCOVERY_PREFIX}/${component}/${DEVICE_ID}/${object_id}/config" "$payload" true
}

publish_rate_discovery() {
    local object_id="$1"
    local name="$2"
    local state_topic="$3"
    local icon="$4"
    local extra=""

    extra=$(jq -n --arg icon "$icon" '{
        device_class: "data_rate",
        unit_of_measurement: "kbit/s",
        state_class: "measurement",
        icon: $icon
    }') || return 1
    publish_discovery_config "sensor" "$object_id" "$name" "$state_topic" "$extra"
}

publish_discovery() {
    local extra=""

    DEVICE_JSON=$(jq -n \
        --arg device_id "$DEVICE_ID" \
        --arg name "$ADDON_NAME" \
        '{
            identifiers: [$device_id],
            name: $name,
            manufacturer: "acommuni",
            model: "Hass.io Access Point Watchdog"
        }') || return 1

    extra=$(jq -n --arg attributes_topic "${MQTT_BASE_TOPIC}/internet/attributes" '{
        icon: "mdi:wan",
        json_attributes_topic: $attributes_topic
    }') || return 1
    publish_discovery_config "sensor" "internet_status" "Diagnostic Internet" \
        "${MQTT_BASE_TOPIC}/internet/status" "$extra" || return 1

    publish_discovery_config "binary_sensor" "internet_connected" "Connexion Internet" \
        "${MQTT_BASE_TOPIC}/internet/connected" \
        '{"device_class":"connectivity","payload_on":"ON","payload_off":"OFF"}' || return 1

    publish_discovery_config "binary_sensor" "ap_active" "Access point active" \
        "${MQTT_BASE_TOPIC}/ap/active" \
        '{"device_class":"power","payload_on":"ON","payload_off":"OFF","icon":"mdi:access-point"}' || return 1

    extra=$(jq -n --arg attributes_topic "${MQTT_BASE_TOPIC}/ap/clients/attributes" '{
        unit_of_measurement: "clients",
        state_class: "measurement",
        icon: "mdi:account-multiple",
        json_attributes_topic: $attributes_topic
    }') || return 1
    publish_discovery_config "sensor" "ap_clients" "Connected Wi-Fi clients" \
        "${MQTT_BASE_TOPIC}/ap/clients" "$extra" || return 1

    publish_rate_discovery "wan_download" "WAN download" \
        "${MQTT_BASE_TOPIC}/wan/download_kbps" "mdi:download" || return 1
    publish_rate_discovery "wan_upload" "WAN upload" \
        "${MQTT_BASE_TOPIC}/wan/upload_kbps" "mdi:upload" || return 1
    publish_rate_discovery "ap_download" "Wi-Fi AP download" \
        "${MQTT_BASE_TOPIC}/ap/download_kbps" "mdi:download" || return 1
    publish_rate_discovery "ap_upload" "Wi-Fi AP upload" \
        "${MQTT_BASE_TOPIC}/ap/upload_kbps" "mdi:upload" || return 1

    return 0
}

read_watchdog_status() {
    local status_json=""

    INTERNET_STATE="unknown"
    INTERNET_CONNECTED="OFF"
    INTERNET_REASON="No watchdog status available"
    INTERNET_UPDATED=0
    WAN_INTERFACE=""

    [ -r "$WATCHDOG_STATUS_FILE" ] || return 1
    status_json=$(cat "$WATCHDOG_STATUS_FILE" 2>/dev/null) || return 1
    INTERNET_STATE=$(jq -r '.state // "unknown"' <<< "$status_json") || return 1
    INTERNET_REASON=$(jq -r '.reason // ""' <<< "$status_json") || return 1
    WAN_INTERFACE=$(jq -r '.wan // ""' <<< "$status_json") || return 1
    INTERNET_UPDATED=$(jq -r '.updated // 0' <<< "$status_json") || return 1
    if jq -e '.connected == true' <<< "$status_json" >/dev/null 2>&1; then
        INTERNET_CONNECTED="ON"
    fi

    case "$INTERNET_STATE" in
        online|degraded|offline|disabled|unknown) ;;
        *) INTERNET_STATE="unknown" ;;
    esac
    case "$INTERNET_UPDATED" in
        ''|*[!0-9]*) INTERNET_UPDATED=0 ;;
    esac
    return 0
}

hostapd_is_running() {
    local proc_path=""
    local proc_name=""

    HOSTAPD_PID_ALIVE="missing"
    HOSTAPD_DETECTION_SOURCE="none"
    HOSTAPD_PROCESS_PATH=""

    if [ -n "$AP_HOSTAPD_PID" ]; then
        if kill -0 "$AP_HOSTAPD_PID" 2>/dev/null; then
            HOSTAPD_PID_ALIVE=true
            HOSTAPD_DETECTION_SOURCE="pid"
            HOSTAPD_PROCESS_PATH="${PROCFS_ROOT}/${AP_HOSTAPD_PID}/comm"
            return 0
        fi
        HOSTAPD_PID_ALIVE=false
    fi

    # Also inspect /proc so detection works when the optional PID is unavailable
    # or stale, without adding a dependency on pgrep or pidof.
    for proc_path in "${PROCFS_ROOT}"/[0-9]*/comm; do
        [ -r "$proc_path" ] || continue
        proc_name=$(cat "$proc_path" 2>/dev/null) || continue
        if [ "$proc_name" = "hostapd" ]; then
            HOSTAPD_DETECTION_SOURCE="proc"
            HOSTAPD_PROCESS_PATH="$proc_path"
            return 0
        fi
    done
    return 1
}

diagnostic_compact() {
    local value="$1"
    local limit="${2:-600}"
    value=${value//$'\r'/}
    value=${value//$'\n'/ | }
    if [ -z "$value" ]; then
        value="<empty>"
    fi
    printf '%.*s' "$limit" "$value"
}

get_neighbor_ip_mappings() {
    local neighbors=""

    # Best-effort passive resolution. No ping or network scan is performed.
    if neighbors=$(ip neigh show dev "$INTERFACE" 2>/dev/null); then
        awk '
            {
                mac = ""
                for (i = 1; i <= NF; i++) {
                    if ($i == "lladdr" && i < NF) {
                        mac = tolower($(i + 1))
                        break
                    }
                }
                if (mac != "" && $1 != "") {
                    print mac ";" $1
                }
            }
        ' <<< "$neighbors"
    fi
    return 0
}

get_dhcp_reservation_mappings() {
    local line=""
    local value=""
    local field=""
    local mac=""
    local ip=""
    local -a fields=()

    # run.sh writes static dhcp-host=MAC,IP reservations to this file. They
    # provide a useful fallback when a client has not yet populated ip neigh.
    [ -r "$DNSMASQ_CONFIG_FILE" ] || return 0

    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in
            dhcp-host=*) value="${line#dhcp-host=}" ;;
            *) continue ;;
        esac

        mac=""
        ip=""
        IFS=',' read -r -a fields <<< "$value"
        for field in "${fields[@]}"; do
            field="${field#"${field%%[![:space:]]*}"}"
            field="${field%"${field##*[![:space:]]}"}"
            if [[ "$field" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]]; then
                mac=$(printf '%s' "$field" | tr '[:upper:]' '[:lower:]')
            elif [ -z "$ip" ] && [[ "$field" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
                ip="$field"
            fi
        done
        if [ -n "$mac" ] && [ -n "$ip" ]; then
            printf '%s;%s\n' "$mac" "$ip"
        fi
    done < "$DNSMASQ_CONFIG_FILE"
    return 0
}

collect_ap_metrics() {
    local link_state=""
    local ap_info=""
    local stations=""
    local station_macs=""
    local neighbor_mappings=""
    local reservation_mappings=""
    local clients_attributes=""
    local clients=0
    local clients_display="unknown"
    local hostapd_running=false
    local iw_ap=false
    local link_up=false
    local ip_rc=0
    local iw_info_rc=0
    local stations_rc=0
    local clients_publish="not_attempted"
    local active_publish="not_attempted"
    local diagnostic_cycle=0

    AP_ACTIVE="OFF"
    if hostapd_is_running; then
        hostapd_running=true
        AP_ACTIVE="ON"
    fi

    # Collect each signal independently and retain errors for the first few
    # diagnostic cycles. A missing or stale PID must not hide associated stations.
    if link_state=$(ip -o link show "$INTERFACE" 2>&1); then
        ip_rc=0
    else
        ip_rc=$?
    fi
    if ap_info=$(iw dev "$INTERFACE" info 2>&1); then
        iw_info_rc=0
    else
        iw_info_rc=$?
    fi
    if [[ "$ap_info" == *"type AP"* ]]; then
        iw_ap=true
    fi
    if [[ "$link_state" == *"LOWER_UP"* ]]; then
        link_up=true
    fi
    if [ "$iw_ap" = true ] && [ "$link_up" = true ]; then
        AP_ACTIVE="ON"
    fi

    if stations=$(iw dev "$INTERFACE" station dump 2>&1); then
        stations_rc=0
        AP_STATIONS_WARNING_REPORTED=false
        clients=$(awk '/^Station / { count++ } END { print count + 0 }' <<< "$stations")
        clients_display="$clients"
        station_macs=$(awk '/^Station / { printf "%s%s", separator, $2; separator="," }' <<< "$stations")
        if [ "$clients" -gt 0 ]; then
            AP_ACTIVE="ON"
        fi
        neighbor_mappings=$(get_neighbor_ip_mappings)
        reservation_mappings=$(get_dhcp_reservation_mappings)
        clients_attributes=$(jq -n \
            --argjson count "$clients" \
            --arg macs "$station_macs" \
            --arg neighbors "$neighbor_mappings" \
            --arg reservations "$reservation_mappings" '
            def unique_preserve:
                reduce .[] as $item ([]; if index($item) == null then . + [$item] else . end);
            def mappings:
                reduce (split("\n")[] | select(length > 0) | split(";")) as $entry
                    ({}; .[$entry[0]] = ((.[$entry[0]] // []) + [$entry[1]]));
            def ordered_ips:
                unique_preserve
                | . as $addresses
                | ($addresses | map(select(contains(":") | not)))
                    + ($addresses | map(select(contains(":"))));
            ($macs | split(",") | map(select(length > 0))) as $mac_addresses
            | ($neighbors | mappings) as $neighbor_ips
            | ($reservations | mappings) as $reservation_ips
            | {
                count: $count,
                mac_addresses: $mac_addresses,
                clients: [$mac_addresses[] | . as $mac
                    | ($mac | ascii_downcase) as $normalized_mac
                    | ($neighbor_ips[$normalized_mac] // []) as $neighbor_addresses
                    | ($reservation_ips[$normalized_mac] // []) as $reservation_addresses
                    | ($neighbor_addresses | ordered_ips) as $ordered_neighbor_addresses
                    | ($reservation_addresses | ordered_ips) as $ordered_reservation_addresses
                    | (($ordered_neighbor_addresses + $ordered_reservation_addresses) | unique_preserve) as $ordered_addresses
                    | (
                        if ($ordered_neighbor_addresses | length) > 0 then $ordered_neighbor_addresses[0]
                        elif ($ordered_reservation_addresses | length) > 0 then $ordered_reservation_addresses[0]
                        else null
                        end
                    ) as $primary_ip
                    | {
                        mac: $mac,
                        ip: $primary_ip,
                        ip_addresses: $ordered_addresses,
                        ip_source: (
                            if ($ordered_neighbor_addresses | length) > 0 then "neighbor"
                            elif ($ordered_reservation_addresses | length) > 0 then "dhcp_reservation"
                            else "unknown"
                            end
                        )
                    }
                ]
            }')
        # Publish an empty attribute list as well, so disconnected clients do
        # not remain visible after the numeric state returns to zero.
        if publish_metric "${MQTT_BASE_TOPIC}/ap/clients" "$clients" && \
            publish_metric "${MQTT_BASE_TOPIC}/ap/clients/attributes" "$clients_attributes"; then
            clients_publish=true
        else
            clients_publish=false
        fi
    else
        stations_rc=$?
        if [ "$AP_STATIONS_WARNING_REPORTED" = false ]; then
            bashio::log.warning "Unable to read Wi-Fi stations on $INTERFACE; client count will not be updated"
            AP_STATIONS_WARNING_REPORTED=true
        fi
    fi

    if publish_metric "${MQTT_BASE_TOPIC}/ap/active" "$AP_ACTIVE"; then
        active_publish=true
    else
        active_publish=false
    fi

    if [ "$AP_DIAGNOSTICS_REMAINING" -gt 0 ]; then
        AP_DIAGNOSTICS_CYCLE=$((AP_DIAGNOSTICS_CYCLE + 1))
        diagnostic_cycle=$AP_DIAGNOSTICS_CYCLE
        bashio::log.info "AP telemetry diagnostic [$diagnostic_cycle/$AP_DIAGNOSTICS_TOTAL] hostapd: pid=${AP_HOSTAPD_PID:-missing}, pid_alive=$HOSTAPD_PID_ALIVE, detection=$HOSTAPD_DETECTION_SOURCE, process=${HOSTAPD_PROCESS_PATH:-none}, running=$hostapd_running"
        bashio::log.info "AP telemetry diagnostic [$diagnostic_cycle/$AP_DIAGNOSTICS_TOTAL] interface=$INTERFACE: ip_rc=$ip_rc, link_up=$link_up, iw_info_rc=$iw_info_rc, iw_ap=$iw_ap, ip_output=$(diagnostic_compact "$link_state"), iw_info_output=$(diagnostic_compact "$ap_info")"
        if [ "$stations_rc" -eq 0 ]; then
            bashio::log.info "AP telemetry diagnostic [$diagnostic_cycle/$AP_DIAGNOSTICS_TOTAL] stations: iw_rc=0, clients=$clients_display, macs=${station_macs:-none}"
            bashio::log.info "AP telemetry diagnostic [$diagnostic_cycle/$AP_DIAGNOSTICS_TOTAL] addresses: neighbors=$(diagnostic_compact "$neighbor_mappings"), reservations=$(diagnostic_compact "$reservation_mappings")"
            bashio::log.info "AP telemetry diagnostic [$diagnostic_cycle/$AP_DIAGNOSTICS_TOTAL] attributes=$(diagnostic_compact "$clients_attributes" 2000)"
        else
            bashio::log.info "AP telemetry diagnostic [$diagnostic_cycle/$AP_DIAGNOSTICS_TOTAL] stations: iw_rc=$stations_rc, clients=$clients_display, error=$(diagnostic_compact "$stations")"
        fi
        bashio::log.info "AP telemetry diagnostic [$diagnostic_cycle/$AP_DIAGNOSTICS_TOTAL] result: active=$AP_ACTIVE, clients_publish=$clients_publish, active_publish=$active_publish"
        AP_DIAGNOSTICS_REMAINING=$((AP_DIAGNOSTICS_REMAINING - 1))
    fi
}

read_counter() {
    local interface="$1"
    local counter="$2"
    cat "${SYSFS_NET_ROOT}/${interface}/statistics/${counter}" 2>/dev/null
}

sample_rates() {
    local key="$1"
    local interface="$2"
    local now="$3"
    local rx=""
    local tx=""
    local previous_rx=""
    local previous_tx=""
    local previous_time=0
    local elapsed=0

    RATE_RX_KBPS=""
    RATE_TX_KBPS=""

    if [ -z "$interface" ] || [ ! -d "${SYSFS_NET_ROOT}/${interface}" ]; then
        PREV_INTERFACE["$key"]=""
        return 0
    fi
    rx=$(read_counter "$interface" "rx_bytes") || rx=""
    tx=$(read_counter "$interface" "tx_bytes") || tx=""
    case "$rx" in
        ''|*[!0-9]*) PREV_INTERFACE["$key"]=""; return 0 ;;
    esac
    case "$tx" in
        ''|*[!0-9]*) PREV_INTERFACE["$key"]=""; return 0 ;;
    esac

    if [ "${PREV_INTERFACE[$key]:-}" = "$interface" ]; then
        previous_rx="${PREV_RX[$key]:-}"
        previous_tx="${PREV_TX[$key]:-}"
        previous_time="${PREV_TIME[$key]:-0}"

        case "$previous_rx" in
            ''|*[!0-9]*) previous_rx="" ;;
        esac
        case "$previous_tx" in
            ''|*[!0-9]*) previous_tx="" ;;
        esac
        case "$previous_time" in
            ''|*[!0-9]*) previous_time=0 ;;
        esac
        elapsed=$((now - previous_time))

        if [ -n "$previous_rx" ] && [ -n "$previous_tx" ] && [ "$elapsed" -gt 0 ] && \
            [ "$rx" -ge "$previous_rx" ] && [ "$tx" -ge "$previous_tx" ]; then
            RATE_RX_KBPS=$(awk -v current="$rx" -v previous="$previous_rx" -v seconds="$elapsed" \
                'BEGIN { printf "%.2f", ((current - previous) * 8 / seconds / 1000) }')
            RATE_TX_KBPS=$(awk -v current="$tx" -v previous="$previous_tx" -v seconds="$elapsed" \
                'BEGIN { printf "%.2f", ((current - previous) * 8 / seconds / 1000) }')
        fi
    fi

    PREV_INTERFACE["$key"]="$interface"
    PREV_RX["$key"]="$rx"
    PREV_TX["$key"]="$tx"
    PREV_TIME["$key"]="$now"
    return 0
}

main() {
    local now=0
    local attributes=""

    load_configuration
    bashio::log.info "MQTT telemetry configuration: interval=${METRICS_INTERVAL}s, AP interface=$INTERFACE, topic=$MQTT_BASE_TOPIC"
    bashio::log.info "AP telemetry startup: hostapd_pid=${AP_HOSTAPD_PID:-missing}, proc_root=$PROCFS_ROOT, detailed_diagnostic_cycles=$AP_DIAGNOSTICS_TOTAL"

    while true; do
        now=$(date +%s)

        if [ "$MQTT_CONFIGURED" = false ]; then
            if ! configure_mqtt; then
                if [ "$MQTT_WAIT_REPORTED" = false ]; then
                    bashio::log.warning "No MQTT broker available yet; telemetry will retry without affecting the access point"
                    MQTT_WAIT_REPORTED=true
                fi
                sleep "$METRICS_INTERVAL"
                continue
            fi
            MQTT_WAIT_REPORTED=false
        fi

        if [ "$DISCOVERY_PUBLISHED" = false ]; then
            if publish_discovery && mqtt_pub "$AVAILABILITY_TOPIC" "online" true; then
                DISCOVERY_PUBLISHED=true
                MQTT_FAILURE_REPORTED=false
                bashio::log.info "MQTT discovery and availability published for $ADDON_NAME"
            else
                DISCOVERY_PUBLISHED=false
                report_mqtt_failure "Unable to publish MQTT discovery; retrying at the next telemetry interval"
                sleep "$METRICS_INTERVAL"
                continue
            fi
        fi

        PUBLISH_FAILED=false
        read_watchdog_status || true
        if [ "$INTERNET_STATE" != "disabled" ] && \
            [ $((now - INTERNET_UPDATED)) -gt "$WATCHDOG_STALE_AFTER" ]; then
            INTERNET_STATE="unknown"
            INTERNET_CONNECTED="OFF"
            INTERNET_REASON="Watchdog status is stale"
        fi

        publish_metric "${MQTT_BASE_TOPIC}/internet/status" "$INTERNET_STATE" || true
        publish_metric "${MQTT_BASE_TOPIC}/internet/connected" "$INTERNET_CONNECTED" || true
        attributes=$(jq -n \
            --arg wan "$WAN_INTERFACE" \
            --arg reason "$INTERNET_REASON" \
            --argjson updated "$INTERNET_UPDATED" \
            '{wan: $wan, reason: $reason, updated: $updated}')
        publish_metric "${MQTT_BASE_TOPIC}/internet/attributes" "$attributes" || true

        collect_ap_metrics

        sample_rates "wan" "$WAN_INTERFACE" "$now"
        if [ -n "$RATE_RX_KBPS" ]; then
            publish_metric "${MQTT_BASE_TOPIC}/wan/download_kbps" "$RATE_RX_KBPS" || true
        fi
        if [ -n "$RATE_TX_KBPS" ]; then
            publish_metric "${MQTT_BASE_TOPIC}/wan/upload_kbps" "$RATE_TX_KBPS" || true
        fi

        sample_rates "ap" "$INTERFACE" "$now"
        if [ -n "$RATE_TX_KBPS" ]; then
            publish_metric "${MQTT_BASE_TOPIC}/ap/download_kbps" "$RATE_TX_KBPS" || true
        fi
        if [ -n "$RATE_RX_KBPS" ]; then
            publish_metric "${MQTT_BASE_TOPIC}/ap/upload_kbps" "$RATE_RX_KBPS" || true
        fi

        if [ "$PUBLISH_FAILED" = true ]; then
            DISCOVERY_PUBLISHED=false
            report_mqtt_failure "MQTT telemetry publish failed; discovery will be refreshed at the next interval"
        else
            MQTT_FAILURE_REPORTED=false
        fi

        sleep "$METRICS_INTERVAL"
    done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
