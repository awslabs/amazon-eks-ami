#!/usr/bin/env bash

# Finishes the switch to the 64 KB-page kernel that user-data.sh started: checks the instance
# runs it and removes the 4 KB kernel, so the AMI ships one kernel.

set -o pipefail
set -o nounset
set -o errexit

if [ "${ENABLE_64K_KERNEL}" != "true" ]; then
  exit 0
fi

if [ "$(uname -m)" != "aarch64" ]; then
  echo "enable_64k_kernel is only supported on arm64"
  exit 1
fi

if [[ "$(uname -r)" != *+64k ]] || [ "$(getconf PAGESIZE)" != 65536 ]; then
  echo "Expected a 64 KB-page kernel, running $(uname -r) with PAGESIZE $(getconf PAGESIZE)"
  exit 1
fi

# Remove the package that owns every other kernel image; dnf also removes its modules.
KERNEL_RELEASE=$(uname -r)
for VMLINUZ in /boot/vmlinuz-*; do
  if [ "${VMLINUZ}" != "/boot/vmlinuz-${KERNEL_RELEASE}" ]; then
    sudo dnf -y remove "$(rpm -qf "${VMLINUZ}")"
  fi
done

# The running 64 KB kernel must be the only one left, and the boot default.
KERNELS=(/boot/vmlinuz-*)
DEFAULT_KERNEL=$(sudo grubby --default-kernel)
if [ "${#KERNELS[@]}" -ne 1 ] || [ "${KERNELS[0]}" != "/boot/vmlinuz-${KERNEL_RELEASE}" ] || [ "${DEFAULT_KERNEL}" != "${KERNELS[0]}" ]; then
  echo "Expected only kernel ${KERNEL_RELEASE}, found: ${KERNELS[*]} (default: ${DEFAULT_KERNEL})"
  exit 1
fi

echo "Running $(uname -r), PAGESIZE $(getconf PAGESIZE); kernel packages: $(rpm -qa 'kernel*' | sort | paste -sd' ')"
