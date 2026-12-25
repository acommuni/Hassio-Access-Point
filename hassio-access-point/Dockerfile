ARG BUILD_FROM=ghcr.io/home-assistant/base:3.24
FROM $BUILD_FROM

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ENV LANG=C.UTF-8

RUN apk update && \
    apk add --no-cache \
        iw \
        curl \
        mosquitto-clients \
        hostapd \
        networkmanager \
        networkmanager-cli \
        net-tools \
        sudo \
        dnsmasq \
        iptables && \
    rm -rf /var/cache/apk/*

COPY hostapd.conf /
COPY dnsmasq.conf /

COPY run.sh /
COPY internet-watchdog.sh /
COPY ap-telemetry.sh /
RUN chmod a+x /run.sh /internet-watchdog.sh /ap-telemetry.sh

CMD [ "/run.sh" ]
