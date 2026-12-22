#!/usr/bin/env nu
# *arr (API v3) reconcile: root folders, download clients, delay profile and notify; acquisition is not ours.
# Requests are checked against the packaged OpenAPI document at build (arr-api-contract.json).
let arr_name = $env.ARR_NAME
let base_url = $env.ARR_URL
let api_key = open $env.ARR_API_KEY_FILE | str trim
let config = open $env.ARR_CONFIG_FILE
let headers = [X-Api-Key, $api_key]

def wait_ready [] {
  for attempt in 1..30 {
    print $"Waiting for ($arr_name)... ($attempt)"
    let r = try { http get $"($base_url)/api/v3/system/status" --headers $headers --full --allow-errors } catch { null }
    if $r != null and $r.status == 200 { return }
    sleep 2sec
  }
  error make {msg: $"($arr_name) failed to start after 30 attempts"}
}

def ensure_root_folders [] {
  let folders = $config | get -o rootFolders | default []
  if ($folders | is-empty) { return }
  print "Reconciling root folders..."
  let existing = http get $"($base_url)/api/v3/rootfolder" --headers $headers --full --allow-errors
  if $existing.status != 200 { error make {msg: $"Failed to list root folders: ($existing.status) - ($existing.body)"} }
  # Root folders are immutable in the *arr API (PUT → 405): create-or-leave.
  for folder in $folders {
    let found = $existing.body | default [] | where path == $folder.path | get 0?
    if $found != null {
      print $"  Root folder exists: ($folder.path)"
      continue
    }
    let r = http post $"($base_url)/api/v3/rootfolder" {path: $folder.path} --headers $headers --content-type application/json --full --allow-errors
    if $r.status not-in [200, 201] { error make {msg: $"Failed to create root folder ($folder.path): ($r.status) - ($r.body)"} }
    print $"  Created root folder: ($folder.path)"
  }
}

# Generic over the implementation: fill the caller-supplied fields by name and upsert. Protocol and implementation
# are the caller's: no torrent/Transmission assumption. Only declared clients and their supplied fields are ours.
def ensure_download_clients [] {
  let clients = $config | get -o downloadClients | default []
  if ($clients | is-empty) { return }
  print "Reconciling download clients..."
  let existing = http get $"($base_url)/api/v3/downloadclient" --headers $headers --full --allow-errors
  if $existing.status != 200 { error make {msg: $"Failed to list download clients: ($existing.status) - ($existing.body)"} }
  let schemas = http get $"($base_url)/api/v3/downloadclient/schema" --headers $headers --full --allow-errors
  if $schemas.status != 200 { error make {msg: $"Failed to list download-client schemas: ($schemas.status)"} }
  for client in $clients {
    let schema = $schemas.body | where implementation == $client.implementation | get 0?
    if $schema == null { error make {msg: $"Download-client schema not found: ($client.implementation)"} }
    let supplied = $client | get -o fields | default {}
    let found = $existing.body | default [] | where name == $client.name | get 0?
    # Onto what the app holds, so priority, tags and fields set in its UI survive.
    let base = if $found == null { $schema | merge {priority: 1, removeCompletedDownloads: true, removeFailedDownloads: true} } else { $found }
    let fields = $base.fields | each {|f| if ($f.name in ($supplied | columns)) { $f | upsert value ($supplied | get $f.name) } else { $f } }
    let payload = $base | merge {name: $client.name, enable: true, protocol: $client.protocol, fields: $fields}
    # The *arr connection-tests a download client on save (forceSave does not skip it), so the client must be
    # reachable here: order this reconcile after its service via the app's `configureAfter`.
    if $found == null {
      let r = http post $"($base_url)/api/v3/downloadclient" $payload --headers $headers --content-type application/json --full --allow-errors
      if $r.status not-in [200, 201] { error make {msg: $"Failed to create download client ($client.name): ($r.status) - ($r.body)"} }
      print $"  Created download client: ($client.name)"
    } else {
      let r = http put $"($base_url)/api/v3/downloadclient/($found.id)" $payload --headers $headers --content-type application/json --full --allow-errors
      if $r.status != 202 { error make {msg: $"Failed to update download client ($client.name): ($r.status) - ($r.body)"} }
      print $"  Updated download client: ($client.name)"
    }
  }
}

