import 'dart:typed_data';
import 'dart:ui' as ui;
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/audio_player_channel.dart';
import '../services/device_info_service.dart';
import '../services/h264_decoder_channel.dart';
import '../services/network_service.dart';
import '../services/security_service.dart' show ChatMessage;
import '../services/settings_service.dart';
import '../widgets/common.dart';

enum _ConnectBy { ip, id }

class ClientScreen extends StatefulWidget {
  final String? initialHost;
  final int? initialScreenPort;
  final int? initialControlPort;

  const ClientScreen({
    super.key,
    this.initialHost,
    this.initialScreenPort,
    this.initialControlPort,
  });

  @override
  State<ClientScreen> createState() => _ClientScreenState();
}

class _ClientScreenState extends State<ClientScreen> with WidgetsBindingObserver {
  bool _wasPaused = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _wasPaused = true;
      _session.screen.paused = true;
    } else if (state == AppLifecycleState.resumed && _wasPaused) {
      _wasPaused = false;
      if (_connected) _session.resume();
    }
  }

  late final TextEditingController _hostController;
  late final TextEditingController _idController;
  late final TextEditingController _passwordController;
  late final TextEditingController _labelController;
  final RemoteSession _session = RemoteSession();
  final _relayController = TextEditingController();

  _ConnectBy _connectBy = _ConnectBy.ip;
  bool _resolving = false;
  bool _pairing = false;
  bool _connected = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _session.screen.connectionState.listen((state) {
      // The stream gave up: leave the remote view.
      if (state.name == 'disconnected' && mounted && _connected) {
        _disconnect();
        setState(() => _error = 'The host stopped sharing or is unreachable');
      }
    });
    SharedPreferences.getInstance().then((prefs) {
      if (mounted) _relayController.text = prefs.getString('relay_address') ?? '';
    });
    final settings = context.read<SettingsService>();
    _hostController = TextEditingController(text: widget.initialHost ?? settings.defaultHost);
    _idController = TextEditingController();
    _passwordController = TextEditingController();
    _labelController = TextEditingController(
      text: settings.deviceLabel,
    );
    // First run: name this device after the phone itself (e.g. "samsung SM-S911B")
    // so the host's Connected Devices list shows a real name, not just an IP.
    if (settings.deviceLabel.isEmpty) {
      DeviceInfoService().getHostname().then((name) {
        if (mounted && _labelController.text.isEmpty) _labelController.text = name;
      });
    }
  }

  Future<void> _connect(SettingsService settings) async {
    setState(() {
      _error = null;
    });

    String host;
    if (_connectBy == _ConnectBy.id) {
      final id = _idController.text.trim();
      if (id.length != 9) {
        setState(() => _error = 'Enter the 9-digit Device ID');
        return;
      }
      setState(() => _resolving = true);
      final resolved = await RemoteSession.resolveDeviceId(id);
      setState(() => _resolving = false);
      if (resolved == null) {
        setState(() => _error = 'Could not find that device on this network');
        return;
      }
      host = resolved;
    } else {
      host = _hostController.text.trim();
      if (host.isEmpty) {
        setState(() => _error = 'Enter the server IP address');
        return;
      }
    }

    final password = _passwordController.text;
    if (password.isEmpty) {
      setState(() => _error = 'Enter the host\'s password');
      return;
    }
    final label = _labelController.text.trim().isEmpty ? await DeviceInfoService().getHostname() : _labelController.text.trim();
    await settings.setDeviceLabel(label);

    setState(() => _pairing = true);
    try {
      final screenPort = widget.initialScreenPort ?? settings.screenPort;
      final controlPort = widget.initialControlPort ?? settings.controlPort;
      await _session.connect(
        host,
        screenPort,
        controlPort,
        settings.pairPort,
        password,
        label,
      );
      if (!mounted) return;
      try {
        await settings.recordRecentConnection(
          ipAddress: host,
          screenPort: screenPort,
          controlPort: controlPort,
        );
      } catch (_) {
        // A local history write should not turn a successful connection into a failure.
      }
      setState(() {
        _pairing = false;
        _connected = true;
      });
    } on PairingDeniedException catch (e) {
      if (!mounted) return;
      setState(() {
        _pairing = false;
        _error = switch (e.reason) {
          'bad_password' => 'Wrong password',
          'host_declined_or_timeout' => 'The host denied the request, or it timed out',
          _ => 'Pairing failed (${e.reason})',
        };
      });
    } on CertificateChangedException catch (e) {
      if (!mounted) return;
      setState(() => _pairing = false);
      final trustAnyway = await _showCertMismatchDialog(host);
      if (trustAnyway == true) {
        await CertPinStore.clear(host);
        _connect(settings);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _pairing = false;
        _error = 'Could not connect: $e';
      });
    }
  }

  Future<bool?> _showCertMismatchDialog(String host) {
    return showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Host identity changed'),
        content: Text(
          'The security certificate for $host does not match the one seen last time. '
              'This can happen if the host reinstalled TouchBridge — or it could mean someone '
              'else is impersonating it on this network.\n\nOnly continue if you\'re sure.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Trust anyway', style: TextStyle(color: Colors.redAccent)),
          ),
        ],
      ),
    );
  }

  void _disconnect() {
    _session.disconnect();
    setState(() => _connected = false);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _session.dispose();
    _hostController.dispose();
    _idController.dispose();
    _passwordController.dispose();
    _labelController.dispose();
    _relayController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_connected) {
      return _RemoteView(session: _session, onDisconnect: _disconnect);
    }

    final settings = context.watch<SettingsService>();
    final theme = settings.currentTheme;
    final busy = _resolving || _pairing;

    return Scaffold(
      appBar: buildSubAppBar(context, plainPart: 'Client', accentPart: 'Mode'),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          children: [
            // Segmented IP-vs-ID toggle — stacked full-width beats a
            // cramped two-tab row on narrow phones.
            Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.15)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: _SegmentButton(
                      label: 'By IP Address',
                      selected: _connectBy == _ConnectBy.ip,
                      color: theme.accent,
                      onTap: () => setState(() => _connectBy = _ConnectBy.ip),
                    ),
                  ),
                  Expanded(
                    child: _SegmentButton(
                      label: 'By Device ID',
                      selected: _connectBy == _ConnectBy.id,
                      color: theme.accent,
                      onTap: () => setState(() => _connectBy = _ConnectBy.id),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),

            OutlinedPanel(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  KickerLabel(_connectBy == _ConnectBy.ip ? 'Server Address' : 'Device ID'),
                  const SizedBox(height: 10),
                  if (_connectBy == _ConnectBy.ip)
                    TextField(
                      controller: _hostController,
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 20),
                      decoration: const InputDecoration(
                        hintText: '192.168.1.100',
                        isDense: true,
                        contentPadding: EdgeInsets.symmetric(vertical: 16, horizontal: 14),
                      ),
                    )
                  else
                    TextField(
                      controller: _idController,
                      keyboardType: TextInputType.number,
                      maxLength: 9,
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 22, letterSpacing: 2),
                      decoration: const InputDecoration(
                        hintText: '123 456 789',
                        counterText: '',
                        isDense: true,
                        contentPadding: EdgeInsets.symmetric(vertical: 16, horizontal: 14),
                      ),
                    ),
                  const SizedBox(height: 4),
                  if (_connectBy == _ConnectBy.id)
                    TextField(
                      controller: _relayController,
                      decoration: const InputDecoration(
                        labelText: 'Relay server (for other networks)',
                        hintText: 'relay.example.com:9000',
                      ),
                      onChanged: (v) async =>
                          (await SharedPreferences.getInstance()).setString('relay_address', v.trim()),
                    ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(child: _PortChip(label: 'Screen', value: '${settings.screenPort}')),
                      const SizedBox(width: 12),
                      Expanded(child: _PortChip(label: 'Control', value: '${settings.controlPort}')),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),

            OutlinedPanel(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const KickerLabel('Host Password'),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _passwordController,
                    obscureText: true,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 18),
                    decoration: const InputDecoration(
                      hintText: 'Password shown on the host',
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(vertical: 14, horizontal: 14),
                    ),
                  ),
                  const SizedBox(height: 14),
                  const KickerLabel('Your Label'),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _labelController,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 16),
                    decoration: const InputDecoration(
                      hintText: 'How you\'ll appear to the host',
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(vertical: 12, horizontal: 14),
                    ),
                  ),
                ],
              ),
            ),

            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(_error!, style: const TextStyle(color: Colors.redAccent, fontSize: 13)),
            ],
            const SizedBox(height: 24),

            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: busy ? null : () => _connect(settings),
                icon: busy
                    ? const SizedBox(
                  width: 18, height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black),
                )
                    : const Icon(Icons.add_link_rounded),
                label: Text(_resolving ? 'Finding device…' : (_pairing ? 'Waiting for host…' : 'Connect')),
                style: ElevatedButton.styleFrom(
                  backgroundColor: theme.accent,
                  foregroundColor: Colors.black,
                  padding: const EdgeInsets.symmetric(vertical: 18),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  textStyle: const TextStyle(fontFamily: 'monospace', fontSize: 17, fontWeight: FontWeight.bold),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SegmentButton extends StatelessWidget {
  final String label;
  final bool selected;
  final Color color;
  final VoidCallback onTap;
  const _SegmentButton({required this.label, required this.selected, required this.color, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(9),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? color.withValues(alpha: 0.15) : Colors.transparent,
          borderRadius: BorderRadius.circular(9),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: selected ? color : Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
          ),
        ),
      ),
    );
  }
}

