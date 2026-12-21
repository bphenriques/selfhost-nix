#!/usr/bin/env nu
const PAGINATION_LIMIT = 100 # selfhost scale; Pocket-ID won't exceed 100 users/groups/clients
const MANAGED = [{ key: "managed-by", value: "nix" }]

let base_url = $env.POCKET_ID_URL
let api_key = open $env.POCKET_ID_API_KEY_FILE | str trim
let headers = {"X-API-KEY": $api_key}

# --- Shared helpers ---
def wait_ready [] {
  for attempt in 1..60 {
    print $"Waiting for Pocket ID... ($attempt)"
    try {
      http get $"($base_url)/.well-known/openid-configuration" --max-time 2sec | ignore
      return
    } catch { sleep 2sec }
  }
  error make {msg: "Pocket ID failed to start in time"}
}

def get_all [resource: string] {
  let r = http get $"($base_url)/api/($resource)?pagination[limit]=($PAGINATION_LIMIT)" --headers $headers --full --allow-errors
  if $r.status != 200 {
    error make {msg: $"Failed to list ($resource): ($r.status) - ($r.body)"}
  }
  $r.body.data
}

def send_invite [user_id: string, email: string] {
  let r = http post $"($base_url)/api/users/($user_id)/one-time-access-email" "{}" --headers $headers --content-type application/json --full --allow-errors
  if $r.status == 204 {
    print $"Sent invite email to ($email)"
  } else {
    error make {msg: $"Failed to send invite email to ($email): ($r.status) - ($r.body)"}
  }
}

def write_credential [path: string, content: string, group: string] {
  let tmp = $"($path).tmp"
  $content | save --force $tmp
  chmod 0640 $tmp
  chown $"root:($group)" $tmp
  mv --force $tmp $path # atomic rename
}

# Nix is the source of truth for clients: a renamed or removed service would otherwise leave its client in
# Pocket-ID with a live secret, and its credentials on disk. Clients made by hand are removed too.
def prune_stale_clients [declared: list<string>, credentials_dir: string] {
  for client in (get_all "oidc/clients" | where {|c| $c.name not-in $declared }) {
    let r = http delete $"($base_url)/api/oidc/clients/($client.id)" --headers $headers --full --allow-errors
    if $r.status not-in [200 204] {
      error make { msg: $"Failed to delete OIDC client ($client.name): ($r.status) - ($r.body)" }
    }
    print $"Deleted undeclared OIDC client: ($client.name)"
  }
  for dir in (ls --short-names $credentials_dir | where type == dir | get name | where {|n| $n not-in $declared }) {
    rm --recursive $"($credentials_dir)/($dir)"
    print $"Removed credentials of undeclared client: ($dir)"
  }
}

def resolve_group_ids [group_names: list<string>] {
  let existing = get_all "user-groups"
  $group_names | each { |g|
    let found = $existing | where name == $g | get 0?
    if $found == null { error make { msg: $"Group '($g)' not found in Pocket-ID" } }
    $found.id
  }
}

