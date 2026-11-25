import 'dart:collection';
import 'dart:io';

/// Sends datagrams in order without losing the ones the socket can't take
/// yet.
///
/// [RawDatagramSocket.send] returns 0 when the socket can't accept a
/// datagram right now, and the datagram is then not sent. On Windows that
/// happens for most back-to-back sends. Such datagrams wait here and go
/// out when the socket reports [RawSocketEvent.write]; route that event to
/// [flush]. Media goes stale, so at most [maxQueued] datagrams wait; the
/// oldest are dropped beyond that.
final class UdpSendQueue {
  UdpSendQueue(this.socket, {this.maxQueued = 50});

  final RawDatagramSocket socket;
  final int maxQueued;

  final Queue<(List<int>, InternetAddress, int)> _queue = Queue();

  /// Datagrams dropped because the queue was full or the send failed.
  int dropped = 0;

  int get pending => _queue.length;

  void send(List<int> data, InternetAddress address, int port) {
    // Fast path: nothing waiting, and the socket takes it (always on
    // Linux, rarely on Windows).
    if (_queue.isEmpty) {
      try {
        if (socket.send(data, address, port) > 0) return;
      } on SocketException {
        dropped++;
        return;
      }
      socket.writeEventsEnabled = true;
      _queue.add((data, address, port));
      return;
    }
    _queue.add((data, address, port));
    if (_queue.length > maxQueued) {
      _queue.removeFirst();
      dropped++;
    }
  }

  /// Sends as many queued datagrams as the socket accepts.
  void flush() {
    while (_queue.isNotEmpty) {
      final (data, address, port) = _queue.first;
      final int written;
      try {
        written = socket.send(data, address, port);
      } on SocketException {
        _queue.removeFirst();
        dropped++;
        continue;
      }
      if (written == 0) {
        socket.writeEventsEnabled = true;
        return;
      }
      _queue.removeFirst();
    }
  }

  void clear() => _queue.clear();
}
