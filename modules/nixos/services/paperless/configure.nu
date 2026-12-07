#!/usr/bin/env nu
# Provisions each service account as a read-only Paperless login through the REST API. Sharing stays in Paperless.
const READ_ONLY = [view_document view_tag view_correspondent view_documenttype view_customfield view_note view_storagepath]

def secret [name: string] { open $"($env.CREDENTIALS_DIRECTORY)/($name)" | str trim }

let base_url = $env.PAPERLESS_URL
let admin = $env.PAPERLESS_ADMIN_USERNAME
let admin_password = secret "admin-password"
let accounts = $env.SERVICE_ACCOUNTS | split row " " | compact --empty

def wait_ready [] {
  for attempt in 1..60 {
    print $"Waiting for Paperless... ($attempt)"
    let up = try { http get $"($base_url)/accounts/login/" --max-time 2sec | ignore; true } catch { false }
    if $up { return }
    sleep 2sec
  }
  error make {msg: "Paperless failed to start after 60 attempts"}
}

def check [r: record, what: string] {
  if $r.status in [401 403] {
    error make {msg: $"($admin) was refused: its password no longer matches paperless-admin-password"}
  }
  if $r.status >= 300 { error make {msg: $"($what): ($r.status) ($r.body | to json -r)"} }
  $r.body
}

def find_user [name: string] {
  let path = $"/api/users/?username__iexact=($name | url encode)"
  check (http get $"($base_url)($path)" --user $admin --password $admin_password --full --allow-errors) $"GET ($path)"
  | get results.0?
}

def save_user [current, body: record] {
  let json = $body | to json
  let r = if $current == null {
    http post $"($base_url)/api/users/" $json --content-type application/json --user $admin --password $admin_password --full --allow-errors
  } else {
    http patch $"($base_url)/api/users/($current.id)/" $json --content-type application/json --user $admin --password $admin_password --full --allow-errors
  }
  check $r $"saving ($body.username)" | ignore
}

# A login that can sign in and read, and nothing else.
def desired [name: string] {
  {
    username: $name, password: (secret $"password-($name)"), is_active: true, is_staff: false, is_superuser: false
    groups: [], user_permissions: $READ_ONLY
  }
}

def main [] {
  wait_ready
  for name in $accounts {
    save_user (find_user $name) (desired $name)
    print $"($name): read-only"
  }
}
