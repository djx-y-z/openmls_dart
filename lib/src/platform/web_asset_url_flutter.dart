// Flutter's web SDK has dart:ui_web; the analyzer of a package without a
// Flutter dependency does not, hence the ignore. Measured: `analyze
// --fatal-infos`, `doc` and a non-Flutter `dart compile js` stay clean.
// ignore_for_file: uri_does_not_exist
import 'dart:ui_web' as ui_web;

/// Asks Flutter where it serves the asset [key]: the asset base applied and,
/// under `flutter build web --web-content-hash` (Flutter 3.50 and later), the
/// file's hashed name, which nothing outside the asset manager can know.
String webAssetUrl(String key) => ui_web.assetManager.getAssetUrl(key);
