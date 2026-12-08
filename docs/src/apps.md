# Bundled apps

`selfhost.apps.<name>.enable` runs a bundled app and wires it into whichever concerns you turned on.
Default-off, and enabling one brings its framework wiring with it. There is no half-wired mode.

[Immich](immich.md), [Jellyfin](jellyfin.md), [FileBrowser Quantum](filebrowser-quantum.md) and the
[\*arr stack](media.md) have their own chapters. Below is what the rest do that their options don't say.
Every option is in the [reference](options.md).

## Radicale

Two routes onto one process. `radicale.<domain>` serves the web UI behind the forward-auth gateway.
`dav.<domain>` serves sync clients on Radicale's own htpasswd, because a phone's calendar app cannot pass a
gateway. `.well-known/caldav` and `/.well-known/carddav` redirect to the root so clients find the server
from the bare hostname.

Each person reaches only their own collections. A service account with `services.radicale.enable` gets a login
and nothing else, until a person grants it theirs with `services.radicale.access.serviceAccounts`. It may then
add and change items and collections, but never delete, replace, rename or share a collection. Its client syncs
from the owner's home, `dav.<domain>/<owner>/`, with the password generated for it
(`homelab-secrets cat radicale-password-<account>`).

Every change is a commit in the collections folder, named after the login that made it. To restore an item:

```console
$ cd /var/lib/radicale/collections
$ sudo -u radicale git log -- collection-root/<owner>/<collection>/<item>.ics
$ sudo -u radicale git checkout <commit>^ -- collection-root/<owner>/<collection>/<item>.ics
$ sudo -u radicale git commit -m "Restore <item>"
```

Clients pick it up on their next sync.

## CouchDB

`access.model` is `native`: a replicating client speaks HTTP basic auth and nothing else, so no gateway
sits in front. `_up` stays answerable without credentials for the healthcheck. Everything else requires
them.

## Gitea

Accounts and the OIDC auth source go in through the `gitea admin` CLI, which stays stable across versions
in a way the API does not. Service-account SSH keys are the exception and use the admin API, since the CLI
cannot add them. Site-admin follows the admin group: the OIDC source sets or clears it at every sign-in.

Keys are declared, never generated: `sshKeys` takes public keys, so the private half is made wherever it
will be used and stays there. Registration is add-only, so a key dropped from the configuration, or added
by hand, stays on the account until removed in the UI. `https://<host>/<username>.keys` lists what an
account actually holds, with no token, which is also how the configure step decides whether it has work to
do. Repositories and their permissions are not provisioned: an account that should push to a repository is
added to it by hand, once.

`ssh.enable` is off because it opens a TCP port. Git over HTTPS works without it, using an access token.

## Kavita

With an OIDC provider it federates, and everyone signs in through it: Kavita can register only its first
account, which the framework keeps as `admin` (`homelab-secrets cat kavita-admin-password`) for its own API
calls. Without a provider, that is the only login. Every OIDC account gets `defaultRoles`, admin group
members Admin instead, reconciled on each run. A user's `services.kavita` narrows what their account sees:

```nix
selfhost.users.alice.services.kavita = {
  ageRating = "Teen";      # the highest rating shown, NotApplicable by default. Hides unrated series too
  libraries = [ "Books" ]; # every declared library by default
};
```

A new account fails closed: once any user is limited, it starts as strict as the strictest one, until the
reconcile next runs (sign in once, then `systemctl restart kavita-configure`). Admins always see everything.
With no libraries declared, accounts keep the libraries set in Kavita.