class _PortChip extends StatelessWidget {
  final String label;
  final String value;
  const _PortChip({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<SettingsService>().currentTheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.15)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: const TextStyle(fontFamily: 'monospace', fontSize: 14)),
          Text(value,
              style: TextStyle(fontFamily: 'monospace', fontSize: 14, fontWeight: FontWeight.bold, color: theme.accent)),
        ],
      ),
    );
  }
}

class _Tip extends StatelessWidget {
  final String text;
  const _Tip(this.text);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('•  ', style: TextStyle(fontFamily: 'monospace', fontSize: 14)),
          Expanded(child: Text(text, style: const TextStyle(fontFamily: 'monospace', fontSize: 14))),
        ],
      ),
    );
  }
}

/// Full-screen live remote view: renders incoming JPEG frames, forwards
/// taps/drags to the control channel, and hosts the chat panel — this is
/// the Flutter equivalent of ClientPage.js's canvas + sidebar.
class _RemoteView extends StatefulWidget {
  final RemoteSession session;
  final VoidCallback onDisconnect;
  const _RemoteView({required this.session, required this.onDisconnect});

  @override
  State<_RemoteView> createState() => _RemoteViewState();
}

class _RemoteViewState extends State<_RemoteView> {
  final List<dynamic> _subs = [];
  Uint8List? _latestFrame;

