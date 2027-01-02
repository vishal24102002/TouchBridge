import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'security_service.dart' show configDir;

/// Keeps an Android host registered with the TouchBridge TCP relay.
/// The relay only forwards bytes; TLS still terminates on the Android host.
class RelayAgent {
  Socket? _registration;
  Future<void>? _runFuture;
  bool _stopping = false;

  Future<void> start({
    required String deviceId,
    required String relayAddress,
  }) async {
    await stop();
    _stopping = false;

    final uri = Uri.parse('tcp://$relayAddress');
    if (uri.host.isEmpty || uri.port == 0) {
      throw FormatException('Relay address must be host:port');
    }

    final secretFile = File('${(await configDir()).path}/relay_secret');
    String secret;
    if (await secretFile.exists()) {
      secret = (await secretFile.readAsString()).trim();
      if (secret.length < 32) {
        throw StateError('Stored relay secret is invalid');
      }
    } else {
      final random = Random.secure();
      secret = List.generate(
        24,
            (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      await secretFile.writeAsString(secret, flush: true);
    }

    _runFuture = _run(uri.host, uri.port, deviceId, secret);
  }

  Future<void> _run(String host, int port, String deviceId, String secret) async {
    while (!_stopping) {
      try {
        final socket = await Socket.connect(
          host,
          port,
          timeout: const Duration(seconds: 8),
        );
        _registration = socket;
        socket.write('HOST $deviceId $secret\n');
        await socket.flush();

        final disconnected = Completer<void>();
        final lineBuffer = StringBuffer();
        socket.listen(
              (bytes) {
            lineBuffer.write(utf8.decode(bytes, allowMalformed: true));
            var text = lineBuffer.toString();
            var newline = text.indexOf('\n');
            while (newline >= 0) {
              final line = text.substring(0, newline).trim();
              text = text.substring(newline + 1);
              final parts = line.split(RegExp(r'\s+'));
              if (parts.length == 3 && parts[0] == 'OPEN') {
                final localPort = int.tryParse(parts[2]);
                if (localPort != null &&
                    const {9997, 8080, 9999}.contains(localPort)) {
                  unawaited(_serve(host, port, parts[1], localPort));
                }
              }
              // PING is the relay keepalive. No reply is required.
              newline = text.indexOf('\n');
            }
            lineBuffer
              ..clear()
              ..write(text);
          },
          onError: (Object _) {
            if (!disconnected.isCompleted) disconnected.complete();
          },
          onDone: () {
            if (!disconnected.isCompleted) disconnected.complete();
          },
          cancelOnError: true,
        );
        await disconnected.future;
      } catch (_) {
        // Retry below; the local TLS servers remain available.
      } finally {
        _registration?.destroy();
        _registration = null;
      }

      if (!_stopping) {
        await Future<void>.delayed(const Duration(seconds: 3));
      }
    }
  }

  Future<void> _serve(
      String relayHost,
      int relayPort,
      String connectionId,
      int localPort,
      ) async {
    Socket? local;
    Socket? relay;
    try {
      local = await Socket.connect(
        InternetAddress.loopbackIPv4,
        localPort,
        timeout: const Duration(seconds: 8),
      );
      relay = await Socket.connect(
        relayHost,
        relayPort,
        timeout: const Duration(seconds: 8),
      );
      relay.write('DATA $connectionId\n');
      await relay.flush();
      await Future.wait([_pipe(local, relay), _pipe(relay, local)]);
    } catch (_) {
      // The relay's JOIN handler expires this request if forwarding fails.
    } finally {
      local?.destroy();
      relay?.destroy();
    }
  }

  Future<void> _pipe(Socket source, Socket destination) async {
    try {
      // addStream waits for the destination, so a slow uplink slows the
      // sender (which then drops frames) instead of buffering without limit.
      await destination.addStream(source);
      await destination.flush();
    } catch (_) {
      // Closing either direction ends the paired relay connection.
    } finally {
      destination.destroy();
    }
  }

  Future<void> stop() async {
    _stopping = true;
    _registration?.destroy();
    _registration = null;
    await _runFuture;
    _runFuture = null;
  }
}