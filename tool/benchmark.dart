// Measures what design_token_lints costs on a large Flutter app.
//
// Generates an app with the example's design system and [--files] screens,
// half written against the tokens and half with raw values, then times
// `dart analyze` with and without the plugin, and the `coverage` and `fix`
// commands. Memory is the peak resident size of all processes involved (the
// analysis server and the plugin run in separate processes), sampled with
// `ps`, so the tool runs on macOS and Linux.
//
// Usage: dart run tool/benchmark.dart [--files 2000] [--runs 3] <directory>
//
// Needs `flutter` on the PATH for `flutter pub get`. The directory is created
// or replaced.
import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption('files', defaultsTo: '2000', help: 'Screens to generate.')
    ..addOption('runs', defaultsTo: '3', help: 'Timed runs per measurement.');
  final ArgResults args;
  try {
    args = parser.parse(arguments);
  } on FormatException catch (error) {
    _usage(parser, error.message);
    return;
  }
  final files = int.tryParse(args.option('files')!);
  final runs = int.tryParse(args.option('runs')!);
  if (args.rest.length != 1 || files == null || files < 2 || runs == null) {
    _usage(parser, 'Expected one directory and numeric options.');
    return;
  }
  if (Platform.isWindows) {
    stderr.writeln('Memory is sampled with ps; run this on macOS or Linux.');
    exitCode = 1;
    return;
  }

  final repo = p.dirname(p.dirname(p.absolute(Platform.script.toFilePath())));
  final app = p.absolute(args.rest.single);
  stdout.writeln('Generating $files screens in $app');
  final lines = _generate(repo, app, files);
  await _run('flutter', ['pub', 'get'], app);

  // A kernel file run by `dart`: no compilation in the timings, and the
  // command finds the SDK next to `dart` as it does under `dart run`.
  final cli = p.join(app, '.benchmark', 'design_token_lints.dill');
  Directory(p.dirname(cli)).createSync();
  await _run('dart', [
    'compile',
    'kernel',
    p.join(repo, 'bin', 'design_token_lints.dart'),
    '-o',
    cli,
  ], repo);

  final options = File(p.join(app, 'analysis_options.yaml'));
  final config = File(p.join(app, 'design_token_lints.yaml'));
  final configText = config.readAsStringSync();

  // Without the plugin; with it but nothing configured, which is what the
  // analysis server's plugin host costs on its own; and with it configured.
  const setups = ['off', 'unconfigured', 'on'];
  Future<_Result> analyze(String setup) {
    options.writeAsStringSync(_analysisOptions(repo, plugin: setup != 'off'));
    if (setup == 'unconfigured') {
      if (config.existsSync()) config.deleteSync();
    } else {
      config.writeAsStringSync(configText);
    }
    return _measure('dart', ['analyze', '--no-fatal-warnings'], app);
  }

  stdout.writeln('Warming up');
  final first = {for (final setup in setups) setup: await analyze(setup)};
  final results = {for (final setup in setups) setup: <_Result>[]};
  for (var i = 0; i < runs; i++) {
    stdout.writeln('Run ${i + 1} of $runs');
    for (final setup in setups) {
      results[setup]!.add(await analyze(setup));
    }
  }
  final coverage = [
    for (var i = 0; i < runs; i++)
      await _measure('dart', [cli, 'coverage'], app),
  ];
  final fix = [
    for (var i = 0; i < runs; i++)
      await _measure('dart', [cli, 'fix', '--dry-run'], app),
  ];

  double time(List<_Result> r) => _median(r.map((r) => r.seconds));
  double memory(List<_Result> r) => _median(r.map((r) => r.megabytes));
  String row(String label, List<_Result> r) =>
      '| $label | ${_s(time(r))} | ${_mb(memory(r))} |';
  String added(String label, List<_Result> r, List<_Result> base) =>
      '| $label | +${_s(time(r) - time(base))} | '
      '+${_mb(memory(r) - memory(base))} |';
  final off = results['off']!;
  final unconfigured = results['unconfigured']!;
  final on = results['on']!;
  stdout
    ..writeln()
    ..writeln(
      '$files screens, $lines lines, ${Platform.numberOfProcessors} cores, '
      'Dart ${Platform.version.split(' ').first}, median of $runs runs.',
    )
    ..writeln()
    ..writeln('| | Time | Peak memory |')
    ..writeln('| --- | ---: | ---: |')
    ..writeln(row('`dart analyze` without the plugin', off))
    ..writeln(row('with the plugin, nothing configured', unconfigured))
    ..writeln(row('with the plugin', on))
    ..writeln(added('Plugin host (any plugin)', unconfigured, off))
    ..writeln(added('design_token_lints rules', on, unconfigured))
    ..writeln(row('`coverage`', coverage))
    ..writeln(row('`fix --dry-run`', fix))
    ..writeln()
    ..writeln(
      'First runs (cold caches): '
      '${[for (final setup in setups) '$setup ${_s(first[setup]!.seconds)}'].join(', ')}'
      '; the first run with the plugin includes building it.',
    );
}

