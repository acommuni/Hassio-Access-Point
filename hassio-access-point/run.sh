#!/usr/bin/with-contenv bashio

# Bashio enables errexit, nounset, pipefail and inherit_errexit. Report any
# unexpected failure instead of letting the add-on restart without a reason.
trap 'status=$?; printf "FATAL: run.sh line %s exited with status %s\n" "$LINENO" "$status" >&2; exit "$status"' ERR

# Fork-specific settings, overridable through the container environment.
ADDON_NAME="${ADDON_NAME:-Hass.io Access Point Watchdog}"
INTERNET_WATCHDOG="${INTERNET_WATCHDOG:-/internet-watchdog.sh}"
TELEMETRY_SCRIPT="${TELEMETRY_SCRIPT:-/ap-telemetry.sh}"
AP_ISOLATE="${AP_ISOLATE:-0}"
LOG_TIMESTAMP_FORMAT="${LOG_TIMESTAMP_FORMAT:-%Y-%m-%d %H:%M:%S %Z}"

# Timestamp output from this script and all child processes. Normalize bashio
# timestamps instead of adding a second prefix. The base image's initial s6-rc
# messages are emitted before this script starts and cannot be captured here.
timestamp_stream() {
    local line timestamp level message

    while IFS= read -r line || [ -n "$line" ]; do
        printf -v timestamp "%(${LOG_TIMESTAMP_FORMAT})T" -1
        if [[ "$line" =~ ^\[[0-9]{2}:[0-9]{2}:[0-9]{2}\]\ ([A-Z]+):\ (.*)$ ]]; then
            level="${BASH_REMATCH[1]}"
            message="${BASH_REMATCH[2]}"
            printf '[%s] %s: %s\n' "$timestamp" "$level" "$message"
        else
            printf '[%s] %s\n' "$timestamp" "$line"
        fi
    done
}

# Emit an initial timestamped line before redirection or configuration reads, so
# startup failures still leave a visible trace in the add-on log.
STARTUP_TIMESTAMP=$(date "+$LOG_TIMESTAMP_FORMAT")
ADDON_VERSION=$(bashio::app.version)
ALPINE_VERSION=$(cat /etc/alpine-release)
printf '[%s] Starting %s: add-on version %s, Alpine version %s\n' \
    "$STARTUP_TIMESTAMP" \
    "$ADDON_NAME" \
    "$ADDON_VERSION" \
    "$ALPINE_VERSION"

exec > >(timestamp_stream) 2>&1

# Bashio 0.20 keeps its own output descriptor (LOG_FD). Reattach it to the
# timestamped stream; otherwise Bashio messages bypass timestamp_stream.
if declare -F bashio::log.reinitialize_output >/dev/null; then
    bashio::log.reinitialize_output
fi
bashio::log.info "Timestamped logging enabled on Alpine $(cat /etc/alpine-release) with Bash $BASH_VERSION"

# SIGTERM-handler this funciton will be executed when the container receives the SIGTERM signal (when stopping)
term_handler(){
	logger "Stopping $ADDON_NAME" 0
	if [ -n "${TELEMETRY_PID:-}" ]; then
		kill "$TELEMETRY_PID" 2>/dev/null || true
		wait "$TELEMETRY_PID" 2>/dev/null || true
	fi
	if [ -n "${WATCHDOG_PID:-}" ]; then
		kill "$WATCHDOG_PID" 2>/dev/null || true
	fi
	if [ -n "${HOSTAPD_PID:-}" ]; then
		kill "$HOSTAPD_PID" 2>/dev/null || true
	fi
	if [ -n "${INTERFACE:-}" ]; then
		if command -v ifdown >/dev/null 2>&1; then
			ifdown "$INTERFACE" 2>/dev/null || true
		fi
		ip link set "$INTERFACE" down 2>/dev/null || true
		ip addr flush dev "$INTERFACE" 2>/dev/null || true
	fi
	exit 0
}

# Logging function to set verbosity of output to addon log
logger(){
    local msg="$1"
    local level="$2"
    if [ "${DEBUG:-0}" -ge "$level" ]; then
        printf '%s\n' "$msg"
    fi
}

CONFIG_PATH=/data/options.json

