# Architecture

design_token_lints is an analyzer plugin plus a command line tool. Both run the
same detectors over the same configuration, so the IDE, `dart analyze` and the
coverage report always agree.

```text
analysis_options.yaml / design_token_lints.yaml
          │   ConfigLoader: find the package, read, validate, cache
          ▼
     DtlConfig ───────► TokenIndex   (token files parsed, cached with the config)
          │                  │
          └────────┬─────────┘
                   ▼
              ProjectConfig ── exemptions (paths, packages, token files, generated)
                   │
        ┌──────────┴───────────┐
        ▼                      ▼
 DesignTokenRule          ProjectAnalyzer
 (one per rule)           (coverage command)
        │                      │
        └──────► Detector ◄────┘        pure AST → Finding + TokenSuggestion
                   │
                   ▼
        TokenFix (quick fixes)       UsageCounter → CoverageReport → renderers
```

## Layout

| Path | Responsibility |
| --- | --- |
| `lib/main.dart` | The top-level `plugin` the analysis server loads. |
| `lib/design_token_lints.dart` | The small public API: configuration model, `TokenIndex`, detectors, coverage report. |
| `lib/src/config/` | `DtlConfig` (parsing and validation), `ConfigLoader` (lookup and caching), exemptions, package discovery. |
| `lib/src/tokens/` | Static evaluation of token declarations, `TokenIndex`, `NearestTokenMatcher`, CIEDE2000, the Flutter `Colors` table. |
| `lib/src/detectors/` | One pure detector per rule, plus the visitors that feed them. |
| `lib/src/rules/` | `DesignTokenRule`, the single `AnalysisRule` implementation, and the diagnostic codes. |
| `lib/src/fixes/` | `TokenFix`, the single quick-fix producer; `BulkFixer` and `IgnoreComments` for the `fix` command. |
| `lib/src/report/` | Usage counting, `ProjectAnalyzer`, `CoverageReport`, renderers. |
| `lib/src/cli/`, `bin/` | The command line tool. |

## Configuration

`ConfigLoader.lookup(file)` finds the package that contains the file by walking
up to the nearest `pubspec.yaml`. In that directory it reads
`design_token_lints.yaml` if it exists, otherwise the `design_token_lints:`
section of `analysis_options.yaml`. The two are never merged, and the section is
read from that one file only, so it is not inherited through `include:`. A
package that is a workspace member (`resolution: workspace`) and has no
configuration of its own falls back to the workspace root.

Parsing is total: `DtlConfig.parse` never throws, and records `ConfigIssue`s
instead. A document that is not a mapping, or that is not valid YAML, yields a
configuration that is not present, so every rule stays silent. Unknown keys are
warnings; missing token files and classes are errors that disable the affected
category. The CLI prints the issues.

Results are cached per configuration directory, in an `Expando` keyed by the
`ResourceProvider`. An entry is reused while the modification stamps of the
configuration file, `analysis_options.yaml` and every token file (including ones
that do not exist yet) are unchanged. Pubspec parsing is cached by stamp as
well. Everything reads through the analyzer's `ResourceProvider`, never
`dart:io`, which is what lets the tests run on an in-memory file system.

## Token discovery

`TokenIndex.build` parses each configured token file with `parseString`, which
gives an unresolved syntax tree and needs no build step. It collects the
`static const` fields of the configured class and the file's top-level
`const`s, and evaluates every initializer with `StaticEvaluator`.

The evaluator handles numeric literals and arithmetic, references to other
constants (with cycle detection), `Color` constructors, the Flutter `Colors`
palette (a generated table, `tool/generate_material_colors.dart`), `FontWeight`,
`Radius`/`BorderRadius`, `TextStyle`, and `BoxShadow`. Constructor calls are
recognized both as `InstanceCreationExpression` and as `MethodInvocation`,
because before resolution `Color(0xFF…)` parses as a method call; `CallView`
hides the difference. A member that cannot be evaluated becomes a
`SkippedToken`.

Resolution would not help here: the files that violate the rules often do not
import the token file, so there is no element to resolve against.

`file:` accepts a path or a `package:` URI, resolved through the nearest
`.dart_tool/package_config.json`.

