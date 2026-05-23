import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// iOS-only: LFLiveKit owns capture, preview (UiKitView), and RTMP — same as the native demo app.
class LFLiveIosCameraController {
  static const MethodChannel _channel = MethodChannel(
    'plugins.flutter.io/rtmp_publisher',
  );

  bool _initialized = false;
  bool get isInitialized => _initialized;

  Future<void> initialize({
    bool enableAudio = true,
    bool useBackCamera = true,
  }) async {
    if (!Platform.isIOS) {
      throw UnsupportedError('LFLiveIosCameraController is iOS-only');
    }
    await _channel.invokeMethod<void>('initializeLFLive', <String, dynamic>{
      'enableAudio': enableAudio,
      'useBackCamera': useBackCamera,
    });
    _initialized = true;
  }

  Future<void> dispose() async {
    if (!_initialized) return;
    await _channel.invokeMethod<void>('disposeLFLive');
    _initialized = false;
  }

  Future<void> startVideoStreaming(
    String url, {
    /// 0 = native adaptive bitrate for detected resolution tier.
    int bitrate = 0,
  }) async {
    await _channel.invokeMethod<void>('startLFLiveStreaming', <String, dynamic>{
      'url': url,
      'bitrate': bitrate,
    });
  }

  Future<void> stopVideoStreaming() async {
    await _channel.invokeMethod<void>('stopLFLiveStreaming');
  }

  Future<void> switchCamera() async {
    await _channel.invokeMethod<void>('switchLFLiveCamera');
  }

  Future<double> getMinZoomLevel() async {
    final value = await _channel.invokeMethod<num>('getLFLiveMinZoom');
    return value?.toDouble() ?? 1.0;
  }

  Future<double> getMaxZoomLevel() async {
    final value = await _channel.invokeMethod<num>('getLFLiveMaxZoom');
    return value?.toDouble() ?? 3.0;
  }

  Future<void> setZoomLevel(double zoom) async {
    await _channel.invokeMethod<void>('setLFLiveZoom', <String, dynamic>{
      'zoom': zoom,
    });
  }

  /// Switch capture/preview/stream between portrait and landscape (device rotation).
  Future<void> setStreamOrientation({required bool landscape}) async {
    if (!_initialized) return;
    await _channel.invokeMethod<void>(
      'setLFLiveStreamOrientation',
      <String, dynamic>{'landscape': landscape},
    );
  }

  /// Prevents native republish when the user rotates the device during live stream.
  Future<void> setStreamOrientationLock({required bool locked}) async {
    if (!_initialized) return;
    await _channel.invokeMethod<void>(
      'setLFLiveStreamOrientationLock',
      <String, dynamic>{'locked': locked},
    );
  }
}

/// Native OpenGL preview from LFLive (`session.preView`).
class LFLiveIosCameraPreview extends StatelessWidget {
  const LFLiveIosCameraPreview({super.key});

  @override
  Widget build(BuildContext context) {
    return const SizedBox.expand(
      child: UiKitView(
        viewType: 'rigatta-lflive-preview',
        layoutDirection: TextDirection.ltr,
        creationParamsCodec: StandardMessageCodec(),
      ),
    );
  }
}