# --- Systemd: provision Nix-managed users and groups ---
def "main provision-users" [] {
  let config = open $env.OIDC_CONFIG_FILE
  let credentials_dir = $env.OIDC_CREDENTIALS_DIR
  wait_ready
  print "Pocket ID is ready"
  # Provision groups
  print "Provisioning groups..."
  let existing_groups = get_all "user-groups"
  let group_body = {|g| {name: $g.name, friendlyName: $g.name} }
  let group_map = $config.groups | each { |g|
      let found = $existing_groups | where name == $g.name | get 0?
      if $found != null {
        let r = http put $"($base_url)/api/user-groups/($found.id)" (do $group_body $g) --headers $headers --content-type application/json --full --allow-errors
        if $r.status != 200 { error make { msg: $"Failed to update group ($g.name): ($r.status) - ($r.body)" } }
        return [$g.name $found.id]
      }

      let r = http post $"($base_url)/api/user-groups" (do $group_body $g) --headers $headers --content-type application/json --full --allow-errors
      if $r.status != 201 { error make { msg: $"Failed to create group ($g.name): ($r.status) - ($r.body)" } }
      print $"  Created group: ($g.name)"
      [$g.name $r.body.id]
    } | into record
  # Provision users
  print "Provisioning users..."
  let existing_users = get_all "users"
  let provisioned_users = $config.users | each { |u|
    print $"Processing user: ($u.username)"
    let group_ids = $u.groups | each {|g| $group_map | get $g }

    let body = {
      username: $u.username
      email: $u.email
      emailVerified: true
      firstName: $u.firstName
      lastName: $u.lastName
      displayName: ([$u.firstName, $u.lastName] | where { $in != "" } | str join " ")
      isAdmin: $u.isAdmin
      disabled: false # re-enables a user declared again
    }

    let found = $existing_users | where username == $u.username | get 0?
    let user_id = if $found != null {
      let r = http put $"($base_url)/api/users/($found.id)" $body --headers $headers --content-type application/json --full --allow-errors
      if $r.status != 200 { error make { msg: $"Failed to update user ($u.username): ($r.status) - ($r.body)" } }
      $found.id
    } else {
      let r = http post $"($base_url)/api/users" $body --headers $headers --content-type application/json --full --allow-errors
      if $r.status != 201 { error make { msg: $"Failed to create user ($u.username): ($r.status) - ($r.body)" } }
      print $"  Created user: ($u.username)"
      if ($u.inviteByEmail? | default false) {
        send_invite $r.body.id $u.email
      } else {
        print $"  Enrol with: pocket-id one-time-access-token ($u.username)"
      }
      $r.body.id
    }

    let gr = http put $"($base_url)/api/users/($user_id)/user-groups" { userGroupIds: $group_ids } --headers $headers --content-type application/json --full --allow-errors
    if $gr.status != 200 { error make { msg: $"Failed to set groups for ($u.username): ($gr.status) - ($gr.body)" } }

    # Its own endpoint: the user body ignores claims. Marks the user as ours, so dropping it later disables it.
    let cr = http put $"($base_url)/api/custom-claims/user/($user_id)" $MANAGED --headers $headers --content-type application/json --full --allow-errors
    if $cr.status != 200 { error make { msg: $"Failed to mark ($u.username) as managed: ($cr.status) - ($cr.body)" } }

    { username: $u.username, id: $user_id }
  }
  # Declared before and dropped since: disabled, not deleted, so passkeys survive a re-add. Users made in the UI carry no claim.
  let declared = $config.users | get username
  let dropped = $existing_users | where { |u| ($u.username not-in $declared) and ($u.customClaims | any { |c| $c.key == "managed-by" and $c.value == "nix" }) and (not $u.disabled) }
  for u in $dropped {
    let body = { username: $u.username, email: $u.email, emailVerified: $u.emailVerified, firstName: $u.firstName, lastName: ($u.lastName | default ""), displayName: $u.displayName, isAdmin: $u.isAdmin, disabled: true }
    let r = http put $"($base_url)/api/users/($u.id)" $body --headers $headers --content-type application/json --full --allow-errors
    if $r.status != 200 { error make { msg: $"Failed to disable ($u.username): ($r.status) - ($r.body)" } }
    print $"  Disabled user no longer declared: ($u.username)"
  }

  # username to Pocket-ID id, a debugging aid nothing reads; 0644 since it holds no secret.
  let users_file = $"($credentials_dir)/oidc-users.json"
  let users_tmp = $"($users_file).tmp"
  $provisioned_users | to json | save --force $users_tmp
  chmod 0644 $users_tmp
  mv --force $users_tmp $users_file # atomic rename
  print $"Wrote users mapping to ($users_file)"
  prune_stale_clients ($config.clients? | default []) $credentials_dir
  print "Pocket ID base provisioning complete"
}

