#!/bin/bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

# Packer connects as soon as sshd accepts the key, while cloud-init's package_update/upgrade
# may still hold the apt lock. Exit code 2 = finished with recoverable warnings, which is fine.
cloud-init status --wait >/dev/null || [ $? -eq 2 ]

IFS=, read -r -a packages <<< "${TEMPLATE_PACKAGES:-}"
IFS=, read -r -a services <<< "${TEMPLATE_SERVICES:-}"

apt-get update
if [ "${#packages[@]}" -gt 0 ]; then
  apt-get install -y --no-install-recommends "${packages[@]}"
fi

if [ -d /tmp/certs ]; then
  find /tmp/certs -type f \( -name '*.crt' -o -name '*.pem' \) -exec cp {} /usr/local/share/ca-certificates/ \;
  if compgen -G "/usr/local/share/ca-certificates/*.crt" > /dev/null; then
    update-ca-certificates
  fi
  rm -rf /tmp/certs
fi

if [ -n "${TEMPLATE_TIMEZONE:-}" ] && [ -f "/usr/share/zoneinfo/${TEMPLATE_TIMEZONE}" ]; then
  ln -sf "/usr/share/zoneinfo/${TEMPLATE_TIMEZONE}" /etc/localtime
  echo "${TEMPLATE_TIMEZONE}" > /etc/timezone
fi

# Kubelet graceful node shutdown (needs systemd inhibitor locks): the node delays shutdown to
# terminate pods first. k3s picks the file up via --kubelet-arg=config=/etc/rancher/k3s/kubelet-shutdown.yaml.
if [ -n "${TEMPLATE_SHUTDOWN_GRACE:-}" ]; then
  grace="${TEMPLATE_SHUTDOWN_GRACE}"
  critical="${TEMPLATE_SHUTDOWN_GRACE_CRITICAL_PODS:?shutdown_grace_period_critical_pods must be set with shutdown_grace_period}"
  if [ "${critical%s}" -ge "${grace%s}" ]; then
    echo "shutdown_grace_period_critical_pods (${critical}) must be less than shutdown_grace_period (${grace})" >&2
    exit 1
  fi
  install -d -m 0755 /etc/rancher/k3s
  cat > /etc/rancher/k3s/kubelet-shutdown.yaml <<EOF
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
shutdownGracePeriod: ${grace}
shutdownGracePeriodCriticalPods: ${critical}
EOF
  # unattended-upgrades caps the logind inhibitor delay at 30s, which would cut a longer grace period short.
  if [ -e /etc/systemd/logind.conf.d/unattended-upgrades-logind-maxdelay.conf ]; then
    ln -sf /dev/null /etc/systemd/logind.conf.d/unattended-upgrades-logind-maxdelay.conf
  fi
fi

for service in "${services[@]}"; do
  systemctl enable "${service}"
done

# Drop build-only SSH access and reset cloud-init so clones get a fresh first boot.
rm -f "/home/${TEMPLATE_BUILD_USER:?}/.ssh/authorized_keys"
rm -f /root/.ssh/authorized_keys
rm -f /etc/ssh/ssh_host_*
cloud-init clean --logs --seed || true
rm -rf /var/lib/cloud /var/log/cloud-init.log /var/log/cloud-init-output.log
truncate -s 0 /etc/machine-id
rm -f /var/lib/dbus/machine-id
ln -sf /etc/machine-id /var/lib/dbus/machine-id

apt-get clean
rm -rf /var/lib/apt/lists/*