  // H.264 frames are decoded natively into a Flutter texture; JPEG/PNG frames
  // go through Image.memory. The host can switch codec mid-session, so the
  // view follows whatever kind of frame arrives last.
  final H264Decoder _decoder = H264Decoder();
  bool _videoMode = false;
  bool _decoderStarting = false;
  final List<Uint8List> _videoBacklog = []; // frames that arrive while the texture is being created
  int? _frameWidth;
  int? _frameHeight;
  // Host audio (shown only once the host actually sends some).
  bool _hasAudio = false;
  bool _audioMuted = false;
  bool _controlsOpen = false;
  bool _chatOpen = false;
  bool _zoomMode = false;
  bool _typeOpen = false;
  bool _disconnectArmed = false;
  Offset? _lastRemoteFocus;
  final FocusNode _typeFocusNode = FocusNode();

  // Touch mouse: direct (tap where you want) or touchpad (relative).
  bool _touchpadMode = false;
  final Set<int> _pointers = {};
  bool _multiTouch = false; // stays true until every finger is lifted
  bool _doubleTapOk = false;
  double _moveX = 0, _moveY = 0, _scrollX = 0, _scrollY = 0;
  bool _controlAllowed = false;
  bool _chatEnabled = true;
  bool _chatHostOnly = false; // false = my messages go to everyone, true = host only
  String? _capabilityNote;
  final _typeController = TextEditingController();
  final _chatController = TextEditingController();
  final _transformController = TransformationController();
  final List<ChatMessage> _chatMessages = [];

  // Mirrors server.py's SHORTCUT_KEYS exactly.
  static const List<_Shortcut> _shortcuts = [
    _Shortcut('Ctrl+C', 'ctrl_c'),
    _Shortcut('Ctrl+V', 'ctrl_v'),
    _Shortcut('Ctrl+X', 'ctrl_x'),
    _Shortcut('Ctrl+Z', 'ctrl_z'),
    _Shortcut('Ctrl+A', 'ctrl_a'),
    _Shortcut('Ctrl+Tab', 'ctrl_tab'),
    _Shortcut('↑', 'arrow_up'),
    _Shortcut('↓', 'arrow_down'),
    _Shortcut('←', 'arrow_left'),
    _Shortcut('→', 'arrow_right'),
    _Shortcut('PgUp', 'page_up'),
    _Shortcut('PgDn', 'page_down'),
    _Shortcut('⌫ Bksp', 'backspace'),
    _Shortcut('↵ Enter', 'enter'),
    _Shortcut('Esc', 'escape'),
    _Shortcut('Tab', 'tab'),
    _Shortcut('Caps Lock', 'caps_lock'),
    _Shortcut('Delete', 'delete'),
    _Shortcut('Insert', 'insert'),
    _Shortcut('Home', 'home'),
    _Shortcut('End', 'end'),
    _Shortcut('Print Scrn', 'print_screen'),
    _Shortcut('Alt+Tab', 'alt_tab'),
    _Shortcut('Alt+F4', 'alt_f4'),
    _Shortcut('Win+D', 'win_d'),
    _Shortcut('Super', 'super'),
    _Shortcut('F1', 'f1'), _Shortcut('F2', 'f2'), _Shortcut('F3', 'f3'),
    _Shortcut('F4', 'f4'), _Shortcut('F5', 'f5'), _Shortcut('F6', 'f6'),
    _Shortcut('F7', 'f7'), _Shortcut('F8', 'f8'), _Shortcut('F9', 'f9'),
    _Shortcut('F10', 'f10'), _Shortcut('F11', 'f11'), _Shortcut('F12', 'f12'),
  ];

