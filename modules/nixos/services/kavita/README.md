# Kavita

Kavita registers only its first account, which the framework keeps as `admin` for its API calls. Everyone
else signs in through OIDC.

The reconcile sets each OIDC account's roles from the admin group. Library access and age limits belong to
Kavita: set them per account in its UI. A new account starts with every declared library. A library declared
later is granted to existing accounts by hand.

A library's name is its identity. Renaming one creates a second library.