void _usage(ArgParser parser, String message) {
  stderr
    ..writeln(message)
    ..writeln(
      'Usage: dart run tool/benchmark.dart [options] <directory>\n'
      '${parser.usage}',
    );
  exitCode = 64;
}

String _analysisOptions(String repo, {required bool plugin}) => [
  'analyzer:',
  '  exclude: [build/**, .benchmark/**]',
  if (plugin) ...['plugins:', '  design_token_lints:', '    path: $repo'],
  '',
].join('\n');

/// Writes the app and returns its number of lines of Dart.
int _generate(String repo, String app, int files) {
  final root = Directory(app);
  if (root.existsSync()) root.deleteSync(recursive: true);
  root.createSync(recursive: true);
  final example = p.join(repo, 'example');
  for (final name in ['pubspec.yaml', 'design_token_lints.yaml']) {
    File(p.join(example, name)).copySync(p.join(app, name));
  }
  var lines = 0;
  void write(String path, String content) {
    final file = File(p.join(app, path))..createSync(recursive: true);
    file.writeAsStringSync(content);
    if (path.endsWith('.dart')) lines += '\n'.allMatches(content).length;
  }

  final designSystem = Directory(p.join(example, 'lib', 'design_system'));
  for (final file in designSystem.listSync().whereType<File>()) {
    write(
      p.join('lib', 'design_system', p.basename(file.path)),
      file.readAsStringSync(),
    );
  }
  write('lib/main.dart', '''
import 'package:acme_shop/screens/group_${(files - 1) ~/ 50}/screen_${files - 1}.dart';
import 'package:material_ui/material_ui.dart';

void main() => runApp(const MaterialApp(home: Screen${files - 1}()));
''');
  for (var i = 0; i < files; i++) {
    write(
      'lib/screens/group_${i ~/ 50}/screen_$i.dart',
      i.isEven ? _clean(i) : _legacy(i),
    );
  }
  return lines;
}

/// The import and child that make screen [i] depend on the previous one in
/// its group, as screens in an app depend on shared widgets.
(String, String) _previous(int i) => i % 50 == 0
    ? ('', 'const SizedBox.shrink()')
    : (
        "import 'package:acme_shop/screens/group_${i ~/ 50}/"
            "screen_${i - 1}.dart';\n",
        'const Screen${i - 1}()',
      );

String _clean(int i) {
  final (import, child) = _previous(i);
  return '''
import 'package:acme_shop/design_system/app_button.dart';
import 'package:acme_shop/design_system/app_colors.dart';
import 'package:acme_shop/design_system/app_radius.dart';
import 'package:acme_shop/design_system/app_shadows.dart';
import 'package:acme_shop/design_system/app_spacing.dart';
import 'package:acme_shop/design_system/app_text.dart';
import 'package:acme_shop/design_system/app_typography.dart';
${import}import 'package:material_ui/material_ui.dart';

class Screen$i extends StatelessWidget {
  const Screen$i({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.md),
      margin: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.lg,
      ),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.md),
        boxShadow: AppShadows.card,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const AppText('Item $i', style: AppTypography.title),
          const SizedBox(height: AppSpacing.sm),
          AppText(
            'Details for item $i',
            style: AppTypography.caption.copyWith(color: scheme.primary),
          ),
          const SizedBox(height: AppSpacing.md),
          _row('Price', '\\\$${i % 90 + 10}.00'),
          _row('Quantity', '${i % 7 + 1}'),
          const SizedBox(height: AppSpacing.lg),
          AppButton(onPressed: () {}, child: const AppText('Buy')),
          $child,
        ],
      ),
    );
  }

  Widget _row(String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
    child: Row(
      children: [
        Expanded(child: AppText(label, style: AppTypography.body)),
        AppText(value, style: AppTypography.body),
      ],
    ),
  );
}
''';
}

const _spacings = [16, 12, 15, 24, 8, 17, 20, 4];
const _colors = [
  0xFFFAFAFA,
  0xFF1E88E6,
  0xFF123456,
  0xFF212121,
  0x801E88E5,
  0xFF2E7D33,
];
const _radii = [8, 6, 16, 999, 3];
const _fontSizes = [22, 12, 14, 18, 15];

