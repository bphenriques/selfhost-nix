#!/usr/bin/env nu
# WireGuard peers (IPv4 only). This owns the peer file and applies every change to the live interface,
# so nothing needs a deploy. A device's tier is its address: inside `fullAccessSubnet` it reaches the
# LAN, anywhere else only the server's restricted ports.
let config_file = ($env.WG_CONFIG_FILE? | default "")
if ($config_file | is-empty) { error make {msg: "WG_CONFIG_FILE required"} }
let cfg = open $config_file

# Read on demand, not at load: only `add` needs it, and the key is root-only, so eager reading means
# even the help text fails for anyone who forgot the sudo.
def server_pubkey [] { open --raw $cfg.serverPublicKeyFile | str trim }

# 0700 on the data dir makes an unprivileged read look like an empty peer list rather than an error.
def require_root [] {
  if (^id -u | into int) != 0 { error make {msg: "wg-manage needs root; re-run with sudo"} }
}

def load_peers [] { if ($cfg.peersFile | path exists) { open $cfg.peersFile } else { [] } }

# Rename rather than truncate: a torn write here leaves nobody able to connect after the next boot.
def save_peers [peers: list] {
  let tmp = $"($cfg.peersFile).tmp"
  ^install -m 0600 /dev/null $tmp
  $peers | to json | save -f $tmp
  mv -f $tmp $cfg.peersFile
}

# Full sync of the peer file onto the interface. Under networkd the peers live in a netdev drop-in, so
# networkd itself re-applies them whenever it restarts instead of replacing them with none.
def sync_peers [] {
  let peers = (load_peers)
  if $cfg.peersDropIn != null {
    let body = (
      $peers
      | each {|p|
        let psk = (if ($p.presharedKey? | is-not-empty) { $"PresharedKey=($p.presharedKey)\n" } else { "" })
        $"[WireGuardPeer]\nPublicKey=($p.publicKey)\n($psk)AllowedIPs=($p.ip)/32\n"
      }
      | str join "\n"
    )
    # It carries the preshared keys, and networkd reads it as systemd-network.
    let tmp = $"($cfg.peersDropIn).tmp"
    ^install -m 0640 -g systemd-network /dev/null $tmp
    $body | save -f $tmp
    mv -f $tmp $cfg.peersDropIn
    networkctl reload
  } else {
    let live = (try { wg show $cfg.interface peers | lines | where {|l| $l != "" } } catch { [] })
    for p in $peers {
      if ($p.presharedKey? | is-not-empty) {
        $p.presharedKey | wg set $cfg.interface peer $p.publicKey preshared-key /dev/stdin allowed-ips $"($p.ip)/32"
      } else {
        wg set $cfg.interface peer $p.publicKey preshared-key /dev/null allowed-ips $"($p.ip)/32"
      }
    }
    let keys = ($peers | get -o publicKey)
    for k in $live { if $k not-in $keys { wg set $cfg.interface peer $k remove } }
  }
}

def ip_to_int [ip: string] {
  $ip | split row "." | into int | reduce -f 0 {|o, acc| $acc * 256 + $o }
}
def int_to_ip [n: int] { [24 16 8 0] | each {|s| ($n | bits shr $s) | bits and 255 } | str join "." }

def in_subnet [ip: string, cidr: any] {
  if $cidr == null { return false }
  let parts = ($cidr | split row "/")
  let mask = (4294967296 - (2 ** (32 - ($parts | get 1 | into int))))
  ((ip_to_int $ip) | bits and $mask) == ((ip_to_int ($parts | get 0)) | bits and $mask)
}

# The pool is the tier, and registered peers plus the server are the only addresses already spoken for.
def next_ip [full: bool] {
  if $full and $cfg.fullAccessSubnet == null {
    error make {msg: "No fullAccessSubnet is configured, so there is no full-access pool to allocate from"}
  }
  let parts = ($cfg.clientSubnet | split row "/")
  let base = (ip_to_int ($parts | get 0))
  let hosts = ((2 ** (32 - ($parts | get 1 | into int))) - 2)
  let used = ((load_peers | get -o ip) | append ($cfg.address | split row "/" | get 0))
  let free = (
    1..$hosts | each {|i| int_to_ip ($base + $i) }
    | where {|ip| (in_subnet $ip $cfg.fullAccessSubnet) == $full and $ip not-in $used }
    | take 1 | get -o 0
  )
  if $free == null {
    error make {msg: $"No free addresses in (if $full { $cfg.fullAccessSubnet } else { $cfg.clientSubnet })"}
  }
  $free
}

# AllowedIPs is the client's routing table, so a restricted device routes the server alone rather than
# the whole LAN, which would capture the local network of anyone whose home uses the same subnet.
def allowed_ips_for [ip: string] {
  if (in_subnet $ip $cfg.fullAccessSubnet) { $cfg.allowedIPs.full } else { $cfg.allowedIPs.restricted }
}

