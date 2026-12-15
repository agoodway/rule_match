# rule_match

A small Elixir rules engine that looks for a match in a set of candidates.

It is a matcher, not a Rete network and not a forward-chaining interpreter. A candidate is a map of fields. A rule is a named list of conditions plus an outcome. Fields a rule does not mention are wildcards.

Rules are data. A ruleset holds the rules, the rosters they reference, and how to normalize a candidate. Load it from a JSON file or PostgreSQL. The package has no domain knowledge and ships no rules; you supply the definitions.

Rosters are optional. Rules can match candidate fields directly without any roster data.

## Install

```elixir
def deps do
  [
    {:rule_match, path: "rule_match"}
  ]
end
```

Requires Elixir 1.18+ for the built-in `JSON` module. Runtime dependencies include `ecto_sql` and `ecto_evolver`. Applications using PostgreSQL supply their own Postgrex dependency and supervised Ecto Repo; the package's Postgrex dependency and local Repo are only for development and testing.

## External definitions and pure decisions

Use the safe decoder for every external document, including previews. The
arity-one decoders, file and Ecto adapters, and Store are trusted format 1
interfaces. They can create atoms from outcome keys. Never use them to
validate or reload external data.

```elixir
alias RuleMatch.{DecisionDiff, Ruleset}

contract = %{
  inputs: %{"tier" => :string, "category" => :string},
  outcomes: %{"queue" => :string},
  operators: ["eq"],
  limits: %{rules: 100, work: 10_000}
}

json = File.read!("test/fixtures/ticket_routing.json")
{:ok, snapshot} = Ruleset.from_json(json, mode: :safe, contract: contract)
{:ok, plan} = RuleMatch.prepare(snapshot, contract)
ticket = %{"tier" => "enterprise", "category" => "billing"}
{:ok, result} = RuleMatch.evaluate(plan, ticket, explain: true, diagnostics: true)
:ok = DecisionDiff.check(result, %{winner_id: "billing", outcome: %{"queue" => "billing"}})
```

Pass the same contract to import and preparation. Use `Ruleset.from_map/2`
for decoded objects with string keys. JSON import also detects duplicate keys.
A host supplies resolved rosters and registry entries in memory. Evaluation
performs no persistence, actions or nested ruleset calls. Reuse the plan
across candidates. Never accept a compiled plan from a document.

- `RuleMatch.capabilities/0` reports supported formats, operators, strategies,
  composition modes, expression versions, formula availability and ceilings.
  A contract can lower any limit. Safe mode excludes regex, selectors and code.
- Omitted input and outcome schemas allow arbitrary JSON fields. A schema
  restricts names and types. Fields are optional unless declared with
  `%{type: :string, required: true}`. Use `nullable: true` for explicit null.
  Supported types include `:any`, `:map`, `:list`, `{:list, :string}`, `:number`,
  `:integer`, `:boolean`, `:string`, `:decimal`, `:date` and `:datetime`.
  Send decimal values as fixed-point text. Use dotted paths for nested
  Predicated inputs. Native fields and normalization use top-level keys.
  Candidate atom keys become strings. Duplicate representations fail.
- A named predicate registry entry looks like
  `predicates: %{"eligible" => %{version: "1", arity: 0, function: fun}}`.
  The function takes the normalized candidate and an argument list of the
  declared length, and returns a boolean. Review every host callback for
  purity and bounded work. Change its immutable version when behavior changes.
- Validation and strict evaluation failures return `{:error, errors}` with
  JSON pointers and codes. Expression errors include byte spans. A structural
  limit stops traversal. Semantic errors are bounded by `limits.errors`.
  A valid empty result returns `{:ok, %RuleMatch.Decision{status: :no_match}}`.
- A decision keeps author data in `outcome`, separate from `matches`,
  `selected`, `selected_ids`, `winner_id`, `skipped_ids` and `fingerprint`.
  Use `explain: true` for visited and skipped branches. Strict errors in
  visited branches abort the entire decision. `DecisionDiff.compare/2`
  reports changed winners even when the output is identical. A reading
  fingerprint tracks prose freshness separately. Approval belongs to the host.

