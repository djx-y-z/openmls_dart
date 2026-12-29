import 'dart:typed_data';

Never _none() => throw UnsupportedError('There is no WASM module here.');

List<String> freeingFunctions() => _none();

void callByName(String function, int address) => _none();

Future<Uint8List> moduleMemory() => _none();
