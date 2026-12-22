#!/usr/bin/env nu
# Gitea post-start setup: the local admin and the declared users; the OIDC source is oidc-source.nu, pre-start.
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

# The CLI takes the password only on its command line, readable in /proc, so it runs only when the secret changed.
def ensure_admin [] {
  let stamp = $env.GITEA_ADMIN_STAMP
  let digest = $admin_password | hash sha256
  let r = gitea $config_flag admin user list --admin | complete
  if $r.exit_code != 0 or ($r.stdout | str trim | lines | length) <= 1 {
    gitea $config_flag admin user create --admin --username admin --password $admin_password --email "admin@localhost" --must-change-password=false
    print "Admin user created"
  } else if not ($stamp | path exists) or (open $stamp | str trim) != $digest {
    # The secret file is the source, applied when it changes: a regenerated file self-heals.
    gitea $config_flag admin user change-password --username admin --password $admin_password --must-change-password=false
    print "Admin password reconciled"
  } else {
    print "Admin password up to date"
    return
  }
  $digest | save -f $stamp
}

# Accounts from the CLI listing: username is column 1. The header row is skipped.
def list_accounts [] {
  let r = gitea $config_flag admin user list | complete
  if $r.exit_code != 0 { error make {msg: $"Failed to list users: ($r.stderr)"} }
  $r.stdout
  | str trim
  | lines
  | skip 1
  | each {|line| $line | split row --regex '\s+' }
  | where ($it | length) >= 3
  | each {|cols| $cols.1 }
}

def ensure_user [user: record, existing: list<string>] {
  if $user.username in $existing { return }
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
  let existing = list_accounts
  for u in $users { ensure_user $u $existing }
  print "Gitea configuration complete"
}