### Format 2

Set `"format": 2` to use new syntax. Export source with
`Ruleset.to_json(snapshot, format: 2)` and reload through the safe decoder.
Explicit format 1 exports and `Ruleset.save/2` reject lossy downgrades.
Store does not persist format 2. Existing trusted matching APIs keep their
original return shapes and alternatives.

Rules rank by decreasing priority and specificity, then array order.
The default strategy `"best"` stops at the winner. `diagnostics: true` also
visits lower ranks without selecting them. Strategy `"all"` includes the
first match with `"stop_processing": true` and skips the remaining rules.
All conditions see the same candidate. Only selected outcomes are computed.

For all, omit `composition` to collect in rank order. Use
`{"mode":"merge"}` for first top-level occurrence, including null, or
declare an operator per output field.

```json
{"mode":"aggregate","fields":{"total":"sum","labels":"unique","rating":{"op":"average","scale":2,"rounding":"half_even"}}}
```

Aggregates ignore absent fields and omit empty groups. Supported operators
are sum, min, max, average, count, any, all, append, unique, first and last.
Count includes explicit null. Append and unique concatenate arrays one level,
preserving order. Average requires scale 0–28 and a Decimal rounding mode.
For `{"mode":"custom","name":"build","version":"1"}`, register
`reducers: %{"build" => %{version: "1", function: fun}}` on the host.
The reducer takes ranked selected rows and returns a string-keyed JSON object.

### Optional Predicated integration

RuleMatch pins Predicated to a GitHub commit for development and tests.
Native rules work independently. To enable expressions and typed formulas
in a consuming application, add the same pin to its Mix dependencies.

```elixir
{:predicated, github: "themusicman/predicated",
 ref: "e34c4c8eb4fcf2d1da38b090f4162ef3966f9378"}
```

This revision supports Decimal 2 and 3. Check `RuleMatch.capabilities/0`
before enabling writes. The pin stays outside the published Hex package.

For P1, allow `"expr"` in the contract and provide a typed input schema.
The billing rule's two native conditions can be replaced by one condition
with specificity two.

```json
{"op":"expr","language_version":1,"expression":"tier == 'enterprise' AND category == 'billing'"}
```

The strict tree runs directly. String equality is exact and missing reads
can fail. Use explicit normalization and presence checks. Choose language
version 2 for typed expressions. Host `functions` use Predicated's versioned
registry. Pass time as an input. RuleMatch reserves work for native traversal and divides the remaining
budget conservatively across program calls. Predicated does not return unused
budget. See the [benchmark results](bench/README.md) for examples.

For P2, declare derived names and types. Only referenced fields run, once in
dependency order. Use `"formulas": true` to opt into tagged top-level outcome
values. Without that flag ordinary objects remain data. This example takes
`inputs: %{"price" => :decimal}` and returns `"0.30"` for `"0.10"`.

```json
{
  "format": 2,
  "formulas": true,
  "derived": {"amount": {"type":"decimal","expression":"price + 0.20"}},
  "rules": [{"id":"invoice","outcome":{"total":{"$formula":"amount"},"example":{"$literal":{"$formula":"text"}}}}]
}
```

Save the source document, host contract and `RuleMatch.Plan.dependencies(plan)`
with the resolved snapshot. On replay, pass the saved function version map
as `required_functions` to preparation. A mismatch returns a validation error.
Compare decision fingerprints before relying on a replay.

## Rulesets

```elixir
{:ok, ruleset} = RuleMatch.Ruleset.load("rules.json")
RuleMatch.decide(ruleset, %{"organization" => "Acme", "tier" => "STANDARD"})
RuleMatch.Ruleset.save(ruleset, "rules.json")
```

The file adapter is the default. Set the path in your application's config:

