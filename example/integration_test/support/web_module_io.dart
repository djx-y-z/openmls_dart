import 'dart:typed_data';

Never _none() => throw UnsupportedError('There is no WASM module here.');

Object get moduleOnWindow => _none();

List<String> get freeingFunctions => _none();

void callByName(String function, int address) => _none();

void free(String function, int address) => _none();

String get channelOfCalls => _none();

Future<void> hangNextDownload(String end) => _none();

Future<void> loadModuleAgain() => _none();

Future<Uint8List> moduleMemory() => _none();
