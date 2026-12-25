import 'dart:io';

import 'shell_path.dart';

void main() {
  final temporary = Directory.systemTemp.createTempSync('shell-path-test-');
  try {
    _selectsStablePrivatePath(temporary);
    _preservesExistingCheckpoint(temporary);
    _rejectsInvalidInputs(temporary);
    _rejectsSymlinkDirectory(temporary);
    _rejectsSymlinkFile(temporary);
    _rejectsSymlinkSupportDirectory(temporary);
    _rejectsUnexpectedFileTypes(temporary);
    print('PASS shell path selection, privacy and symlink refusal');
  } finally {
    temporary.deleteSync(recursive: true);
  }
}

void _selectsStablePrivatePath(Directory temporary) {
  final support = _caseDirectory(temporary, 'stable');
  final path = selectShellPath(support.path, 'debug');
  final directoryPath = '${support.path}/debug';
  _check(
    path == '$directoryPath/$shellCheckpointFileName',
    'stable checkpoint path',
  );
  _check(Directory(directoryPath).existsSync(), 'private directory created');
  _check(!File(path).existsSync(), 'missing database is not initialized');
  _check(
    selectShellPath(support.path, 'debug') == path,
    'selection is stable across calls',
  );
  _check(support.listSync().length == 1, 'no temporary directory remains');
  if (!Platform.isWindows) {
    final mode = FileStat.statSync(directoryPath).mode & 0x1ff; // 0777
    _check(mode == 0x1c0, 'directory is owner-only'); // 0700
  }

  final dotted = selectShellPath(support.path, 'org.vehicoule.debug');
  _check(
    dotted == '${support.path}/org.vehicoule.debug/$shellCheckpointFileName',
    'portable dotted namespace',
  );
}

void _preservesExistingCheckpoint(Directory temporary) {
  final support = _caseDirectory(temporary, 'existing');
  final path = selectShellPath(support.path, 'debug');
  File(path).writeAsStringSync('keep this checkpoint');
  _check(
    selectShellPath(support.path, 'debug') == path,
    'existing checkpoint path remains stable',
  );
  _check(
    File(path).readAsStringSync() == 'keep this checkpoint',
    'existing database is preserved',
  );
}

void _rejectsInvalidInputs(Directory temporary) {
  final support = _caseDirectory(temporary, 'invalid');
  for (final path in [
    '',
    'relative/path',
    '${support.path}/missing',
    '${support.path}/../outside',
  ]) {
    _rejects(
      () => selectShellPath(path, 'debug'),
      'invalid application support directory "$path"',
    );
  }
  final regularFile = File('${support.path}/host-file');
  regularFile.writeAsStringSync('host');
  _rejects(
    () => selectShellPath(regularFile.path, 'debug'),
    'regular file as application support directory',
  );
  for (final namespace in [
    '',
    '.',
    '..',
    'debug/other',
    r'debug\other',
    '/absolute',
    'has space',
    'debug\u0000other',
    List.filled(129, 'a').join(),
  ]) {
    _rejects(
      () => selectShellPath(support.path, namespace),
      'invalid debug namespace "$namespace"',
    );
  }
}

void _rejectsSymlinkDirectory(Directory temporary) {
  final support = _caseDirectory(temporary, 'directory-link');
  final outside = _caseDirectory(temporary, 'directory-link-target');
  final outsideCheckpoint = File('${outside.path}/$shellCheckpointFileName');
  outsideCheckpoint.writeAsStringSync('outside data');
  final link = Link('${support.path}/debug');
  link.createSync(outside.path);

  _rejects(
    () => selectShellPath(support.path, 'debug'),
    'symbolic-link checkpoint directory',
  );
  _check(
    FileSystemEntity.typeSync(link.path, followLinks: false) ==
        FileSystemEntityType.link,
    'directory link is not replaced',
  );
  _check(
    outsideCheckpoint.readAsStringSync() == 'outside data',
    'directory link target is untouched',
  );
}

void _rejectsSymlinkFile(Directory temporary) {
  final support = _caseDirectory(temporary, 'file-link');
  final path = selectShellPath(support.path, 'debug');
  final outside = File('${temporary.path}/outside-checkpoint');
  outside.writeAsStringSync('outside data');
  Link(path).createSync(outside.path);

  _rejects(
    () => selectShellPath(support.path, 'debug'),
    'symbolic-link checkpoint file',
  );
  _check(
    FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.link,
    'file link is not replaced',
  );
  _check(
    outside.readAsStringSync() == 'outside data',
    'file link target is untouched',
  );
}

void _rejectsSymlinkSupportDirectory(Directory temporary) {
  final actual = _caseDirectory(temporary, 'support-link-target');
  final link = Link('${temporary.path}/support-link');
  link.createSync(actual.path);

  _rejects(
    () => selectShellPath(link.path, 'debug'),
    'symbolic-link application support directory',
  );
  _check(
    !Directory('${actual.path}/debug').existsSync(),
    'support link target is not used',
  );
}

void _rejectsUnexpectedFileTypes(Directory temporary) {
  final support = _caseDirectory(temporary, 'unexpected');
  final path = selectShellPath(support.path, 'debug');
  Directory(path).createSync();
  _rejects(
    () => selectShellPath(support.path, 'debug'),
    'directory at checkpoint file path',
  );
  _check(Directory(path).existsSync(), 'unexpected directory is preserved');

  final insecureSupport = _caseDirectory(temporary, 'insecure');
  Directory('${insecureSupport.path}/debug').createSync();
  _rejects(
    () => selectShellPath(insecureSupport.path, 'debug'),
    'non-private existing checkpoint directory',
  );
}

Directory _caseDirectory(Directory temporary, String name) {
  final directory = Directory('${temporary.path}/$name');
  directory.createSync();
  return directory;
}

void _rejects(void Function() action, String label) {
  try {
    action();
  } on ArgumentError {
    return;
  } on FileSystemException {
    return;
  } catch (error) {
    throw StateError('$label threw ${error.runtimeType}: $error');
  }
  throw StateError('$label was accepted');
}

void _check(bool condition, String label) {
  if (!condition) throw StateError('check failed: $label');
}