```elixir
config :rule_match, :ruleset, "/path/to/rules.json"
```

Then load the configured ruleset or an explicit path:

```elixir
ruleset = RuleMatch.ruleset()
RuleMatch.decide(ruleset, %{"organization" => "Acme", "tier" => "STANDARD"})

other_ruleset = RuleMatch.ruleset("other_rules.json")
```

`RuleMatch.ruleset/0,1,2` returns a runtime `%RuleMatch.Ruleset{}` and raises
`ArgumentError` on expected loading failures. With no identifier it uses the
configured `:ruleset`. `RuleMatch.Ruleset.load/1,2` returns `{:ok, ruleset}` or
`{:error, reason}`; `load!/1,2` returns the ruleset or raises. Unexpected adapter
or database exceptions propagate. Identifiers must be nonblank strings.

Both adapters read their source on every call, without caching. A loaded
ruleset is a snapshot: reload it to see later changes. `Ruleset.save/2` exports
that snapshot to a JSON file and returns `:ok` or `{:error, reason}` regardless
of the loading adapter; database writes use `RuleMatch.Store`.

`from_json/1` / `to_json/1` and `from_map/1` / `to_map/1` are the in-memory forms. Saving then loading gives back the same rules and rosters. `to_json/1` uses a stable key order and puts short conditions on one line, so diffs of an edited file stay small.

```json
{
  "format": 1,
  "name": "access",
  "version": "2026-01-01",
  "normalize": {"downcase": ["organization", "tier"], "dates": ["as_of"]},
  "rules": [
    {
      "id": "acme_standard",
      "priority": 10,
      "conditions": [
        {"op": "eq", "field": "organization", "value": "acme"},
        {"op": "in", "field": "tier", "values": ["standard", "premium"]}
      ],
      "outcome": {"access_status": "allowed"}
    }
  ],
  "rosters": {
    "access_a": [{"member": "member_a", "categories": ["read", "write"], "effective_on": "2024-08-15"}]
  }
}
```

`normalize.downcase` fields are trimmed and downcased, and `normalize.dates` fields parsed from ISO strings, before matching. String keys that name a known atom become atom keys.

Decoding never creates atoms from ops, field names, or values. Outcome keys do become atoms so that `result.access_status` works; outcome values stay JSON values (`"allowed"`, not `:allowed`). Load only ruleset definitions you trust.

`match/3`, `best/3`, `select/3`, and `decide/3` take either a ruleset or a plain list of `%RuleMatch.Rule{}`. With a ruleset, its rosters join the context and its normalization runs first. `match/3` returns `{:ok, matches}` (possibly empty); `best/3` returns `{:ok, %RuleMatch.Match{}}` or `:nomatch`. `decide/3` returns `{:ok, outcome}` or `:nomatch`; the winning outcome includes `:rule_id`, `:explanation`, `:priority`, `:specificity`, and `:alternatives` (every other rule that matched). `select/3` returns a list of candidate/match maps; `explain/3` returns a list of condition explanations.

## Readings

Each rule may carry a `reading`, a plain-English sentence for a person.
`description` stays a short label written by the author. Matching ignores
the reading. This library does not call a model and does not write the sentence.

A generating model puts the sentence in `reading` and omits
`reading_fingerprint`. The sentence describes that rule's conditions, outcome,
and priority. It leaves out other rules, tie-breaks, and position. Those are
not part of the freshness check. A predicate's code and any field units are
not part of it either. The predicate name and `args` are.

The host then accepts the prose:

    sealed = RuleMatch.Ruleset.seal_readings(ruleset)
    RuleMatch.Ruleset.save(sealed, "rules.json")

`RuleMatch.Reading.status/2` returns `:absent`, `:unsealed`, `:fresh`, or
`:stale`. `:unsealed` means a sentence is stored and no fingerprint has been
accepted. `:stale` means the conditions, outcome, priority, normalize spec, or
a roster named by that rule changed after the sentence was accepted. Load and
`Ruleset.save/2` do not seal.

