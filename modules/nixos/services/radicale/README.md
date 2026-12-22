# Radicale

`radicale.<domain>` serves the web UI behind forward-auth. `dav.<domain>` serves sync clients on Radicale's
own htpasswd, because a phone's calendar app cannot pass a gateway.

A service account with `services.radicale.enable` gets a login and nothing else, until a person grants it
their collections with `services.radicale.access.serviceAccounts`. It then syncs from
`dav.<domain>/<owner>/` and may add and change items, but never delete, replace, rename or share a
collection.

Every change is a commit in the collections folder. To restore an item:

```console
$ cd /var/lib/radicale/collections
$ sudo -u radicale git log -- collection-root/<owner>/<collection>/<item>.ics
$ sudo -u radicale git checkout <commit>^ -- collection-root/<owner>/<collection>/<item>.ics
$ sudo -u radicale git commit -m "Restore <item>"
```

A backup holds the collections folder as files. To restore all of it:

```console
$ sudo cp -a <snapshot>/extras/radicale/. /var/lib/radicale/collections/
```
