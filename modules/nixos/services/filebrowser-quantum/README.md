# FileBrowser Quantum

Quantum auto-creates any authenticated name it does not know. Point `unlistedScope` at an empty directory
unless the edge admits only listed users. The reconciler deletes accounts the config no longer declares.

The reconciler logs in as `adminUsername` with a password, so no name the gateway can authenticate becomes
admin.

WebDAV carries a JWT in Basic auth, which collides with an edge that owns `Authorization`. It is off.

Under OIDC, Quantum resolves the issuer at start and exits if it cannot reach it, so it depends on the
provider being up at boot.