`Store.create_rule/3` and `Store.update_rule/4` accept `reading`. Sending it
seals that sentence against the rule as stored after the write. Omitting it
leaves the stored sentence and fingerprint unchanged, so a body-only edit
becomes stale. `nil` or a blank string clears both. `reading_fingerprint` is
rejected. `Store.seal_readings/2` accepts every stored sentence against the
parent as it stands, which is how a roster or normalize edit is acknowledged
without retyping the prose.

## PostgreSQL rulesets

Add `{:postgrex, "~> 0.22"}` to your application's dependencies and configure
and supervise its Ecto Repo. For an application named `:my_app`:

```elixir
# Define this in your application before the Repo uses it.
Postgrex.Types.define(MyApp.PostgresTypes, [], json: JSON)

defmodule MyApp.Repo do
  use Ecto.Repo, otp_app: :my_app, adapter: Ecto.Adapters.Postgres
end

# Application configuration; supply your database connection settings too.
config :my_app, ecto_repos: [MyApp.Repo]
config :my_app, MyApp.Repo,
  url: "postgres://user:password@localhost/my_app",
  types: MyApp.PostgresTypes
```

The host-owned types module uses Elixir's built-in `JSON` for JSONB fields.
Configure it on every Repo used with RuleMatch; Postgrex's default JSON codec
otherwise requires a separate Jason dependency.

Include `MyApp.Repo` in your application's supervised children. Then select
the Ecto loader:

```elixir
config :rule_match,
  adapter: RuleMatch.Adapters.Ecto,
  repo: MyApp.Repo,
  prefix: "rule_match",
  ruleset: "coverage"
```

The Ecto identifier is an exact, case-sensitive key. The default prefix is
`"rule_match"`; there is no default application Repo. Per-call options override
application configuration for both loader entry points:

```elixir
ruleset = RuleMatch.ruleset()
ruleset = RuleMatch.ruleset("coverage")
ruleset = RuleMatch.ruleset("coverage", repo: OtherApp.Repo, prefix: "other_rules")
{:ok, ruleset} = RuleMatch.Ruleset.load("coverage")
ruleset = RuleMatch.Ruleset.load!("coverage")
{:ok, file_ruleset} = RuleMatch.Ruleset.load("rules.json", adapter: RuleMatch.Adapters.File)
```

The file override works without a Repo. Custom loaders implement
`RuleMatch.Adapter.load/2`, returning `{:ok, ruleset}` or `{:error, reason}`.

Install the library tables through your application's own Ecto migration:

```elixir
defmodule MyApp.Repo.Migrations.AddRuleMatch do
  use Ecto.Migration

  def up, do: RuleMatch.Migration.up(prefix: "rule_match")
  def down, do: RuleMatch.Migration.down(prefix: "rule_match")
end
```

Run your application's `mix ecto.migrate`. The migration prefix and the query
prefix must agree. `RuleMatch.Migration` uses EctoEvolver with versioned SQL
shipped in `priv/rule_match/sql/versions/v01/`. It creates the schema, `rulesets`
and `rules` tables, indexes, and constraints. The `rulesets` table tracks the
migration version independently of a definition's application `version` string.
Rollback drops the rules table before the rulesets table and preserves the
schema and unrelated objects. Loading a ruleset or starting the library never
runs migrations.

## Persisting rulesets

`RuleMatch.Store` always uses the database, regardless of the loader adapter.
It accepts `repo:` and `prefix:` options with the same configuration defaults
and override rules as the Ecto loader. Successful records are stored
`RuleMatch.Schemas.Ruleset` or `RuleMatch.Schemas.Rule` structs, distinct from
the runtime structs used for matching.

