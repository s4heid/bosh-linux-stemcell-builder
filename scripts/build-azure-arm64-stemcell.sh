#!/usr/bin/env bash
#
# PROTOTYPE (not for upstream): builds a BOSH stemcell for Azure Arm64 (Cobalt 200) from this
# checkout. Run it on an arm64 Linux host with Docker as the uid-1000 user, for example on an
# Azure Cobalt VM running Ubuntu. The build area needs about 40 GB.
#
#   1. Builds the four blobstore CLIs for linux/arm64 at the versions this checkout pins (upstream
#      publishes no arm64 builds yet) and points the blobstore_clis stage at them (untracked files).
#   2. Downloads the published ubuntu-resolute arm64 OS image and checks it against this checkout's
#      metalink or, once upstream has published a newer image, against upstream's current metalink.
#   3. Runs rake stemcell:build[azure,hyperv,ubuntu,resolute,...,arm64] in the arm64 builder image.
#      Rake packages the stemcell before it runs the stemcell specs, so the spec failures expected
#      for this prototype don't stop the script.
#
# Usage: scripts/build-azure-arm64-stemcell.sh
# Optional environment: STEMCELL_VERSION (default 0.0.1), WORK_DIR (the build area mounted at
# /mnt/stemcells, default ~/stemcell-work), BUILDER_IMAGE (default
# bosh/os-image-stemcell-builder:resolute-arm64).

set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
version=${STEMCELL_VERSION:-0.0.1}
work_dir=${WORK_DIR:-$HOME/stemcell-work}
image=${BUILDER_IMAGE:-bosh/os-image-stemcell-builder:resolute-arm64}
tarball=$repo/tmp/bosh-stemcell-$version-azure-hyperv-ubuntu-resolute-arm64.tgz
os_image=$repo/tmp/ubuntu-resolute-arm64-os-image.tgz
log_file=$repo/tmp/build-azure-hyperv-ubuntu-resolute-arm64.log
clis=$repo/tmp/arm64-blobstore-clis
assets=$repo/stemcell_builder/stages/blobstore_clis/assets

die() {
  echo "ERROR: $*" >&2
  exit 1
}

[ "$(uname -m)" = aarch64 ] || die "run this on an arm64 Linux host."
[ "$(id -u)" = 1000 ] || die "run this as uid 1000, which owns the builder image's gem home and /mnt/stemcells."
docker info >/dev/null ||
  die "can't reach the Docker daemon (see Docker's error above). If it isn't running, start it with" \
    "'sudo systemctl enable --now docker'. If the error says 'permission denied', log out and back in" \
    "so that your docker group membership takes effect."
mkdir -p "$clis" "$work_dir"

echo "==> Building the blobstore CLIs for linux/arm64"
# <blobstore type> <cloudfoundry repository> <binary prefix> <main package>
while read -r type repository prefix package; do
  cli_version=$(cat "$assets/bosh-blobstore-$type.version")
  echo "$type $repository $prefix-$cli_version-linux-arm64 $cli_version $package"
done >"$clis/clis.txt" <<'CLIS'
dav bosh-davcli davcli ./main
gcs bosh-gcscli bosh-gcscli .
s3 bosh-s3cli s3cli .
azure-storage bosh-azure-storage-cli azure-storage-cli .
CLIS
# Same build flags as the CLI repositories. GOTOOLCHAIN=auto lets the image's Go fetch the
# toolchain their go.mod requires. Binaries from an earlier run are reused.
docker run --rm --user 1000:1000 -e GOTOOLCHAIN=auto -v "$clis:/out" "$image" bash -euc '
  while read -r _ repository binary cli_version package; do
    [ -s "/out/$binary" ] && continue
    git clone --quiet --depth 1 --branch "v$cli_version" "https://github.com/cloudfoundry/$repository.git" "/tmp/$repository"
    (cd "/tmp/$repository" && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 \
      go build -buildvcs=false -ldflags "-X main.version=$cli_version" -o "/out/$binary" "$package")
  done </out/clis.txt'
