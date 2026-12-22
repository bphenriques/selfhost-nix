#!/usr/bin/env nu
# Prowlarr reconcile: the linked *arrs, the ntfy notification and declared indexers, then a forced sync.
# Requests are checked against Prowlarr's OpenAPI document at build (prowlarr-api-contract.json).
let base_url = $env.PROWLARR_URL
let credentials = $env.CREDENTIALS_DIRECTORY
let config = open $env.PROWLARR_CONFIG_FILE
let headers = [X-Api-Key, (open $"($credentials)/api-key" | str trim)]

def api [path: string] { $"($base_url)/api/v1/($path)" }

# Writes report Prowlarr's own refusal, not just its status.
def send [method: string, path: string, body: any] {
  let r = match $method {
    "post" => (http post (api $path) $body --headers $headers --content-type application/json --full --allow-errors)
    "put" => (http put (api $path) $body --headers $headers --content-type application/json --full --allow-errors)
  }
  if $r.status >= 300 { error make {msg: $"($method | str uppercase) ($path): ($r.status) ($r.body | to json -r)"} }
  $r.body
}

def wait_ready [] {
  for attempt in 1..30 {
    print $"Waiting for Prowlarr... ($attempt)"
    let r = try { http get (api "system/status") --headers $headers --max-time 2sec --full --allow-errors } catch { null }
    if $r != null and $r.status == 200 { return }
    sleep 2sec
  }
  error make {msg: "Prowlarr failed to start after 30 attempts"}
}

# Upserted by name onto what Prowlarr holds; applications added in its UI are left alone.
def ensure_applications [] {
  let existing = http get (api "applications") --headers $headers | default []
  let schemas = http get (api "applications/schema") --headers $headers
  for app in $config.applications {
    let found = $existing | where name == $app.name | get 0?
    let base = if $found == null { $schemas | where implementation == $app.implementation | first } else { $found }
    let api_key = open $"($credentials)/($app.apiKeyCredential)" | str trim
    let fields = $base.fields | each {|f|
      match $f.name {
        "baseUrl" => ($f | upsert value $app.baseUrl)
        "prowlarrUrl" => ($f | upsert value $config.prowlarrUrl)
        "apiKey" => ($f | upsert value $api_key)
        _ => $f
      }
    }
    let payload = $base | merge {name: $app.name, syncLevel: "fullSync", fields: $fields}
    if $found == null {
      send post "applications" ($payload | merge {tags: []}) | ignore
      print $"  Created application: ($app.name)"
    } else {
      send put $"applications/($found.id)" $payload | ignore
      print $"  Updated application: ($app.name)"
    }
  }
}

# Upserted every run, so a re-minted ntfy token reaches an existing notification too.
def ensure_notification [] {
  let n = $config.notification?
  if $n == null { return }
  let token = open $"($credentials)/ntfy-token" | str trim
  let found = http get (api "notification") --headers $headers | default [] | where name == "ntfy" | get 0?
  let base = if $found != null { $found } else {
    http get (api "notification/schema") --headers $headers | where implementation == "Ntfy" | first | merge {name: "ntfy"}
  }
  let fields = $base.fields | each {|f|
    match $f.name {
      "serverUrl" => ($f | upsert value $n.serverUrl)
      "accessToken" => ($f | upsert value $token)
      "topics" => ($f | upsert value $n.topic)
      "tags" => ($f | upsert value $n.tags)
      _ => $f
    }
  }
  let payload = $base | merge {
    fields: $fields
    onHealthIssue: true
    onHealthRestored: true
    onGrab: false
    onApplicationUpdate: false
  }
  # forceSave skips the save-time test, which would otherwise push a test notification on every run.
  if $found == null {
    send post "notification?forceSave=true" $payload | ignore
    print "  Created notification: ntfy"
  } else {
    send put $"notification/($found.id)?forceSave=true" $payload | ignore
    print "  Updated notification: ntfy"
  }
}

# Create only: an indexer that exists by name is the UI's, including one whose settings changed there.
def ensure_indexers [] {
  if ($config.indexers | is-empty) { return }
  let existing = http get (api "indexer") --headers $headers | default [] | get -o name | default []
  let schemas = http get (api "indexer/schema") --headers $headers
  let profile = http get (api "appprofile") --headers $headers | first
  # Best effort: an indexer's site can be down, which must not hold back the rest.
  mut failed = []
  for idx in $config.indexers {
    if $idx.name in $existing {
      print $"  Indexer exists: ($idx.name)"
      continue
    }
    let schema = $schemas | where definitionName == $idx.definitionName | get 0?
    if $schema == null {
      print -e $"  No indexer definition ($idx.definitionName) for ($idx.name)"
      $failed = ($failed | append $idx.name)
      continue
    }
    let payload = $schema | merge {name: $idx.name, enable: true, appProfileId: $profile.id, tags: []}
    let r = http post (api "indexer?forceSave=true") $payload --headers $headers --content-type application/json --full --allow-errors
    if $r.status >= 300 {
      print -e $"  Failed to create indexer ($idx.name): ($r.status) ($r.body | to json -r)"
      $failed = ($failed | append $idx.name)
    } else {
      print $"  Created indexer: ($idx.name)"
    }
  }
  if ($failed | is-not-empty) { print -e $"Indexers not created: ($failed | str join ', ')" }
}

def main [] {
  wait_ready
  ensure_applications
  ensure_notification
  ensure_indexers
  # forceSync: the *arrs mask the key Prowlarr embedded, so a rotation is otherwise invisible to it.
  send post "command" {name: "ApplicationIndexerSync", forceSync: true} | ignore
  print "Prowlarr reconcile complete"
}
