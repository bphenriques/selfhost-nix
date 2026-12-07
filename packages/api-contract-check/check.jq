# Input: an api-contract.json. $spec[0]: the app's OpenAPI document. Emits one line per problem.
def schema_of($s):
  if $s == null then null
  elif $s["$ref"] then $spec[0].components.schemas[$s["$ref"] | split("/") | last]
  elif $s.allOf then
    [$s.allOf[] | schema_of(.)]
    | { properties: (map(.properties // {}) | add), required: (map(.required // []) | add) }
  else $s end;

. as $contract
| (
    $contract.sends | to_entries[]
    | .key as $op
    | (.key | split(" ")) as [$method, $path]
    | .value as $sent
    | ($contract.undocumented[$op] // []) as $allowed
    | $spec[0].paths[$path][$method] as $operation
    | if $operation == null then "\($op): not in the spec"
      else
        schema_of($operation.requestBody.content["application/json"].schema) as $schema
        | ($schema.properties // {} | keys) as $documented
        | if $schema == null and ($sent | length) > 0 then "\($op): the spec has no JSON body for it"
          else
            (($sent - $documented - $allowed) | select(length > 0) | "\($op): sends fields the spec lacks: \(join(", "))"),
            ((($schema.required // []) - $sent) | select(length > 0) | "\($op): omits required fields: \(join(", "))"),
            # Breaks nothing at runtime, so a warning rather than a failed build.
            (($allowed - ($allowed - $documented)) | select(length > 0) | "warning: \($op): now documented, drop from undocumented: \(join(", "))")
          end
      end
  ),
  (
    # Enum names the module maps to numbers, against the spec's x-enum-varnames.
    $contract.enums // {} | to_entries[]
    | .key as $name
    | $spec[0].components.schemas[$name] as $e
    | .value | to_entries[]
    | .key as $k
    | ($e["x-enum-varnames"] // [] | index($k)) as $i
    | select($i == null or $e.enum[$i] != .value)
    | "enum \($name).\(.key): the spec does not give it \(.value)"
  )
