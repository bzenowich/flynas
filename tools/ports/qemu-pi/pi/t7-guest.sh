#!/bin/sh
# T7 inside the guest (root): docker + forgejo:11 + vaultwarden/server:1.37.2,
# the recipes' steps. Prints elapsed seconds per step.
T0=$(date +%s); ts() { echo "[$(( $(date +%s)-T0 ))s] $*"; }
ts "apk add docker"
apk add --no-cache docker docker-cli-compose iptables ip6tables > /dev/null 2>&1 || { ts "apk failed"; exit 1; }
ts "start cgroups + docker"
rc-service cgroups start > /dev/null 2>&1; rc-service docker start > /dev/null 2>&1
i=0; while [ $i -lt 150 ]; do docker info >/dev/null 2>&1 && break; i=$((i+1)); sleep 2; done
ts "docker up: $(docker version --format '{{.Server.Version}}' 2>&1)"
ts "pull forgejo"; docker pull -q codeberg.org/forgejo/forgejo:11 > /dev/null 2>&1; ts "pulled forgejo"
docker run -d --name forgejo -p 3000:3000 -v /var/lib/forgejo:/data \
  -e FORGEJO__security__INSTALL_LOCK=true -e FORGEJO__database__SQLITE_TIMEOUT=30 \
  codeberg.org/forgejo/forgejo:11 > /dev/null
ts "forgejo started"
i=0; while [ $i -lt 300 ]; do wget -qO /dev/null http://127.0.0.1:3000/ 2>/dev/null && break; i=$((i+1)); sleep 2; done
ts "forgejo http 200 (in-guest)"
ts "pull vaultwarden"; docker pull -q vaultwarden/server:1.37.2 > /dev/null 2>&1; ts "pulled vaultwarden"
docker run -d --name vw -p 8080:80 -v /var/lib/vw:/data vaultwarden/server:1.37.2 > /dev/null
ts "vaultwarden started"
i=0; while [ $i -lt 300 ]; do wget -qO /dev/null http://127.0.0.1:8080/alive 2>/dev/null && break; i=$((i+1)); sleep 2; done
ts "vaultwarden /alive 200 (in-guest)"
docker images --format '{{.Repository}}:{{.Tag}} {{.Size}}'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}} {{.CPUPerc}}'
free -m | head -2; df -h / | tail -1
