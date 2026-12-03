# frigate

Frigate NVR on the docker host (CT 120), added 2026-12-04 for 3 HD cameras that Sercan is
ordering. Runs without cameras until they arrive.

| File | What |
|---|---|
| `compose.yaml` | `frigate` (pinned 0.18.3), iGPU render node, 2 GB memory, 256 MB shm, 1 GB tmpfs cache, on the `proxy` network, no published ports |
| `config.yml` | Seed for `/srv/data/frigate/config/config.yml`: OpenVINO detector on the iGPU (`device: GPU`, SSDLite MobileNet v2 from the image, ~10 ms per inference), VAAPI decoding, recordings 7 days (motion), snapshots 14 days, MQTT off, no cameras |
| `hook.sh` | `pre` seeds the config once (never overwrites UI edits), checks `/srv/frigate` is mounted; `post` prints version and detector speed |

- Web: `https://frigate.gungors.duckdns.org`, LAN only, Authelia forward-auth (group
  `cekirdek_aile`) in front of Frigate's internal port 5000.
- Storage: recordings and snapshots on the LV `nas-frigate` (150 GB thin), mounted at
  `/srv/frigate` (`proxmox/nas-disks.sh`, `proxmox/docker-ct.sh`); config and database on nas-data.

## When the cameras arrive

1. Add each camera (RTSP main stream for record, sub stream for detect) in the UI or in the live
   `config.yml`; raise `shm_size` if Frigate warns.
2. MQTT: a Mosquitto login for Frigate in HA, then `mqtt.enabled: true` with host 192.168.0.221.
3. HA: the Frigate integration (HACS) pointing at `http://192.168.0.222:5000` is not possible
   (no published port): publish 5000 on the LAN address only, or use the NPM host with a bypass
   rule for HA's address. Decide then.
4. Pick the retention (days) and copy the final config back into `config.yml` here.

## Deploy

`frigate/deploy.sh <status|deploy|force|rollback>` on the Proxmox host (docker-host/stack.sh).
Deploy `proxy` and `auth` too after host or policy changes.
