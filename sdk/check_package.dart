import 'dart:io';
import 'dart:isolate';

Future<void> main(List<String> args) async {
  for (final name in [
    'client',
    'wire',
    'owner',
    'lifecycle',
    'shell_path',
    'provider_client',
    'vehicoule_blood_sdk',
  ]) {
    final resolved = await Isolate.resolvePackageUri(
      Uri.parse('package:vehicoule_blood_sdk/$name.dart'),
    );
    final source = File('${args.single}/lib/$name.dart');
    if (resolved == null ||
        !FileSystemEntity.identicalSync(source.path, resolved.toFilePath())) {
      throw StateError(
        'Flutter resolves $name to $resolved instead of ${source.path}',
      );
    }
  }
  print('Flutter resolves the local Blood SDK package.');
}
