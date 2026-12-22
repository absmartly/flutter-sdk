import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('an app can implement Context but not extend it', () async {
    final directory = Directory.systemTemp.createTempSync('absmartly_surface');
    addTearDown(() => directory.deleteSync(recursive: true));
    Future<ProcessResult> compile(String declaration) {
      final file = File('${directory.path}/app.dart')..writeAsStringSync('''
import 'package:absmartly_dart/absmartly_dart.dart';
$declaration
void main() => print(App);
''');
      return Process.run(Platform.resolvedExecutable, [
        'compile',
        'kernel',
        '--packages=${File('.dart_tool/package_config.json').absolute.path}',
        '-o',
        '${directory.path}/app.dill',
        file.path
      ]);
    }

    final implementing = await compile('class App implements Context { '
        'dynamic noSuchMethod(Invocation i) => null; }');
    expect(implementing.exitCode, 0, reason: '${implementing.stderr}');
    final extending = await compile('class App extends Context {}');
    expect(extending.exitCode, isNot(0));
    expect('${extending.stdout}${extending.stderr}', contains("'Context'"));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