# --- Systemd: provision a single OIDC client ---
def "main provision-client" [] {
  let client = open $env.OIDC_CLIENT_CONFIG_FILE
  let credentials_dir = $env.OIDC_CREDENTIALS_DIR
  wait_ready
  let client_dir = $"($credentials_dir)/($client.name)"
  let client_group = $"homelab-oidc-($client.name)"
  let id_file = $"($client_dir)/id"
  let secret_file = $"($client_dir)/secret"
  print $"Provisioning OIDC client: ($client.name)"
  let existing_clients = get_all "oidc/clients"
  let found = $existing_clients | where name == $client.name | get 0?
  let allowed_groups = $client.allowedGroups? | default []
  let is_group_restricted = $allowed_groups | is-not-empty
  let desired = {
    name: $client.name
    callbackURLs: ($client.callbackURLs | sort)
    pkceEnabled: $client.pkce
    # Confidential either way: a public client has no secret, and every app here signs in with one.
    isPublic: false
    isGroupRestricted: $is_group_restricted
  }
  let is_new = $found == null
  let client_id = if $found != null {
    let dominated_fields = $desired | columns
    let current = $found | select --optional ...$dominated_fields | update callbackURLs { sort }
    if $current != $desired {
      let r = http put $"($base_url)/api/oidc/clients/($found.id)" $desired --headers $headers --content-type application/json --full --allow-errors
      if $r.status != 200 {
        error make {msg: $"Failed to update OIDC client ($client.name): ($r.status) - ($r.body)"}
      }
      print $"  Updated OIDC client config: ($client.name)"
    } else {
      print $"  OIDC client config up-to-date: ($client.name)"
    }
    $found.id
  } else {
    let r = http post $"($base_url)/api/oidc/clients" $desired --headers $headers --content-type application/json --full --allow-errors
    if $r.status != 201 {
      error make {msg: $"Failed to create OIDC client ($client.name): ($r.status) - ($r.body)"}
    }
    print $"  Created OIDC client: ($client.name)"
    $r.body.id
  }
  if not ($client_dir | path exists) { mkdir $client_dir }
  chmod 0750 $client_dir
  chown $"root:($client_group)" $client_dir
  write_credential $id_file ($client_id | into string) $client_group

  # Minted with no cached secret or on request (oidc-rotate); the old file stays until the new secret exists.
  let rotate_file = $"($client_dir)/rotate"
  if $is_new or (not ($secret_file | path exists)) or ($rotate_file | path exists) {
    # Pocket-ID keeps every secret, up to 20: revoke all but the newest, which consumers not yet restarted still use.
    let secrets_url = $"($base_url)/api/oidc/clients/($client_id)/secrets"
    let listed = http get $secrets_url --headers $headers --full --allow-errors
    if $listed.status != 200 {
      error make {msg: $"Failed to list secrets of OIDC client ($client.name): ($listed.status) - ($listed.body)"}
    }
    for old in ($listed.body | update createdAt { into datetime } | sort-by createdAt --reverse | skip 1) {
      let r = http delete $"($secrets_url)/($old.id)" --headers $headers --full --allow-errors
      if $r.status not-in [200 204] {
        error make {msg: $"Failed to delete an old secret of OIDC client ($client.name): ($r.status) - ($r.body)"}
      }
    }
    # Empty *object*: the body binds into a DTO, and a bare "" would be a JSON string to it.
    let secret_r = http post $secrets_url {} --headers $headers --content-type application/json --full --allow-errors
    if $secret_r.status != 201 {
      error make {msg: $"Failed to generate secret for OIDC client ($client.name): ($secret_r.status) - ($secret_r.body)"}
    }
    write_credential $secret_file $secret_r.body.secret $client_group
    rm --force $rotate_file
    print $"  Provisioned secret for: ($client.name)"
  } else {
    print $"  Secret already provisioned: ($client.name)"
  }
  print $"  Credentials ready at ($client_dir)"
  # Update allowed user groups if restricted
  if $is_group_restricted {
    let group_ids = resolve_group_ids $allowed_groups
    let gr = http put $"($base_url)/api/oidc/clients/($client_id)/allowed-user-groups" { userGroupIds: $group_ids } --headers $headers --content-type application/json --full --allow-errors
    if $gr.status != 200 {
      error make {msg: $"Failed to set allowed groups for ($client.name): ($gr.status) - ($gr.body)"}
    }
    print $"  Set allowed groups: ($allowed_groups | str join ', ')"
  }
  print $"OIDC client ($client.name) provisioning complete"
}

def main [] {
  print "pocket-id-manage - Pocket-ID management

  Provisioning (systemd):
    provision-users          Provision Nix-managed users and groups
    provision-client         Provision a single OIDC client with credentials"
}
