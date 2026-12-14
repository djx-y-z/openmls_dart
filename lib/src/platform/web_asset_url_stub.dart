/// Outside Flutter there is no asset manager to ask: the path Flutter uses
/// when no content hash or asset base applies.
String webAssetUrl(String key) => 'assets/$key';
