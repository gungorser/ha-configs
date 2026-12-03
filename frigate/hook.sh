#!/bin/bash
# Stack hook for the frigate area (see docker-host/stack.sh), run on the docker host as root from
# the area's folder: check | pre | post <mode> | status.
#   pre:  folders; seeds /srv/data/frigate/config/config.yml from config.yml when it is missing
#         (never overwrites: the UI edits that file).
#   post: waits for Frigate's API and prints its version and detector.
set -euo pipefail
cd "$(dirname "$0")"
CONF=/srv/data/frigate/config
MEDIA=/srv/frigate

api() { docker exec frigate-frigate-1 curl -fsS "http://127.0.0.1:5000/api/$1"; }

case "${1:-status}" in
  check) exit 0 ;;
  pre)
    mountpoint -q "$MEDIA" || { echo "frigate: $MEDIA is not mounted (nas-frigate, proxmox/docker-ct.sh)"; exit 1; }
    install -d -m 755 "$CONF"
    [ -f "$CONF/config.yml" ] || { install -m 644 config.yml "$CONF/config.yml"; echo "frigate: config seeded"; }
    ;;
  post)
    for _ in $(seq 60); do api version >/dev/null 2>&1 && break; sleep 3; done
    speeds=$(api stats | python3 -c 'import sys, json
d = json.load(sys.stdin)["detectors"]
print(", ".join("%s %s ms" % (k, v.get("inference_speed")) for k, v in d.items()))')
    echo "frigate: $(api version) running, detectors: $speeds"
    ;;
  status)
    api version >/dev/null 2>&1 && echo "frigate: $(api version) up" || echo "frigate: API not answering"
    cmp -s config.yml "$CONF/config.yml" || echo "frigate: live config differs from the seed (UI edits or cameras; expected)"
    ;;
  *) echo "usage: hook.sh check|pre|post <mode>|status"; exit 1 ;;
esac
