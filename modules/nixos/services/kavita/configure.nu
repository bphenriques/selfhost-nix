#!/usr/bin/env nu
# Kavita post-start setup; requests and enum numbers are checked against its OpenAPI document (api-contract.json).
let base_url = $env.KAVITA_URL
let config = open $env.KAVITA_CONFIG_FILE
let admin_password = open $env.KAVITA_ADMIN_PASSWORD_FILE | str trim

def wait_ready [] {
  for attempt in 1..60 {
    print $"Waiting for Kavita... ($attempt)"
    let up = try { http get $"($base_url)/api/Health" --max-time 2sec | ignore; true } catch { false }
    if $up { return }
    sleep 2sec
  }
  error make {msg: "Kavita failed to start after 60 attempts"}
}

# Writes report Kavita's own refusal, not just its status.
def send [path: string, body: any, headers: record = {}] {
  let r = http post $"($base_url)/api($path)" $body --headers $headers --content-type application/json --full --allow-errors
  if $r.status >= 300 { error make {msg: $"POST ($path): ($r.status) ($r.body | to json -r)"} }
  $r.body
}

# Kavita registers only its first account, the admin; everyone else comes in through the provider.
def ensure_admin [] {
  if (http get $"($base_url)/api/Admin/exists") { return }
  send "/Account/register" {username: "admin", password: $admin_password} | ignore
  print "Registered admin"
}

def login [] {
  let r = http post $"($base_url)/api/Account/login" {username: "admin", password: $admin_password} --content-type application/json --full --allow-errors
  if $r.status != 200 { error make {msg: $"admin was refused: its password no longer matches kavita-admin-password ($r.status)"} }
  {Authorization: $"Bearer ($r.body.token)"}
}

# Name, type, folders and file types are declared; everything else keeps what Kavita holds, or its defaults on create.
def ensure_libraries [headers: record] {
  let existing = http get $"($base_url)/api/Library/libraries" --headers $headers
  for lib in $config.libraries {
    let declared = {name: $lib.name, type: $lib.type, folders: $lib.folders, fileGroupTypes: $lib.fileGroupTypes}
    let found = $existing | where name == $lib.name | get 0?
    if $found == null {
      # Required on create although the spec does not mark it: the first Kavita offers for the type, as its UI picks.
      let provider = http get $"($base_url)/api/Library/metadata-providers?libraryType=($lib.type)" --headers $headers | first
      send "/Library/create" ($declared | merge {
        id: 0
        metadataProvider: $provider
        folderWatching: true
        includeInDashboard: true
        includeInSearch: true
        manageCollections: true
        manageReadingLists: true
        allowScrobbling: false
        allowMetadataMatching: true
        enableMetadata: true
        removePrefixForSortName: false
        inheritWebLinksFromFirstChapter: false
        excludePatterns: []
      }) $headers | ignore
      print $"Created library ($lib.name)"
      continue
    }
    let current = {
      type: $found.type
      folders: ($found.folders | sort)
      fileGroupTypes: ($found.libraryFileTypes? | default [] | sort)
    }
    if $current == {type: $lib.type, folders: ($lib.folders | sort), fileGroupTypes: ($lib.fileGroupTypes | sort)} {
      print $"Library ($lib.name) up to date"
      continue
    }
    send "/Library/update" ($declared | merge {
      id: $found.id
      folderWatching: $found.folderWatching
      includeInDashboard: $found.includeInDashboard
      includeInSearch: $found.includeInSearch
      manageCollections: $found.manageCollections
      manageReadingLists: $found.manageReadingLists
      allowScrobbling: $found.allowScrobbling
      allowMetadataMatching: $found.allowMetadataMatching
      enableMetadata: $found.enableMetadata
      removePrefixForSortName: $found.removePrefixForSortName
      inheritWebLinksFromFirstChapter: $found.inheritWebLinksFromFirstChapter
      excludePatterns: ($found.excludePatterns? | default [])
      metadataProvider: $found.metadataProvider?
      defaultLanguage: $found.defaultLanguage?
    }) $headers | ignore
    print $"Updated library ($lib.name)"
  }
}

def apply_settings [library_ids: list<int>, headers: record] {
  let current = http get $"($base_url)/api/Settings" --headers $headers
  mut desired = $current | merge {hostName: $config.hostName, allowStatCollection: false}
  let oidc = $config.oidc
  if $oidc != null {
    # New OIDC accounts start with these; existing ones are reconciled below.
    let new = $oidc.newAccount
    $desired = $desired | merge {oidcConfig: ($current.oidcConfig? | default {} | merge {
      providerName: $oidc.providerName
      provisionAccounts: true
      syncUserSettings: false
      defaultRoles: $oidc.defaultRoles
      defaultLibraries: (if $new.libraries == null { $library_ids } else { [] })
      defaultAgeRestriction: $new.ageRating
      defaultIncludeUnknowns: $new.includeUnrated
    })}
  }
  if $desired == $current {
    print "Settings up to date"
    return
  }
  send "/Settings" $desired $headers | ignore
  print "Settings updated"
}

# Admins get every library from Kavita. Others get their (or a new account's) libraries, else every declared one.
def reconcile_accounts [library_map: record, headers: record] {
  let oidc = $config.oidc
  if $oidc == null { return }
  for user in (http get $"($base_url)/api/Users" --headers $headers | where identityProvider == $oidc.identityProvider) {
    let admin = $user.username in $oidc.admins
    let declared = $oidc.users | get -o $user.username | default $oidc.newAccount
    # Kavita forces admins to no age limit, so theirs is left as it is.
    let age = if $admin { $user.ageRestriction | select ageRating includeUnknowns } else {
      {ageRating: $declared.ageRating, includeUnknowns: $declared.includeUnrated}
    }
    let roles = if $admin { ["Admin"] } else { $oidc.defaultRoles }
    let held = $user.libraries | each {|l| $l.id } | sort
    let libraries = if $admin or ($library_map | is-empty) {
      $held
    } else if $declared.libraries? != null {
      $declared.libraries | each {|name| $library_map | get $name } | sort
    } else {
      $library_map | values | sort
    }
    # Kavita adds the hidden Pleb role to every non-admin it updates.
    let current = {
      roles: ($user.roles | where $it != "Pleb" | sort)
      libraries: $held
      age: ($user.ageRestriction | select ageRating includeUnknowns)
    }
    if $current == {roles: ($roles | sort), libraries: $libraries, age: $age} {
      print $"($user.username) up to date"
      continue
    }
    send "/Account/update" {
      userId: $user.id
      username: $user.username
      email: ($user.email? | default "")
      roles: $roles
      libraries: $libraries
      ageRestriction: $age
      identityProvider: $user.identityProvider
    } $headers | ignore
    print $"Updated ($user.username): ($roles | str join ', ')"
  }
}

def main [] {
  wait_ready
  ensure_admin
  let headers = login
  ensure_libraries $headers
  let declared = $config.libraries | each {|l| $l.name }
  let library_map = http get $"($base_url)/api/Library/libraries" --headers $headers
    | where name in $declared
    | reduce --fold {} {|l, acc| $acc | insert $l.name $l.id }
  apply_settings ($library_map | values) $headers
  reconcile_accounts $library_map $headers
  print "Kavita configuration complete"
}
