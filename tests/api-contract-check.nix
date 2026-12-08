# api-contract-check passes a matching contract and fails each kind of drift, against a small spec with a $ref,
# an allOf, a nested field and an enum.
{ pkgs, ... }:
let
  check = pkgs.lib.getExe pkgs.selfhost.api-contract-check;
  spec = builtins.toFile "spec.json" (
    builtins.toJSON {
      paths = {
        "/items".post.requestBody.content."application/json".schema."$ref" = "#/components/schemas/Item";
        "/items".get = { };
        "/owners".post.requestBody.content."application/json".schema.allOf = [
          { "$ref" = "#/components/schemas/Item"; }
          {
            properties.owner = { };
            required = [ "owner" ];
          }
        ];
      };
      components.schemas = {
        Item = {
          properties = {
            name = { };
            kind = { };
            meta."$ref" = "#/components/schemas/Meta";
          };
          required = [ "name" ];
        };
        Meta.properties.tag = { };
        Kind = {
          enum = [
            0
            1
          ];
          x-enum-varnames = [
            "Book"
            "Comic"
          ];
        };
      };
    }
  );
  contract = name: value: builtins.toFile "${name}.json" (builtins.toJSON value);
  good = {
    sends = {
      "post /items" = [
        "name"
        "kind"
        "meta.tag"
      ];
      "get /items" = [ ];
      "post /owners" = [
        "name"
        "owner"
      ];
    };
    enums.Kind.Comic = 1;
  };
  drift = {
    unknown-route.sends."post /nope" = [ ];
    unknown-field.sends."post /items" = [
      "name"
      "colour"
    ];
    unknown-nested-field.sends."post /items" = [
      "name"
      "meta.colour"
    ];
    missing-required.sends."post /items" = [ "kind" ];
    missing-allof-required.sends."post /owners" = [ "name" ];
    body-on-get.sends."get /items" = [ "name" ];
    wrong-enum = {
      sends = { };
      enums.Kind.Comic = 2;
    };
  };
in
pkgs.runCommand "selfhost-api-contract-check" { } ''
  ${check} ${spec} ${contract "good" good}
  # A stale allow-list entry warns without failing.
  stale=$(${check} ${spec} ${
    contract "stale" {
      sends."post /items" = [ "name" ];
      undocumented."post /items" = [ "kind" ];
    }
  } 2>&1)
  grep -q "warning: post /items: now documented" <<<"$stale"
  ${pkgs.lib.concatStrings (
    pkgs.lib.mapAttrsToList (name: value: ''
      if ${check} ${spec} ${contract name value}; then echo "drift not caught: ${name}" >&2; exit 1; fi
    '') drift
  )}
  touch $out
''
