#!/usr/bin/env bash

# Finishes the 64 KB kernel switch that user-data.sh started. Checks the instance runs it and
# removes the 4 KB kernel, so the AMI ships one kernel.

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

# Remove the packages that own the other kernel images. dnf removes their modules too.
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

# 64 KB pages make the kernel's defaults oversized:
# - THP is 512 MB, and glibc's malloc requests it on arm64. Use 2 MB, on request only, as NVIDIA
#   recommends. thp_anon sets every unlisted size to never.
#   https://docs.nvidia.com/dccpu/grace-perf-tuning-guide/os-settings.html#transparent-huge-pages
# - SMMUv3 queues (8-16 MiB each) don't fit the 64 MiB CMA area. They allocate fine without CMA,
#   and CMA slows long-term pinning (GPU, EFA), so turn it off as Ubuntu's NVIDIA kernels do.
#   https://bugs.launchpad.net/bugs/2150898
# - DMA atomic pools grow from 4 MiB to 256 MiB each. Keep them at 4 MiB.
#   https://elixir.bootlin.com/linux/v7.3/source/kernel/dma/pool.c
set-kernel-arg "thp_anon=2M:madvise cma=0 coherent_pool=4M"

echo "Running $(uname -r), PAGESIZE $(getconf PAGESIZE); kernel packages: $(rpm -qa 'kernel*' | sort | paste -sd' ')"
