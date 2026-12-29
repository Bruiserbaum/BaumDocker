# Frigate

Local NVR with real-time AI object detection for IP cameras, integrated with Home Assistant. This stack targets the **Turing RK1 (RK3588)**. Detection runs on the RK1's NPU, and video decode runs on its hardware VPU. Config and recordings live on the RK1's local NVMe, so the CPU is left almost entirely free.

## Services

| Service | Port | Description |
|---------|------|-------------|
| **Frigate** | 8971 | Web UI + API (login required). Use this for Nginx Proxy Manager and Home Assistant |
| **go2rtc** | 8554 | RTSP restream. Home Assistant live view connects here |
| **WebRTC** | 8555 TCP/UDP | Low-latency live view / two-way audio |
| *(disabled)* | 5000 | Unauthenticated UI + API. Only expose it on a trusted network |

## Storage

| Host path | Container path | Contents |
|-----------|----------------|----------|
| `/mnt/nvme/frigate/config` | `/config` | `config.yml`, SQLite DB, NPU model cache |
| `/mnt/nvme/frigate/media` | `/media/frigate` | Recordings, snapshots, exports |
| tmpfs (1 GB RAM) | `/tmp/cache` | Recording segment cache. Keeps write churn off the NVMe |

## Requirements

- Turing RK1 running a **Rockchip BSP kernel** (`uname -r` ends in `-rockchip`, 5.10 or 6.1). The Ubuntu RK1 images ship this kernel.
- `/dev/dri/renderD128` (VPU) and `/dev/dri/renderD129` (NPU) present
- rknpu driver `v0.9.2`+ (`sudo cat /sys/kernel/debug/rknpu/version`)
- An MQTT broker that Home Assistant also uses (e.g. the Mosquitto add-on)

`setup.sh` checks all of these.

## Setup

### 1. Prepare the NVMe and directories (on the RK1)

```bash
git clone https://github.com/Bruiserbaum/BaumDocker
cd BaumDocker/frigate
./setup.sh              # defaults to /dev/nvme0n1
```

The script:
- checks the Rockchip kernel, NPU, and VPU devices
- if `/mnt/nvme` isn't mounted yet: creates one GPT ext4 partition on the NVMe, mounts it at `/mnt/nvme`, and adds it to `/etc/fstab` by UUID with `nofail`. It **erases the disk** and asks you to type the device name to confirm. An existing ext4 partition is reused, not reformatted.
- creates `/mnt/nvme/frigate/{config,media}` and seeds `config.yml` from [config/config.example.yml](config/config.example.yml)

### 2. Edit config.yml (on the RK1)

```bash
sudo nano /mnt/nvme/frigate/config/config.yml
```

Settings to check:
- `mqtt`: `host`, `user` and `password` should be the `{FRIGATE_MQTT_*}` placeholders, so the real values come from the stack's environment variables (step 3). See [MQTT settings](#mqtt-settings)
- `go2rtc.streams`: one entry per camera stream. Use the main stream for recording and the sub stream (~640×360) for detection
- `cameras`: one block per camera. `detect.width`/`height` must match the sub stream resolution
- `tls.enabled: false`: required so Home Assistant can connect to port 8971 over LAN. For HTTPS, put Frigate behind Nginx Proxy Manager.

Values like `{FRIGATE_RTSP_PASSWORD}` are filled in from the stack's environment variables (step 3), which keeps camera passwords out of the file. Later on you can edit the config from Frigate's own UI (**Settings → Configuration editor**).

### 3. Deploy in Portainer

The RK1 runs plain Docker (no Swarm), so Portainer deploys this as a normal compose stack. That matters: Swarm services would silently drop `privileged`, `devices` and `shm_size`.

