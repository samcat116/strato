# 26.04 LTS: hosts of a BGP site announce their addresses through OVN's dynamic
# routing (STR-443), which needs OVN 26.03; 24.04 ships OVN 24.03.
FROM ubuntu:26.04

# Per-site OVN central: northbound DB, southbound DB, and ovn-northd for one
# Strato site (issue #343). Every hypervisor in the site points its
# ovn-controller (`ovn_remote`) and the Strato agent's NB client
# (`ovn_northbound`) at this host.
#
# OVN comes from Strato's package source, where that has a newer version than
# Ubuntu. 26.03.3 is the first one in which removing a security group rule also
# stops open connections (#1657). The image must not quietly get an older OVN when
# the source can't be reached, so that fails the build.
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY --from=host-packages strato.sources /etc/apt/sources.list.d/strato.sources
COPY --from=host-packages strato.pref /etc/apt/preferences.d/strato
RUN apt-get update -o APT::Update::Error-Mode=any \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ovn-central \
        ovn-common \
    && rm -rf /var/lib/apt/lists/*

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# 6641 = northbound (agents' NB clients), 6642 = southbound (ovn-controller)
EXPOSE 6641/tcp 6642/tcp

HEALTHCHECK --interval=15s --timeout=5s --start-period=10s \
    CMD ovn-nbctl --db=tcp:127.0.0.1:6641 --timeout=3 ls-list >/dev/null || exit 1

ENTRYPOINT ["/entrypoint.sh"]
