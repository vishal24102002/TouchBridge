import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../services/settings_service.dart';
import '../widgets/common.dart';
import 'server_screen.dart';
import 'client_screen.dart';
import 'settings_screen.dart';

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<SettingsService>().currentTheme;
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // ---- Top bar: logo + wordmark, settings gear ----
              Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: theme.primary,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(Icons.podcasts_rounded, color: theme.background, size: 24),
                  ),
                  const SizedBox(width: 12),
                  RichText(
                    text: TextSpan(
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                      children: [
                        TextSpan(text: 'Touch', style: TextStyle(color: scheme.onSurface)),
                        TextSpan(text: 'Bridge', style: TextStyle(color: theme.primary)),
                      ],
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => const SettingsScreen()),
                    ),
                    icon: const Icon(Icons.settings_outlined),
                    style: IconButton.styleFrom(
                      backgroundColor: scheme.surface,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 40),

              Center(child: StatusPill(label: 'REMOTE DESKTOP', color: theme.primary)),
              const SizedBox(height: 20),

              Center(
                child: RichText(
                  textAlign: TextAlign.center,
                  text: TextSpan(
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 44,
                      fontWeight: FontWeight.bold,
                      height: 1.05,
                    ),
                    children: [
                      TextSpan(text: 'Touch', style: TextStyle(color: scheme.onSurface)),
                      TextSpan(text: 'Bridge', style: TextStyle(color: theme.primary)),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Center(
                child: Text(
                  'Secure screen sharing across Android,\nLinux and Windows.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 15,
                    color: theme.textSecondary,
                    height: 1.5,
                  ),
                ),
              ),
              const SizedBox(height: 44),

              _ModeCard(
                icon: Icons.desktop_windows_outlined,
                title: 'Server Mode',
                tag: 'HOST',
                tagColor: theme.primary,
                description:
                'Share your screen. Let others view and control this device remotely.',
                accent: theme.primary,
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const ServerScreen()),
                ),
              ),
              const SizedBox(height: 18),
              _ModeCard(
                icon: Icons.link_rounded,
                title: 'Client Mode',
                tag: 'CONNECT',
                tagColor: theme.accent,
                description:
                'View and control a remote device. Connect using its IP address.',
                accent: theme.accent,
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const ClientScreen()),
                ),
              ),
              const _RecentConnectionsSection(),
            ],
          ),
        ),
      ),
    );
  }
}

class _RecentConnectionsSection extends StatefulWidget {
  const _RecentConnectionsSection();

  @override
  State<_RecentConnectionsSection> createState() => _RecentConnectionsSectionState();
}

class _RecentConnectionsSectionState extends State<_RecentConnectionsSection> {
  bool _editing = false;

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsService>();
    final connections = settings.recentConnections;
    if (connections.isEmpty) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.only(top: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.history_rounded, size: 16, color: Color(0xFF9CA3AF)),
              const SizedBox(width: 7),
              const Expanded(
                child: Text('Recent Connections', style: TextStyle(
                    color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold)),
              ),
              if (_editing)
                TextButton(
                  onPressed: () async {
                    await settings.clearRecentConnections();
                    if (mounted) setState(() => _editing = false);
                  },
                  style: TextButton.styleFrom(foregroundColor: const Color(0xFF10B981),
                      padding: const EdgeInsets.symmetric(horizontal: 8), minimumSize: Size.zero),
                  child: const Text('Clear All', style: TextStyle(fontSize: 12)),
                ),
              TextButton(
                onPressed: () => setState(() => _editing = !_editing),
                style: TextButton.styleFrom(foregroundColor: const Color(0xFF10B981),
                    padding: const EdgeInsets.symmetric(horizontal: 8), minimumSize: Size.zero),
                child: Text(_editing ? 'Done' : 'Edit', style: const TextStyle(fontSize: 13)),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 72,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              clipBehavior: Clip.none,
              itemCount: connections.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (context, index) {
                final connection = connections[index];
                return _RecentConnectionCard(
                  connection: connection,
                  editing: _editing,
                  onRemove: () async {
                    await settings.removeRecentConnection(connection.ipAddress);
                    if (mounted && settings.recentConnections.isEmpty) {
                      setState(() => _editing = false);
                    }
                  },
                  onTap: _editing ? null : () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => ClientScreen(
                      initialHost: connection.ipAddress,
                      initialScreenPort: connection.screenPort,
                      initialControlPort: connection.controlPort,
                    )),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _RecentConnectionCard extends StatelessWidget {
  final RecentConnection connection;
  final bool editing;
  final VoidCallback onRemove;
  final VoidCallback? onTap;

  const _RecentConnectionCard({
    required this.connection,
    required this.editing,
    required this.onRemove,
    required this.onTap,
  });

  IconData get _platformIcon => switch (connection.platform.toLowerCase()) {
    'linux' => Icons.desktop_windows,
    'windows' => Icons.laptop_windows,
    'macos' || 'darwin' => Icons.laptop_mac,
    'android' => Icons.phone_android,
    _ => Icons.desktop_windows_outlined,
  };

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 165,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: const Color(0xFF0D1612),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: const Color(0xFF1F2937)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Row(children: [
                Icon(_platformIcon, size: 16, color: const Color(0xFF10B981)),
                const SizedBox(width: 6),
                Expanded(child: Text(connection.deviceName, maxLines: 1,
                    overflow: TextOverflow.ellipsis, style: const TextStyle(
                        color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600))),
                if (editing)
                  InkWell(
                    onTap: onRemove,
                    borderRadius: BorderRadius.circular(10),
                    child: const Padding(padding: EdgeInsets.all(2),
                        child: Icon(Icons.close_rounded, size: 16, color: Color(0xFF10B981))),
                  ),
              ]),
              const SizedBox(height: 5),
              Text('${connection.ipAddress} • ${_relativeTime(connection.lastUsed)}',
                  maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Color(0xFF9CA3AF), fontSize: 11)),
            ],
          ),
        ),
      ),
    );
  }

  String _relativeTime(DateTime lastUsed) {
    final elapsed = DateTime.now().difference(lastUsed);
    if (elapsed.isNegative || elapsed.inMinutes < 1) return 'just now';
    if (elapsed.inHours < 1) return '${elapsed.inMinutes}m ago';
    if (elapsed.inDays < 1) return '${elapsed.inHours}h ago';
    return '${elapsed.inDays}d ago';
  }
}

class _ModeCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String tag;
  final Color tagColor;
  final String description;
  final Color accent;
  final VoidCallback onTap;

  const _ModeCard({
    required this.icon,
    required this.title,
    required this.tag,
    required this.tagColor,
    required this.description,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(18),
      child: Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: accent.withValues(alpha: 0.35)),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [accent.withValues(alpha: 0.10), Colors.transparent],
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: accent.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Icon(icon, color: accent, size: 26),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 19,
                          fontWeight: FontWeight.bold,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        tag,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11,
                          letterSpacing: 1,
                          fontWeight: FontWeight.w600,
                          color: tagColor,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    description,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 13,
                      height: 1.4,
                      color: scheme.onSurface.withValues(alpha: 0.55),
                    ),
                  ),
                ],
              ),
            ),
            Icon(Icons.chevron_right, color: scheme.onSurface.withValues(alpha: 0.35)),
          ],
        ),
      ),
    );
  }
}
