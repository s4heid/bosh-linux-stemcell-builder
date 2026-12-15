#!/usr/bin/env bash

set -e

base_dir=$(readlink -nf $(dirname $0)/../..)
source $base_dir/lib/prelude_apply.bash
source $base_dir/etc/settings.bash

stage_dir=$(readlink -nf $(dirname $0))

echo '# prevent modules from being loaded
install usb-storage /bin/true
install bluetooth /bin/true
install tipc /bin/true
install sctp /bin/true
install dccp /bin/true
install cramfs /bin/true
install freevxfs /bin/true
install jffs2 /bin/true
install hfs /bin/true
install hfsplus /bin/true
install squashfs /bin/true
install udf /bin/true
install rds /bin/true
install floppy /bin/true
install algif_aead /bin/true
' >> $chroot/etc/modprobe.d/blacklist.conf

echo '# prevent nouveau from loading
blacklist nouveau
blacklist lbm-nouveau
options nouveau modeset=0
alias nouveau off
alias lbm-nouveau off' >> $chroot/etc/modprobe.d/blacklist-nouveau.conf

rm -rf $chroot/lib/modules/*/kernel/zfs $chroot/usr/src/linux-headers-*/zfs

# Must match the kernel package installed by the system_kernel / system_fips_kernel stages
kernel_package=linux-generic
if [ "${stemcell_operating_system_variant}" == "fips" ]; then
  kernel_package=linux-fips
  if [ -n "${UBUNTU_FIPS_USE_IAAS_KERNEL:-}" ]; then
    kernel_package=linux-$stemcell_infrastructure-fips
  fi
fi

# Delete kernel modules that stemcells don't need, as listed in <kernel package>.csv (amd64) or
# <kernel package>-<arch>.csv: other architectures ship a different set of modules.
arch=$(stemcell_target_arch)
csv_name=$kernel_package
if [ "$arch" != "amd64" ]; then
  csv_name=$kernel_package-$arch
fi
modules_csv=$stage_dir/$csv_name.csv
shopt -s nullglob
modules_dirs=("$chroot"/usr/lib/modules/*)
shopt -u nullglob
if [ ${#modules_dirs[@]} -eq 0 ]; then
  echo "ERROR: no kernel modules found in $chroot/usr/lib/modules." >&2
  exit 1
fi

# PROTOTYPE ONLY (build-azure-arm64-stemcell.sh): without a module list for this architecture,
# generate one that reuses the amd64 decisions for modules both architectures ship and keeps
# every other module. The generated list in $work is a starting point for triaging a real one.
generated_csv=false
if [ ! -f "$modules_csv" ] && [ "$arch" != "amd64" ] && [ -f "$stage_dir/$kernel_package.csv" ]; then
  generated_csv=true
  modules_csv=$work/$csv_name.csv
  for modules_dir in "${modules_dirs[@]}"; do
    (cd "$modules_dir" && find . -type f -name '*.ko*' | sed 's#^\./##')
  done | sort -u > "$work/$csv_name.present"
  head -n 1 "$stage_dir/$kernel_package.csv" > "$modules_csv"
  awk -F, 'NR == FNR { present[$0] = 1; next }
    FNR > 1 && ($2 in present) { print; listed[$2] = 1 }
    END {
      for (path in present) if (!(path in listed)) {
        name = path; sub(/.*\//, "", name); sub(/\.ko(\.[a-z]+)?$/, "", name)
        print name "," path ",No,Untriaged (prototype),Not triaged for this architecture yet; kept."
      }
    }' "$work/$csv_name.present" "$stage_dir/$kernel_package.csv" >> "$modules_csv"
  echo "WARNING: PROTOTYPE: no $csv_name.csv; generated $modules_csv for $(($(wc -l < "$modules_csv") - 1)) modules."
fi
if [ ! -f "$modules_csv" ]; then
  echo "ERROR: no kernel module list for $kernel_package on $arch." \
    "Create stemcell_builder/stages/system_kernel_modules/$csv_name.csv (see linux-generic.csv)." >&2
  exit 1
fi

# PROTOTYPE ONLY: a module the generated list keeps can depend on one the amd64 decisions remove.
# remove_kernel_modules.sh then removes nothing and names those dependencies; keep them and retry.
remove_modules_with_generated_csv() {
  local output needed attempt
  for attempt in 1 2 3 4 5; do
    if output=$("$stage_dir/remove_kernel_modules.sh" "$1" "$modules_csv" 2>&1); then
      echo "$output"
      return 0
    fi
    needed=$(sed -n 's/^  [^ ]* needs \([^ ]*\).*$/\1/p' <<<"$output" | sort -u)
    if [ -z "$needed" ]; then
      echo "$output" >&2
      return 1
    fi
    echo "PROTOTYPE: keeping $(wc -l <<<"$needed") dependencies of kept modules, then retrying."
    awk -F, -v OFS=, 'NR == FNR { keep[$0] = 1; next } FNR > 1 && ($2 in keep) { $3 = "No" } { print }' \
      - "$modules_csv" <<<"$needed" > "$modules_csv.tmp"
    mv "$modules_csv.tmp" "$modules_csv"
  done
  echo "$output" >&2
  return 1
}

for modules_dir in "${modules_dirs[@]}"; do
  if [ "$generated_csv" == true ]; then
    remove_modules_with_generated_csv "$modules_dir"
  else
    "$stage_dir/remove_kernel_modules.sh" "$modules_dir" "$modules_csv"
  fi
  run_in_chroot $chroot "depmod -a $(basename "$modules_dir")"
done

mount --bind /sys "$chroot/sys"
add_on_exit "umount $chroot/sys"
run_in_chroot $chroot "update-initramfs -u -k all"
