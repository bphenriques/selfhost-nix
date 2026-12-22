# WireGuard

Peers are runtime state in `/var/lib/wireguard/peers.json`, owned by `wg-manage`. Adding or removing one
needs no deploy.

```console
$ sudo wg-manage add alice-phone          # restricted tier, prints a QR
$ sudo wg-manage add laptop --full-access # full-access tier
$ sudo wg-manage status
$ sudo wg-manage remove alice-phone
```

A device's tier is its address. `fullAccessSubnet` reaches the LAN. Every other address reaches only this
host on `restrictedPeers`, so a peer nobody registered is still restricted.

Restricted devices reach no DNS here. `dns` must name a resolver they reach over their own connection,
and it must answer for your domain.

The server mints each client keypair so one command yields a QR. Generate the key on the device and edit
the peer file by hand, then `wg-manage apply`, to keep the private key off this host.

The backup covers the peer file, not the server private key. After a restore every device needs its peer
`PublicKey` edited, not a re-enrolment.
