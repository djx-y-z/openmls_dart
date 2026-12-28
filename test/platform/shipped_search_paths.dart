// Prints where `Openmls.init` looks for the library named by the argument, one
// path a line, and then what it opens after those. native_asset_search_paths_test.dart
// runs it, once compiled as a program that is shipped and once not.
import 'package:openmls/src/platform/platform_io.dart';

void main(List<String> args) => [
  ...nativeAssetSearchPaths(args.single),
  'then ${shippedLibraryPath('x') ?? 'the default loader'}',
  // ignore: avoid_print
].forEach(print);