def render_conf [priv_key: string, psk: string, ip: string] {
  $"[Interface]
PrivateKey = ($priv_key)
Address = ($ip)/32
DNS = ($cfg.dns)

[Peer]
PublicKey = (server_pubkey)
PresharedKey = ($psk)
Endpoint = ($cfg.endpoint)
AllowedIPs = (allowed_ips_for $ip)
PersistentKeepalive = 25
"
}

# The name is the handle `revoke` takes, so it has to be unique and unambiguous. wg keys a peer by its
# public key, so a reused one silently becomes a single peer at whichever address was written last.
def register [name: string, ip: string, pubkey: string, psk: string] {
  if $name !~ '^[a-z0-9][a-z0-9-]*$' {
    error make {msg: $"($name) is not a peer name: lowercase alphanumerics and dashes"}
  }
  let peers = (load_peers)
  if ($peers | any {|p| $p.name == $name }) { error make {msg: $"($name) is already registered"} }
  if ($peers | any {|p| $p.ip == $ip }) { error make {msg: $"($ip) is already taken"} }
  if ($peers | any {|p| $p.publicKey == $pubkey }) { error make {msg: $"($pubkey) is already registered"} }
  save_peers ($peers | append {name: $name, ip: $ip, publicKey: $pubkey, presharedKey: $psk, added: (date now | format date "%Y-%m-%d")})
  sync_peers
}

# Mints the key, brings the peer up, and renders its QR once. `--conf` prints the config instead, for
# someone you cannot hand a screen to; what you send is then a live credential, which the restricted
# tier is what bounds. Losing the output means adding again, the same answer as a lost phone.
def "main add" [name: string, --full-access, --conf] {
  require_root
  let addr = (next_ip $full_access)
  let priv = (wg genkey | str trim)
  let psk = (wg genpsk | str trim)
  register $name $addr ($priv | wg pubkey | str trim) $psk
  print -e $"($name) is live at ($addr)."
  if $conf { render_conf $priv $psk $addr } else { render_conf $priv $psk $addr | qrencode -t ANSIUTF8 }
}

# Forget before cutting. The other order means a failed write leaves the peer in the file, and the next
# boot quietly hands the access back.
def "main remove" [name: string] {
  require_root
  let peers = (load_peers)
  let match = ($peers | where name == $name | get -o 0)
  if $match == null { error make {msg: $"($name) is not registered"} }
  save_peers ($peers | where name != $name)
  sync_peers
  print -e $"Removed ($name)."
}

# Restores the interface when it appears and picks up a hand-edited file. An absent file is not an empty
# one: it means leave the interface alone.
def "main apply" [] {
  require_root
  if not ($cfg.peersFile | path exists) {
    print -e $"No ($cfg.peersFile); leaving ($cfg.interface) alone."
    return
  }
  sync_peers
  print -e $"Applied (load_peers | length) peers."
}

def "main status" [] {
  require_root
  # Past the root check a missing dump only means the interface is down. Saying so beats reporting
  # every peer as never connected, which sends you debugging a problem that is not there.
  let raw = (try { wg show $cfg.interface dump err> /dev/null } catch { null })
  if $raw == null { print -e $"($cfg.interface) is not up; handshakes unknown." }
  let dump = (
    ($raw | default "") | lines | skip 1 | where {|l| ($l | str trim) != "" }
    | reduce -f {} {|line, acc| let f = ($line | split row "\t"); $acc | insert ($f | get 0) ($f | get -o 4 | default "0" | into int) }
  )
  let peers = (load_peers)
  # Live but unregistered means a hand-run `wg set` or a peer file restored from an older backup.
  let stray = ($dump | columns | where {|k| $k not-in ($peers | get -o publicKey) })
  if ($stray | is-not-empty) { print -e $"Live but unregistered, apply drops them: ($stray | str join ', ')" }
  if ($peers | is-empty) { print "No peers"; return }
  let now = ((date now | into int) // 1_000_000_000)
  $peers | each {|p|
    let hs = ($dump | get -o $p.publicKey | default 0)
    let ago = (if $hs > 0 { [($now - $hs) 0] | math max } else { null })
    {
      peer: $p.name
      ip: $p.ip
      access: (if (in_subnet $p.ip $cfg.fullAccessSubnet) { "lan" } else { "server" })
      psk: ($p.presharedKey? | is-not-empty)
      handshake: (if $raw == null { "unknown" } else if $ago == null { "never" } else { $ago * 1sec })
    }
  }
  # Fixed width, not the terminal: table fits to content either way, and a pipe reports no width at all.
  | table --width 200
}

def main [] {
  print "wg-manage - WireGuard peers (runtime state in the peer file, applied live, no deploy)

  add <name> [--full-access] [--conf]   Mint a keypair, bring the peer up, render its QR
  remove <name>                         Cut a peer and forget it
  status                                Peers, tier, preshared key, last handshake, plus anything live and unregistered
  apply                                 Re-sync the peer file onto the interface; runs at boot

  --full-access allocates from the full-access block, which reaches the LAN. Every other address
  reaches the server's restricted ports only. Anything these cannot do, edit the peer file and
  run `apply`."
}
