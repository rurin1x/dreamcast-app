/// A device on the local network that can play a stream while the phone acts as
/// the source. Discovery currently reports Chromecast/Google TV devices: they
/// expose the Google Cast receiver on port 8009 and need no app installed.
final class CastTarget {
  const CastTarget({
    required this.id,
    required this.name,
    required this.host,
    required this.model,
  });

  /// Stable identifier (the device UDN when the device reports one).
  final String id;

  /// Name shown to the user, e.g. «Комната».
  final String name;

  /// IPv4 address of the device on the local network.
  final String host;

  /// Hardware model reported by the device, e.g. `Chromecast`.
  final String? model;

  @override
  bool operator ==(Object other) => other is CastTarget && other.id == id;

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() => 'CastTarget($name, $host)';
}
