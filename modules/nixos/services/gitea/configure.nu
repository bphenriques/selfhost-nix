#!/usr/bin/env nu
# Gitea post-start setup: admin, user accounts, service-account bots and their SSH keys (admin API + an ephemeral
# token). The OIDC auth source is provisioned separately, before the server starts (oidc-source.nu).
let base_url = $env.GITEA_URL
let config_flag = $"-c=($env.GITEA_CONFIG)"
let admin_password = open $env.GITEA_ADMIN_PASSWORD_FILE | str trim
let users = open $env.GITEA_USERS_FILE

def wait_ready [] {
  for attempt in 1..60 {
    print $"Waiting for Gitea... ($attempt)"
    try {
      http get $"($base_url)/api/healthz" --max-time 2sec | ignore
      return
    } catch { sleep 2sec }
  }
  error make {msg: "Gitea failed to start after 60 attempts"}
}

def ensure_admin [] {
  let r = gitea $config_flag admin user list --admin | complete
  if $r.exit_code != 0 or ($r.stdout | str trim | lines | length) <= 1 {
    gitea $config_flag admin user create --admin --username admin --password $admin_password --email "admin@localhost" --must-change-password=false
    print "Admin user created"
  } else {
    # Reconcile so the runtime secret stays the source of truth (a regenerated file self-heals).
    gitea $config_flag admin user change-password --username admin --password $admin_password --must-change-password=false
    print "Admin password reconciled"
  }
}

# Mint an ephemeral admin API token (the CLI can't add SSH keys). Not revocable here: token-management
# endpoints require basic auth, which is disabled (gitea is OIDC-only); see main for the leftover note.
def admin_token [] {
  let name = $"gitea-configure-(random chars --length 8)"
  let r = gitea $config_flag admin user generate-access-token --username admin --scopes write:admin --token-name $name | complete
  if $r.exit_code != 0 { error make {msg: $"Failed to mint admin token: ($r.stderr)"} }
  {
    name: $name
    token: ($r.stdout | parse --regex '(?<t>[0-9a-f]{40})' | get t.0)
  }
}

# Full user records — the API exposes login_name/source_id (which the admin PATCH needs), the CLI doesn't.
def get_users_api [token: string] {
  let r = http get $"($base_url)/api/v1/admin/users?limit=50" --headers { Authorization: $"token ($token)" } --full --allow-errors
  if $r.status != 200 { error make {msg: $"Failed to list users: ($r.status) - ($r.body)"} }
  $r.body
}

# Promote/demote via the admin API (no CLI toggle). gitea requires a non-empty login_name + source_id even
# for one field: echo the real source_id (keeps an OIDC-linked source); fall back to username when empty.
def set_admin [user: record, is_admin: bool, token: string] {
  let login_name = if ($user.login_name | is-empty) { $user.login } else { $user.login_name }
  let body = {admin: $is_admin, login_name: $login_name, source_id: $user.source_id}
  let r = http patch $"($base_url)/api/v1/admin/users/($user.login)" $body --content-type application/json --headers { Authorization: $"token ($token)" } --full --allow-errors
  if $r.status != 200 {
    error make {msg: $"($user.login): failed to set admin=($is_admin): ($r.status) - ($r.body)"}
  }
  print $"  ($user.login): admin=($is_admin)"
}

# Type and base64 body only: the trailing comment does not round-trip, so a key has to compare equal
# however it was labelled.
def key_id [key: string] {
  $key | split row " " | first 2 | str join " "
}

# Public keys currently registered for a user, from gitea's unauthenticated authorized_keys view. The
# /api/v1 equivalent answers 401 without a token, and minting one merely to look would defeat the
# mint-only-on-a-delta rule in main.
def user_keys [username: string] {
  let r = http get $"($base_url)/($username).keys" --full --allow-errors
  if $r.status != 200 {
    error make {msg: $"($username): failed to list ssh keys: ($r.status) - ($r.body)"}
  }
  $r.body | lines | where {|l| ($l | str trim) != "" and not ($l | str starts-with "#") } | each {|l| key_id $l }
}