  @override
  void initState() {
    super.initState();
    _controlAllowed = widget.session.control.allowed;
    _subs.add(widget.session.screen.frames.listen((frame) {
      if (mounted) setState(() {
        _latestFrame = frame;
        _videoMode = false;
      });
      _updateFrameDimensions(frame);
    }));
    _subs.add(widget.session.screen.videoFrames.listen(_onVideoFrame));
    // Settings → Audio decides whether host audio starts muted; the speaker
    // button in the bottom bar toggles it for this session.
    _audioMuted = !context.read<SettingsService>().playRemoteAudio;
    AudioPlayerChannel.setMuted(_audioMuted);
    _subs.add(widget.session.screen.audioFrames.listen((chunk) {
      if (!mounted) return;
      if (!_hasAudio) setState(() => _hasAudio = true);
      if (!_audioMuted) AudioPlayerChannel.play(chunk);
    }));
    _subs.add(_decoder.onSize.listen((size) {
      if (mounted) {
        setState(() {
          _frameWidth = size.width.round();
          _frameHeight = size.height.round();
        });
      }
    }));
    _subs.add(widget.session.control.onGrantChanged.listen((granted) {
      if (!mounted) return;
      if (!granted) FocusScope.of(context).unfocus();
      setState(() {
        _controlAllowed = granted;
        if (!granted) {
          _typeOpen = false;
          _controlsOpen = false;
        }
      });
    }));
    _subs.add(widget.session.control.onChatStateChanged.listen((on) {
      if (mounted) setState(() => _chatEnabled = on);
    }));
    _subs.add(widget.session.control.onChat.listen((msg) {
      if (mounted) setState(() => _chatMessages.add(msg));
    }));
    _subs.add(widget.session.control.onError.listen((line) {
      if (!mounted) return;
      if (line.startsWith('NOCAP:')) {
        setState(() => _capabilityNote = line.substring('NOCAP:'.length));
      } else if (line == 'CHAT_ERROR:disabled') {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Chat is currently disabled by the host')),
        );
      }
    }));
  }

  Future<void> _onVideoFrame(Uint8List frame) async {
    if (!mounted) return;
    if (!_videoMode) setState(() => _videoMode = true);
    if (_decoder.textureId == null || _decoderStarting) {
      _videoBacklog.add(frame);
      if (_videoBacklog.length > 300) _videoBacklog.removeAt(0);
      if (!_decoderStarting && _decoder.textureId == null) {
        _decoderStarting = true;
        final ok = await _decoder.start();
        if (!mounted) return;
        if (!ok) {
          _decoderStarting = false;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('This device cannot decode H.264 — ask the host to switch to JPEG in Settings')),
          );
          return;
        }
        // Flush in order BEFORE accepting live frames again.
        for (final f in _videoBacklog) {
          _decoder.decode(f);
        }
        _videoBacklog.clear();
        _decoderStarting = false;
        setState(() {});
      }
      return;
    }
    _decoder.decode(frame);
  }

  @override
  void dispose() {
    for (final sub in _subs) {
      sub.cancel();
    }
    AudioPlayerChannel.release();
    _decoder.release();
    _typeController.dispose();
    _chatController.dispose();
    _typeFocusNode.dispose();
    _transformController.dispose();
    super.dispose();
  }

  void _zoomBy(double factor) {
    final current = _transformController.value.getMaxScaleOnAxis();
    final next = (current * factor).clamp(1.0, 5.0);
    _transformController.value = Matrix4.identity()..scale(next);
  }

  void _zoomReset() => _transformController.value = Matrix4.identity();

  /// Decodes just enough of each frame to know its real pixel dimensions,
  /// used to compute the actual rendered image content box (accounting
  /// for the centered cover crop) so gestures can be mapped to an
  /// exact absolute position — see _contentRectFor/_sendAbsoluteFromLocal.
  /// Skipped once dimensions are already known and haven't changed size
  /// class (still decodes the header on every frame, which is cheap
  /// relative to the frame sizes this app sends, but avoids the
  /// setState/rebuild when nothing actually changed).
  Future<void> _updateFrameDimensions(Uint8List bytes) async {
    try {
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      final w = frame.image.width;
      final h = frame.image.height;
      frame.image.dispose();
      codec.dispose();
      if (mounted && (w != _frameWidth || h != _frameHeight)) {
        setState(() {
          _frameWidth = w;
          _frameHeight = h;
        });
      }
    } catch (_) {
      // Malformed/partial frame — keep whatever dimensions we already
      // have rather than losing gesture mapping over one bad frame.
    }
  }

  /// The real rendered image content rectangle within a box of [boxSize],
  /// accounting for the centered BoxFit.cover crop — mirrors the rendered frame.
  /// recomputeContentRect. Null until the first frame's dimensions are
  /// known.
  Rect? _contentRectFor(Size boxSize) {
    final fw = _frameWidth;
    final fh = _frameHeight;
    if (fw == null || fh == null || fw == 0 || fh == 0) return null;
    if (boxSize.width == 0 || boxSize.height == 0) return null;

    final fit = _frameFitFor(boxSize);
    final scale = (fit == BoxFit.contain
        ? math.min(boxSize.width / fw, boxSize.height / fh)
        : math.max(boxSize.width / fw, boxSize.height / fh)).toDouble();
    final contentWidth = fw * scale;
    final contentHeight = fh * scale;
    final left = (boxSize.width - contentWidth) / 2;
    final top = (boxSize.height - contentHeight) / 2;
    return Rect.fromLTWH(left, top, contentWidth, contentHeight);
  }

  /// Maps a tap/drag position (relative to the gesture box) to an
  /// absolute fractional position and sends it — but only if that
  /// position actually falls within the real image content, never the
  /// empty letterboxed padding around it. Returns whether it sent
  /// anything, so callers can skip firing a click for a tap that landed
  /// outside the image.
  bool _sendAbsoluteFromLocal(Offset localPosition, Size boxSize) {
    _lastRemoteFocus = localPosition;
    final content = _contentRectFor(boxSize);
    if (content == null || !content.contains(localPosition)) return false;
    final fx = (localPosition.dx - content.left) / content.width;
    final fy = (localPosition.dy - content.top) / content.height;
    widget.session.control.sendMouseMoveAbsolute(fx, fy);
    return true;
  }

  /// Positions the cursor before a click. Touchpad mode clicks wherever the
  /// cursor already is; direct mode only clicks inside the remote image.
  bool _aim(Offset position, Size boxSize) => _touchpadMode || _sendAbsoluteFromLocal(position, boxSize);

  void _onPointerDown(PointerDownEvent e) {
    _pointers.add(e.pointer);
    if (_pointers.length > 1) _multiTouch = true;
  }

  void _onPointerEnd(PointerEvent e) {
    _pointers.remove(e.pointer);
    if (_pointers.isEmpty) {
      _multiTouch = false;
      _moveX = _moveY = _scrollX = _scrollY = 0;
    }
  }

  /// One finger moves the cursor, two fingers scroll.
  void _onDrag(ScaleUpdateDetails d, Size boxSize) {
    final control = widget.session.control;
    if (_pointers.length >= 2) {
      const step = 30.0; // logical pixels per scroll notch
      _scrollX -= d.focalPointDelta.dx;
      _scrollY -= d.focalPointDelta.dy; // fingers up = scroll down
      final h = (_scrollX / step).truncate();
      final v = (_scrollY / step).truncate();
      if (h != 0 || v != 0) {
        control.sendScroll(h, v);
        _scrollX -= h * step;
        _scrollY -= v * step;
      }
    } else if (!_multiTouch) {
      if (_touchpadMode) {
        const speed = 2.0;
        _moveX += d.focalPointDelta.dx * speed;
        _moveY += d.focalPointDelta.dy * speed;
        final dx = _moveX.round();
        final dy = _moveY.round();
        if (dx != 0 || dy != 0) {
          control.sendMouseMoveRelative(dx, dy);
          _moveX -= dx;
          _moveY -= dy;
        }
      } else {
        _sendAbsoluteFromLocal(d.localFocalPoint, boxSize);
      }
    }
  }

  void _sendTypedText() {
    final text = _typeController.text;
    if (text.isEmpty) return;
    widget.session.control.sendText(text);
    _typeController.clear();
  }

  void _sendChat() {
    final text = _chatController.text.trim();
    if (text.isEmpty) return;
    widget.session.control.sendChat(text, hostOnly: _chatHostOnly);
    setState(() => _chatMessages.add(
        ChatMessage(from: 'You', text: text, time: DateTime.now(), isMe: true, hostOnly: _chatHostOnly)));
    _chatController.clear();
  }

  BoxFit _frameFitFor(Size boxSize) =>
      boxSize.height > boxSize.width ? BoxFit.contain : BoxFit.cover;

  Widget _buildFrame(BoxFit fit) {
    final tex = _decoder.textureId;
    if (_videoMode && tex != null && _frameWidth != null && _frameHeight != null) {
      // The responsive fit matches _contentRectFor for gesture mapping.
      return FittedBox(
        fit: fit,
        child: SizedBox(
          width: _frameWidth!.toDouble(),
          height: _frameHeight!.toDouble(),
          child: Texture(textureId: tex),
        ),
      );
    }
    if (_latestFrame == null || _videoMode) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: Colors.white54),
            SizedBox(height: 16),
            Text('Waiting for first frame…', style: TextStyle(color: Colors.white54, fontFamily: 'monospace')),
          ],
        ),
      );
    }
    return Image.memory(_latestFrame!, gaplessPlayback: true, fit: fit);
  }

  void _openType() {
    setState(() {
      _chatOpen = false;
      _controlsOpen = false;
      _typeOpen = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final focus = _lastRemoteFocus;
      final box = context.size;
      if (focus != null && box != null && box.width > 0 && box.height > 0) {
        const scale = 1.35;
        final center = Offset(box.width / 2, box.height / 2);
        _transformController.value = Matrix4.identity()
          ..translate(center.dx - focus.dx * scale, center.dy - focus.dy * scale)
          ..scale(scale);
      }
      _typeFocusNode.requestFocus();
    });
  }

  void _openChat() {
    FocusScope.of(context).unfocus();
    setState(() {
      _typeOpen = false;
      _controlsOpen = false;
      _chatOpen = true;
    });
  }

  void _openMacroDrawer() {
    FocusScope.of(context).unfocus();
    setState(() {
      _typeOpen = false;
      _chatOpen = false;
      _controlsOpen = true;
    });
  }

  void _selectPointerMode({required bool touchpad}) {
    FocusScope.of(context).unfocus();
    setState(() {
      _touchpadMode = touchpad;
      _typeOpen = false;
      _zoomMode = false;
      _transformController.value = Matrix4.identity();
    });
  }

  Widget _buildHeader() {
    return SizedBox(
      height: 44,
      child: Row(
        children: [
          IconButton(
            tooltip: 'Back',
            padding: EdgeInsets.zero,
            onPressed: () => Navigator.of(context).maybePop(),
            icon: const Icon(Icons.arrow_back_rounded, size: 20),
          ),
          Expanded(
            child: Center(
              child: _controlAllowed
                  ? Container(
                height: 34,
                decoration: BoxDecoration(color: const Color(0xFF1B1D23), borderRadius: BorderRadius.circular(10)),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  _ModeButton(label: '👆 Touch', selected: !_touchpadMode,
                      onTap: () => _selectPointerMode(touchpad: false)),
                  _ModeButton(label: '🖱️ Trackpad', selected: _touchpadMode,
                      onTap: () => _selectPointerMode(touchpad: true)),
                ]),
              )
                  : const SizedBox.shrink(),
            ),
          ),
          TextButton(
            onPressed: () {
              if (_disconnectArmed) {
                widget.onDisconnect();
              } else {
                setState(() => _disconnectArmed = true);
                Future<void>.delayed(const Duration(seconds: 3), () {
                  if (mounted && _disconnectArmed) setState(() => _disconnectArmed = false);
                });
              }
            },
            child: Text(_disconnectArmed ? 'Confirm' : '✕ Disconnect',
                style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final viewportBottomInset = keyboardInset +
        (keyboardInset > 0
            ? (_typeOpen ? 162.0 : 58.0)
            : (_typeOpen ? 162.0 : (_controlAllowed ? 104.0 : 58.0)));
    return Scaffold(
      resizeToAvoidBottomInset: false,
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: [
            _buildHeader(),
            if (!_controlAllowed)
              Container(
                width: double.infinity,
                color: Colors.amber.withValues(alpha: 0.15),
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 12),
                child: Text(
                  _capabilityNote != null ? 'View-only — $_capabilityNote' : 'View-only — the host hasn\'t granted you control',
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12, color: Colors.amber),
                ),
              ),
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Positioned.fill(
                    bottom: viewportBottomInset,
                    child: LayoutBuilder(builder: (context, constraints) {
                      final boxSize = constraints.biggest;
                      final frameFit = _frameFitFor(boxSize);
                      Widget stream = SizedBox.expand(child: _buildFrame(frameFit));
                      if (_zoomMode || _typeOpen) {
                        stream = InteractiveViewer(
                          transformationController: _transformController,
                          minScale: 1,
                          maxScale: 5,
                          child: stream,
                        );
                      }
                      if (!_zoomMode && !_typeOpen) {
                        stream = Listener(
                          onPointerDown: _onPointerDown,
                          onPointerUp: _onPointerEnd,
                          onPointerCancel: _onPointerEnd,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTapUp: _controlAllowed ? (d) {
                              if (_aim(d.localPosition, boxSize)) widget.session.control.sendClick();
                            } : null,
                            onScaleUpdate: _controlAllowed ? (d) => _onDrag(d, boxSize) : null,
                            onLongPressStart: _controlAllowed ? (d) {
                              if (_aim(d.localPosition, boxSize)) widget.session.control.sendRightClick();
                            } : null,
                            onDoubleTapDown: _controlAllowed ? (d) => _doubleTapOk = _aim(d.localPosition, boxSize) : null,
                            onDoubleTap: _controlAllowed ? () {
                              if (_doubleTapOk) widget.session.control.sendDoubleClick();
                            } : null,
                            child: stream,
                          ),
                        );
                      }
                      return stream;
                    }),
                  ),
                  if (_chatOpen) ...[
                    GestureDetector(onTap: () => setState(() => _chatOpen = false),
                        child: Container(color: Colors.black54)),
                    Align(
                      alignment: Alignment.bottomCenter,
                      child: SizedBox(
                        height: MediaQuery.sizeOf(context).height * 0.5,
                        child: _ChatPanel(
                          messages: _chatMessages, enabled: _chatEnabled, controller: _chatController,
                          onSend: _sendChat, hostOnly: _chatHostOnly,
                          onTargetChanged: (v) => setState(() => _chatHostOnly = v),
                          onClose: () => setState(() => _chatOpen = false),
                        ),
                      ),
                    ),
                  ],
                  if (_controlsOpen)
                    Align(
                      alignment: Alignment.bottomCenter,
                      child: FractionallySizedBox(
                        heightFactor: 0.62,
                        child: Material(
                          color: const Color(0xFF101116),
                          borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
                          child: SafeArea(
                            top: false,
                            child: Column(children: [
                              ListTile(
                                title: const Text('Remote keys', style: TextStyle(color: Colors.white)),
                                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                                  if (_hasAudio)
                                    IconButton(
                                      tooltip: _audioMuted ? 'Listen to host audio' : 'Mute host audio',
                                      onPressed: () {
                                        setState(() => _audioMuted = !_audioMuted);
                                        AudioPlayerChannel.setMuted(_audioMuted);
                                      },
                                      icon: Icon(_audioMuted ? Icons.volume_off : Icons.volume_up,
                                          color: Colors.white70),
                                    ),
                                  IconButton(onPressed: () => setState(() => _controlsOpen = false),
                                      icon: const Icon(Icons.close, color: Colors.white70)),
                                ]),
                              ),
                              Expanded(child: GridView.builder(
                                padding: const EdgeInsets.symmetric(horizontal: 12),
                                itemCount: _shortcuts.length,
                                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                                    crossAxisCount: 4, mainAxisSpacing: 8, crossAxisSpacing: 8, childAspectRatio: 2.1),
                                itemBuilder: (context, i) {
                                  final shortcut = _shortcuts[i];
                                  return _PanelButton(label: shortcut.label,
                                      onTap: () => widget.session.control.sendShortcut(shortcut.command));
                                },
                              )),
                              Padding(
                                padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                                child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                                  for (final key in const ['←', '→', '↑', '↓'])
                                    Padding(padding: const EdgeInsets.symmetric(horizontal: 5),
                                        child: _PanelButton(label: key,
                                            onTap: () => widget.session.control.sendShortcut(switch (key) {
                                              '←' => 'arrow_left', '→' => 'arrow_right',
                                              '↑' => 'arrow_up', _ => 'arrow_down',
                                            }),
                                            iconSize: 22)),
                                ]),
                              ),
                            ]),
                          ),
                        ),
                      ),
                    ),
                  if (_controlAllowed && !_chatOpen && !_controlsOpen)
                    Positioned(left: 0, right: 0, bottom: keyboardInset + (_typeOpen ? 104 : 58),
                        child: _buildQuickRibbon(keyboardInset)),
                  if (_typeOpen && !_chatOpen)
                    Positioned(left: 10, right: 10, bottom: keyboardInset + 58,
                        child: Row(children: [
                          Expanded(child: TextField(
                            focusNode: _typeFocusNode,
                            controller: _typeController,
                            style: const TextStyle(color: Colors.white, fontSize: 14),
                            decoration: const InputDecoration(hintText: 'Send text to PC...', isDense: true,
                                filled: true, fillColor: Color(0xFF17191F)),
                            onSubmitted: (_) => _sendTypedText(),
                          )),
                          IconButton(onPressed: _sendTypedText,
                              icon: const Icon(Icons.send, color: Colors.white)),
                        ])),
                  if (!_controlsOpen)
                    Positioned(left: 0, right: 0, bottom: keyboardInset,
                        child: _buildBottomToolbar()),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQuickRibbon(double keyboardInset) {
    return Padding(
      padding: EdgeInsets.only(bottom: keyboardInset > 0 ? 0 : 2),
      child: Container(
        height: 46,
        color: const Color(0xFF101116),
        child: Row(children: [
          _RibbonButton(label: 'Right Click', onTap: () => widget.session.control.sendRightClick()),
          _RibbonButton(label: 'Double Click', onTap: () => widget.session.control.sendDoubleClick()),
          Expanded(child: ListView(
            scrollDirection: Axis.horizontal,
            children: ['Esc', 'Tab', 'Ctrl+C', 'Ctrl+V', 'Ctrl+Z', 'Enter', 'Bksp', '↑', '↓']
                .map((label) => _RibbonShortcut(label: label, onTap: () {
              final command = switch (label) {
                'Esc' => 'escape', 'Tab' => 'tab', 'Ctrl+C' => 'ctrl_c',
                'Ctrl+V' => 'ctrl_v', 'Ctrl+Z' => 'ctrl_z', 'Enter' => 'enter',
                'Bksp' => 'backspace', '↑' => 'arrow_up', _ => 'arrow_down',
              };
              widget.session.control.sendShortcut(command);
            })).toList(),
          )),
          TextButton(onPressed: _openMacroDrawer,
              child: const Text('⊞ More', style: TextStyle(color: Colors.cyanAccent, fontSize: 12))),
        ]),
      ),
    );
  }

  Widget _buildBottomToolbar() {
    return Container(
      height: 58,
      color: const Color(0xFF0B0C10),
      child: SafeArea(top: false, child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          _DockButton(icon: Icons.zoom_in_rounded, label: 'Zoom', selected: _zoomMode,
              onTap: () => setState(() { _zoomMode = !_zoomMode; if (!_zoomMode) _zoomReset(); })),
          if (_controlAllowed) ...[
            _DockButton(icon: Icons.keyboard_outlined, label: 'Type', selected: _typeOpen,
                onTap: () { if (_typeOpen) { FocusScope.of(context).unfocus(); setState(() => _typeOpen = false); } else { _openType(); } }),
            _DockButton(icon: Icons.gamepad_outlined, label: 'Keys', selected: _controlsOpen,
                onTap: _openMacroDrawer),
          ],
          _DockButton(icon: Icons.chat_bubble_outline_rounded, label: 'Chat',
              badge: _chatMessages.isNotEmpty && !_chatOpen, selected: _chatOpen, onTap: _openChat),
        ],
      )),
    );
  }

}