def ensure_delay_profile [] {
  let profile = $config | get -o delayProfile
  if $profile == null { return }
  print "Reconciling default delay profile..."
  let existing = http get $"($base_url)/api/v3/delayprofile" --headers $headers --full --allow-errors
  if $existing.status != 200 { error make {msg: $"Failed to list delay profiles: ($existing.status) - ($existing.body)"} }
  let defaults = $existing.body | where tags == []
  if ($defaults | length) != 1 {
    print $"  Expected exactly one default delay profile, found ($defaults | length): skipping"
    return
  }
  let current = $defaults | get 0
  let r = http put $"($base_url)/api/v3/delayprofile/($current.id)" ($current | merge $profile) --headers $headers --content-type application/json --full --allow-errors
  if $r.status not-in [200, 202] { error make {msg: $"Failed to update delay profile: ($r.status) - ($r.body)"} }
  print "  Updated default delay profile"
}

# GET/merge/PUT: the endpoint replaces the whole object.
def ensure_media_management [] {
  let mm = $config | get -o mediaManagement
  if $mm == null { return }
  print "Reconciling media management..."
  let existing = http get $"($base_url)/api/v3/config/mediamanagement" --headers $headers --full --allow-errors
  if $existing.status != 200 { error make {msg: $"Failed to get media management: ($existing.status) - ($existing.body)"} }
  let r = http put $"($base_url)/api/v3/config/mediamanagement/($existing.body.id)" ($existing.body | upsert $mm.field $mm.unmonitorDeleted) --headers $headers --content-type application/json --full --allow-errors
  if $r.status not-in [200, 202] { error make {msg: $"Failed to update media management: ($r.status) - ($r.body)"} }
  print $"  ($mm.field) = ($mm.unmonitorDeleted)"
}

# ntfy connection (framework notify seam). Upserted, so flag changes reach hosts that already have it.
def ensure_notification [] {
  let n = $config | get -o notification
  if $n == null { return }
  print "Reconciling ntfy notification..."
  let token = open $env.NTFY_TOKEN_FILE | str trim
  let existing = http get $"($base_url)/api/v3/notification" --headers $headers --full --allow-errors
  if $existing.status != 200 { error make {msg: $"Failed to list notifications: ($existing.status) - ($existing.body)"} }
  let found = $existing.body | default [] | where name == "ntfy" | get 0?
  let schemas = http get $"($base_url)/api/v3/notification/schema" --headers $headers --full --allow-errors
  if $schemas.status != 200 { error make {msg: $"Failed to list notification schemas: ($schemas.status)"} }
  let schema = $schemas.body | where implementation == "Ntfy" | get 0?
  if $schema == null { error make {msg: "Ntfy notification schema not found"} }
  # Onto what the app holds, so fields set in its UI survive; an unchanged notification is not re-tested.
  let fields = (if $found == null { $schema.fields } else { $found.fields }) | each { |f|
    match $f.name {
      "serverUrl" => ($f | upsert value $n.serverUrl)
      "accessToken" => ($f | upsert value $token)
      "topics" => ($f | upsert value $n.topic)
      "tags" => ($f | upsert value ($n | get -o tags | default ""))
      _ => $f
    }
  }
  let payload = {
    name: "ntfy"
    fields: $fields
    implementation: "Ntfy"
    implementationName: "Ntfy"
    configContract: "NtfySettings"
    # Content events are opt-out: a downstream request manager may already announce the same arrival.
    onDownload: ($n | get -o onImport | default true)
    onUpgrade: ($n | get -o onImport | default true)
    onGrab: false
    onRename: false
    onApplicationUpdate: false
    # The *arr raises a health check for these; nothing else surfaces them.
    onHealthIssue: true
    onHealthRestored: true
    onManualInteractionRequired: true
    # Errors only. Warnings are dominated by "a new version exists", which is never actionable in a
    # Nix deployment; they still reach Prometheus, which can filter per health-check source.
    includeHealthWarnings: false
  }
  if $found == null {
    let r = http post $"($base_url)/api/v3/notification" $payload --headers $headers --content-type application/json --full --allow-errors
    if $r.status not-in [200, 201] { error make {msg: $"Failed to create notification: ($r.status) - ($r.body)"} }
    print "  Created notification: ntfy"
  } else {
    let r = http put $"($base_url)/api/v3/notification/($found.id)" ($found | merge $payload) --headers $headers --content-type application/json --full --allow-errors
    if $r.status not-in [200, 202] { error make {msg: $"Failed to update notification: ($r.status) - ($r.body)"} }
    print "  Updated notification: ntfy"
  }
}

def main [] {
  wait_ready
  print $"($arr_name) is ready"
  ensure_root_folders
  ensure_download_clients
  ensure_delay_profile
  ensure_media_management
  ensure_notification
  print $"($arr_name) reconcile complete"
}