A token source with `instance:` describes a `ThemeExtension`. The index reads
that `static const` field's constructor call, finds the constructor in the
same class, and maps each argument to a field through its initializing formal
(`this.brand`). Its entries carry the `access` template, which becomes their
`reference`; they are not constants. `canApply` (`detectors/applicability.dart`)
lets a fix use such a token only where a non-constant expression is allowed
and, when the template mentions `context`, where a `BuildContext context` is
in scope: a parameter of an enclosing function, method or closure, or an
instance member of a class that extends `State`. Messages show the template
everywhere.

## Detectors

A `Detector` declares the `NodeKind`s it inspects and implements
`check(node, report)`. It produces `Finding`s, each carrying the narrowest node
to report at and a list of `TokenSuggestion`s (token, distance, replacement
range, replacement text, import). Suggestions are computed once, by the
detector, so the rule message, the quick fix and the coverage report cannot
disagree.

- Number-valued rules (spacing, radius, icon size, elevation) report at the
  literal, so a surrounding constructor is kept, and match with
  `NearestTokenMatcher.matchNumber`. Icon size and elevation share
  `NumericArgumentDetector`, a table of constructors and argument names.
- Colors match on ARGB, then on CIEDE2000 in CIE L*a*b* with equal alpha. A
  translucent color with the RGB of an opaque token also gets an exact
  suggestion of `Token.withValues(alpha: …)`, unless the node is in a constant
  context or a default value. The
  implementation is tested against the reference data in Sharma, Wu and Dalal,
  *The CIEDE2000 Color-Difference Formula* (2005).
- Typography and shadows match structurally and only exactly.
- Constructors are recognized by name, so most rules need only the parsed tree.
  `Colors.*` and the classes under `components:` are checked through the
  resolved element, because identity matters there. An element counts as
  Flutter's when its library is in `flutter`, `material_ui` or `cupertino_ui`:
  since Flutter 3.47 those packages declare their own copies of the Material
  and Cupertino classes.
- Nodes inside a configured token class are ignored.

## Rules and the analysis server

Every `RuleId` has one `DesignTokenRule`, registered with
`registerWarningRule` so that it is on by default. The server calls
`registerNodeProcessors` once per library, so the rule decides there, once,
whether it has anything to do: it looks up the configuration and registers
nothing if the rule's category is not configured. Exemptions that depend on the
file (design-system paths, generated files, excludes) are checked per
compilation unit when a finding is reported, with the result cached per path.

A server only uses parsed results when every enabled rule says it can
(`canUseParsedResult`). Colors and components need resolution, so in practice
the plugin runs on resolved units; the other rules do not depend on it.

## Quick fixes

`TokenFix` is the only `ResolvedCorrectionProducer`. It finds the diagnostic's
node, re-runs the rule's detector, takes the `rank`-th exact or nearest
suggestion, and edits the file. The plugin API registers one producer per fix
kind, so ranks are separate registrations: up to two exact fixes and three
nearest ones, with ids `design_token_lints.fix.<rule>[.nearest][.<n>]`. Exact
fixes outrank nearest ones. Imports go through `importLibraryElement`, which
reuses an existing import and honors its prefix.

