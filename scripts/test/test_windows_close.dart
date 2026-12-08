import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:win32/win32.dart' as win32;

import 'support.dart';

const _usage =
    'dart scripts/test/test_windows_close.dart --executable <pagashell.exe> '
    '[--output-path <path>] [--iterations <1-10>] '
    '[--max-visible-milliseconds <ms>] [--max-exit-milliseconds <ms>]';
const _windowTimeout = Duration(seconds: 30);

Future<void> main(List<String> args) async {
  if (args.length == 1 && (args.single == '--help' || args.single == '-h')) {
    stdout.writeln(_usage);
    return;
  }
  if (!Platform.isWindows) {
    stdout.writeln('SKIP: Windows native window close test.');
    return;
  }

  try {
    final options = _Options.parse(args);
    final executable = File(
      await File(options.executable).resolveSymbolicLinks(),
    );
    final output = File(options.outputPath).absolute;
    await output.parent.create(recursive: true);
    final measurements = <Map<String, Object?>>[];
    final failures = <String>[];
    try {
      for (var iteration = 1; iteration <= options.iterations; iteration++) {
        final measurement = await _measure(
          executable,
          output.parent,
          iteration,
        );
        measurements.add(measurement.toJson());
        stdout.writeln(jsonEncode(measurements.last));
        failures.addAll(measurement.failures(options));
      }
    } finally {
      await output.writeAsString(
        '${const JsonEncoder.withIndent('  ').convert(measurements)}\n',
      );
    }
    if (failures.isNotEmpty) throw StateError(failures.join('\n'));
  } on FormatException catch (error) {
    stderr.writeln('${error.message}\n$_usage');
    exitCode = 2;
  } on Object catch (error) {
    stderr.writeln(error);
    exitCode = 1;
  }
}

class _Options {
  const _Options({
    required this.executable,
    required this.outputPath,
    required this.iterations,
    required this.maxVisibleMs,
    required this.maxExitMs,
  });

  final String executable;
  final String outputPath;
  final int iterations;
  final int maxVisibleMs;
  final int maxExitMs;

  static _Options parse(List<String> args) {
    const flags = {
      '--executable',
      '--output-path',
      '--iterations',
      '--max-visible-milliseconds',
      '--max-exit-milliseconds',
    };
    final values = <String, String>{};
    for (var i = 0; i < args.length; i += 2) {
      final flag = args[i];
      if (!flags.contains(flag) || i + 1 == args.length) {
        throw FormatException('Invalid option: $flag');
      }
      values[flag] = args[i + 1];
    }
    final executable = values['--executable'];
    if (executable == null || executable.isEmpty) {
      throw const FormatException('Missing --executable');
    }

    int number(String flag, int defaultValue) {
      final raw = values[flag];
      if (raw == null) return defaultValue;
      final value = int.tryParse(raw);
      if (value == null || value < 0) {
        throw FormatException('$flag must be a nonnegative integer');
      }
      return value;
    }

    final iterations = number('--iterations', 3);
    if (iterations < 1 || iterations > 10) {
      throw const FormatException('--iterations must be between 1 and 10');
    }
    return _Options(
      executable: executable,
      outputPath: values['--output-path'] ?? 'build/windows-close-results.json',
      iterations: iterations,
      maxVisibleMs: number('--max-visible-milliseconds', 0),
      maxExitMs: number('--max-exit-milliseconds', 0),
    );
  }
}

class _Measurement {
  const _Measurement(
    this.iteration,
    this.windowHiddenMs,
    this.exitMs,
    this.code,
  );

  final int iteration;
  final int? windowHiddenMs;
  final int exitMs;
  final int? code;

  Map<String, Object?> toJson() => {
    'iteration': iteration,
    'windowHiddenMs': windowHiddenMs,
    'processExitMs': exitMs,
    'exited': code != null,
    'exitCode': code,
  };

  List<String> failures(_Options options) => [
    if (code == null) 'Run $iteration: process did not exit within 30 seconds',
    if (code != null && code != 0) 'Run $iteration: exit code $code',
    if (options.maxVisibleMs > 0 &&
        (windowHiddenMs == null || windowHiddenMs! > options.maxVisibleMs))
      'Run $iteration: window stayed visible for $windowHiddenMs ms',
    if (options.maxExitMs > 0 && exitMs > options.maxExitMs)
      'Run $iteration: process exit took $exitMs ms',
  ];
}

Future<_Measurement> _measure(
  File executable,
  Directory logs,
  int iteration,
) async {
  final profile = await Directory.systemTemp.createTemp('pagashell-close-');
  try {
    final roaming = await profile.dir('Roaming').create();
    final local = await profile.dir('Local').create();
    final app = await TestProcess.start(
      executable.path,
      const [],
      workingDirectory: executable.parent.path,
      environment: {'APPDATA': roaming.path, 'LOCALAPPDATA': local.path},
    );
    try {
      await _waitForWindow(app);
      // The native window appears before the Flutter close listener is mounted.
      await Future<void>.delayed(const Duration(seconds: 5));
      check(app.status == null, 'Application exited before the close request');
      final window = _visibleWindow(app.pid);
      if (window == null) {
        throw StateError('Application window disappeared before close');
      }

      final elapsed = Stopwatch()..start();
      final sent = win32.PostMessage(
        window,
        win32.WM_SYSCOMMAND,
        const win32.WPARAM(win32.SC_CLOSE),
        const win32.LPARAM(0),
      );
      check(sent.value, 'Cannot send SC_CLOSE (${sent.error})');

      int? hiddenMs;
      while (app.status == null && elapsed.elapsed < _windowTimeout) {
        if (hiddenMs == null &&
            (!win32.IsWindow(window) || !win32.IsWindowVisible(window))) {
          hiddenMs = elapsed.elapsedMilliseconds;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final exitMs = elapsed.elapsedMilliseconds;
      return _Measurement(
        iteration,
        hiddenMs ?? (app.status == null ? null : exitMs),
        exitMs,
        app.status,
      );
    } finally {
      try {
        await app.close();
      } finally {
        await logs
            .file('close-$iteration.stdout.log')
            .writeAsString(app.output);
        await logs
            .file('close-$iteration.stderr.log')
            .writeAsString(app.errors);
      }
    }
  } finally {
    await profile.delete(recursive: true);
  }
}

Future<void> _waitForWindow(TestProcess app) async {
  final elapsed = Stopwatch()..start();
  while (elapsed.elapsed < _windowTimeout) {
    check(
      app.status == null,
      'Application exited before showing a window (${app.status})',
    );
    if (_visibleWindow(app.pid) != null) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  throw StateError('Application did not show a window within 30 seconds');
}

win32.HWND? _visibleWindow(int pid) {
  final owner = win32.CoTaskMemAlloc(sizeOf<Uint32>()).cast<Uint32>();
  check(owner != nullptr, 'Could not allocate memory for the window owner');
  win32.HWND? window;
  final callback = NativeCallable<win32.WNDENUMPROC>.isolateLocal((
    Pointer handle,
    int _,
  ) {
    final hwnd = win32.HWND(handle);
    final thread = win32.GetWindowThreadProcessId(hwnd, owner);
    if (thread != 0 && owner.value == pid && win32.IsWindowVisible(hwnd)) {
      window = hwnd;
      return 0;
    }
    return 1;
  }, exceptionalReturn: 0);
  try {
    win32.EnumWindows(callback.nativeFunction, const win32.LPARAM(0));
    return window;
  } finally {
    callback.close();
    win32.CoTaskMemFree(owner);
  }
}