class _Shortcut {
  final String label;
  final String command;
  const _Shortcut(this.label, this.command);
}

class _PanelButton extends StatelessWidget {
  final String label;
  final VoidCallback onTap;
  final double iconSize;
  const _PanelButton({required this.label, required this.onTap, this.iconSize = 12});

  @override
  Widget build(BuildContext context) => InkWell(
    onTap: onTap,
    borderRadius: BorderRadius.circular(8),
    child: Container(
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.white.withValues(alpha: 0.28)),
      ),
      child: Text(label, textAlign: TextAlign.center,
          style: TextStyle(fontFamily: 'monospace', color: Colors.white, fontSize: iconSize,
              fontWeight: iconSize >= 20 ? FontWeight.bold : FontWeight.normal)),
    ),
  );
}

class _ModeButton extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _ModeButton({required this.label, required this.selected, required this.onTap});
  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: onTap,
    child: Container(
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(color: selected ? const Color(0xFF30343D) : null,
          borderRadius: BorderRadius.circular(8)),
      child: Text(label, style: TextStyle(fontSize: 11,
          color: selected ? Colors.white : Colors.white54)),
    ),
  );
}

class _RibbonButton extends StatelessWidget {
  final String label;
  final VoidCallback onTap;
  const _RibbonButton({required this.label, required this.onTap});
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 8),
    child: OutlinedButton(onPressed: onTap, style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 8), minimumSize: Size.zero,
        side: const BorderSide(color: Colors.white24)), child: Text(label,
        style: const TextStyle(color: Colors.white, fontSize: 10))),
  );
}