| Function | Successful result |
| --- | --- |
| `list_rulesets(opts \\ [])` | `{:ok, records}`, ordered by key |
| `fetch_ruleset(key, opts \\ [])` | `{:ok, record}`, with ordered rules loaded |
| `create_ruleset(attrs, opts \\ [])` | `{:ok, record}` |
| `update_ruleset(key, attrs, opts \\ [])` | `{:ok, record}` |
| `delete_ruleset(key, opts \\ [])` | `{:ok, deleted_record}` |
| `list_rules(key, opts \\ [])` | `{:ok, records}`, ordered by position and primary key |
| `fetch_rule(key, rule_id, opts \\ [])` | `{:ok, record}` |
| `create_rule(key, attrs, opts \\ [])` | `{:ok, record}` |
| `update_rule(key, rule_id, attrs, opts \\ [])` | `{:ok, record}` |
| `delete_rule(key, rule_id, opts \\ [])` | `{:ok, deleted_record}` |

Missing parents or rules return `{:error, :not_found}`, including listing rules
for a missing parent. Empty collections return `{:ok, []}`. Invalid writes
return `{:error, %Ecto.Changeset{}}`; invalid configuration returns
`{:error, {:invalid_config, message}}`. Unexpected database exceptions propagate.

Attribute maps accept atom or string field names at the top level. Nested JSON
objects require string keys and JSON values, using the same condition and roster
shapes as file definitions. Conditions are a JSONB array; `outcome`, `normalize`,
`rosters`, and `meta` are JSONB objects. Tags are a list of strings, including
empty and whitespace-only strings. Database rules use `rule_id` for the runtime
rule's `id`.

Ruleset attributes are `key`, `name`, `version`, `description`, `normalize`,
`rosters`, and `meta`. Rule attributes are `rule_id`, `description`, `reading`,
`priority`, `position`, `conditions`, `outcome`, `tags`, and `meta`.
`reading_fingerprint` is set by the library. Primary keys and
timestamps are server-managed. Creating a ruleset creates an empty parent;
updates change only its own attributes, including its key when supplied.
Nested `rules` input is rejected with a changeset error. Change rules through
the rule functions. The parent comes from the key argument; overriding
`ruleset_id` or assigning a parent association is rejected. Rule updates may
rename `rule_id`, which remains unique within its parent.

Parent and rule writes resolve and lock the parent row inside a transaction.
A write waiting on a parent deletion or rename returns `{:error, :not_found}`
for the old key. Omitting a creation position appends after the maximum position,
starting at zero. Priorities range from -2_147_483_648 to 2_147_483_647;
positions range from zero to 2_147_483_647. Ties and gaps are valid. Out-of-range
values, including an automatic append beyond the maximum position, return
changeset errors. The Ecto loader reads the parent and all rules in one joined
snapshot, ordered by position then primary key. Matching ranks by priority then recomputed specificity; equal
scores keep input order, so the first stored rule in that order wins a tie.
Deleting a parent cascades to its rules.

After installing the tables and starting your Repo, this example creates a
definition, loads a runtime snapshot, and makes a decision:

```elixir
opts = [repo: MyApp.Repo, prefix: "rule_match"]

{:ok, _stored} = RuleMatch.Store.create_ruleset(%{
  key: "coverage",
  name: "Coverage",
  version: "2026-10",
  normalize: %{"downcase" => ["payer"], "dates" => []}
}, opts)

{:ok, _rule} = RuleMatch.Store.create_rule("coverage", %{
  rule_id: "acme_ppo",
  priority: 10,
  conditions: [
    %{"op" => "eq", "field" => "payer", "value" => "acme"},
    %{"op" => "eq", "field" => "plan_type", "value" => "ppo"}
  ],
  outcome: %{"network_status" => "in_network"},
  tags: ["coverage"]
}, opts)

{:ok, ruleset} = RuleMatch.Ruleset.load("coverage",
  adapter: RuleMatch.Adapters.Ecto, repo: MyApp.Repo, prefix: "rule_match")

{:ok, decision} = RuleMatch.decide(ruleset, %{"payer" => " Acme ", "plan_type" => "PPO"})
decision.network_status # => "in_network"
decision.rule_id        # => "acme_ppo"
```