String _legacy(int i) {
  final (import, child) = _previous(i);
  int pick(List<int> values, int salt) => values[(i + salt) % values.length];
  String hex(int value) =>
      '0x${value.toRadixString(16).toUpperCase().padLeft(8, '0')}';
  return '''
${import}import 'package:material_ui/material_ui.dart';

class Screen$i extends StatelessWidget {
  const Screen$i({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(${pick(_spacings, 0)}),
      margin: const EdgeInsets.symmetric(horizontal: ${pick(_spacings, 1)}, vertical: ${pick(_spacings, 2)}),
      decoration: BoxDecoration(
        color: const Color(${hex(pick(_colors, 0))}),
        borderRadius: BorderRadius.circular(${pick(_radii, 0)}),
        boxShadow: const [
          BoxShadow(
            color: Color(0x1A000000),
            blurRadius: 8,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Item $i',
            style: TextStyle(fontSize: ${pick(_fontSizes, 0)}, fontWeight: FontWeight.w700),
          ),
          SizedBox(height: ${pick(_spacings, 3)}),
          Text(
            'Details for item $i',
            style: TextStyle(
              fontSize: ${pick(_fontSizes, 1)},
              color: Color(${hex(pick(_colors, 1))}),
            ),
          ),
          SizedBox(height: ${pick(_spacings, 4)}),
          _row('Price', '\\\$${i % 90 + 10}.00'),
          _row('Quantity', '${i % 7 + 1}'),
          Icon(Icons.add, size: ${pick(_spacings, 5)}),
          Card(elevation: ${i % 4}, child: const Text('Offer')),
          ElevatedButton(onPressed: () {}, child: const Text('Buy')),
          $child,
        ],
      ),
    );
  }

  Widget _row(String label, String value) => Padding(
    padding: EdgeInsets.symmetric(vertical: ${pick(_spacings, 6)}),
    child: Row(
      children: [
        Expanded(child: Text(label)),
        Text(value, style: const TextStyle(color: Color(${hex(pick(_colors, 2))}))),
      ],
    ),
  );
}
''';
}

Future<void> _run(String executable, List<String> args, String dir) async {
  final result = await Process.run(executable, args, workingDirectory: dir);
  if (result.exitCode != 0) {
    stderr
      ..writeln('$executable ${args.join(' ')} failed:')
      ..writeln(result.stdout)
      ..writeln(result.stderr);
    exit(1);
  }
}

final class _Result {
  const _Result(this.seconds, this.megabytes);
  final double seconds;
  final double megabytes;
}

/// Runs the command and samples the resident size of it and its descendants.
Future<_Result> _measure(
  String executable,
  List<String> args,
  String dir,
) async {
  final watch = Stopwatch()..start();
  final process = await Process.start(executable, args, workingDirectory: dir);
  final output = StringBuffer();
  final done = Future.wait([
    for (final stream in [process.stdout, process.stderr])
      stream.transform(const SystemEncoding().decoder).forEach(output.write),
  ]);
  var peakKb = 0;
  var sampling = true;
  final sampler = () async {
    while (sampling) {
      peakKb = [
        peakKb,
        await _treeKb(process.pid),
      ].reduce((a, b) => a > b ? a : b);
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }();
  final code = await process.exitCode;
  watch.stop();
  sampling = false;
  await Future.wait([done, sampler]);
  // `dart analyze` exits with 1 or 2 when it reports diagnostics, and the
  // commands with 1 when a fix or a threshold applies; 3 and above, and 64
  // and above, are failures.
  if (code >= 3) {
    stderr
      ..writeln('$executable ${args.join(' ')} exited with $code:')
      ..writeln(output);
    exit(1);
  }
  return _Result(watch.elapsedMilliseconds / 1000, peakKb / 1024);
}

/// The summed resident size, in kilobytes, of [pid] and its descendants.
Future<int> _treeKb(int pid) async {
  final result = await Process.run('ps', ['-A', '-o', 'pid=,ppid=,rss=']);
  final children = <int, List<int>>{};
  final rss = <int, int>{};
  for (final line in (result.stdout as String).split('\n')) {
    final fields = line.trim().split(RegExp(r'\s+'));
    if (fields.length != 3) continue;
    final [id, parent, size] = fields.map(int.tryParse).toList();
    if (id == null || parent == null || size == null) continue;
    children.putIfAbsent(parent, () => []).add(id);
    rss[id] = size;
  }
  var total = 0;
  final pending = [pid];
  while (pending.isNotEmpty) {
    final id = pending.removeLast();
    total += rss[id] ?? 0;
    pending.addAll(children[id] ?? const []);
  }
  return total;
}

double _median(Iterable<double> values) {
  final sorted = values.toList()..sort();
  final middle = sorted.length ~/ 2;
  return sorted.length.isOdd
      ? sorted[middle]
      : (sorted[middle - 1] + sorted[middle]) / 2;
}

String _s(double seconds) => '${seconds.toStringAsFixed(1)} s';

String _mb(double megabytes) => '${megabytes.round()} MB';
