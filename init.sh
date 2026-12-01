#!/usr/bin/env bash
# Initialize a new DNF-based Linux server for the existing V2Ray deployment.
# Usage: save init.sh to /root/init.sh, then sh init.sh, vim save config.json, so easy.
set -Eeuo pipefail
trap 'echo "[ERROR] Line $LINENO failed (exit $?)." >&2' ERR

ARCHIVE_URL='https://raw.githubusercontent.com/robin-czp/maintain/refs/heads/main/docker.tgz'
DEPLOY_DIR='/root/docker'
NETWORK='v2ray-openresty'
SYSCTL_FILE='/etc/sysctl.d/99-v2ray-bbr.conf'

if (( EUID != 0 )); then
    echo 'Please run as root: sudo bash init-v2ray.sh [config.json]' >&2
    exit 1
fi
if (( $# > 1 )); then
    echo 'Usage: bash init-v2ray.sh [config.json]' >&2
    exit 1
fi
CONFIG_SOURCE=''
if (( $# == 1 )); then
    CONFIG_SOURCE=$(realpath -e -- "$1")
    [[ -f "$CONFIG_SOURCE" ]] || { echo 'Config is not a regular file.' >&2; exit 1; }
fi
if [[ -e "$DEPLOY_DIR" || -L "$DEPLOY_DIR" ]]; then
    echo "$DEPLOY_DIR already exists. Stopping to avoid overwriting a deployment." >&2
    exit 1
fi

printf '\n[1/6] Update system and install dependencies\n'
dnf update -y
dnf install -y vim wget yum-utils docker tar
# Amazon Linux 2023 normally ships curl-minimal, which provides curl.
if ! command -v curl >/dev/null 2>&1; then
    dnf install -y curl-minimal
fi
systemctl enable --now docker
systemctl is-active --quiet docker

printf '\n[2/6] Prepare Docker network\n'
if docker network inspect "$NETWORK" >/dev/null 2>&1; then
    [[ $(docker network inspect --format '{{.Driver}}' "$NETWORK") == bridge ]] || { echo 'Existing network is not a bridge.' >&2; exit 1; }
else
    docker network create -d bridge "$NETWORK"
fi

printf '\n[3/6] Enable BBR\n'
if ! modprobe tcp_bbr 2>/dev/null; then
    echo 'BBR module could not be loaded explicitly; checking available algorithms.'
fi
if ! sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw bbr; then
    echo 'BBR is not available on this running kernel. Stopping.' >&2
    exit 1
fi
cat > "$SYSCTL_FILE" <<'SYSCTL'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
SYSCTL
sysctl -p "$SYSCTL_FILE"
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc

printf '\n[4/6] Download and extract deployment archive\n'
WORKDIR=$(mktemp -d /root/v2ray-init.XXXXXX)
trap 'rm -rf -- "$WORKDIR"' EXIT
wget -O "$WORKDIR/docker.tgz" "$ARCHIVE_URL"
# The archive is supplied by the operator's trusted repository.
tar -xzf "$WORKDIR/docker.tgz" -C "$WORKDIR" --no-same-owner --no-same-permissions
[[ -f "$WORKDIR/docker.pub/start_v2ray.sh" && -f "$WORKDIR/docker.pub/v2ray/config/config.json" ]] || { echo 'Unexpected archive layout.' >&2; exit 1; }
mv -- "$WORKDIR/docker.pub" "$DEPLOY_DIR"

printf '\n[5/6] Configure V2Ray\n'
cd "$DEPLOY_DIR"
CONFIG='v2ray/config/config.json'
if [[ -n "$CONFIG_SOURCE" ]]; then
    install -m 600 -- "$CONFIG_SOURCE" "$CONFIG"
else
    echo 'Edit V2Ray configuration, save and exit vim to continue.'
    vim "$CONFIG"
    read -r -p 'Start V2Ray with this configuration? [y/N] ' ANSWER
    [[ "$ANSWER" == [yY] ]] || { echo 'Deployment files saved; V2Ray was not started.'; exit 0; }
fi

printf '\n[6/6] Start and inspect containers\n'
./start_v2ray.sh
docker ps -a
printf '\nRestart policies (all containers):\n'
while IFS= read -r ID; do
    [[ -n "$ID" ]] || continue
    docker inspect --format '{{.Name}}: {{.HostConfig.RestartPolicy.Name}} ({{.State.Status}})' "$ID"
done < <(docker ps -aq)
printf '\nPublic outbound IP: '
if ! curl --fail --silent --show-error --max-time 10 https://ifconfig.io/ip; then
    echo '(lookup failed; check network separately)'
fi
printf '\nDeployment commands completed. Verify client connectivity and restart policies.\n'
printf 'No automatic reboot. If a kernel update requires one, reboot manually.\n'
