FROM ghcr.io/ublue-os/bazzite-dx:stable@sha256:f70cbb04cdf69389063ef492c1cacfc8cfab58e01b7c4b0658bdf1a10c203284

ARG IMAGE_REVISION=unknown
ARG NEXTDNS_VERSION=1.50.2
ARG NEXTDNS_SHA256=502a5969d730aff4f69586ca5a5be3600459684c326d042e8180b065ba22e2f5
# Optional exact WezTerm nightly pin, e.g. 20260815_143815_9c04f79f. The COPR
# nightly repository only keeps recent builds, so a pin ages out and must be
# refreshed; leave it empty to layer the newest published nightly.
ARG WEZTERM_VERSION=""

LABEL org.opencontainers.image.description="Personal Bazzite DX image with additional workstation packages" \
      org.opencontainers.image.revision="${IMAGE_REVISION}" \
      org.opencontainers.image.source="https://github.com/KevinTCoughlin/bazzite-custom" \
      org.opencontainers.image.title="bazzite-custom"

COPY repos/wezterm-nightly.repo /etc/yum.repos.d/wezterm-nightly.repo
COPY repos/keys/RPM-GPG-KEY-wezterm-nightly /etc/pki/rpm-gpg/RPM-GPG-KEY-wezterm-nightly
COPY systemd/nextdns.service /usr/lib/systemd/system/nextdns.service

# NextDNS ships unsigned RPMs and RPM 6 verifies every package by default.
# The download is pinned by SHA-256, so dnf5 skips the OpenPGP check for that
# one local file only. Repository packages still install with gpgcheck enabled.
# dnf5 is required here: the bootc base is not a libostree-booted host, so
# rpm-ostree override and install fail during the container build. This matches
# the Universal Blue image-template, which customizes images with dnf5.
RUN set -eu \
    && curl --fail --location --retry 3 --proto '=https' --proto-redir '=https' \
      --output /nextdns.rpm \
      "https://github.com/nextdns/nextdns/releases/download/v${NEXTDNS_VERSION}/nextdns_${NEXTDNS_VERSION}_linux_amd64.rpm" \
    && test "$(sha256sum /nextdns.rpm)" = "${NEXTDNS_SHA256}  /nextdns.rpm" \
    && wezterm_packages="wezterm wezterm-common wezterm-gui wezterm-mux-server" \
    && if [ -n "${WEZTERM_VERSION}" ]; then \
         pinned_packages="" ; \
         for package in ${wezterm_packages}; do \
           pinned_packages="${pinned_packages} ${package}-${WEZTERM_VERSION}-0.x86_64" ; \
         done ; \
         wezterm_packages="${pinned_packages}" ; \
       fi \
    && dnf5 -y remove code \
    && dnf5 -y install --nogpgcheck /nextdns.rpm \
    && dnf5 -y install \
      gamemode \
      kmail \
      ${wezterm_packages} \
    && rpm -q wezterm wezterm-common wezterm-gui wezterm-mux-server \
    && rm --force /nextdns.rpm \
    && dnf5 clean all \
    && rm --force /var/log/dnf5.log /var/log/dnf5.log.* \
    && rm --recursive --force \
      /run/dnf /var/cache/ldconfig/aux-cache /var/cache/libdnf5 /var/lib/dnf/repos

RUN rm --force /etc/init.d/nextdns \
    && chmod 0644 \
      /etc/pki/rpm-gpg/RPM-GPG-KEY-wezterm-nightly \
      /etc/yum.repos.d/wezterm-nightly.repo \
      /usr/lib/systemd/system/nextdns.service

# Verify the final bootc image, matching the Universal Blue image-template.
# The dnf5 state removed above is what lint flagged as untracked /run and /var
# content. bootc does not update /var from new images, and /run is a tmpfs.
RUN bootc container lint
