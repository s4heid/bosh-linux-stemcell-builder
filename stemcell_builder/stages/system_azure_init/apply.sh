#!/usr/bin/env bash

set -e

base_dir="$(readlink -nf "$(dirname "$0")"/../..)"

source "$base_dir/lib/prelude_apply.bash"

readonly WALA_RELEASE="2.16.0.2"
readonly WALA_EXPECTED_SHA1="1b572cf08a89b6fbae88d554cfdb87e1d8b178c4"
readonly WALA_TARBALL_URL="https://github.com/Azure/WALinuxAgent/archive/v${WALA_RELEASE}.tar.gz"

readonly -a COMMON_PACKAGES=(
  python3
  python3-pyasn1
  python3-setuptools
  python3-distro
  python-is-python3
  cloud-init
  azure-vm-utils
)
readonly -a COMMON_CLOUD_INIT_CONFIGS=(
  05-logging.cfg
  90-azure-apt-sources.cfg
  90-datasource.cfg
)
readonly -a COMMON_SERVICES=(
  walinuxagent.service
)
readonly -a HYPERV_KVP_PACKAGES=(
  linux-cloud-tools-common
  linux-cloud-tools-generic
)
readonly -a HYPERV_KVP_CLOUD_INIT_CONFIGS=(
  10-azure-kvp.cfg
)
readonly -a HYPERV_KVP_SERVICES=(
  hv-kvp-daemon.service
)

install_walinuxagent() {
  local tarball="$work/wala.tar.gz"
  curl_five_times "$tarball" "$WALA_TARBALL_URL"

  local actual_sha1
  actual_sha1="$(sha1sum "$tarball" | cut -d' ' -f1)"
  if [[ "$actual_sha1" != "$WALA_EXPECTED_SHA1" ]]; then
    echo "SHA1 of downloaded v${WALA_RELEASE}.tar.gz (${actual_sha1}) does not match expected SHA1 (${WALA_EXPECTED_SHA1})." >&2
    rm -f "$tarball"
    exit 1
  fi

  mv -f "$tarball" "$chroot/tmp/wala.tar.gz"

  run_in_chroot "$chroot" "
    cd /tmp
    tar zxvf wala.tar.gz
    cd WALinuxAgent-${WALA_RELEASE}
    sudo python3 setup.py install --skip-data-files
    cp bin/waagent* /usr/sbin/
    chmod 0755 /usr/sbin/waagent*
    cd /tmp
    sudo rm -fr WALinuxAgent-${WALA_RELEASE}
    rm wala.tar.gz
  "
}

configure_walinuxagent() {
  mkdir -p "$chroot/var/log/azure" "$chroot/etc/logrotate.d"
  install -m 0644 "$assets_dir/etc/waagent/waagent.conf" "$chroot/etc/waagent.conf"
  install -m 0644 "$assets_dir/etc/waagent/walinuxagent.service" "$chroot/lib/systemd/system/walinuxagent.service"
  install -m 0644 "$assets_dir/etc/logrotate.d/waagent" "$chroot/etc/logrotate.d/waagent"
}

configure_cloud_init() {
  rm -f "$chroot"/etc/cloud/*.cfg "$chroot"/etc/cloud/cloud.cfg.d/*.cfg
  install -m 0644 "$assets_dir/etc/cloud-init/cloud.cfg" "$chroot/etc/cloud/cloud.cfg"

  local cfg
  for cfg in "$@"; do
    install -m 0644 "$assets_dir/etc/cloud-init/${cfg}" "$chroot/etc/cloud/cloud.cfg.d/${cfg}"
  done

  # Ensures that cloud-init waits until host keys have been regenerated.
  mkdir -p "$chroot/etc/systemd/system/cloud-config.service.d"
  install -m 0644 "$assets_dir/etc/systemd/system/cloud-config.service.d/firstboot-blocker.conf" \
    "$chroot/etc/systemd/system/cloud-config.service.d/firstboot-blocker.conf"
}

configure_cloud_init_rsyslog() {
  # Append cloud-init's rsyslog rule to 50-default.conf so [CLOUDINIT] messages
  # go only to /var/log/cloud-init.log (via "& stop") and not /var/log/syslog,
  # then remove 21-cloudinit.conf so /etc/rsyslog.d only has builder-managed configs.
  cat "$chroot/etc/rsyslog.d/21-cloudinit.conf" >> "$chroot/etc/rsyslog.d/50-default.conf"
  rm -f "$chroot/etc/rsyslog.d/21-cloudinit.conf"
}

apply() {
  local arch
  arch="$(stemcell_target_arch)"

  local -a packages=("${COMMON_PACKAGES[@]}")
  local -a cloud_init_configs=("${COMMON_CLOUD_INIT_CONFIGS[@]}")
  local -a services=("${COMMON_SERVICES[@]}")

  case "$arch" in
    amd64)
      packages+=("${HYPERV_KVP_PACKAGES[@]}")
      cloud_init_configs+=("${HYPERV_KVP_CLOUD_INIT_CONFIGS[@]}")
      services+=("${HYPERV_KVP_SERVICES[@]}")
      ;;
    arm64)
      # Hyper-V KVP is omitted on arm64, because linux-cloud-tools-generic is not packaged for arm64.
      ;;
    *)
      echo "Unsupported architecture: ${arch}" >&2
      exit 1
      ;;
  esac

  pkg_mgr install "${packages[@]}"
  install_walinuxagent
  configure_walinuxagent
  configure_cloud_init "${cloud_init_configs[@]}"
  configure_cloud_init_rsyslog
  run_in_chroot "$chroot" "systemctl enable ${services[*]}"
}

apply
