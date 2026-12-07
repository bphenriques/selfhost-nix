#!/usr/bin/env nu
# Gitea post-start setup: admin, users, bots and their SSH keys; the OIDC source is oidc-source.nu, pre-start.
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
# endpoints require basic auth, which is disabled (gitea is OIDC-only).
def admin_token [] {
  let r = gitea $config_flag admin user generate-access-token --username admin --scopes write:admin --token-name $"gitea-configure-(random chars --length 8)" --raw | complete
  if $r.exit_code != 0 { error make {msg: $"Failed to mint admin token: ($r.stderr)"} }
  $r.stdout | str trim
}

# Type and base64 body only: the trailing comment does not round-trip, so a key has to compare equal
# however it was labelled.
def key_id [key: string] {
  $key | split row " " | first 2 | str join " "
}

# Keys from the unauthenticated authorized_keys view: the API needs a token, minted only on a delta.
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
def list_accounts [] {
  let r = gitea $config_flag admin user list | complete
  if $r.exit_code != 0 { error make {msg: $"Failed to list users: ($r.stderr)"} }
  $r.stdout
  | str trim
  | lines
  | skip 1
  | each {|line| $line | split row --regex '\s+' }
  | where ($it | length) >= 3
  | each {|cols| {username: $cols.1, type: ($cols | last)} }
}

# Creates the account if missing (SSH keys are reconciled separately, in main). A service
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

# Post-start only; the OIDC source, which syncs site-admin from the admin group, is oidc-source.nu, pre-start.
def main [] {
  wait_ready
  print "Gitea is ready"
  ensure_admin

  # Create any missing accounts first (no token needed), so the keys endpoint below is valid for every user.
  let existing = list_accounts
  for u in $users { ensure_user $u $existing }

  # Detect missing keys token-free (the public keys endpoint), so a steady-state run mints nothing.
  let missing_keys = $users | each {|u|
    let desired = $u.sshKeys? | default []
    if ($desired | is-empty) { [] } else {
      let present = user_keys $u.username
      $desired | where {|k| (key_id $k.key) not-in $present } | each {|k| { username: $u.username, key: $k } }
    }
  } | flatten

  if ($missing_keys | is-not-empty) {
    let token = admin_token
    # Add-only: existing and out-of-band keys are left untouched.
    for m in $missing_keys { add_key $m.username $m.key $token }
    # Unrevocable (basic auth is off, no CLI delete), but gitea stores only a hash, so the row is inert.
    print "Ephemeral admin token left in place (not revocable: gitea basic auth is disabled)"
  }
  print "Gitea configuration complete"
}
