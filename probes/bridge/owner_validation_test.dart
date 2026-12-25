import 'dart:ffi';

import 'owner.dart';

void _expectInvalidSession(DynamicLibrary lib, int session) {
  try {
    WireOwner(lib, session);
  } on ArgumentError catch (error) {
    if (error.name != 'session' ||
        error.invalidValue != session ||
        error.message != 'must be positive') {
      throw StateError('Unexpected ArgumentError for session $session: $error');
    }
    return;
  }
  throw StateError('Session $session was accepted');
}

void main() {
  // Validation must happen before the owner looks up any native symbols.
  final lib = DynamicLibrary.process();
  for (final session in <int>[0, -1]) {
    _expectInvalidSession(lib, session);
  }
  print(
    'PASS owner validation: nonpositive sessions rejected before native lookup',
  );
}
