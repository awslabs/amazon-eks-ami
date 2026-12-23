#!/usr/bin/env bash

set -o nounset
set -o errexit
set -o pipefail

validate_file_nonexists() {
  local file_blob=$1
  for f in $file_blob; do
    if [ -e "$f" ]; then
      echo "$f shouldn't exists"
      exit 1
    fi
  done
}

validate_file_nonexists '/etc/hostname'
validate_file_nonexists '/etc/resolv.conf'
validate_file_nonexists '/etc/ssh/ssh_host*'
validate_file_nonexists '/home/ec2-user/.ssh/authorized_keys'
validate_file_nonexists '/root/.ssh/authorized_keys'
validate_file_nonexists '/var/lib/cloud/data'
validate_file_nonexists '/var/lib/cloud/instance'
validate_file_nonexists '/var/lib/cloud/instances'
validate_file_nonexists '/var/lib/cloud/sem'
validate_file_nonexists '/var/lib/dhclient/*'
validate_file_nonexists '/var/lib/dhcp/dhclient.*'
validate_file_nonexists '/var/lib/dnf/history*'
validate_file_nonexists '/var/lib/amazon/ssm'
validate_file_nonexists '/var/log/cloud-init-output.log'
validate_file_nonexists '/var/log/cloud-init.log'
validate_file_nonexists '/var/log/secure'
validate_file_nonexists '/var/log/wtmp'

REQUIRED_COMMANDS=(unpigz)

for ENTRY in "${REQUIRED_COMMANDS[@]}"; do
  if ! command -v "$ENTRY" > /dev/null; then
    echo "Required command does not exist: '$ENTRY'"
    exit 1
  fi
done

echo "Required commands were found: ${REQUIRED_COMMANDS[*]}"

REQUIRED_FREE_MEBIBYTES=1024
TOTAL_MEBIBYTES=$(df -m / | tail -n1 | awk '{print $2}')
FREE_MEBIBYTES=$(df -m / | tail -n1 | awk '{print $4}')
echo "Disk space in mebibytes (required/free/total): ${REQUIRED_FREE_MEBIBYTES}/${FREE_MEBIBYTES}/${TOTAL_MEBIBYTES}"
if [ ${FREE_MEBIBYTES} -lt ${REQUIRED_FREE_MEBIBYTES} ]; then
  echo "Disk space requirements not met!"
  exit 1
else
  echo "Disk space requirements were met."
fi

################################
### pause image archive ########
################################

# prevent truncated archive of /etc/eks/pause.tar
PAUSE_ARCHIVE=/etc/eks/pause.tar
if [ ! -s "${PAUSE_ARCHIVE}" ]; then
  echo "${PAUSE_ARCHIVE} is missing or empty."
  exit 1
fi

if ! tar tf "${PAUSE_ARCHIVE}" > /dev/null; then
  echo "${PAUSE_ARCHIVE} is not a complete tar archive."
  exit 1
fi

# tar tf still succeeds when archive cut between entries
# oci-layout is the last entry, so check that it exists
if ! tar tf "${PAUSE_ARCHIVE}" | grep -x "oci-layout" > /dev/null; then
  echo "${PAUSE_ARCHIVE} is truncated or not a valid tar archive."
  exit 1
fi

# truncate inside the trailing end marker bypass tar tf
# but it breaks during import
if [ $(($(stat -c %s "${PAUSE_ARCHIVE}") % 512)) -ne 0 ]; then
  echo "${PAUSE_ARCHIVE} is truncated (size is not a multiple of 512 bytes)."
  exit 1
fi
echo "Pause image archive is valid."

################################
### network ####################
################################

if sudo ip link | grep nerdctl0; then
  echo "nerdctl0 interface should be removed."
  exit 1
fi

################################
### local disks ################
################################

# md arrays' members are recorded in udev for GPUDirect Storage (65-md-raid-devices.rules)
if ! sudo udevadm verify --no-summary /etc/udev/rules.d/65-md-raid-devices.rules; then
  echo "/etc/udev/rules.d/65-md-raid-devices.rules is missing or invalid"
  exit 1
fi

#############################
### 64 KB pages #############
#############################

# 2 MB transparent huge pages, no CMA area, small DMA atomic pools (install-64k-kernel.sh)
if [ "$(getconf PAGESIZE)" = "65536" ]; then
  for ARG in thp_anon=2M:madvise cma=0 coherent_pool=4M; do
    if ! sudo grubby --info=DEFAULT | grep -qE "^args=.*[\" ]${ARG}([\" ]|$)"; then
      echo "kernel argument ${ARG} is missing from the default boot entry"
      exit 1
    fi
  done
fi

#############################
### dkms ####################
#############################

if command -v dkms > /dev/null; then
  if ! diff <(sudo dkms status | grep 'installed') <(sudo dkms status); then
    echo "At least one dkms module is not installed."
    exit 1
  fi
fi

#############################
### nvidia drivers ##########
#############################

