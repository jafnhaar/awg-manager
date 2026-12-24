# awg-manager

This manager supports **AmneziaWG 3.1 only**. Both the server and clients
must support AWG 3.1. The installer targets Debian or Ubuntu on AMD64 with systemd.

## Quick start

Install directly from GitHub without cloning the repository.

```bash
curl -fsSL https://raw.githubusercontent.com/jafnhaar/awg-manager/master/init.sh | sudo bash -s -- install
```

Alternatively, install from a local checkout.

```bash
sudo bash init.sh install
```

After either installation, run the following as root. Replace `vpn.example.org`
with the public hostname or IP address of the server.

```bash
cd /etc/amnezia/amneziawg
./awg-manager.sh -i -s vpn.example.org
./awg-manager.sh --status
./awg-manager.sh -c -u alice -q
```

The installer pins amneziawg-go
`v3.1.20261221` and amneziawg-tools `v3.1.20260812`. It does not migrate older profiles.

New server and client profiles default to `MTU = 1280`. Existing profiles keep their settings.

Generated server and client profiles use `RandomTrailers = on` and the same
random padding size (12–32 bytes) for S1 through S4. `DisableCookies = off`
keeps handshake flood protection enabled.

Each new client gets an `I1` template for a DNS A or AAAA query with a randomly
selected domain. AWG generates the two-byte transaction ID when sending the
packet. The template stays in the saved client profile across exports and
lock/unlock operations. New server profiles omit `I1`.

## Usage

```bash
Usage: ./awg-manager.sh [<options>] [command [arg]]
Options:
 -i : Init (Create server keys and configs)
 -c : Create new user
 -d : Delete user
 -L : Lock user
 -U : Unlock user
 -p : Print user config
 -q : Print user QR code
 -u <user> : User identifier (uniq field for vpn account)
 -s <server> : Server host for user connection
 -n <subnet> : Private IPv4 /24 network (init only)
 -I : Interface (default auto)
 --status : Check the live server configuration
 -h : Usage
 ```

## Tunnel addresses

By default, initialization picks a random /24 within 10.0.0.0/8. To choose a
subnet, pass its network address with `-n` when initializing the server.

```bash
./awg-manager.sh -i -s vpn.example.org -n 192.168.42.0/24
```

Use a /24 ending in `.0/24` within `10.0.0.0/8`, `172.16.0.0/12`, or
`192.168.0.0/16`. Check for overlap with local routes before initializing.
The server gets .1 and each new client gets the
lowest available /32 from .2 through .254. Locking a client reserves its address.
Deleting a client frees its address for reuse. Existing servers keep their original subnet,
including 10.10.10.0/24.
