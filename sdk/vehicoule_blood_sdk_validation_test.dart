import 'dart:async';
import 'dart:ffi';

import 'vehicoule_blood_sdk.dart';

Future<void> _expectOpenArgumentError({
  required String name,
  required Object? invalidValue,
  required Future<VehicouleBloodSdk> Function() open,
}) async {
  try {
    final sdk = await open();
    await sdk.close();
  } on ArgumentError catch (error) {
    if (error.name != name ||
        error.invalidValue != invalidValue ||
        error.message != 'must be positive') {
      throw StateError('Unexpected ArgumentError for $name: $error');
    }
    return;
  }
  throw StateError('Expected ArgumentError for $name ($invalidValue)');
}

Future<void> _verifyNativeCleanup(DynamicLibrary lib) async {
  final stop = lib.lookupFunction<Int32 Function(), int Function()>('vca_stop');
  const validSessionId = 9101;

  Future<void> expectStopped(Future<void> Function() check) async {
    try {
      await check();
    } finally {
      final code = stop();
      if (code == 0) {
        throw StateError('Invalid open left the native owner running');
      }
      if (code != 7) {
        throw StateError('Unexpected vca_stop status: $code');
      }
    }
  }

  for (final sessionId in <int>[0, -1]) {
    await expectStopped(
      () => _expectOpenArgumentError(
        name: 'sessionId',
        invalidValue: sessionId,
        open: () =>
            VehicouleBloodSdk.open(ownerLibrary: lib, sessionId: sessionId),
      ),
    );
  }
  for (final timeout in <Duration>[
    Duration.zero,
    const Duration(microseconds: -1),
  ]) {
    await expectStopped(
      () => _expectOpenArgumentError(
        name: 'timeout',
        invalidValue: timeout,
        open: () => VehicouleBloodSdk.open(
          ownerLibrary: lib,
          sessionId: validSessionId,
          timeout: timeout,
        ),
      ),
    );
  }
  print('PASS SDK native validation: no invalid open started the owner');
}

Future<void> _verifyValidationBeforeNativeLookup() async {
  final lib = DynamicLibrary.process();
  for (final sessionId in <int>[0, -1]) {
    await _expectOpenArgumentError(
      name: 'sessionId',
      invalidValue: sessionId,
      open: () =>
          VehicouleBloodSdk.open(ownerLibrary: lib, sessionId: sessionId),
    );
  }
  for (final timeout in <Duration>[
    Duration.zero,
    const Duration(microseconds: -1),
  ]) {
    await _expectOpenArgumentError(
      name: 'timeout',
      invalidValue: timeout,
      open: () => VehicouleBloodSdk.open(
        ownerLibrary: lib,
        sessionId: 1,
        timeout: timeout,
      ),
    );
  }
}

Future<void> main(List<String> args) async {
  if (args.length > 1) {
    throw ArgumentError(
      'Usage: dart sdk/vehicoule_blood_sdk_validation_test.dart [owner-library]',
    );
  }
  if (args.isNotEmpty) {
    await _verifyNativeCleanup(DynamicLibrary.open(args.single));
  }
  await _verifyValidationBeforeNativeLookup();
  print(
    'PASS SDK validation: nonpositive arguments rejected before native lookup',
  );
}