validate_nvidia_fabricmanager_condition() {
  local condition=/etc/eks/nvidia-fabricmanager-condition.sh
  local dropin=/etc/systemd/system/nvidia-fabricmanager.service.d/10-condition.conf

  if [ ! -x "${condition}" ]; then
    echo "${condition} is missing or not executable"
    exit 1
  fi
  if ! grep -q "^ExecCondition=${condition}$" "${dropin}"; then
    echo "${dropin} does not gate nvidia-fabricmanager.service on ${condition}"
    exit 1
  fi
  # systemd applies a drop-in only to the unit whose name exactly matches the drop-in directory.
  if [ ! -f /usr/lib/systemd/system/nvidia-fabricmanager.service ]; then
    echo "there is no nvidia-fabricmanager.service for ${dropin} to apply to"
    exit 1
  fi

  local fake
  fake=$(mktemp -d)
  # Fake lspci: the listing comes from $fake/devices, per-device details from $fake/<bdf>.
  # A missing file makes the call fail. $fake/nvswitch stands in for
  # /proc/driver/nvidia-nvswitch/devices.
  cat > "${fake}/lspci" << 'EOF'
#!/usr/bin/env bash
dir=$(dirname "$0")
if [[ "$*" == *-mm* ]]; then
  cat "${dir}/devices" 2> /dev/null || exit 1
else
  while [[ "$1" != "-s" ]]; do shift; done
  cat "${dir}/$2" 2> /dev/null || exit 1
fi
EOF
  chmod 0755 "${fake}/lspci"

  # `lspci -D -n -mm` lines. Fields: domain:bus:slot.fn "class" "vendor" "device" [-rREV]
  # "subvendor" "subdevice". Vendor, class and device IDs match /usr/share/hwdata/pci.ids,
  # except the Blackwell GPUs (2901, 2941), which are newer than it and come from the
  # nvidia-open-supported-devices-*.txt lists.
  # captured verbatim from a g4dn.xlarge: 1eb8 = TU104GL [Tesla T4]
  local t4='0000:00:1e.0 "0302" "10de" "1eb8" -ra1 "10de" "12a2"'
  # captured verbatim from a p4d.24xlarge: 20b0 = GA100 [A100 SXM4 40GB]
  local a100='0000:10:1c.0 "0302" "10de" "20b0" -ra1 "10de" "134f"'
  # captured verbatim from a p4d.24xlarge: 1af1 = GA100 [A100 NVSwitch], class 0680
  local nvswitch='0000:80:1a.0 "0680" "10de" "1af1" -ra1 "10de" "13b8"'
  # hand-written, not captured: 2901 = B200, 2941 = GB200 (on a non-zero PCI domain, 0008, so the
  # domain prefix gets exercised), 1021 = MT2910 Family [ConnectX-7] with class 0207 (Infiniband
  # controller)
  local b200='0000:51:00.0 "0302" "10de" "2901" -ra1 "10de" "1999"'
  local gb200='0008:06:00.0 "0302" "10de" "2941" -ra1 "10de" "2046"'
  local cx7='0000:73:00.0 "0207" "15b3" "1021" "15b3" "0087"'

  # name|expected exit|lspci listing (empty = lspci fails)|cx7 details (empty = lspci -s fails)
  # |NVSwitches registered in procfs (empty = an empty directory)
  local cases=(
    "single-gpu, no fabric|1|${t4}||"
    "hgx a100, nvswitches on pci, driver not loaded yet|0|${a100}"$'\n'"${nvswitch}||"
    "hgx a100, nvswitches registered by the driver|0|${a100}"$'\n'"${nvswitch}||0000:80:1a.0"
    "nvswitch registered but not on lspci|0|${a100}||0000:80:1a.0"
    "hgx b200, sw_mng bridge|0|${b200}"$'\n'"${cx7}|Capabilities: [48] Vital Product Data\n    [V2] Vendor specific: SW_MNG|"
    "hgx b200, bridge unreadable|0|${b200}"$'\n'"${cx7}||"
    "cx7 without sw_mng|1|${t4}"$'\n'"${cx7}|Capabilities: [48] Vital Product Data|"
    "gb200, no local fabric|1|${gb200}||"
    "lspci fails|0|||"
  )

  local case name expected devices details registered actual
  for case in "${cases[@]}"; do
    IFS='|' read -r name expected devices details registered <<< "${case//$'\n'/\\n}"
    rm -rf "${fake}/devices" "${fake}/0000:73:00.0" "${fake}/nvswitch"
    mkdir "${fake}/nvswitch"
    [ -n "${devices}" ] && printf '%b\n' "${devices}" > "${fake}/devices"
    [ -n "${details}" ] && printf '%b\n' "${details}" > "${fake}/0000:73:00.0"
    [ -n "${registered}" ] && mkdir "${fake}/nvswitch/${registered}"
    actual=0
    NVSWITCH_PROCFS_DEVICES="${fake}/nvswitch" PATH="${fake}:${PATH}" "${condition}" > /dev/null || actual=$?
    if [ "${actual}" != "${expected}" ]; then
      echo "${condition}: case '${name}' exited ${actual}, expected ${expected}"
      exit 1
    fi
  done
  rm -rf "${fake}"
}

