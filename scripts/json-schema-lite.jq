# SPDX-License-Identifier: MPL-2.0
# json-schema-lite.jq - a validator for the JSON Schema subset the pr-verdict schemas use, so the
# repository needs no Python and no new dependency to check fixtures against the schema (S1/S2).
# Usage: jq -e --slurpfile schema SCHEMA.json -f scripts/json-schema-lite.jq INSTANCE.json
#   prints one line per violation ("<path>: <why>"), nothing when valid; exit status: jq -e sees `empty`
#   as no output (1), so callers use: [ -z "$(jq -r ... )" ].
# Keywords: type (name or array), enum, const, pattern, required, properties, additionalProperties
# (false or a schema), items, oneOf (exactly one), $ref ("#/$defs/name" only). Anything else in a
# schema is ignored EXCEPT that an unknown keyword is reported, so a schema cannot silently use a
# keyword this file does not enforce.
$schema[0] as $root
| def known: ["$schema", "$id", "title", "description", "type", "enum", "const", "pattern", "required",
               "properties", "additionalProperties", "items", "oneOf", "$ref", "$defs"];
  def tname: if . == null then "null" elif type == "number" then (if . == floor then "integer" else "number" end) else type end;
  def tmatch($t): tname as $n | ($t | if type == "array" then . else [.] end) | any(. == $n or (. == "number" and $n == "integer"));
  def resolve: if has("$ref") then (.["$ref"] as $r | $root | getpath($r | ltrimstr("#/") | split("/"))) else . end;
  def v($s; $p):
    ($s | resolve) as $s
    | ([ ($s | keys[]) | select(. as $k | known | index($k) | not) | "\($p): schema uses unsupported keyword \(.)" ][]),
      (if $s | has("type") then (if tmatch($s.type) then empty else "\($p): expected \($s.type|tojson), got \(tname)" end) else empty end),
      (if $s | has("enum") then (if . as $x | $s.enum | any(. == $x) then empty else "\($p): not in enum \($s.enum|tojson)" end) else empty end),
      (if $s | has("const") then (if . == $s.const then empty else "\($p): expected const \($s.const|tojson)" end) else empty end),
      (if ($s | has("pattern")) and type == "string" then (if test($s.pattern) then empty else "\($p): does not match \($s.pattern)" end) else empty end),
      (if type == "object" then
         . as $o
         | ($s.required // [] | .[] | select(. as $k | $o | has($k) | not) | "\($p): missing required \(.)"),
           (($s.properties // {}) as $props
            | ($o | keys[]) as $k
            | if $props | has($k) then ($o[$k] | v($props[$k]; "\($p).\($k)"))
              elif ($s | has("additionalProperties")) then
                (if $s.additionalProperties == false then "\($p): unexpected member \($k)"
                 elif $s.additionalProperties == true then empty
                 else ($o[$k] | v($s.additionalProperties; "\($p).\($k)")) end)
              else empty end)
       else empty end),
      (if type == "array" and ($s | has("items")) then . as $a | range(0; length) as $i | ($a[$i] | v($s.items; "\($p)[\($i)]")) else empty end),
      (if $s | has("oneOf") then
         . as $x | ([ $s.oneOf[] | . as $b | select(([$x | v($b; $p)] | length) == 0) ] | length) as $n
         | (if $n == 1 then empty else "\($p): oneOf matched \($n) branches, need exactly 1" end)
       else empty end);
  v($root; "$")
