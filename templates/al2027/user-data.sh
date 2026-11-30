#!/usr/bin/env bash
# Build-time user data for the AL2027 AMI, rendered by templatefile() in template.pkr.hcl.
#
# The AL2027 minimal source AMIs do not ship amazon-ssm-agent.
# But Packer's ssh_interface=session_manager needs an SSM agent before it can open its tunnel, so install and start one here.
set -o errexit
set -o pipefail

dnf install -y amazon-ssm-agent

# Switch to the 64 KB kernel before Packer connects: Packer can't reconnect over Session Manager
# after a reboot. Temporary, until AL ships 64 KB-kernel AMIs.
# enable_64k_kernel is filled in by templatefile() in template.pkr.hcl.
# shellcheck disable=SC2154
if [ "${enable_64k_kernel}" = "true" ] && [ "$(uname -m)" = "aarch64" ] && [[ "$(uname -r)" != *+64k ]]; then
  # On failure, start the agent anyway so install-64k-kernel.sh fails the build with a clear
  # error instead of Packer timing out.
  trap 'systemctl enable --now amazon-ssm-agent' ERR

  # e.g. kernel7.2 -> kernel7.2-64k. Only the kernel package itself, as the base AMI ships.
  KERNEL_PACKAGE=$(rpm -qf "/boot/vmlinuz-$(uname -r)" --queryformat '%%{name}')
  dnf install -y "$KERNEL_PACKAGE-64k"
  KERNEL_64K=$(rpm -q "$KERNEL_PACKAGE-64k" --queryformat '%%{version}-%%{release}.%%{arch}+64k\n' | sort -V | tail -1)
  grubby --set-default "/boot/vmlinuz-$KERNEL_64K"

  # Enabled, not started: Packer only connects after the reboot.
  systemctl enable amazon-ssm-agent
  systemctl reboot
  exit 0
fi

systemctl enable --now amazon-ssm-agent