if [[ "$ENABLE_ACCELERATOR" == "nvidia" ]]; then
  KERNEL_RELEASE=$(uname -r)
  DRIVER_VERSION=$(rpm -q --queryformat '%{version}' kmod-nvidia-open-dkms)

  for MODULE in nvidia nvidia-drm nvidia-modeset nvidia-uvm; do
    if [ "$(modinfo -k "${KERNEL_RELEASE}" -F version "${MODULE}")" != "${DRIVER_VERSION}" ]; then
      echo "${MODULE}.ko for ${KERNEL_RELEASE} is not version ${DRIVER_VERSION}"
      exit 1
    fi
  done
  # the open module, not the proprietary one
  if [ "$(modinfo -k "${KERNEL_RELEASE}" -F license nvidia)" != "Dual MIT/GPL" ]; then
    echo "nvidia.ko for ${KERNEL_RELEASE} is not the open kernel module"
    exit 1
  fi

  # The driver's dependencies must not have brought in another kernel.
  KERNELS=(/boot/vmlinuz-*)
  if [ "${#KERNELS[@]}" -ne 1 ] || [ "$(sudo grubby --default-kernel)" != "/boot/vmlinuz-${KERNEL_RELEASE}" ]; then
    echo "expected only kernel ${KERNEL_RELEASE}, found: ${KERNELS[*]} (default: $(sudo grubby --default-kernel))"
    exit 1
  fi

  # UltraServer-variant kernel arguments (arm64, 64 KB pages, see install-nvidia-drivers.sh)
  if [ "$(uname -m)" = "aarch64" ] && [ "$(getconf PAGESIZE)" = "65536" ]; then
    for ARG in init_on_alloc=0 numa_balancing=disable; do
      if ! sudo grubby --info=DEFAULT | grep -qE "^args=.*[\" ]${ARG}([\" ]|$)"; then
        echo "kernel argument ${ARG} is missing from the default boot entry"
        exit 1
      fi
    done
    if ! grep -qx "options nvidia NVreg_CoherentGPUMemoryMode=driver" /etc/modprobe.d/40-eks-nvidia-ultraserver.conf; then
      echo "CDMM (NVreg_CoherentGPUMemoryMode=driver) is not set"
      exit 1
    fi
    if ! grep -qxF 'options nvidia NVreg_RegistryDwords="PeerMappingOverride=1;RMForceStaticBar1=1;RmForceDisableIomapWC=1"' /etc/modprobe.d/40-eks-nvidia-ultraserver.conf; then
      echo "NVIDIA registry keys (NVreg_RegistryDwords) are not set"
      exit 1
    fi
  fi

  # GDRCopy's kernel driver, built by DKMS for the AMI's kernel and loaded at boot
  if ! modinfo -k "$(uname -r)" gdrdrv > /dev/null 2>&1; then
    echo "gdrdrv is not built for kernel $(uname -r)"
    exit 1
  fi
  if ! grep -qx gdrdrv /etc/modules-load.d/gdrdrv.conf; then
    echo "gdrdrv is not loaded at boot"
    exit 1
  fi

  # libcuda is version-locked to nvidia.ko
  if [ ! -e "/usr/lib64/libcuda.so.${DRIVER_VERSION}" ]; then
    echo "/usr/lib64/libcuda.so.${DRIVER_VERSION} is missing"
    exit 1
  fi

  # nodeadm configures containerd's nvidia runtime only if this binary exists.
  if [ ! -x /usr/bin/nvidia-container-runtime ]; then
    echo "/usr/bin/nvidia-container-runtime is missing"
    exit 1
  fi

  if ! systemctl is-enabled --quiet nvidia-fabricmanager.service; then
    echo "nvidia-fabricmanager.service is not enabled"
    exit 1
  fi
  # nvidia-persistenced, started by the package's udev rule on GPU hosts (install-nvidia-drivers.sh)
  if [ "$(systemctl is-enabled nvidia-persistenced.service)" = masked ] ||
    ! grep -q 'SYSTEMD_WANTS}+="nvidia-persistenced.service"' /usr/lib/udev/rules.d/60-nvidia-persistenced.rules; then
    echo "nvidia-persistenced.service is masked or its udev rule is missing"
    exit 1
  fi
  if [ -e /usr/bin/set-nvidia-clocks ] || [ -e /etc/systemd/system/set-nvidia-clocks.service ]; then
    echo "set-nvidia-clocks is installed"
    exit 1
  fi

  validate_nvidia_fabricmanager_condition

  if ! grep -q "^Restart=on-failure$" /etc/systemd/system/nvidia-fabricmanager.service.d/20-restart.conf; then
    echo "nvidia-fabricmanager.service is not restarted on failure"
    exit 1
  fi

  echo "NVIDIA driver ${DRIVER_VERSION} was validated for kernel ${KERNEL_RELEASE}"
fi
