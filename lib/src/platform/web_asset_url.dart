/// Where Flutter serves one of this package's web assets.
library;

export 'web_asset_url_stub.dart'
    if (dart.library.ui_web) 'web_asset_url_flutter.dart';
