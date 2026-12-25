# Hass.io Access Point Watchdog
Use your hass.io host as a WiFi access point, with automatic WAN discovery and Internet recovery. This fork can be installed alongside the official Hass.io Access Point add-on.

## Main features
- Create a WiFi access point with built-in (Raspberry Pi) or external WiFi (USB) cards (using hostapd)
- Hidden or visible SSIDs
- DHCP server (Optional. Uses dnsmasq)
- MAC address filtering (allow/deny)
- Internet routing for clients (Optional)
- Automatic WAN discovery and recovery without restarting the local access point
- Outage detection using the default route, WAN carrier, and active HTTPS connectivity, with three consecutive failures required before changing routes
- Optional MQTT Discovery sensors for Internet/AP status, associated Wi-Fi clients, and WAN/AP throughput
- Full date, time, and timezone on add-on and child process logs, including hostapd and dnsmasq (initial s6-rc messages remain managed by the base image)

## Installation

Add `https://github.com/acommuni/Hassio-Access-Point` to your Home Assistant add-on repositories list. If you're not sure how, see the [Home Assistant instructions](https://www.home-assistant.io/hassio/installing_third_party_addons/).

The official repository can remain configured. This fork installs as **Hass.io Access Point Watchdog** with the slug `hassio-access-point-watchdog`; the official add-on keeps its own name and slug.

## Coexistence with the official add-on

- Install both add-ons, but run only one at a time. They both default to `wlan0` and `192.168.99.1` and modify the host network.
- This fork defaults to manual boot. In Home Assistant, enable **Start on boot** for only the add-on you want to use, and stop the other one before starting it.
- The watchdog uses the dedicated firewall tag `ap-addon-inet-watchdog`, so it does not manage rules created by the official add-on.
- If you previously installed this fork under the old `hassio-access-point` slug, copy its options to the new Watchdog add-on. Home Assistant does not migrate that configuration automatically.

## Config

### Options
- **ssid** (**required**): The name of your access point
- **wpa_passphrase** (**required**): The passkey for your access point
- **channel** (**required**): The WiFi channel to use
- **address** (**required**): The address of your hass.io WiFi card/network
- **netmask** (**required**): Subnet mask of the network
- **broadcast** (**required**): Broadcast address of the network
- **interface** (_optional_): Which wlan card to use. Default: wlan0
- **hide_ssid** (_optional_): Whether SSID is visible or hidden. 0 = visible, 1 = hidden. Defaults to visible
- **dhcp** (_optional_): Enable or disable DHCP server. 0 = disable, 1 = enable. Defaults to disabled
- **dhcp_start_addr** (_optional_): Start address for DHCP range. Required if DHCP enabled
- **dhcp_end_addr** (_optional_): End address for DHCP range. Required if DHCP enabled
- **allow_mac_addresses** (_optional_): List of MAC addresses to allow. Note: if using allow, blocks everything not in list
- **deny_mac_addresses** (_optional_): List of MAC addresses to block. Note: if using deny, allows everything not in list
- **debug** (_optional_): Set logging level. 0 = basic output, 1 = show addon detail, 2 = same as 1 plus run hostapd in debug mode
- **ht_capab** (_optional_): Set WiFi adapter's HT capabilities. Defaults to `[HT40][SHORT-GI-20][DSSS_CCK-40]`
- **hostapd_config_override** (_optional_): List of hostapd config options to add to hostapd.conf (can be used to override existing options)
- **client_internet_access** (_optional_): Provide internet access for clients. 1 = enable
- **check_interval** (_optional_): Seconds between WAN and Internet routing checks. Default: 15
- **recovery_interval** (_optional_): Minimum seconds between DHCP renewal attempts. Default: 300
- **status_interval** (_optional_): Seconds between periodic Internet status log messages. Default: 300
- **metrics_interval** (_optional_): Seconds between MQTT measurements. Default: 30
- **mqtt_enabled** (_optional_): Enable MQTT Discovery telemetry. Default: true
- **mqtt_host** (_optional_): Custom MQTT broker host. Leave empty to auto-detect the Supervisor MQTT service
- **mqtt_port** (_optional_): Custom MQTT broker port. Default: 1883
- **mqtt_username** (_optional_): Custom MQTT username. Leave empty for Supervisor credentials or anonymous access
- **mqtt_password** (_optional_): Custom MQTT password
- **mqtt_discovery_prefix** (_optional_): Home Assistant MQTT Discovery prefix. Default: `homeassistant`
- **client_dns_override** (_optional_): Specify list of DNS servers for clients. Requires DHCP to be enabled. Note: Add-on will try to use DNS servers of the parent host by default.
- **dnsmasq_config_override** (_optional_): List of dnsmasq config options to add to dnsmasq.conf (can be used to override existing options, as well as reserving IPs, e.g. `dhcp-host=12:34:56:78:90:AB,192.168.99.123`)