class _RibbonShortcut extends StatelessWidget {
  final String label;
  final VoidCallback onTap;
  const _RibbonShortcut({required this.label, required this.onTap});
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 8),
    child: OutlinedButton(onPressed: onTap,
        style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8),
            minimumSize: Size.zero, side: const BorderSide(color: Colors.white24)),
        child: Text(label, style: const TextStyle(color: Colors.white, fontSize: 11))),
  );
}

class _DockButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final bool badge;
  final VoidCallback onTap;
  const _DockButton({required this.icon, required this.label, required this.onTap,
    this.selected = false, this.badge = false});
  @override
  Widget build(BuildContext context) => Expanded(child: InkWell(
    onTap: onTap,
    child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
      Badge(isLabelVisible: badge, child: Icon(icon, size: 20,
          color: selected ? Colors.cyanAccent : Colors.white)),
      const SizedBox(height: 2),
      Text(label, style: TextStyle(fontSize: 10,
          color: selected ? Colors.cyanAccent : Colors.white70)),
    ]),
  ));
}

/// In-session chat, relayed by the host over the control channel. Slides
/// up from the bottom rather than living in a permanent sidebar, since a
/// phone has no room to show the remote screen and a sidebar at once.
class _ChatPanel extends StatelessWidget {
  final List<ChatMessage> messages;
  final bool enabled;
  final TextEditingController controller;
  final VoidCallback onSend;
  final VoidCallback onClose;
  final bool hostOnly;
  final ValueChanged<bool> onTargetChanged;