**a. Add the RK1 to Portainer** (skip this if it's already an environment). On the RK1:

```bash
docker run -d -p 9001:9001 --name portainer_agent --restart=always \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v /var/lib/docker/volumes:/var/lib/docker/volumes \
  portainer/agent:latest
```

Use the agent tag that matches your Portainer server version if `latest` doesn't. Then in Portainer go to **Environments → Add environment → Docker Standalone → Agent**, and enter `192.168.5.9:9001`.

**b. Create the stack.** Select the RK1 environment, then go to **Stacks → Add stack → Repository**:

| Field | Value |
|-------|-------|
| Name | `frigate` |
| Repository URL | `https://github.com/Bruiserbaum/BaumDocker` |
| Repository reference | `refs/heads/master` |
| Compose path | `frigate/docker-compose.yml` |

**c. Environment variables.** Add these (or use **Load variables from .env file** with a filled-in copy of [.env.example](.env.example)):

| Variable | Value |
|----------|-------|
| `FRIGATE_MQTT_HOST` | IP or DNS name of the MQTT broker (normally Home Assistant). No `mqtt://`, no port |
| `FRIGATE_MQTT_USER` | MQTT username for Frigate |
| `FRIGATE_MQTT_PASSWORD` | its password |
| `FRIGATE_RTSP_USER` | camera username |
| `FRIGATE_RTSP_PASSWORD` | camera password |
| `TZ` | e.g. `America/Chicago` |

These are optional and have working defaults: `FRIGATE_VERSION`, `FRIGATE_SHM_SIZE`, `FRIGATE_CONFIG_PATH`, `FRIGATE_MEDIA_PATH`.

**d.** Optional: turn on **GitOps updates** (polling) so a `git push` redeploys the stack. Then click **Deploy the stack**.

### 4. First start

Open the `frigate` container's **Logs** in Portainer. On first start Frigate:
- prints a generated **admin password**. Save it.
- downloads its default RKNN model into `config/model_cache` (needs internet once)

Open `http://192.168.5.9:8971`. Confirm in **System → Metrics** that the `rknn` detector is running with low inference times. NPU load: `sudo cat /sys/kernel/debug/rknpu/load`.

### 5. Drop privileged mode (recommended)

The stack starts with `privileged: true` to make first-time setup easy. Once detection and hardware decode work, edit [docker-compose.yml](docker-compose.yml) as follows:
- comment out `privileged: true`
- uncomment `security_opt`, `devices`, and the `/sys/:/sys/:ro` volume

Push the change, then redeploy the stack in Portainer (**Pull and redeploy**, or wait for the GitOps poll).

## MQTT settings

Frigate and Home Assistant must use the same MQTT broker. Without it, Frigate's entities show as **Unavailable** in Home Assistant even when video works.

The three variables above only take effect if the live `config.yml` refers to them:

```yaml
mqtt:
  enabled: true
  host: "{FRIGATE_MQTT_HOST}"
  port: 1883
  user: "{FRIGATE_MQTT_USER}"
  password: "{FRIGATE_MQTT_PASSWORD}"
```

**Existing installs:** the live file is `/mnt/nvme/frigate/config/config.yml` on the host. Git pulls and stack redeploys never change it, so update this block once by hand:

1. Add the variables to the Portainer stack and redeploy it.
2. Edit the block above in Frigate's configuration editor, then save and restart.

Do it in that order: Frigate won't accept a placeholder whose variable is missing from the container.

- `{FRIGATE_MQTT_HOST}` needs Frigate **0.18 or later**. On older versions, put the IP in `mqtt.host`.
- The port isn't a variable, because Frigate only accepts a number there. Change it in `config.yml` if your broker doesn't use 1883.
- If Frigate and the broker are on different VLANs, allow TCP 1883 from Frigate to the broker.
- `client_id` defaults to `frigate`. If you run a second Frigate on the same broker, give each its own `client_id` and `topic_prefix`.

## Home Assistant

1. In Home Assistant, create an MQTT user for Frigate (Settings → People → Users, or a Mosquitto login) and set the `FRIGATE_MQTT_*` variables on the stack.
2. Install the **Frigate** integration: **HACS → search "Frigate" → Download**, then restart HA.
3. **Settings → Devices & Services → Add Integration → Frigate**
   - URL: `http://192.168.5.9:8971`
   - Username / password: a Frigate user (create a dedicated one in Frigate → Settings → Users)
4. Optional: install the *Advanced Camera Card* from HACS for a richer dashboard view.

Home Assistant gets a camera entity per camera, plus sensors, binary sensors (occupancy/motion), and events. It pulls live view directly from port `8554`.

## Sizing notes

- **shm_size**: about 210 MB covers two 720p detect streams. Raise `FRIGATE_SHM_SIZE` as you add cameras. Bus errors in the log mean it's too small.
- **Disk**: 232 GB of NVMe holds roughly a week of continuous 1080p H.264 from 2–3 cameras, or far more with `retain.mode: motion` (the default here). Frigate deletes the oldest recordings automatically when the disk is nearly full.

## Source

[blakeblackshear/frigate](https://github.com/blakeblackshear/frigate) · [Docs](https://docs.frigate.video/)