while read -r type _ binary cli_version _; do
  echo "file:///opt/bosh/tmp/arm64-blobstore-clis/$binary" >"$assets/bosh-blobstore-$type.linux-arm64.url"
  sha256sum "$clis/$binary" | cut -d' ' -f1 >"$assets/bosh-blobstore-$type.linux-arm64.sha256sum"
  echo "$cli_version" >"$assets/bosh-blobstore-$type.linux-arm64.version"
done <"$clis/clis.txt"

echo "==> Fetching the ubuntu-resolute arm64 OS image"
meta4=image-metalinks/ubuntu-resolute/ubuntu-resolute-arm64.meta4
meta4_value() { sed -n "/<file name=\"ubuntu-resolute.tgz\">/,/<\/file>/s:.*<$1>\([^<]*\)<.*:\1:p" | head -n 1; }
os_image_sha() { if [ -f "$os_image" ]; then sha256sum "$os_image" | cut -d' ' -f1; fi; }
metalink=$(cat "$repo/$meta4")
if [ "$(os_image_sha)" != "$(meta4_value 'hash type="sha-256"' <<<"$metalink")" ]; then
  # The bucket keeps only the newest OS image, so once upstream publishes another one, this
  # checkout's metalink pins an image that no longer exists. Use the one upstream pins now.
  metalink=$(curl --fail --silent --show-error --location \
    "https://raw.githubusercontent.com/cloudfoundry/bosh-linux-stemcell-builder/ubuntu-resolute/$meta4") ||
    die "can't fetch upstream's $meta4."
  sha=$(meta4_value 'hash type="sha-256"' <<<"$metalink")
  if [ "$(os_image_sha)" != "$sha" ]; then
    curl --fail --location --retry 3 --output "$os_image" "$(meta4_value url <<<"$metalink")"
    [ "$(os_image_sha)" = "$sha" ] || die "$os_image doesn't match upstream's $meta4." \
      "If upstream has just published a new OS image, try again in a few minutes."
  fi
fi
echo "    OS image version $(meta4_value version <<<"$metalink"): $os_image"

echo "==> Building the stemcell (log: $log_file)"
rm -f "$tarball"
marker=$(mktemp)
set +e
docker run --rm --privileged --user 1000:1000 -v "$repo:/opt/bosh" -v "$work_dir:/mnt/stemcells" \
  --workdir /opt/bosh "$image" /bin/bash --login -c "set -e
    # As in ci/tasks/build.sh: loop devices created after the container started aren't visible in it.
    sudo bash -c 'for i in \$(seq 0 64); do [ -e /dev/loop\$i ] || mknod -m 0660 /dev/loop\$i b 7 \$i; done'
    cd /opt/bosh
    bundle install
    bundle exec rake 'stemcell:build[azure,hyperv,ubuntu,resolute,/opt/bosh/tmp/$(basename "$os_image"),$version,arm64]'
  " 2>&1 | tee "$log_file"
rc=${PIPESTATUS[0]}
set -e
[ -f "$tarball" ] || die "the build failed before the stemcell was packaged. See $log_file."
[ "$rc" -eq 0 ] || echo "WARNING: the stemcell specs failed, which is expected for this prototype. See $log_file." >&2

# The next build deletes the build area, so keep the kernel module list the build generated.
generated=$(find "$work_dir" -name linux-generic-arm64.csv -newer "$marker" | head -n 1)
rm -f "$marker"
[ -z "$generated" ] || cp "$generated" "$repo/tmp/linux-generic-arm64.generated.csv"

echo "==> Stemcell: $tarball"
[ -z "$generated" ] || echo "    Generated kernel module list: $repo/tmp/linux-generic-arm64.generated.csv"
echo "    Next: bosh upload-stemcell $tarball"