# Convert legacy integer configs to booleans without triggering errexit.
declare -r bool_configs=( hide_ssid client_internet_access dhcp mqtt_enabled )
for i in "${bool_configs[@]}"; do
    config_value=$(bashio::config "$i")
    case "$config_value" in
        true|false)
            ;;
        0)
            bashio::app.option "$i" "^false"
            ;;
        1)
            bashio::app.option "$i" "^true"
            ;;
        *)
            bashio::log.warning "Ignoring invalid boolean value for $i: $config_value"
            ;;
    esac
done

SSID=$(bashio::config "ssid")
WPA_PASSPHRASE=$(bashio::config "wpa_passphrase")
CHANNEL=$(bashio::config "channel")
ADDRESS=$(bashio::config "address")
NETMASK=$(bashio::config "netmask")
BROADCAST=$(bashio::config "broadcast")
INTERFACE=$(bashio::config "interface")
if bashio::config.true "hide_ssid"; then HIDE_SSID=1; else HIDE_SSID=0; fi
if bashio::config.true "dhcp"; then DHCP=1; else DHCP=0; fi
DHCP_START_ADDR=$(bashio::config "dhcp_start_addr" )
DHCP_END_ADDR=$(bashio::config "dhcp_end_addr" )
DNSMASQ_CONFIG_OVERRIDE=$(bashio::config 'dnsmasq_config_override' )
ALLOW_MAC_ADDRESSES=$(bashio::config 'allow_mac_addresses' )
DENY_MAC_ADDRESSES=$(bashio::config 'deny_mac_addresses' )
DEBUG=$(bashio::config 'debug' )
HT_CAPAB=$(bashio::config 'ht_capab' '[HT40][SHORT-GI-20][DSSS_CCK-40]')
HOSTAPD_CONFIG_OVERRIDE=$(bashio::config 'hostapd_config_override' )
if bashio::config.true 'client_internet_access'; then CLIENT_INTERNET_ACCESS=1; else CLIENT_INTERNET_ACCESS=0; fi
CLIENT_DNS_OVERRIDE=$(bashio::config 'client_dns_override' )
DNSMASQ_CONFIG_OVERRIDE=$(bashio::config 'dnsmasq_config_override' )

# Internet routing is managed by internet-watchdog.sh

# Setup interface
logger "# Setup interface:" 1
logger "Add to /etc/network/interfaces: iface $INTERFACE inet static" 1
# Create and add our interface to interfaces file
echo "iface $INTERFACE inet static"$'\n' >> /etc/network/interfaces

logger "Run command: nmcli dev set $INTERFACE managed no" 1
nmcli dev set $INTERFACE managed no

logger "Run command: ip link set $INTERFACE down" 1
ip link set $INTERFACE down

logger "Add to /etc/network/interfaces: address $ADDRESS" 1
echo "address $ADDRESS"$'\n' >> /etc/network/interfaces
logger "Add to /etc/network/interfaces: netmask $NETMASK" 1
echo "netmask $NETMASK"$'\n' >> /etc/network/interfaces
logger "Add to /etc/network/interfaces: broadcast $BROADCAST" 1
echo "broadcast $BROADCAST"$'\n' >> /etc/network/interfaces

logger "Run command: ip link set $INTERFACE up" 1
ip link set $INTERFACE up

# Setup signal handlers
trap 'term_handler' SIGTERM

# Enforces required env variables
required_vars=(ssid wpa_passphrase channel address netmask broadcast)
for required_var in "${required_vars[@]}"; do
    bashio::config.require $required_var "An AP cannot be created without this information"
done