# Add-only: register one public key for a user (the caller diffs against user_keys for idempotency).
def add_key [username: string, key: record, token: string] {
  let title = $"($username)-($key.key | hash md5 | str substring 0..8)"
  let body = {key: $key.key, title: $title, read_only: $key.readOnly}
  let r = http post $"($base_url)/api/v1/admin/users/($username)/keys" $body --content-type application/json --headers { Authorization: $"token ($token)" } --full --allow-errors
  if $r.status != 201 {
    error make {msg: $"($username): failed to add ssh key: ($r.status) - ($r.body)"}
  }
  print $"  ($username): ssh key registered"
}

# Accounts from the CLI listing (no token needed): username is column 1 and type the last. The header row
# is skipped.
def list_accounts [--admin] {
  let r = if $admin {
    gitea $config_flag admin user list --admin | complete
  } else {
    gitea $config_flag admin user list | complete
  }
  if $r.exit_code != 0 { error make {msg: $"Failed to list users: ($r.stderr)"} }
  $r.stdout
  | str trim
  | lines
  | skip 1
  | each {|line| $line | split row --regex '\s+' }
  | where ($it | length) >= 3
  | each {|cols| {username: $cols.1, type: ($cols | last)} }
}

# Creates the account if missing (admin status and SSH keys are reconciled separately, in main). A service
# account is a bot: no password, so no web login, while git over SSH still works.
def ensure_user [user: record, existing: list<record>] {
  let found = $existing | where username == $user.username | get 0?
  if $user.bot {
    if $found == null {
      gitea $config_flag admin user create --username $user.username --email $user.email --user-type Bot
      print $"Created bot '($user.username)'"
    } else if $found.type != "Bot" {
      gitea $config_flag admin user change-type --username $user.username --user-type Bot
      print $"Converted '($user.username)' to a bot"
    }
    return
  }
  if $found != null { return }
  # Never used (sign-in is OIDC), so Gitea generates it and the output, which prints it, is dropped.
  let r = gitea $config_flag admin user create --username $user.username --random-password --email $user.email --must-change-password=false | complete
  if $r.exit_code != 0 { error make {msg: $"Failed to create '($user.username)': ($r.stderr)"} }
  print $"Created user '($user.username)'"
}

# The OIDC auth source is provisioned separately, before gitea starts (see oidc-source.nu); everything here
# needs the running server (API for keys/admin-status) or is cheap to do post-start (admin, user accounts).
def main [] {
  wait_ready
  print "Gitea is ready"
  ensure_admin

  # Create any missing accounts first (no token needed), so the keys endpoint below is valid for every user.
  let existing = list_accounts
  for u in $users { ensure_user $u $existing }

  # Detect work token-free (CLI admin list + the public keys endpoint), then mint the ephemeral admin token
  # only on a real delta — a missing SSH key or an admin-status change — so a steady-state run touches nothing.
  let current_admins = list_accounts --admin | get username
  let missing_keys = $users | each {|u|
    let desired = $u.sshKeys? | default []
    if ($desired | is-empty) { [] } else {
      let present = user_keys $u.username
      $desired | where {|k| (key_id $k.key) not-in $present } | each {|k| { username: $u.username, key: $k } }
    }
  } | flatten
  let needs_admin = $users | any {|u| ($u.isAdmin? | default false) != ($u.username in $current_admins) }
  let tok = if ($missing_keys | is-not-empty) or $needs_admin { admin_token } else { null }

  if $tok != null {
    let token = $tok.token

    # SSH keys: add the missing ones (add-only — existing and out-of-band keys are left untouched).
    for m in $missing_keys { add_key $m.username $m.key $token }

    # Admin: reconcile against the live records (now including just-created users); PATCH only on a delta,
    # echoing the record's login_name/source_id so the auth source is left intact.
    let records = get_users_api $token
    for u in $users {
      let want = $u.isAdmin? | default false
      let rec = $records | where login == $u.username | get 0?
      if $rec != null and $rec.is_admin != $want { set_admin $rec $want $token }
    }

    # The token can't be revoked: token-management endpoints require basic auth, which is disabled (gitea
    # is OIDC-only), and there's no CLI delete or token expiry. gitea stores only a hash, so the leftover
    # row is inert (unusable) and just lingers in admin's token list until pruned by hand.
    print "Ephemeral admin token left in place (not revocable: gitea basic auth is disabled)"
  }
  print "Gitea configuration complete"
}
