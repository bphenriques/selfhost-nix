#!/usr/bin/env nu
# Idempotent Cleanuparr reconcile. Config lives in a database behind an authenticated API, so this
# bootstraps an account, then applies each section read-modify-write to preserve keys we do not declare.
let base_url = $env.CLEANUPARR_URL
let config = open $env.CLEANUPARR_CONFIG_FILE

def creds [] {
  {username: "provisioner", password: (open $env.CLEANUPARR_CREDENTIALS_FILE | str trim)}
}

def auth [token: string] { [Authorization $"Bearer ($token)"] }

def wait_ready [] {
  for attempt in 1..60 {
    print $"Waiting for Cleanuparr... ($attempt)"
    let r = try { http get $"($base_url)/api/auth/status" --full --allow-errors } catch { null }
    if $r != null and $r.status == 200 { return $r.body }
    sleep 2sec
  }
  error make {msg: "Cleanuparr failed to start after 60 attempts"}
}

# First run only. Changing the password in the UI breaks login until the secret is regenerated.
def ensure_account [status: record] {
  if ($status.setupCompleted? | default false) { return }
  print "Bootstrapping the provisioning account..."
  http post $"($base_url)/api/auth/setup/account" (creds) --content-type application/json | ignore
  http post $"($base_url)/api/auth/setup/complete" {} --content-type application/json | ignore
}

def login [] {
  let r = http post $"($base_url)/api/auth/login" (creds) --content-type application/json
  if ($r.requiresTwoFactor? | default false) {
    error make {msg: "The provisioning account has 2FA enabled, so the reconcile cannot log in"}
  }
  $r.tokens.accessToken
}

def apply_section [token: string, section: string, changes: record] {
  let url = $"($base_url)/api/configuration/($section)"
  let current = http get $url --headers (auth $token)
  let desired = $current | merge deep --strategy overwrite $changes
  if $desired == $current {
    print $"  ($section) already matches"
    return
  }
  http put $url $desired --headers (auth $token) --content-type application/json | ignore
  print $"  Applied ($section)"
}

# Creates the item named like `payload`, or updates it in place. Some resources want their id in the body too.
def upsert_by_name [token: string, existing: list, url: string, what: string, payload: record, --id-in-body] {
  let found = $existing | where name == $payload.name | get 0?
  if $found == null {
    http post $url $payload --headers (auth $token) --content-type application/json | ignore
    print $"  Created ($what): ($payload.name)"
  } else {
    let body = if $id_in_body { $payload | merge {id: $found.id} } else { $payload }
    http put $"($url)/($found.id)" $body --headers (auth $token) --content-type application/json | ignore
    print $"  Updated ($what): ($payload.name)"
  }
}

def ensure_arr_instance [token: string, arr: string, instance: record] {
  let existing = (http get $"($base_url)/api/configuration/($arr)" --headers (auth $token)).instances
  upsert_by_name $token $existing $"($base_url)/api/configuration/($arr)/instances" $"($arr) instance" {
    enabled: true
    name: $instance.name
    url: $instance.url
    apiKey: (open $instance.apiKeyFile | str trim)
    version: $instance.version
  }
}

def ensure_download_client [token: string, client: record] {
  let url = $"($base_url)/api/configuration/download_client"
  let existing = (http get $url --headers (auth $token)).clients
  upsert_by_name $token $existing $url "download client" $client --id-in-body
}

# Their own resource: sent inline on queue_cleaner they are silently dropped by the update DTO.
def ensure_stall_rule [token: string, rule: record] {
  let url = $"($base_url)/api/queue-rules/stall"
  let existing = http get $url --headers (auth $token) | default []
  upsert_by_name $token $existing $url "stall rule" $rule --id-in-body
}

# Upserted every run, so the event flags and the token reach an instance that already has the provider.
def ensure_notification [token: string, n: record] {
  let existing = (http get $"($base_url)/api/configuration/notification_providers" --headers (auth $token)).providers | default []
  upsert_by_name $token $existing $"($base_url)/api/configuration/notification_providers/ntfy" "notification" {
    name: "ntfy"
    isEnabled: true
    serverUrl: $n.serverUrl
    topics: [$n.topic]
    authenticationType: "AccessToken"
    accessToken: (open $env.NTFY_TOKEN_FILE | str trim)
    priority: "Default"
    tags: [$n.tags]
    onFailedImportStrike: true
    onStalledStrike: true
    onQueueItemDeleted: true
    onDownloadCleaned: true
  }
}

def main [] {
  let status = wait_ready
  print "Cleanuparr is ready"
  ensure_account $status
  let token = login

  apply_section $token "general" {
    displaySupportBanner: false
    statusCheckEnabled: false  # no outbound version pings
  }

  let strikes = $config.failedImportMaxStrikes?
  let blocklist = $config.malwareBlocklistUrl?
  let arrs = ["sonarr" "radarr"] | where {|arr| ($config | get -o $arr) != null }

  if $config.downloadClient? != null { ensure_download_client $token $config.downloadClient }
  for arr in $arrs {
    ensure_arr_instance $token $arr ($config | get $arr)
    if $strikes != null { apply_section $token $arr {failedImportMaxStrikes: $strikes} }
  }

  # The queue cleaner runs both the failed-import strikes and the stall rules.
  if $strikes != null or $config.stallRule? != null {
    let failed_import = if $strikes == null { {} } else {
      {failedImport: {
        maxStrikes: $strikes
        # Include mode with no patterns is rejected; Exclude means "strike everything except these".
        patternMode: "Exclude"
        skipIfNotFoundInClient: true
      }}
    }
    apply_section $token "queue_cleaner" ({enabled: true} | merge $failed_import)
  }

  if $blocklist != null {
    let blocker = {enabled: true, blocklistType: "Blacklist", blocklistPath: $blocklist}
    apply_section $token "malware_blocker" ($arrs | reduce --fold {enabled: true} {|arr, acc| $acc | insert $arr $blocker })
  }

  if $config.stallRule? != null { ensure_stall_rule $token $config.stallRule }
  if $config.notification? != null { ensure_notification $token $config.notification }
  print "Cleanuparr reconcile complete"
}
