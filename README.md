# System-Wide Proxy Tunnel (`socks-tun.sh`)

A Bash wrapper around [`tun2socks`](https://github.com/xjasonlyu/tun2socks) that routes all system IPv4 traffic (`apt`, `curl`, Python, ROS 2, browsers) through a proxy via a virtual `tun0` interface, while keeping local LAN traffic and SSH (port 22) reachable.

Unlike `http_proxy` and `https_proxy` environment variables, which many CLI tools and background services ignore, a TUN interface applies system-wide and restores your original routes cleanly when stopped.

---

## Contents

1. [Dependencies and Installation](#1-dependencies-and-installation)
2. [Configuration and Supported Proxy Types](#2-configuration-and-supported-proxy-types)
3. [How to Use](#3-how-to-use)
4. [How Routing and SSH Bypass Work](#4-how-routing-and-ssh-bypass-work)
5. [Troubleshooting](#5-troubleshooting)

---

## 1. Dependencies and Installation

### System packages (Ubuntu / Debian / Jetson Linux)

```bash
sudo apt update
sudo apt install -y iproute2 iptables curl procps util-linux coreutils
```

| Dependency | Package / Source | Purpose |
| :--- | :--- | :--- |
| `tun2socks` | [xjasonlyu/tun2socks](https://github.com/xjasonlyu/tun2socks) (`v2.6.0` tested) | Forwards IP packets from `tun0` to your proxy server |
| Kernel TUN | Built-in (`CONFIG_TUN=y`, `/dev/net/tun`) | Creates the virtual `tun0` network interface |
| `ip` | `iproute2` | Creates `tun0`, detects subnet/gateway, sets routing tables and `ip rule` |
| `iptables` | `iptables` | Marks outbound SSH replies (`sport 22`) in the `mangle` table |
| `setsid`, `nohup`, `timeout`, `pgrep` | `util-linux`, `coreutils`, `procps` | Background detachment, reachability checks, process management |
| `tail` | `coreutils` | Streams the live traffic log (`[l]`) |
| `bash`, `sudo`, `awk` | Standard Linux base | Script execution and automatic privilege escalation |
| `curl` *(optional)* | `curl` | Used by `status` / `[s]` to check your external IP |

### Installing `tun2socks`

Download the release archive matching your CPU architecture from the [tun2socks releases page](https://github.com/xjasonlyu/tun2socks/releases) and place the binary in `/usr/local/bin/`:

* **Jetson / ARM64 (`aarch64`):** `tun2socks-linux-arm64.zip`
* **Standard PC / Server (`x86_64`):** `tun2socks-linux-amd64.zip`

```bash
unzip tun2socks-linux-*.zip
sudo mv tun2socks-linux-* /usr/local/bin/tun2socks
sudo chmod +x /usr/local/bin/tun2socks
tun2socks -version
```

---

## 2. Configuration and Supported Proxy Types

Make the script executable:

```bash
chmod +x socks-tun.sh
```

Open `socks-tun.sh` and set `PROXY_URL` at the top of the file. `tun2socks` (`v2.6.0`) supports several proxy protocols beyond SOCKS5:

| Proxy Type | `PROXY_URL` Format | Notes |
| :--- | :--- | :--- |
| **SOCKS5 (no auth)** | `socks5://192.168.1.50:1080` | Supports TCP and UDP (`socks5h://` is also supported) |
| **SOCKS5 (with auth)** | `socks5://myuser:mypass@192.168.1.50:1080` | Standard username/password authentication |
| **SOCKS4** | `socks4://192.168.1.50:1080` | TCP forwarding (`socks4://user@host:port` for user ID) |
| **HTTP CONNECT** | `http://192.168.1.50:8080` | Supports `http://user:pass@host:port` |
| **Shadowsocks** | `ss://aes-256-gcm:mypass@192.168.1.50:8388` | Supports AEAD/stream ciphers (such as `aes-256-gcm`, `aes-128-gcm`, `chacha20-ietf-poly1305`) and optional plugin query parameters |
| **Relay** | `relay://myuser:mypass@192.168.1.50:1080` | Relay protocol supported by `tun2socks` |

* You can use either an IP address or a hostname (`socks5://proxy.example.com:1080`); the script resolves hostnames automatically before adding routes.
* If your password includes special characters (`@`, `:`, `/`), URL-encode them (for example, `@` becomes `%40` and `:` becomes `%3A`).
* You can override `PROXY_URL` at runtime without editing the file:
  ```bash
  ./socks-tun.sh --proxy http://192.168.1.50:8080
  ```
* Keep real proxy credentials out of public Git commits.

### Other configuration variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `TUN_DEV` | `tun0` | Virtual TUN interface name |
| `TUN_IP` / `TUN_CIDR` | `10.0.0.1` / `10.0.0.1/24` | Local tunnel interface address |
| `LOG_LEVEL` | `info` | `tun2socks` verbosity (`debug`, `info`, `warn`, `error`, `silent`); `info` logs live connections for `[l]` without flooding the menu |
| `FWMARK_ID` / `BYPASS_TABLE` | `100` / `100` | Firewall mark and routing table used for SSH bypass |

---

## 3. How to Use

### Foreground mode (interactive)

```bash
./socks-tun.sh
```

The script requests `sudo` if needed, checks that the proxy host/port responds, starts the tunnel, and displays live controls:

| Key | Action |
| :--- | :--- |
| `b` | Shift tunnel to the background (keeps running even after closing the terminal) |
| `l` | Open **live traffic log** showing connections passing through the tunnel; press `q`, `Esc`, `Enter`, or `Ctrl+C` to return to the menu (`c` clears the log) |
| `s` | Check tunnel PID, proxy reachability, and external IP |
| `q` or `Ctrl+C` | Stop the tunnel and restore your normal direct network |

### Stopping, viewing logs, or managing a background tunnel

Once shifted to the background, you can disable it with one command:

```bash
./socks-tun.sh stop
```

Or run `./socks-tun.sh` again with no arguments to open the background management menu:

* `d`: Disable / stop tunnel and restore normal routing
* `l`: Open **live traffic log** (`q`, `Esc`, `Enter`, or `Ctrl+C` returns straight back to the menu)
* `s`: Check status & external IP (press any key to return to the menu)
* `r`: Restart tunnel in foreground
* `q`: Exit while keeping the background tunnel active

### Direct CLI commands

```bash
./socks-tun.sh start      # Start directly in background
./socks-tun.sh stop       # Stop tunnel & restore direct routes (aliases: disable, off)
./socks-tun.sh status     # Show tunnel PID, proxy reachability, and external IP
./socks-tun.sh logs       # Stream live traffic log (press q or Ctrl+C to exit)
./socks-tun.sh --help     # Print CLI usage summary
```

---

## 4. How Routing and SSH Bypass Work

1. **Pre-flight check:** Resolves the proxy host and tests TCP reachability before changing any routes. If the proxy is offline, your network stays untouched.
2. **No routing loops:** Binds `tun2socks` directly to your active uplink (`-interface <dev>`) and adds a `/32` direct route via your default gateway only when the proxy IP is outside your local LAN.
3. **Default route override:** Adds `0.0.0.0/1` and `128.0.0.0/1` via `tun0`, which take precedence over the main `default` route without deleting your DHCP route.
4. **SSH bypass:** Marks outbound replies from TCP source port `22` in `iptables -t mangle OUTPUT` with `fwmark 100` and routes them via table `100` (which contains both your local LAN subnet route and your original gateway). Incoming SSH connections stay reachable whether from your LAN or a remote network.
5. **Clean teardown:** `stop` (or `Ctrl+C` / `q`) stops `tun2socks`, removes the `iptables` mark, `ip rule`, table `100`, `/1` routes, and deletes `tun0`.

---

## 5. Troubleshooting

* **"Proxy is not reachable":** Verify your proxy server is running, listening on LAN (`0.0.0.0`, not `127.0.0.1` only), and allowed through the proxy host's firewall.
* **Live log shows `UDP ASSOCIATE: general SOCKS server failure`:** Your SOCKS5 server does not allow UDP forwarding (common on some SSH `-D` or proxy servers). TCP connections will still work, or you can switch to `LOG_LEVEL="error"` if you only want fatal errors logged.
* **Tunnel starts but external IP check times out:** Press `l` (or run `./socks-tun.sh logs`) to see live errors. Usually this means wrong credentials, wrong cipher (for Shadowsocks), or an offline upstream on the proxy server.
* **ROS 2 multi-interface warning:** With `tun0` active alongside `wlan0` or `eth0`, CycloneDDS may report choosing an interface arbitrarily between `wlan0` and `tun0`. Pin your LAN interface via `CYCLONEDDS_URI` if ROS 2 discovery picks `tun0`.
