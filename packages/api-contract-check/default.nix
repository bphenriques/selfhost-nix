# Checks a reconciler's api-contract.json against the OpenAPI document of the packaged app version.
{ pkgs, ... }:
pkgs.writeShellApplication {
  name = "api-contract-check";
  runtimeInputs = [
    pkgs.jq
    pkgs.yq-go
  ];
  text = ''
    if [ "$#" -ne 2 ]; then
      echo "usage: api-contract-check <openapi.json|yaml> <api-contract.json>" >&2
      exit 2
    fi
    spec=$(mktemp)
    trap 'rm -f "$spec"' EXIT
    yq -o=json '.' "$1" > "$spec"
    problems=$(jq -r --slurpfile spec "$spec" -f ${./check.jq} "$2")
    if [ -n "$problems" ]; then echo "$problems" >&2; fi
    if [ -n "$problems" ] && grep -qv "^warning: " <<<"$problems"; then exit 1; fi
    echo "API contract OK: $2"
  '';
}
