import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../theme/app_themes.dart';

class RecentConnection {
  final String ipAddress;
  final String deviceName;
  final String platform;
  final int screenPort;
  final int controlPort;
  final DateTime lastUsed;

  const RecentConnection({
    required this.ipAddress,
    required this.deviceName,
    required this.platform,
    required this.screenPort,
    required this.controlPort,
    required this.lastUsed,
  });

  Map<String, Object?> toJson() => {
    'ipAddress': ipAddress,
    'deviceName': deviceName,
    'platform': platform,
    'screenPort': screenPort,
    'controlPort': controlPort,
    'lastUsed': lastUsed.toIso8601String(),
  };

  factory RecentConnection.fromJson(Map<String, dynamic> json) => RecentConnection(
    ipAddress: json['ipAddress'] as String,
    deviceName: json['deviceName'] as String,
    platform: json['platform'] as String? ?? 'unknown',
    screenPort: json['screenPort'] as int,
    controlPort: json['controlPort'] as int,
    lastUsed: DateTime.parse(json['lastUsed'] as String),
  );
}

/// Holds and persists user preferences: theme + connection defaults.
/// Mirrors the "Settings & Preferences" screen in the TouchBridge README:
/// - Color theme
/// - Default Server Host (pre-fills Client Mode IP field)
/// - Screen Port (default 8080)
/// - Control Port (default 9999)
class SettingsService extends ChangeNotifier {
  static const _kTheme = 'theme_id';
  static const _kDefaultHost = 'default_host';
  static const _kScreenPort = 'screen_port';
  static const _kControlPort = 'control_port';
  static const _kPairPort = 'pair_port';
  static const _kLabel = 'device_label';
  static const _kVideoCodec = 'video_codec';
  static const _kAudioSource = 'audio_source';
  static const _kPlayRemoteAudio = 'play_remote_audio';
  static const _kRecentConnections = 'recent_connections';

  AppThemeId themeId = AppThemeId.matrix; // Matrix is the default theme
  String defaultHost = '';
  int screenPort = 8080;
  int controlPort = 9999;
  int pairPort = 9997; // pairing/handshake port, matches server.py's default
  String deviceLabel = ''; // friendly name shown to hosts you pair with

  /// Video codec used when this device HOSTS a session: 'h264' (default) or
  /// 'jpeg'. Viewing needs no setting — the codec is detected per frame.
  String videoCodec = 'h264';

  /// Sound shared when this device HOSTS: 'off' (default) | 'system' | 'mic'.
  String audioSource = 'off';

  /// When VIEWING, play the host's shared audio (can still be muted on the viewer screen).
  bool playRemoteAudio = true;
  List<RecentConnection> recentConnections = const [];

  SharedPreferences? _prefs;

  Future<void> load() async {
    _prefs = await SharedPreferences.getInstance();
    final storedTheme = _prefs!.getString(_kTheme);
    if (storedTheme != null) {
      themeId = AppThemeId.values.firstWhere(
            (e) => e.name == storedTheme,
        orElse: () => AppThemeId.matrix,
      );
    }
    defaultHost = _prefs!.getString(_kDefaultHost) ?? '';
    screenPort = _prefs!.getInt(_kScreenPort) ?? 8080;
    controlPort = _prefs!.getInt(_kControlPort) ?? 9999;
    pairPort = _prefs!.getInt(_kPairPort) ?? 9997;
    deviceLabel = _prefs!.getString(_kLabel) ?? '';
    final codec = _prefs!.getString(_kVideoCodec);
    videoCodec = (codec == 'jpeg') ? 'jpeg' : 'h264';
    final audio = _prefs!.getString(_kAudioSource);
    audioSource = (audio == 'mic' || audio == 'system') ? audio! : 'off';
    playRemoteAudio = _prefs!.getBool(_kPlayRemoteAudio) ?? true;
    recentConnections = _readRecentConnections(_prefs!.getString(_kRecentConnections));
    notifyListeners();
  }

  List<RecentConnection> _readRecentConnections(String? value) {
    if (value == null || value.isEmpty) return const [];
    try {
      final decoded = jsonDecode(value) as List<dynamic>;
      return decoded
          .whereType<Map<String, dynamic>>()
          .map(RecentConnection.fromJson)
          .take(10)
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  Future<void> recordRecentConnection({
    required String ipAddress,
    required int screenPort,
    required int controlPort,
  }) async {
    final normalized = ipAddress.trim();
    if (normalized.isEmpty) return;
    recentConnections = [
      RecentConnection(
        ipAddress: normalized,
        deviceName: normalized,
        platform: 'unknown',
        screenPort: screenPort,
        controlPort: controlPort,
        lastUsed: DateTime.now(),
      ),
      ...recentConnections.where((entry) => entry.ipAddress != normalized),
    ].take(10).toList(growable: false);
    await _prefs?.setString(
      _kRecentConnections,
      jsonEncode(recentConnections.map((entry) => entry.toJson()).toList()),
    );
    notifyListeners();
  }

  Future<void> removeRecentConnection(String ipAddress) async {
    recentConnections = recentConnections
        .where((entry) => entry.ipAddress != ipAddress)
        .toList(growable: false);
    await _persistRecentConnections();
  }

  Future<void> clearRecentConnections() async {
    recentConnections = const [];
    await _persistRecentConnections();
  }

  Future<void> _persistRecentConnections() async {
    await _prefs?.setString(
      _kRecentConnections,
      jsonEncode(recentConnections.map((entry) => entry.toJson()).toList()),
    );
    notifyListeners();
  }

  AppThemeDef get currentTheme => AppThemes.byId(themeId);

  Future<void> setTheme(AppThemeId id) async {
    themeId = id;
    await _prefs?.setString(_kTheme, id.name);
    notifyListeners();
  }

  Future<void> setDefaultHost(String host) async {
    defaultHost = host;
    await _prefs?.setString(_kDefaultHost, host);
    notifyListeners();
  }

  Future<void> setScreenPort(int port) async {
    screenPort = port;
    await _prefs?.setInt(_kScreenPort, port);
    notifyListeners();
  }

  Future<void> setControlPort(int port) async {
    controlPort = port;
    await _prefs?.setInt(_kControlPort, port);
    notifyListeners();
  }

  Future<void> setPairPort(int port) async {
    pairPort = port;
    await _prefs?.setInt(_kPairPort, port);
    notifyListeners();
  }

  Future<void> setDeviceLabel(String label) async {
    deviceLabel = label;
    await _prefs?.setString(_kLabel, label);
    notifyListeners();
  }

  Future<void> setVideoCodec(String codec) async {
    videoCodec = codec == 'jpeg' ? 'jpeg' : 'h264';
    await _prefs?.setString(_kVideoCodec, videoCodec);
    notifyListeners();
  }

  Future<void> setAudioSource(String source) async {
    audioSource = (source == 'mic' || source == 'system') ? source : 'off';
    await _prefs?.setString(_kAudioSource, audioSource);
    notifyListeners();
  }

  Future<void> setPlayRemoteAudio(bool value) async {
    playRemoteAudio = value;
    await _prefs?.setBool(_kPlayRemoteAudio, value);
    notifyListeners();
  }
}
