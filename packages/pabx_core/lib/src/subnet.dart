import 'dart:io';

/// An IPv4 or IPv6 network in CIDR notation (`52.112.0.0/14`). A bare
/// address is a single-host network.
final class IpSubnet {
  IpSubnet._(this.network, this.prefixLength, this._text);

  factory IpSubnet.parse(String text) {
    final slash = text.indexOf('/');
    final address = InternetAddress.tryParse(
      slash < 0 ? text.trim() : text.substring(0, slash).trim(),
    );
    if (address == null) throw FormatException('invalid subnet', text);
    final bits = address.rawAddress.length * 8;
    final prefix =
        slash < 0 ? bits : int.tryParse(text.substring(slash + 1).trim());
    if (prefix == null || prefix < 0 || prefix > bits) {
      throw FormatException('invalid subnet prefix length', text);
    }
    return IpSubnet._(address, prefix, text.trim());
  }

  final InternetAddress network;
  final int prefixLength;
  final String _text;

  bool contains(InternetAddress address) {
    final a = address.rawAddress;
    final n = network.rawAddress;
    if (a.length != n.length) return false;
    var bits = prefixLength;
    for (var i = 0; i < n.length && bits > 0; i++, bits -= 8) {
      final mask = bits >= 8 ? 0xff : (0xff << (8 - bits)) & 0xff;
      if (a[i] & mask != n[i] & mask) return false;
    }
    return true;
  }

  @override
  String toString() => _text;
}
