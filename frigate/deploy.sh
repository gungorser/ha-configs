#!/bin/bash
# Deploys the frigate area to the docker host (CT 120); see README.md here.
# Runs on the Proxmox host as claude. mode: status | deploy | force (Sercan only) | rollback
exec "$(dirname "$0")/../docker-host/stack.sh" frigate "${1:-status}"