Note: use either allow or deny lists for MAC filtering. If using allow, deny will be ignored.

### Example configuration

```
    "ssid": "AP-NAME",
    "wpa_passphrase": "AP-PASSWORD",
    "channel": "6",
    "address": "192.168.10.1",
    "netmask": "255.255.255.0",
    "broadcast": "192.168.10.255",
    "interface": "wlan0",
    "hide_ssid": "1",
    "dhcp": "1",
    "dhcp_start_addr": "192.168.10.10",
    "dhcp_end_addr": "192.168.10.20",
    "allow_mac_addresses": [],
    "deny_mac_addresses": ['ab:cd:ef:fe:dc:ba'],
    "debug": "0",
    "hostapd_config_override": [],
    "client_internet_access": '1',
    "check_interval": 15,
    "recovery_interval": 300,
    "status_interval": 300,
    "metrics_interval": 30,
    "mqtt_enabled": true,
    "mqtt_host": "",
    "mqtt_port": 1883,
    "mqtt_username": "",
    "mqtt_password": "",
    "mqtt_discovery_prefix": "homeassistant",
    "client_dns_override": ['1.1.1.1', '8.8.8.8']
```

### MQTT sensors

Like the ebusd add-on, this fork can use the Supervisor MQTT service and Home Assistant MQTT Discovery. Install and start the **Mosquitto broker** add-on, configure Home Assistant's **MQTT** integration, and leave `mqtt_host` empty. The credentials are read automatically from Supervisor. No manual sensor YAML is required.

The following entities are created under the **Hass.io Access Point Watchdog** device:

| Entity | Meaning |
| --- | --- |
| `Internet status` | `online`, `degraded`, `offline`, `disabled`, or `unknown`, with WAN, reason, and heartbeat attributes |
| `Internet connected` | Binary connectivity sensor derived from the watchdog state |
| `Access point active` | Binary sensor based on hostapd, the AP link, and `iw` AP mode |
| `Connected Wi-Fi clients` | Number of associated stations reported by `iw dev <interface> station dump`, with MAC and best-effort IP attributes |
| `WAN download` / `WAN upload` | WAN received/transmitted throughput in `kbit/s` |
| `Wi-Fi AP download` / `Wi-Fi AP upload` | AP transmitted/received throughput in `kbit/s`, from the clients' perspective |

The `Connected Wi-Fi clients` sensor also exposes `mac_addresses` and `clients` attributes. Each entry in `clients` contains `mac`, `ip`, `ip_addresses`, and `ip_source`. IP resolution is passive, using the neighbor table on the AP interface, with static `dhcp-host=MAC,IP` reservations from `/dnsmasq.conf` as a fallback. Observed neighbor addresses take precedence over reservations, IPv4 is preferred within each source, and all known addresses are retained in `ip_addresses`. `ip_source` is `neighbor`, `dhcp_reservation`, or `unknown`; an unknown address is represented by `null` and an empty list. No ping or network scan is performed. An empty client list is published when the count returns to zero so stale clients are cleared.

Attributes are not displayed as rows by a standard Entities card. To inspect them, open **Developer tools > States**, select `sensor.connected_wi_fi_clients`, and look under **Attributes**. A Markdown card can display the list directly:

```yaml
type: markdown
content: |
  {% set clients = state_attr('sensor.connected_wi_fi_clients', 'clients') or [] %}
  {% if clients | length == 0 %}
  No client connected.
  {% else %}
  {% for client in clients %}
  - `{{ client.mac }}` : {{ client.ip or 'IP unknown' }}
  {% endfor %}
  {% endif %}
title: Connected Wi-Fi clients
```

Throughput is calculated from the interface byte counters between two samples, so the first rate appears after two telemetry intervals. Counter resets and WAN interface changes start a new baseline. Sensor states expire after three missed telemetry intervals. Discovery and availability messages are retained, but measurement payloads are not.

For an external broker, set `mqtt_host`, `mqtt_port`, `mqtt_username`, and `mqtt_password`. Custom broker connections currently use plain MQTT without TLS. Set `mqtt_enabled` to `false` to disable telemetry completely. Telemetry runs in a separate optional process and is deliberately excluded from the supervision that stops the add-on, so an unavailable broker cannot stop hostapd or the local AP.

### Device & OS compatibility

The add-on uses the official multi-architecture Home Assistant base image with Alpine 3.24. Only `aarch64` and `amd64` are supported.

New releases will always be tested on the latest Home Assistant OS using Raspberry Pi 3B+ and Pi 4, but existing versions won't be proactively tested when new Home Assistant OS/Supervisor versions are released. If a new HAOS/Supervisor version breaks something, please raise an issue.

This add-on supports 64-bit HAOS on `aarch64` and `amd64`, and has also been tested on Debian 10 with Home Assistant Supervised.
