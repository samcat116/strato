# This image is a disposable test host for install.sh, not the agent image.
ARG UBUNTU_VERSION=26.04
FROM ubuntu:${UBUNTU_VERSION}
ENV container=docker
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      systemd systemd-sysv dbus ca-certificates curl socat \
    && rm -rf /var/lib/apt/lists/* \
    # Ubuntu's image keeps packages from starting their services, a host doesn't.
    && rm -f /usr/sbin/policy-rc.d
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