## Two directions

Rules can also be built in code, which is handy in tests. Rules against one subject — which rule wins:

```elixir
rules = [
  RuleMatch.rule("acme_standard",
    priority: 10,
    conditions: [{:eq, :organization, "acme"}, {:eq, :tier, "standard"}],
    outcome: %{access_status: :allowed}
  )
]

{:ok, winner} = RuleMatch.best(rules, %{organization: "Acme", tier: "STANDARD", market: "north"})
winner.outcome.access_status
```

One rule set against many candidates — which candidates match:

```elixir
RuleMatch.select(rules, [
  %{id: 1, organization: "acme", tier: "standard"},
  %{id: 2, organization: "globex", tier: "starter"}
])
```

`match/3` returns every matching rule, ranked by `{priority, specificity}` descending. Specificity is the number of leaf constraints, so a rule checking organization, tier, and region beats one checking only organization at the same priority. `explain/3` returns pass/fail for every condition.

## Conditions

| JSON | Elixir | Meaning |
| --- | --- | --- |
| `{"op": "eq", "field": f, "value": v}`, `neq` | `{:eq, field, value}` | Equality. Strings are case-insensitive. |
| `{"op": "in", "field": f, "values": [...]}`, `not_in` | `{:in, field, list}` | Membership. |
| `{"op": "contains", "field": f, "value": s}` | `{:contains, field, substring}` | Case-insensitive substring. |
| `{"op": "matches", "field": f, "pattern": p}` | `{:matches, field, regex}` | Regex. Add `"flags": "i"` (letters from `imsux`, `""` for none) to fix the flags; without it the pattern is case-insensitive. |
| `{"op": "present", "field": f}`, `blank` | `{:present, field}` | Blank is `nil` or `""`. |
| `{"op": "gte", "field": f, "value": v}`, `gt` / `lt` / `lte` | `{:gte, field, value}` | Comparison. ISO dates compare as dates. |
| `{"op": "between", "field": f, "from": a, "to": b}` | `{:between, field, from, to}` | Either bound may be `null` (open). |
| `{"op": "compare_fields", "field": f, "comparison": "lte", "other_field": g}` | `{:compare_fields, f, :lte, g}` | Compare two candidate fields. |
| `{"op": "has", "field": f, "value": v}` | `{:has, f, v}` | Candidate list contains a value. |
| `{"op": "has_any", "field": f, "values": [...]}`, `has_all` | `{:has_any, f, values}` | Candidate list contains any/all required values. |
| `{"op": "exists", "field": f}`, `missing` / `is_null` | `{:exists, f}` | Key exists, key is absent, or present value is null. |
| `{"op": "timestamp", "field": f, "comparison": "lt", "value": "2026-10-09T12:00:00Z"}` | `{:timestamp, f, :lt, timestamp}` | Full timestamp comparison. |
| `{"op": "approx", "field": f, "value": 10, "tolerance": 0.01}` | `{:approx, f, 10, 0.01}` | Absolute difference is at most the tolerance. |
| `{"op": "overlaps", "start_field": f, "end_field": g, "from": a, "to": b}` | `{:overlaps, f, g, a, b}` | Inclusive interval overlap. |
| `{"op": "starts_with", "field": f, "value": s}`, `ends_with` | `{:starts_with, f, s}` | String prefix/suffix; follows case settings. |
| `{"op": "length", "field": f, "comparison": "gte", "value": 2}` | `{:length, f, :gte, 2}` | Compare list count, map size, or string grapheme length. |
| `{"op": "all", "conditions": [...]}`, `any` / `none` | `{:all, conds}` | Compound. |
| `{"op": "not", "condition": {...}}` | `{:not, cond}` | Negation. |
| `{"op": "pred", "name": n, "args": a}` | `{:pred, name, args}` | Named function passed as `predicates:`, called as `fun.(candidate, args)`. |
| `{"op": "roster", "roster": r, ...}` | `{:roster, name, opts}` | Category-and-date membership. See below. |

