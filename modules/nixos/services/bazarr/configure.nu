#!/usr/bin/env nu
# Bazarr reconcile for what lives in its database (language profiles); config.yaml is services.bazarr.settings.
let base_url = $env.BAZARR_URL
let api_key = open $env.BAZARR_API_KEY_FILE | str trim
let config = open $env.BAZARR_CONFIG_FILE
let headers = [X-API-KEY, $api_key]

def wait_ready [] {
  for attempt in 1..30 {
    print $"Waiting for Bazarr... ($attempt)"
    let r = try { http get $"($base_url)/api/system/ping" --full --allow-errors } catch { null }
    if $r != null and $r.status == 200 { return }
    sleep 2sec
  }
  error make {msg: "Bazarr failed to start after 30 attempts"}
}

def get_json [path: string] {
  let r = http get $"($base_url)($path)" --headers $headers --full --allow-errors
  if $r.status != 200 { error make {msg: $"GET ($path) failed: ($r.status) - ($r.body)"} }
  $r.body
}

# Ids are reused by name so media keeps pointing at them. Bazarr deletes what the list leaves out, so undeclared ones go back.
def build_profiles [existing: list<any>] {
  let declared = $config | get -o languageProfiles | default []
  # New profiles number above every existing id, so they never take one a kept profile still holds.
  let base = $existing | get -o profileId | append 0 | math max
  $declared | enumerate | each { |it|
    let profile = $it.item
    let previous = $existing | where name == $profile.name | get 0?
    let items = $profile.languages | enumerate | each { |l|
      # A language kept from before keeps its UI flags. They are Python-flavoured strings, unlike top-level form values.
      let held = $previous | get -o items | default [] | where language == $l.item | get 0?
      let flags = if $held == null {
        {audio_exclude: "False", audio_only_include: "False", forced: "False", hi: "False"}
      } else {
        $held | select audio_exclude audio_only_include forced hi
      }
      {id: ($l.index + 1), language: $l.item} | merge $flags
    }
    # cutoff names the language that ends the search; null means "keep looking for every language".
    let cutoff = if ($profile | get -o cutoff) == null { null } else {
      let match = $items | where language == $profile.cutoff | get 0?
      if $match == null {
        error make {msg: $"Profile '($profile.name)': cutoff '($profile.cutoff)' is not one of its languages"}
      }
      $match.id
    }
    let defaults = {mustContain: [], mustNotContain: [], originalFormat: false, tag: null}
    ($previous | default $defaults) | merge {
      profileId: (if $previous == null { $base + $it.index + 1 } else { $previous.profileId })
      name: $profile.name
      cutoff: $cutoff
      items: $items
    }
  }
  | append ($existing | where name not-in ($declared | get -o name | default []))
}

# settings-<section>-<key>, the shape save_settings() parses. Lists become repeated keys for getlist().
def settings_form [section: string, values: record] {
  $values | transpose key value | reduce --fold {} { |it, acc|
    let v = if ($it.value | describe) == "bool" {
      if $it.value { "true" } else { "false" }
    } else {
      $it.value
    }
    $acc | insert $"settings-($section)-($it.key)" $v
  }
}

def main [] {
  wait_ready
  print "Bazarr is ready"

  let existing = get_json "/api/system/languages/profiles"
  let profiles = build_profiles $existing
  # Posting the list replaces which languages are enabled, so those enabled in the UI stay on.
  let enabled = get_json "/api/system/languages" | where enabled | get -o code2 | default []
  let languages = $profiles | get items | flatten | get language | append $enabled | uniq

  let default_profile = $config | get -o defaultProfile
  let default_id = if $default_profile == null { null } else {
    let match = $profiles | where name == $default_profile | get 0?
    if $match == null { error make {msg: $"defaultProfile '($default_profile)' is not a declared profile"} }
    $match.profileId
  }
  # Applied to newly-added media only; existing series/movies keep whatever they already have.
  let defaults = if $default_id == null { {} } else {
    settings_form "general" {
      serie_default_enabled: true
      serie_default_profile: $default_id
      movie_default_enabled: true
      movie_default_profile: $default_id
    }
  }

  let form = {}
  | merge {"languages-enabled": $languages}
  | merge (if ($profiles | is-empty) { {} } else { {
    "languages-profiles": ($profiles | to json --raw)
  } })
  | merge $defaults

  print $"Applying ($form | columns | length) settings, ($profiles | length) language profile\(s\)..."
  # Hand-encoded: the --content-type flag rejects list values, which getlist() keys need.
  let body = $form | url build-query
  let post_headers = $headers ++ [Content-Type "application/x-www-form-urlencoded"]
  let r = http post $"($base_url)/api/system/settings" $body --headers $post_headers --full --allow-errors
  if $r.status not-in [200, 204] { error make {msg: $"Failed to apply settings: ($r.status) - ($r.body)"} }

  # Verify rather than trust: a 204 only means the form parsed, not that the profile landed.
  let applied = get_json "/api/system/languages/profiles"
  for p in $profiles {
    if ($applied | where name == $p.name | is-empty) {
      error make {msg: $"Language profile '($p.name)' missing after apply"}
    }
  }
  print "Bazarr reconcile complete"
}
