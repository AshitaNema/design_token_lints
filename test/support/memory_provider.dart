import 'dart:io';

import 'package:analyzer/file_system/memory_file_system.dart';
import 'package:path/path.dart' as p;

/// Whether memory file systems use Windows paths: on Windows, or anywhere
/// when `TEST_ANALYZER_WINDOWS_PATHS` is `true`, as in `analyzer_testing`.
final bool _windowsPaths =
    Platform.isWindows ||
    Platform.environment['TEST_ANALYZER_WINDOWS_PATHS'] == 'true';

final p.Context _context = _windowsPaths ? p.windows : p.posix;

/// A memory file system whose paths [fsPath] converts to.
MemoryResourceProvider memoryProvider() =>
    MemoryResourceProvider(context: _context);

/// [posixPath], such as `/pkg/lib/a.dart`, as a path of [memoryProvider]'s
/// file systems (`C:\pkg\lib\a.dart` with Windows paths).
String fsPath(String posixPath) {
  if (!_windowsPaths) return posixPath;
  final absolute = posixPath.startsWith('/') ? 'C:$posixPath' : posixPath;
  return absolute.replaceAll('/', r'\');
}