  const _ChatPanel({
    required this.messages,
    required this.enabled,
    required this.controller,
    required this.onSend,
    required this.onClose,
    required this.hostOnly,
    required this.onTargetChanged,
  });

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Container(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.5),
        decoration: const BoxDecoration(
          color: Color(0xF0121212),
          borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 8, 6),
              child: Row(
                children: [
                  const Expanded(
                    child: Text('Chat', style: TextStyle(fontFamily: 'monospace', color: Colors.white70, fontSize: 13, letterSpacing: 1)),
                  ),
                  IconButton(icon: const Icon(Icons.close_rounded, color: Colors.white54, size: 20), onPressed: onClose),
                ],
              ),
            ),
            Flexible(
              child: !enabled
                  ? const Padding(
                padding: EdgeInsets.all(20),
                child: Text('Chat is turned off by the host.',
                    style: TextStyle(fontFamily: 'monospace', color: Colors.white38, fontSize: 12)),
              )
                  : ListView.builder(
                shrinkWrap: true,
                reverse: true,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: messages.length,
                itemBuilder: (context, i) {
                  final m = messages[messages.length - 1 - i];
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Align(
                      alignment: m.isMe ? Alignment.centerRight : Alignment.centerLeft,
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 260),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          color: m.isMe ? Colors.blueAccent.withValues(alpha: 0.25) : Colors.white.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (!m.isMe)
                              Text(m.from, style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.white54)),
                            Text(m.text, style: const TextStyle(fontFamily: 'monospace', fontSize: 13, color: Colors.white)),
                            if (m.isMe)
                              Text(m.hostOnly ? '🔒 Host only' : 'Everyone',
                                  style: const TextStyle(fontSize: 9, color: Colors.white38)),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
            if (enabled)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                child: Row(
                  children: [
                    const Text('SEND TO', style: TextStyle(fontFamily: 'monospace', fontSize: 10, color: Colors.white38)),
                    const SizedBox(width: 8),
                    ChoiceChip(
                      label: const Text('Everyone', style: TextStyle(fontSize: 11)),
                      selected: !hostOnly,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => onTargetChanged(false),
                    ),
                    const SizedBox(width: 6),
                    ChoiceChip(
                      label: const Text('Host only', style: TextStyle(fontSize: 11)),
                      selected: hostOnly,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => onTargetChanged(true),
                    ),
                  ],
                ),
              ),
            if (enabled)
              Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: controller,
                        style: const TextStyle(fontFamily: 'monospace', color: Colors.white, fontSize: 14),
                        decoration: InputDecoration(
                          hintText: hostOnly ? 'Message to host only…' : 'Message to everyone…',
                          hintStyle: const TextStyle(color: Colors.white38),
                          isDense: true,
                          filled: true,
                          fillColor: Colors.white.withValues(alpha: 0.06),
                          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
                        ),
                        onSubmitted: (_) => onSend(),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filled(onPressed: onSend, icon: const Icon(Icons.send_rounded, size: 18)),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