A roster condition reads the member from `member_field` (default `member_id`) and the date from `as_of_field` (default `as_of`). The category is a candidate field (`category_field`, default `category`), a literal (`"category": "read"`), or any category (`"category": "*"`). See `RuleMatch.Codec` for the full reference.

A missing field fails every operator that needs a value. `{:eq, field, nil}` does not match a missing key; use `:blank` for that. `false` stored under a present key is a real value (`Map.has_key?/2`, never `||`).

The `comparison` property accepts `eq`, `neq`, `gt`, `gte`, `lt`, or `lte`.
Field comparisons use compatible types: numbers with numbers, dates with dates,
and timestamps with the same timestamp domain. Ordinary string equality follows
the case setting; string ordering is lexical. Boolean, list, and plain map field
values support equality and inequality. Incompatible operands fail, including
`neq`.

`exists` checks key presence even for null, empty strings, and false. `missing`
checks key absence. `is_null` requires a present key containing null. Collection
operators require a candidate list and use the existing equality semantics;
`has_all` with no required values passes for any list, while `has_any` with no
required values fails.

`timestamp` preserves time and accepts datetime structs or ISO 8601 strings.
Offset-aware values compare by instant, including equivalent offsets; naive
values compare only with other naive values. Date-only values are rejected.
Existing `gt`/`gte`/`lt`/`lte`/`between` retain their date-only handling of datetime
structs. `approx` requires numbers and a nonnegative absolute tolerance.

Overlap includes touching endpoints, rejects reversed or incompatible intervals,
and requires both candidate endpoint keys. Explicit null endpoints are unbounded;
both rule bounds must be supplied, with null for an unbounded endpoint. Numeric,
date, timestamp, and ordinary string intervals are supported. Length requires a
nonnegative integer threshold; strings count Unicode graphemes, maps count keys,
and lists count items. Structs are rejected. Empty strings and collections have
length zero; prefix/suffix operations also accept empty strings.

## Rosters

Rosters are named membership tables: a member row, a category column, and effective dates in each cell. A member can be a person, organization, device, location, or any other identified entity. Categories can represent roles, permissions, or groups.

```elixir
book =
  RuleMatch.Roster.new()
  |> RuleMatch.Roster.put(:access_a, "asset_a", "read", effective_on: ~D[2024-08-15])

RuleMatch.Roster.member?(book, :access_a, "asset_a", "read", ~D[2026-06-01])
# => true

rule = RuleMatch.rule("read_access",
  conditions: [{:roster, :access_a, []}],
  outcome: %{allowed: true}
)

RuleMatch.decide([rule],
  %{member_id: "asset_a", category: "read", as_of: ~D[2026-06-01]},
  rosters: book
)
```

In a ruleset file, each roster is a list of entries with `member` and `categories` (or a singular `category`). Use `"categories": ["*"]` for every category. Optional `effective_on` and `terminates_on` dates bound membership; `meta` carries additional data included in matching explanations. In Elixir, pass `:any` as the category argument to `Roster.put/5` for all-category membership.

Membership starts on `effective_on` and ends before `terminates_on`. Member and category strings are trimmed and downcased; roster names retain their case. A specific category cell takes precedence over an all-category cell, even when the specific cell has expired. Each member/category pair holds one cell; inserting it again replaces its dates and metadata.

A cell's own `terminates_on` applies to one member/category pair. A broader restriction, such as shutting down an entire category on a given date, can be a higher-priority rule that overrides an otherwise active membership.

The roster API now uses `member` and `category` terminology. Existing roster JSON must rename `provider` to `member`, `product`/`products` to `category`/`categories`, and `provider_field`/`product_field` to `member_field`/`category_field`. Elixir condition options are now `member:` and `category:`, and explanation maps use `:member` and `:category`. The default candidate fields are now `member_id`, `category`, and `as_of`; map other field names explicitly with `member_field`, `category_field`, and `as_of_field` (or Elixir `member:`, `category:`, and `as_of:`).

