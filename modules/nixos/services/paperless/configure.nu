#!/usr/bin/env nu
# Provisions each service account as a read-only Paperless login through the REST API. Sharing stays in Paperless.
const READ_ONLY = [view_document view_tag view_correspondent view_documenttype view_customfield view_note view_storagepath]

def secret [name: string] { open $"($env.CREDENTIALS_DIRECTORY)/($name)" | str trim }

def call [method: string, path: string, body?: record] {
  let url = $"($env.PAPERLESS_URL)/api($path)"
  let user = $env.PAPERLESS_ADMIN_USERNAME
  let password = $env.ADMIN_PASSWORD
  let r = match $method {
    get => (http get $url --user $user --password $password --full --allow-errors)
    post => (http post $url ($body | to json) --content-type application/json --user $user --password $password --full --allow-errors)
    patch => (http patch $url ($body | to json) --content-type application/json --user $user --password $password --full --allow-errors)
  }
  if $r.status in [401 403] {
    error make {msg: $"($user) was refused: its password no longer matches paperless-admin-password"}
  }
  if $r.status >= 300 { error make {msg: $"($method | str uppercase) ($path): ($r.status) ($r.body | to json -r)"} }
  $r.body
}

def wait_ready [] {
  for attempt in 1..60 {
    print $"Waiting for Paperless... ($attempt)"
    let up = try { http get $"($env.PAPERLESS_URL)/accounts/login/" --max-time 2sec | ignore; true } catch { false }
    if $up { return }
    sleep 2sec
  }
  error make {msg: "Paperless failed to start after 60 attempts"}
}

def main [] {
  $env.ADMIN_PASSWORD = secret "admin-password"
  wait_ready
  for name in ($env.SERVICE_ACCOUNTS | split row " " | compact --empty) {
    let body = {
      username: $name, password: (secret $"password-($name)"), is_active: true, is_staff: false, is_superuser: false
      groups: [], user_permissions: $READ_ONLY
    }
    let current = call get $"/users/?username__iexact=($name | url encode)" | get results.0?
    if $current == null { call post "/users/" $body | ignore } else { call patch $"/users/($current.id)/" $body | ignore }
    print $"($name): read-only"
  }
}