`design_token_lints fix` (`BulkFixer`) applies the same suggestions outside the
IDE. It walks the project with `ProjectAnalyzer.walkFiles`, keeps findings that
have exactly one exact suggestion, drops findings silenced by `// ignore:`
comments (`IgnoreComments`, which reads comment tokens with the analysis
server's line rules), and skips a replacement that overlaps a larger one. Each
file gets one `ChangeBuilder` edit, so imports are added once, and the edits
are applied with `SourceEdit.applySequence`. Files are written only after the
whole project has been analyzed without configuration errors.

## Baseline

`Baseline` (`lib/src/config/baseline.dart`) maps a file, relative to the
configuration, to rules, to a finding's code as `toSource()` prints it, to a
count. `ConfigLoader` reads `design_token_lints.baseline.yaml` next to the
configuration and watches its stamp like the other files. A
`BaselineMatcher` per file accepts up to the recorded count of each identity,
in source order; the rule and `ProjectAnalyzer` both see findings in source
order, so the IDE and the coverage report agree on which ones are accepted.

The analysis server applies `// ignore:` comments after the plugin reports, so
the matcher also sees ignored findings. `BaselineWriter` therefore records
every finding, ignored or not. When it runs on a subdirectory it keeps the
entries for files outside it.

## Design tokens files

`lib/src/design_tokens/` reads design tokens files and compares them with the
Dart tokens (`check-tokens`). `DesignTokenFile.parse` walks groups and tokens
of the Design Tokens Format Module 2025.10 with `$type` inheritance, and
resolves `{group.token}` aliases and `$ref` JSON pointers, following chains and
reporting cycles. `compareDesignTokens` converts each token of a mapped group
into the `TokenValue` the Dart side uses (`ColorValue`, `NumberValue`,
`TextStyleValue`, `ShadowValue`), so equality means the same thing on both
sides, and matches it to a Dart member by camelCase name or a configured
override. A token that cannot be converted is reported as not compared, and
still counts as present, so its Dart counterpart is not reported as missing.

## Coverage

`ProjectAnalyzer` builds an `AnalysisContextCollection` over the target
directory, so analyzer excludes apply. For each file it looks up the
configuration, skips exempt files, resolves the unit and walks it once with the
active detectors (`DetectorWalker`) and once with `UsageCounter`. A usage is a
reference to a member of a configured token class, the construction of a
configured replacement widget, or a read of a `Color` from Flutter's
`ColorScheme` or a `TextStyle` from its `TextTheme`. Theme members are
recognized by the static type of the receiver, so getters, `.of(context)`,
chains and local variables all count, and a class of the same name declared
elsewhere does not. Category coverage is
`usages / (usages + findings)`; the overall figure is the same ratio over all
counts. Renderers (`console`, `json`, `markdown`) are pure functions of the
`CoverageReport`.

## Performance

`tool/benchmark.dart` generates a Flutter app with the example's design system
and a given number of screens, half written against the tokens and half with
raw values, and measures `dart analyze` in three setups: without the plugin,
with the plugin but no configuration (so the rules register nothing), and with
the plugin configured. Memory is the peak resident size of every process
involved, because the plugin runs in its own process.

2,000 screens (116,049 lines), Apple M5 with 10 cores and 16 GB, Flutter 3.50.0,
Dart 3.14.0, analyzer 14.7.0, warm caches, median of three runs:

| | Time | Peak memory |
| --- | ---: | ---: |
| `dart analyze` without the plugin | 1.5 s | 478 MB |
| with the plugin, nothing configured | 7.7 s | 1724 MB |
| with the plugin | 8.3 s | 1758 MB |
| Plugin host (any plugin) | +6.2 s | +1247 MB |
| design_token_lints rules | +0.6 s | +33 MB |
| `coverage` | 9.8 s | 1365 MB |
| `fix --dry-run` | 10.9 s | 1377 MB |

Almost all of the cost is the analysis server's plugin host, not the rules. The
host analyzes the project again in the plugin's process, including Flutter
itself, and keeps its results in memory only (`analysis_server_plugin` uses a
`NullByteStore`), so every server start resolves everything from source; on 20
screens it already adds 4.6 s and 1.2 GB. Any plugin with a rule that needs
resolved code pays this. In an IDE it is paid once per server start; after
that, an edit re-analyzes only the files it affects. The rules add about 0.3 ms
per file. `coverage` and `fix` also resolve everything from source, since the
CLI uses only the analyzer's public API, which has no persistent cache.

**Budget.** On the benchmark app, the rules (`with the plugin` minus `nothing
configured`) may add at most 15% time and 100 MB. Run the benchmark before a
release that changes detectors, the rule or token discovery:

```sh
dart run tool/benchmark.dart --files 2000 --runs 3 /tmp/dtl_benchmark
```

How the rules stay cheap:

- A rule whose category is not configured registers no visitors.
- Detectors are asked only about the node kinds they declare, and most reject a
  node after one name comparison.
- Configuration, token indexes and pubspecs are parsed once and revalidated with
  one stat call per file.
- Token files are parsed, not resolved.

## Supported analyzers

`pubspec.yaml` allows `analysis_server_plugin` 0.3.15 to 0.3.26 and the analyzer
releases they pin (13.0 to 14.7). Every plugin release pins one analyzer, so
the range is a range of pairs. The code uses only APIs present across the range:
for example it reads the AST through `CallView` and file-system children through
`childFile`, because `NamedArgument` and `Folder.getFile` do not exist in every
version. Analyzer 12 and older use a different argument model and are not
supported.

## Known limitations

- Constructors other than `Colors` and the components are matched by name.
- Tokens must be constant; `static final` members and getters are skipped.
  `ThemeExtension` tokens are read from a `static const` instance.
- Plugin fixes cannot be applied in bulk by `dart fix`; the `fix` command
  covers exact fixes.
- The `Colors` table follows the Flutter version it was generated from.
