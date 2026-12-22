#!/usr/bin/env nu
# Seerr post-start setup; requests are checked against its OpenAPI document (api-contract.json).
let base_url = $env.SEERR_URL
let config = open $env.SEERR_CONFIG_FILE

def secret [name: string] { open $"($env.CREDENTIALS_DIRECTORY)/($name)" | str trim }

let headers = {X-Api-Key: (secret "api-key")}

def api [path: string] { $"($base_url)/api/v1($path)" }

# Writes report Seerr's own refusal, not just its status.
def send [method: string, path: string, body: any, --anonymous] {
  let h = if $anonymous { {} } else { $headers }
  let r = match $method {
    post => (http post (api $path) $body --headers $h --content-type application/json --full --allow-errors)
    put => (http put (api $path) $body --headers $h --content-type application/json --full --allow-errors)
  }
  if $r.status >= 300 { error make {msg: $"($method | str uppercase) ($path): ($r.status) ($r.body | to json -r)"} }
  $r.body
}

def wait_ready [] {
  for attempt in 1..30 {
    print $"Waiting for Seerr... ($attempt)"
    let up = try { http get (api "/status") --max-time 2sec | ignore; true } catch { false }
    if $up { return }
    sleep 2sec
  }
  error make {msg: "Seerr failed to start after 30 attempts"}
}

# Signing in as Jellyfin's admin creates Seerr's owner and, the first time, points Seerr at Jellyfin.
def complete_setup_wizard [] {
  let public = http get (api "/settings/public")
  if $public.initialized {
    print "Seerr already initialized"
    return
  }
  let jellyfin_server_type = 2
  let credentials = {username: "admin", password: (secret "jellyfin-admin-password")}
  let server = if $public.mediaServerType == $jellyfin_server_type { {} } else {
    {
      hostname: $config.jellyfin.hostname
      port: $config.jellyfin.port
      urlBase: ""
      useSsl: false
      email: "admin@localhost"
      serverType: $jellyfin_server_type
    }
  }
  send post "/auth/jellyfin" ($credentials | merge $server) --anonymous | ignore
  send post "/settings/initialize" {} | ignore
  print "Setup wizard completed"
}

def quality_profile_id [arr: record, api_key: string] {
  let url = $"http://($arr.hostname):($arr.port)($arr.baseUrl)/api/v3/qualityprofile"
  let profile = http get $url --headers {X-Api-Key: $api_key} | where name == $arr.qualityProfile | get 0?
  if $profile == null { error make {msg: $"($arr.name) has no quality profile '($arr.qualityProfile)'"} }
  $profile.id
}

def ensure_arr [kind: string, arr: record] {
  let api_key = secret $"($kind)-api-key"
  let endpoint = $"/settings/($kind)"
  let existing = http get (api $endpoint) --headers $headers | where name == $arr.name | get 0?
  let payload = {
    name: $arr.name
    hostname: $arr.hostname
    port: $arr.port
    apiKey: $api_key
    useSsl: false
    baseUrl: $arr.baseUrl
    activeProfileId: (quality_profile_id $arr $api_key)
    activeProfileName: $arr.qualityProfile
    activeDirectory: $arr.rootFolder
    is4k: false
    isDefault: true
    externalUrl: $arr.externalUrl
  } | merge (if $kind == "radarr" { {minimumAvailability: $arr.minimumAvailability} } else { {enableSeasonFolders: true} })
  if $existing == null {
    send post $endpoint $payload | ignore
    print $"Created ($arr.name) server"
  } else {
    # Onto what Seerr holds, minus the read-only id: its update replaces the whole server, so UI settings would go.
    send put $"($endpoint)/($existing.id)" ($existing | reject id | merge $payload) | ignore
    print $"Updated ($arr.name) server"
  }
}

# Owns url, topic and token, the rest is seeded once then Seerr's. Built on the held object: a missing key fails at send.
def ensure_notification [n: record] {
  let current = http get (api "/settings/notifications/ntfy") --headers $headers
  let base = if ($current.options.url | is-empty) {
    $current | merge {
      types: (4 bit-or 8 bit-or 16) # approved, available, failed; pending and auto-approved are noise
      options: ($current.options | merge {username: "", password: ""})
    }
  } else { $current }
  send post "/settings/notifications/ntfy" ($base | merge {
    enabled: true
    options: ($base.options | merge {
      url: $n.serverUrl
      topic: $n.topic
      authMethodUsernamePassword: false
      authMethodToken: true
      token: (secret "ntfy-token")
    })
  }) | ignore
  print $"ntfy notifications on topic ($n.topic)"
}

def import_users [users: list<record>] {
  let wanted = $users | each {|u| $u.username }
  let ids = http get (api "/settings/jellyfin/users") --headers $headers
    | where {|u| ($u.username? | default "") in $wanted }
    | each {|u| $u.id }
  if ($ids | is-empty) { return }
  let imported = send post "/user/import-from-jellyfin" {jellyfinUserIds: $ids} | default []
  print $"Imported ($imported | length) users from Jellyfin"
}

# Permission bits from Seerr's server/lib/permissions.ts; only these are managed, anything else Seerr granted stays.
const REQUEST = 32
const ADVANCED = 8192
const AUTO_APPROVE = 128 bit-or 256 bit-or 512
const RECENT_VIEW = 67108864
const MANAGED = $REQUEST bit-or $ADVANCED bit-or $AUTO_APPROVE bit-or $RECENT_VIEW

def set_permissions [users: list<record>] {
  let accounts = (http get (api "/user?take=1000") --headers $headers).results
  for wanted in $users {
    let account = $accounts | where {|a| ($a.jellyfinUsername? | default "") == $wanted.username } | get 0?
    if $account == null { error make {msg: $"($wanted.username) is not a Seerr user: does Jellyfin know them?"} }
    mut managed = $REQUEST
    if $wanted.autoApprove { $managed = $managed bit-or $AUTO_APPROVE }
    if $wanted.advancedRequests { $managed = $managed bit-or $ADVANCED }
    if $wanted.viewRecentlyAdded { $managed = $managed bit-or $RECENT_VIEW }
    let desired = ($account.permissions bit-and (0xFFFFFFFF bit-xor $MANAGED)) bit-or $managed
    if $account.permissions == $desired {
      print $"($wanted.username) permissions up to date"
      continue
    }
    send post $"/user/($account.id)/settings/permissions" {permissions: $desired} | ignore
    print $"Updated ($wanted.username) permissions"
  }
}

def main [] {
  wait_ready
  complete_setup_wizard
  send post "/settings/main" {applicationUrl: $config.applicationUrl} | ignore
  if $config.notification != null { ensure_notification $config.notification }
  if $config.radarr != null { ensure_arr "radarr" $config.radarr }
  if $config.sonarr != null { ensure_arr "sonarr" $config.sonarr }
  if ($config.users | is-not-empty) {
    import_users $config.users
    set_permissions $config.users
  }
  print "Seerr configuration complete"
}
