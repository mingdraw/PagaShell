// Process and file helpers for the Windows window close test.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

extension TestDirectory on Directory {
  Directory dir(String name) => Directory.fromUri(uri.resolve(name));

  File file(String name) => File.fromUri(uri.resolve(name));
}

void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

class TestProcess {
  TestProcess._(this._process) {
    exited = _process.exitCode.then((code) {
      status = code;
      return code;
    });
    _output = _capture(_process.stdout, _stdout, _outputDone);
    _errors = _capture(_process.stderr, _stderr, _errorsDone);
  }

  final Process _process;
  final _stdout = StringBuffer();
  final _stderr = StringBuffer();
  final _outputDone = Completer<void>();
  final _errorsDone = Completer<void>();
  late final StreamSubscription<String> _output;
  late final StreamSubscription<String> _errors;
  late final Future<int> exited;
  int? status;

  int get pid => _process.pid;

  void kill() {
    if (status == null) _process.kill(ProcessSignal.sigkill);
  }

  String get output => _stdout.toString();
  String get errors => _stderr.toString();

  static Future<TestProcess> start(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  }) async {
    final process = await Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: environment,
    );
    final child = TestProcess._(process);
    try {
      await process.stdin.close();
    } on Object {
      await child.close();
      rethrow;
    }
    return child;
  }

  StreamSubscription<String> _capture(
    Stream<List<int>> stream,
    StringBuffer sink,
    Completer<void> done,
  ) => stream
      .transform(const Utf8Decoder(allowMalformed: true))
      .listen(
        sink.write,
        onError: (Object error) => sink.writeln(error),
        onDone: done.complete,
      );

  Future<void> close() async {
    try {
      kill();
      await exited.timeout(const Duration(seconds: 10));
      await Future.wait([_outputDone.future, _errorsDone.future])
          .timeout(const Duration(seconds: 1), onTimeout: () => const []);
    } finally {
      await Future.wait([_output.cancel(), _errors.cancel()]);
    }
  }
}
