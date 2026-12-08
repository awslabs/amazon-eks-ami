#!/usr/bin/env bash

set -o pipefail
set -o nounset
set -o errexit

if [ "$ENABLE_ACCELERATOR" != "nvidia" ]; then
  exit 0
fi

################################################################################
### Validate Required Arguments ################################################
################################################################################
: "${AWS_REGION:?Packer variable AWS_REGION was not set}"
: "${NVIDIA_DRIVER_MAJOR_VERSION:?Packer variable NVIDIA_DRIVER_MAJOR_VERSION was not set}"
: "${NVIDIA_RPMS:?Packer variable NVIDIA_RPMS was not set}"
: "${WORKING_DIR:?Packer variable WORKING_DIR was not set}"

KERNEL_RELEASE=$(uname -r)
readonly KERNEL_RELEASE

################################################################################
### Repositories ###############################################################
################################################################################

# AL ships the driver. nvidia-release-driver-<major> adds its repos.
sudo dnf -y install "nvidia-release-driver-${NVIDIA_DRIVER_MAJOR_VERSION}"

# Not in AL2027 yet, so installed from S3: NVIDIA-signed rpms plus NVIDIA's keys (*.pub).
# NVIDIA's amzn2023 repo can't be used: AL2027 rejects its SHA-1 signing key (D42D0685).
# TODO: drop once Amazon Linux ships them.
S3_PACKAGES=(
  gdrdrv-dkms
  libnvidia-container-tools
  libnvidia-container1
  nvidia-container-toolkit
  nvidia-container-toolkit-base
  nvidia-fabricmanager-direct
  nvidia-imex-direct
  nvlsm
)
NVIDIA_RPMS_DIR="${WORKING_DIR}/nvidia-rpms"
aws s3 cp --no-progress --region "${AWS_REGION}" --recursive "${NVIDIA_RPMS%/}/" "${NVIDIA_RPMS_DIR}"
for KEY in "${NVIDIA_RPMS_DIR}"/*.pub; do
  sudo rpm --import "${KEY}"
done
# dnf doesn't check the signatures of local rpm files.
rpm -K "${NVIDIA_RPMS_DIR}"/*.rpm
# Every rpm there gets installed, so the prefix must hold exactly S3_PACKAGES.
FOUND=$(rpm -qp --queryformat '%{name}\n' "${NVIDIA_RPMS_DIR}"/*.rpm | LC_ALL=C sort | paste -sd' ')
if [ "${FOUND}" != "${S3_PACKAGES[*]}" ]; then
  echo "${NVIDIA_RPMS} has: ${FOUND}; expected: ${S3_PACKAGES[*]}"
  exit 1
fi

################################################################################
### Kernel module build dependencies ###########################################
################################################################################

# dkms and modules-extra pull in kernel-headers and kernel-modules-extra-common, which resolve to
# kernel7.2's packages (Epoch 1 beats newer kernels' Epoch 0). Pin both to the running kernel.
# TODO: drop once AL fixes the epochs.
KERNEL_VR=$(rpm -qf --queryformat '%{version}-%{release}' "/boot/vmlinuz-${KERNEL_RELEASE}")
sudo dnf -y install dkms "kernel-devel-uname-r = ${KERNEL_RELEASE}" \
  "kernel-headers = ${KERNEL_VR}" "kernel-modules-extra-common = ${KERNEL_VR}"

################################################################################
### Install the driver #########################################################
################################################################################

# AL2023's package set minus X (AL2027 has no X server), plus the S3 rpms. One transaction keeps
# their exact-version requirements matched. kmod-nvidia-open-dkms builds the module with DKMS.
# infiniband-diags provides the ibstat that nvidia-fabricmanager-start.sh calls.
DRIVER_PACKAGES=(
  kmod-nvidia-open-dkms
  libnvidia-fbc
  nvidia-driver
  nvidia-driver-cuda
)
sudo dnf -y install --setopt=install_weak_deps=False "${DRIVER_PACKAGES[@]}" infiniband-diags \
  "${NVIDIA_RPMS_DIR}"/*.rpm
rm -rf "${NVIDIA_RPMS_DIR}"
echo "Installed NVIDIA driver $(rpm -q --queryformat '%{version}' kmod-nvidia-open-dkms)"

# Keep node updates from moving any of these off the validated versions.
sudo dnf versionlock add 'kmod-nvidia-open-dkms' 'nvidia-*' 'libnvidia-*' 'nvlsm' 'gdrdrv-dkms'

# GDRCopy's kernel driver gives the CPU low-latency access to GPU memory. NCCL, libfabric and
# NVSHMEM use it when present (containers opt in with NVIDIA_GDRCOPY=enabled). As on AL2023, DKMS
# builds it, it loads at boot, and /dev/gdrdrv is 0666 so non-root containers can use it.
# https://github.com/NVIDIA/gdrcopy
echo "gdrdrv" | sudo tee /etc/modules-load.d/gdrdrv.conf > /dev/null
echo 'KERNEL=="gdrdrv", MODE="0666"' | sudo tee /etc/udev/rules.d/60-gdrdrv.rules > /dev/null

# NVLSM talks to the NVSwitches through ib_umad.
# https://docs.nvidia.com/datacenter/tesla/fabric-manager-user-guide/index.html#systems-using-fourth-generation-nvswitches
echo "ib_umad" | sudo tee /etc/modules-load.d/ib-umad.conf > /dev/null

# The arm64 64 KB NVIDIA variant is the UltraServer variant (GB200, GB300, Vera Rubin), tuned per
# NVIDIA's Grace guide. NUMA balancing faults slow GPU work, and zeroing pages on allocation slows
# cudaMalloc on coherent systems.
# https://docs.nvidia.com/dccpu/grace-perf-tuning-guide/os-settings.html#automatic-numa-scheduling-and-balancing
# https://docs.nvidia.com/dccpu/grace-perf-tuning-guide/os-settings.html#init-on-alloc
if [ "$(uname -m)" = "aarch64" ] && [ "$(getconf PAGESIZE)" = "65536" ]; then
  set-kernel-arg "init_on_alloc=0 numa_balancing=disable"
  # CDMM: the driver manages GPU memory instead of onlining it as system memory, as NVIDIA
  # recommends for Kubernetes. It's 620's default, pinned as on AL2023.
  # https://docs.nvidia.com/dccpu/grace-perf-tuning-guide/os-settings.html#cdmm-mode-no-numa-onlining-of-gpu-memory
  echo "options nvidia NVreg_CoherentGPUMemoryMode=driver" | sudo tee /etc/modprobe.d/40-eks-nvidia-ultraserver.conf > /dev/null
  # Driver registry keys. PeerMappingOverride lets unprivileged processes map EFA's doorbells into
  # the GPU, for GPU-initiated EFA (NCCL GIN, NVSHMEM). RMForceStaticBar1 and RmForceDisableIomapWC
  # map all GPU memory into BAR1, uncached, for GPUDirect Storage.
  # https://github.com/NVIDIA/open-gpu-kernel-modules/blob/620.70.10/src/nvidia/interface/nvrm_registry.h
  # https://github.com/aws/aws-ofi-nccl/blob/master/doc/gin-getting-started.md#enabling-peermappingoverride-in-the-nvidia-driver
  # https://docs.nvidia.com/gpudirect-storage/index.html
  echo 'options nvidia NVreg_RegistryDwords="PeerMappingOverride=1;RMForceStaticBar1=1;RmForceDisableIomapWC=1"' \
    | sudo tee -a /etc/modprobe.d/40-eks-nvidia-ultraserver.conf > /dev/null
fi

################################################################################
### Services ###################################################################
################################################################################

# Fabric Manager only starts on hosts with local NVSwitches, and restarts if it fails.
sudo install -D -m 0755 "${WORKING_DIR}/gpu/nvidia-fabricmanager-condition.sh" /etc/eks/nvidia-fabricmanager-condition.sh
sudo install -D -m 0644 "${WORKING_DIR}/gpu/nvidia-fabricmanager-condition.conf" \
  /etc/systemd/system/nvidia-fabricmanager.service.d/10-condition.conf
sudo install -m 0644 "${WORKING_DIR}/gpu/nvidia-fabricmanager-restart.conf" \
  /etc/systemd/system/nvidia-fabricmanager.service.d/20-restart.conf
sudo systemctl enable nvidia-fabricmanager.service

# No nvidia-persistenced: since 620, init-on-probe keeps each GPU initialized (except in NUMA mode).
# Mask it so the package's udev rule can't start it.
# https://github.com/NVIDIA/open-gpu-kernel-modules/blob/620.70.10/kernel-open/nvidia/nv-reg.h#L1035-L1052
sudo systemctl mask nvidia-persistenced.service

# No set-nvidia-clocks either: it needs persistenced and sets application clocks, which NVML
# deprecated in 580. Default boost matches what it set. To fix clocks, run nvidia-smi
# --lock-gpu-clocks and --lock-memory-clocks from user data or a privileged DaemonSet.
# https://docs.nvidia.com/deploy/nvml-api/change-log.html (Changes between v575 and v580)
# https://github.com/NVIDIA/go-nvml/blob/main/gen/nvml/nvml.h (nvmlDeviceSetApplicationsClocks)
# https://developer.nvidia.com/blog/increase-performance-gpu-boost-k80-autoboost/