A library's name is its identity. Its type, folders and file types are reconciled, and everything else,
including the metadata provider (Kavita's first choice for the type at creation), keeps what Kavita holds.
Folders are mounted read-only for Kavita.

## Seerr

Signs in through the local Jellyfin, since Seerr has no OIDC: the first run completes the setup wizard as
Jellyfin's admin, and people sign in with their Jellyfin password. So a user with `services.seerr.enable`
needs a Jellyfin account with a `passwordFile`, and is imported from Jellyfin on the next run. Their three
permissions are reconciled, and any other permission granted in Seerr is kept.

`radarr` and `sonarr` link the local apps by default, while `rootFolder` and `qualityProfile` are yours to name,
since they are taste. A remote arr is reached over plain HTTP, so one behind TLS cannot be linked. With a
notify topic, approved, available and failed requests go to ntfy. The backup takes the requests database and
`settings.json`.

## Keeping up with Kavita and Seerr

Both publish an OpenAPI document with the package: Kavita's `openapi.json` in its source, Seerr's
`share/seerr-api.yml`. `api-contract.json` beside each module lists every request its `configure.nu`
sends, and a check in the host's own build (`system.checks`) holds it against the document of the version
nixpkgs ships: every route exists, every field sent is documented or listed as undocumented, and every
required one is sent. A bump that breaks the reconciler fails the build, before it reaches a host.

## RomM

Upstream serves the frontend, the downloads and the emulator's cross-origin headers from its own nginx
vhost, so ingress routes to that vhost and RomM's API keeps a separate socket behind it. That is why RomM
registers two ports where other apps register one.

`settings` is RomM's `config.yml`, linked in from the store, so RomM reports it read-only and its own
config editor refuses to save. Netplay is the exception: its TURN password is generated at boot, so the
file renders at boot too.

It needs `selfhost-nix.overlays.romm` in `nixpkgs.overlays`, a fix nixpkgs has not taken yet.

## coturn

A STUN/TURN relay for clients that cannot reach each other directly, which today means RomM's netplay. An
app needing it appends a login to `logins` and reads the generated password back from
`credential.<login>`, so the relay names no service and the password never reaches the store. Relaying is
denied to every address `allowedPeerRanges` does not list, which is what keeps a LAN relay on the LAN. A
public relay is that option set to the whole range, spelled out.

## Open WebUI

Never behind forward-auth: the gateway answers this app's XHR with a redirect it cannot follow and the UI
reload-loops. With an OIDC provider it federates, otherwise it keeps its own accounts.

Images load only from the app itself (`img-src 'self' data: blob:`). A reply's markdown image would otherwise make the
browser fetch any URL the model wrote, data included, without a click.

Unfree in nixpkgs, so it needs `nixpkgs.config.allowUnfree` or a predicate admitting `open-webui`. Every
other bundled app is free software.

## Papra

With an OIDC provider it federates and turns off its email login. Registration stays on, because Papra
applies it to OIDC sign-up too, so the provider's group check decides who gets an account. Without a
provider, its login is yours to configure through `services.papra.environment`.

`ocrLanguages` puts a tesseract binary with those languages on the unit's path and tells Papra to use
them, so OCR runs offline. Left empty, Papra falls back to tesseract.js, which downloads language data on
every start.

## Paperless

Federates with the OIDC provider and skips the password form. Admin group members become superusers on sign-in.
The client also accepts `x-paperless://oidc-callback`, for mobile apps that sign in themselves.

The framework calls the API as a local `homelab-admin` (`homelab-secrets cat paperless-admin-password`). Upstream
sets that password only when it creates the user, so after regenerating the secret run
`sudo paperless-manage changepassword homelab-admin`.

A service account with `services.paperless.enable` gets a read-only login
(`homelab-secrets cat paperless-password-<account>`). It sees documents shared with it, and any without an owner.
Dropping the account turns the login off.

Paths on a selfhost share wait for its automount and are not created at boot, so make them once.

With `services.paperless.exporter.enable`, the backup takes a fresh export, which stops Paperless for its duration;
set `exporter.onCalendar = null` to drop upstream's own nightly export.

## WireGuard

The way in. Peers are runtime state in `/var/lib/wireguard/peers.json`, owned by `wg-manage`, which
applies every change to the live interface. Adding or removing someone needs no deploy.

A device's tier is its address. `fullAccessSubnet` carves a block out of `clientSubnet` whose devices
reach the LAN. Every other address reaches this host on `restrictedPeers` (TCP 80 and 443 by default,
no UDP) and nothing else. The firewall matches those prefixes, so an address is bounded by where it
sits rather than by any list being correct, and a peer nobody registered is still restricted.

```console
$ sudo wg-manage add alice-phone
alice-phone is live at 10.100.0.16.
<QR code>
```

`--full-access` allocates from the full-access block instead, and errors rather than spilling out of it.
`--conf` prints the config instead of a QR, for someone you cannot hand a screen to. What you send is
then a live credential, which the restricted tier is what bounds. Nothing is stored beyond the peer
file, so losing the output means adding again, the same answer as a lost phone.

Each peer also gets a preshared key, which WireGuard mixes into the handshake, so a recorded session
stays private even if Curve25519 falls later. A peer without one is refused: `apply` fails and names it.

The server mints the keypair, so a client private key does exist here for as long as it takes to render
the QR. That is a deliberate trade for one command over an enrolment round-trip, and it holds because
the admin already has root on this host. Generate the key on the device and add its public key, with a
`wg genpsk` preshared key, to the peer file by hand if you want that property back.

`wg-manage status` is the inventory: address, tier, last handshake, and anything live the file does not
list. The peer file also records when each was added. `remove <name>` cuts a peer and forgets it.
`apply` re-syncs the file onto the interface in both directions, and `wireguard-apply-peers` runs it
whenever the interface appears, so a reboot restores everyone. Anything the three commands do not cover,
edit the file and run `apply`.

Restricted devices reach no DNS either, so `dns` normally names a resolver the device reaches over its
own connection. That resolver has to answer for your domain, since it maps `<subdomain>.<domain>` to the
address the tunnel then carries traffic to. Naming this host instead takes `restrictedPeers.udpPorts = [ 53 ]`.

A restricted client also routes only `lanAccess.serverAddress` rather than the whole subnet, so someone
whose home network overlaps yours keeps their own devices reachable.

The backup hook covers the peer file, not the server private key. Losing the host therefore costs each
device one edited field, its peer `PublicKey`, which the restored file is what makes possible.

## deSEC

Keeps hostnames pointed at the current public IP, for reaching a WireGuard server on a connection whose IP
moves. WireGuard never answers an unauthenticated packet, so a published home IP offers a scanner nothing.
That does not extend to services: publishing an IP and then opening ports to it is a different decision,
and one this project does not help you make.
