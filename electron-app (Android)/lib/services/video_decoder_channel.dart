import 'dart:typed_data';
import 'package:flutter/services.dart';

/// Hardware H.264 decoding for viewing another device's screen.
///
/// Wraps the native VideoDecoderPlugin (android/.../VideoDecoderPlugin.kt):
/// encoded Annex-B access units go in, and a MediaCodec decoder renders them
/// straight into a Flutter texture, shown with `Texture(textureId: id)`.
/// Decoded pixels never pass through Dart.
class NativeVideoDecoder {
  static const _channel = MethodChannel('touchbridge/video_decoder');

  int? textureId;
  int width = 0;
  int height = 0;

  /// (Re)creates the decoder for a stream of [w] x [h]. Returns the texture
  /// id, or null if this device can't decode H.264 into a texture.
  Future<int?> start(int w, int h) async {
    try {
      final id = await _channel.invokeMethod<int>('start', {'width': w, 'height': h});
      textureId = id;
      width = w;
      height = h;
      return id;
    } catch (_) {
      textureId = null;
      return null;
    }
  }

  /// 1 = accepted, 0 = dropped (decoder is waiting for a keyframe), -1 =
  /// decoder is dead and must be started again.
  Future<int> queue(Uint8List data, bool isKey) async {
    try {
      return await _channel.invokeMethod<int>('queue', {'data': data, 'key': isKey}) ?? -1;
    } catch (_) {
      return -1;
    }
  }

  Future<void> release() async {
    textureId = null;
    try {
      await _channel.invokeMethod('release');
    } catch (_) {}
  }
}
