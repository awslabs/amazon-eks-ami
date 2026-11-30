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

# AL ships the driver; nvidia-release-driver-<major> adds its repos.
sudo dnf -y install "nvidia-release-driver-${NVIDIA_DRIVER_MAJOR_VERSION}"

# Not in AL2027 yet, so installed from S3: NVIDIA-signed rpms plus NVIDIA's keys (*.pub).
# NVIDIA's amzn2023 repo can't be used: AL2027 rejects its SHA-1 signing key (D42D0685).
# TODO: drop once Amazon Linux ships them.
S3_PACKAGES=(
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

# dkms (via gcc and glibc-devel) and modules-extra require kernel-headers and
# kernel-modules-extra-common, which resolve to kernel7.2's packages: they carry Epoch 1, newer
# kernels Epoch 0. Pin both to the running kernel's version. TODO: drop once AL fixes the epochs.
KERNEL_VR=$(rpm -qf --queryformat '%{version}-%{release}' "/boot/vmlinuz-${KERNEL_RELEASE}")
sudo dnf -y install dkms "kernel-devel-uname-r = ${KERNEL_RELEASE}" \
  "kernel-headers = ${KERNEL_VR}" "kernel-modules-extra-common = ${KERNEL_VR}"

################################################################################
### Install the driver #########################################################
################################################################################

# The AL2023 set without the X packages (AL2027 has no X server), plus the S3_PACKAGES rpms.
# The driver packages require exact versions of each other, so one transaction gives a matching
# set. kmod-nvidia-open-dkms builds the module with DKMS; infiniband-diags provides the ibstat
# that nvidia-fabricmanager-start.sh calls.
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
sudo dnf versionlock add 'kmod-nvidia-open-dkms' 'nvidia-*' 'libnvidia-*' 'nvlsm'

# NVLSM talks to the NVSwitches through ib_umad.
# https://docs.nvidia.com/datacenter/tesla/fabric-manager-user-guide/index.html#systems-using-fourth-generation-nvswitches
echo "ib_umad" | sudo tee /etc/modules-load.d/ib-umad.conf > /dev/null

################################################################################
### Services ###################################################################
################################################################################

# Fabric Manager only starts with local NVSwitches (p7-rubin, not VR), and restarts if it fails.
sudo install -D -m 0755 "${WORKING_DIR}/gpu/nvidia-fabricmanager-condition.sh" /etc/eks/nvidia-fabricmanager-condition.sh
sudo install -D -m 0644 "${WORKING_DIR}/gpu/nvidia-fabricmanager-condition.conf" \
  /etc/systemd/system/nvidia-fabricmanager.service.d/10-condition.conf
sudo install -m 0644 "${WORKING_DIR}/gpu/nvidia-fabricmanager-restart.conf" \
  /etc/systemd/system/nvidia-fabricmanager.service.d/20-restart.conf
sudo install -m 0644 "${WORKING_DIR}/gpu/set-nvidia-clocks.service" /etc/systemd/system/set-nvidia-clocks.service

sudo systemctl enable nvidia-persistenced.service nvidia-fabricmanager.service set-nvidia-clocks.service