## What this is not

Not a Rete network, not a forward-chaining interpreter, and not a rule editor. Rules are only as current as the snapshot you load.

## Running tests locally

After database setup, `mix test` exercises native decisions and both
Predicated language versions using the revision in `mix.lock`.

```bash
MIX_ENV=test mix run --no-start test/support/atom_probe.exs
MIX_ENV=test mix run --no-start bench/decisions.exs
```

The atom probe uses a separate warmed VM. The benchmark reports decode and preparation separately
from repeated evaluation, with traces on and off.

Install Elixir 1.18+, a compatible Erlang/OTP installation, and Docker with
Compose v2. PostgreSQL 17 runs in Docker; Mix and the tests run on the host.
The full suite requires PostgreSQL, including the database integration tests.

From the repository root:

```sh
mix deps.get
docker compose up -d --wait
MIX_ENV=test mix rule_match.setup
mix test
```

The service is named `postgres` and binds to `127.0.0.1:5432`. Default username
and password are both `rule_match`. Compose creates `rule_match_dev` and the
bootstrap SQL creates `rule_match_test` when a new named volume is initialized.
Initialization scripts run only for a new volume. The setup task selects
`rule_match_test` under `MIX_ENV=test`, creates the database if necessary, and
installs the library tables. Setup is safe to repeat.

Run a single file or the test beginning at line 13:

```sh
mix test test/ecto_adapter_test.exs
mix test test/ecto_adapter_test.exs:13
```

Initialize the separate development database for interactive work:

```sh
mix rule_match.setup
```

The ordinary test workflow preserves development data. The repository's test
Repo uses Ecto SQL Sandbox; concurrency tests use separate committed connections
and explicit cleanup. Store tests expect the test library tables to start empty;
keep interactive definitions in the development database. This local Repo and
setup tooling are for contributors;
consuming applications provide their own Repo and migrations.

If another PostgreSQL server uses port 5432, pass the same alternate port to
Compose, setup, and tests (the file/line examples accept this override too):

```sh
RULE_MATCH_POSTGRES_PORT=55441 docker compose up -d --wait
RULE_MATCH_POSTGRES_PORT=55441 MIX_ENV=test mix rule_match.setup
RULE_MATCH_POSTGRES_PORT=55441 mix test
RULE_MATCH_POSTGRES_PORT=55441 mix rule_match.setup
```

For an existing server or CI, `RULE_MATCH_DATABASE_URL` overrides the host,
port, credentials, and environment database selection. Use the test database
for tests and the development database for development:

```sh
RULE_MATCH_DATABASE_URL=postgres://rule_match:rule_match@127.0.0.1:55441/rule_match_test MIX_ENV=test mix rule_match.setup
RULE_MATCH_DATABASE_URL=postgres://rule_match:rule_match@127.0.0.1:55441/rule_match_test mix test test/ecto_adapter_test.exs:13
RULE_MATCH_DATABASE_URL=postgres://rule_match:rule_match@127.0.0.1:55441/rule_match_dev mix rule_match.setup
```

Inspect startup or connection problems:

```sh
docker compose ps
docker compose logs postgres
```

Stop PostgreSQL while preserving the named volume and its data:

```sh
docker compose down
```

To explicitly reset local data, the following deletes the named volume and
**both local databases**, then recreates them and the library tables:

```sh
docker compose down -v
docker compose up -d --wait
MIX_ENV=test mix rule_match.setup
mix rule_match.setup
mix test
```

Keep using the same `RULE_MATCH_POSTGRES_PORT` override on Compose, setup, and
test commands if you chose an alternate port. `COMPOSE_PROJECT_NAME` can isolate
a separate Compose project and volume when needed.