if [ ${#WPA_PASSPHRASE} -lt 8 ] ; then
    bashio::exit.nok "The WPA password must be at least 8 characters long!"
fi

# Setup hostapd.conf
logger "# Setup hostapd:" 1
logger "Add to hostapd.conf: ssid=$SSID" 1
echo "ssid=$SSID"$'\n' >> /hostapd.conf
logger "Add to hostapd.conf: wpa_passphrase=********" 1
echo "wpa_passphrase=$WPA_PASSPHRASE"$'\n' >> /hostapd.conf
logger "Add to hostapd.conf: channel=$CHANNEL" 1
echo "channel=$CHANNEL"$'\n' >> /hostapd.conf
logger "Add to hostapd.conf: ignore_broadcast_ssid=$HIDE_SSID" 1
echo "ignore_broadcast_ssid=$HIDE_SSID"$'\n' >> /hostapd.conf
logger "Add to hostapd.conf: ht_capab=$HT_CAPAB" 1
echo "ht_capab=$HT_CAPAB"$'\n' >> /hostapd.conf

### MAC address filtering
## Allow is more restrictive, so we prioritise that and set
## macaddr_acl to 1, and add allowed MAC addresses to hostapd.allow
if [ ${#ALLOW_MAC_ADDRESSES} -ge 1 ]; then
    logger "Add to hostapd.conf: macaddr_acl=1" 1
    echo "macaddr_acl=1"$'\n' >> /hostapd.conf
    ALLOWED=($ALLOW_MAC_ADDRESSES)
    logger "# Setup hostapd.allow:" 1
    logger "Allowed MAC addresses:" 0
    for mac in "${ALLOWED[@]}"; do
        echo "$mac"$'\n' >> /hostapd.allow
        logger "$mac" 0
    done
    logger "Add to hostapd.conf: accept_mac_file=/hostapd.allow" 1
    echo "accept_mac_file=/hostapd.allow"$'\n' >> /hostapd.conf
## else set macaddr_acl to 0, and add denied MAC addresses to hostapd.deny
elif [ ${#DENY_MAC_ADDRESSES} -ge 1 ]; then
        logger "Add to hostapd.conf: macaddr_acl=0" 1
        echo "macaddr_acl=0"$'\n' >> /hostapd.conf
        DENIED=($DENY_MAC_ADDRESSES)
        logger "Denied MAC addresses:" 0
        for mac in "${DENIED[@]}"; do
            echo "$mac"$'\n' >> /hostapd.deny
            logger "$mac" 0
        done
        logger "Add to hostapd.conf: deny_mac_file=/hostapd.deny" 1
        echo "deny_mac_file=/hostapd.deny"$'\n' >> /hostapd.conf
## else set macaddr_acl to 0, with blank allow and deny files
else
    logger "Add to hostapd.conf: macaddr_acl=0" 1
    echo "macaddr_acl=0"$'\n' >> /hostapd.conf
fi


# Set address for the selected interface. Not sure why this is now not being set via /etc/network/interfaces, but maybe interfaces file is no longer required...
ifconfig $INTERFACE $ADDRESS netmask $NETMASK broadcast $BROADCAST

# Add interface to hostapd.conf
logger "Add to hostapd.conf: interface=$INTERFACE" 1
echo "interface=$INTERFACE"$'\n' >> /hostapd.conf

# Allow local communication between Wi-Fi clients by default.
logger "Add to hostapd.conf: ap_isolate=$AP_ISOLATE" 1
echo "ap_isolate=$AP_ISOLATE"$'\n' >> /hostapd.conf

# Append override options to hostapd.conf
if [ ${#HOSTAPD_CONFIG_OVERRIDE} -ge 1 ]; then
    logger "# Custom hostapd config options:" 0
    HOSTAPD_OVERRIDES=($HOSTAPD_CONFIG_OVERRIDE)
    for override in "${HOSTAPD_OVERRIDES[@]}"; do
        echo "$override"$'\n' >> /hostapd.conf
        logger "Add to hostapd.conf: $override" 0
    done
fi

# Setup dnsmasq.conf if DHCP is enabled in config
if bashio::config.true "dhcp"; then
    logger "# DHCP enabled. Setup dnsmasq:" 1
    logger "Add to dnsmasq.conf: dhcp-range=$DHCP_START_ADDR,$DHCP_END_ADDR,12h" 1
        echo "dhcp-range=$DHCP_START_ADDR,$DHCP_END_ADDR,12h"$'\n' >> /dnsmasq.conf
        logger "Add to dnsmasq.conf: interface=$INTERFACE" 1
        echo "interface=$INTERFACE"$'\n' >> /dnsmasq.conf

    ## DNS
    dns_array=()
        if [ ${#CLIENT_DNS_OVERRIDE} -ge 1 ]; then
            dns_string="dhcp-option=6"
            DNS_OVERRIDES=($CLIENT_DNS_OVERRIDE)
            for override in "${DNS_OVERRIDES[@]}"; do
                dns_string+=",$override"
            done
            echo "$dns_string"$'\n' >> /dnsmasq.conf
            logger "Add custom DNS: $dns_string" 0
        else
            IFS=$'\n' read -r -d '' -a dns_array < <( nmcli device show | grep IP4.DNS | awk '{print $2}' && printf '\0' ) || true

            if [ ${#dns_array[@]} -eq 0 ]; then
                logger "Couldn't get DNS servers from host. Consider setting with 'client_dns_override' config option." 0
            else
                dns_string="dhcp-option=6"
                for dns_entry in "${dns_array[@]}"; do
                    dns_string+=",$dns_entry"
                done
                echo "$dns_string"$'\n' >> /dnsmasq.conf
                logger "Add DNS: $dns_string" 0
            fi

        fi

    # Append override options to dnsmasq.conf
    if [ ${#DNSMASQ_CONFIG_OVERRIDE} -ge 1 ]; then
        logger "# Custom dnsmasq config options:" 0
        DNSMASQ_OVERRIDES=($DNSMASQ_CONFIG_OVERRIDE)
        for override in "${DNSMASQ_OVERRIDES[@]}"; do
            echo "$override"$'\n' >> /dnsmasq.conf
            logger "Add to dnsmasq.conf: $override" 0
        done
    fi
else
	logger "# DHCP not enabled. Skipping dnsmasq" 1
fi

# Internet NAT and forwarding are managed by internet-watchdog.sh

# Start dnsmasq if DHCP is enabled in config
if bashio::config.true "dhcp"; then
    logger "## Starting dnsmasq daemon" 1
    if dnsmasq -C /dnsmasq.conf; then
        bashio::log.info "dnsmasq started for DHCP on $INTERFACE"
    else
        bashio::log.error "dnsmasq failed to start; DHCP will be unavailable on $INTERFACE"
    fi
fi

logger "## Starting hostapd daemon" 1
# If debug level is greater than 1, start hostapd in debug mode
if [ "$DEBUG" -gt 1 ]; then
    hostapd -d /hostapd.conf &
else
    hostapd /hostapd.conf &
fi
HOSTAPD_PID=$!
bashio::log.info "hostapd launched on $INTERFACE (PID $HOSTAPD_PID)"

# MQTT telemetry is optional and is deliberately excluded from wait -n:
# a broker or telemetry failure must never stop hostapd or the local AP.
TELEMETRY_PID=""
if bashio::config.true "mqtt_enabled"; then
    # with-contenv clears inline environment assignments before Bashio starts.
    # Pass the PID as the first script argument so it reaches the telemetry process.
    "$TELEMETRY_SCRIPT" "$HOSTAPD_PID" &
    TELEMETRY_PID=$!
    bashio::log.info "MQTT telemetry launched (PID $TELEMETRY_PID)"
fi

WATCHDOG_PID=""
if bashio::config.true "client_internet_access"; then
    logger "## Starting Internet watchdog" 1
    "$INTERNET_WATCHDOG" &
    WATCHDOG_PID=$!
    bashio::log.info "Internet watchdog launched (PID $WATCHDOG_PID)"
else
    # Remove legacy Internet rules without affecting local AP traffic
    "$INTERNET_WATCHDOG"
fi

EXITED_PID=""
if [ -n "$WATCHDOG_PID" ]; then
    if wait -n -p EXITED_PID "$HOSTAPD_PID" "$WATCHDOG_PID"; then
        EXIT_STATUS=0
    else
        EXIT_STATUS=$?
    fi
    if [ "$EXITED_PID" = "$HOSTAPD_PID" ]; then
        bashio::log.error "hostapd stopped with status $EXIT_STATUS; add-on will exit"
    elif [ "$EXITED_PID" = "$WATCHDOG_PID" ]; then
        bashio::log.error "Internet watchdog stopped with status $EXIT_STATUS; add-on will exit"
    else
        bashio::log.error "A supervised process stopped with status $EXIT_STATUS; add-on will exit"
    fi
else
    if wait "$HOSTAPD_PID"; then
        EXIT_STATUS=0
    else
        EXIT_STATUS=$?
    fi
    bashio::log.error "hostapd stopped with status $EXIT_STATUS; add-on will exit"
fi

if [ -n "$TELEMETRY_PID" ]; then
    kill "$TELEMETRY_PID" 2>/dev/null || true
    wait "$TELEMETRY_PID" 2>/dev/null || true
fi

exit "$EXIT_STATUS"
