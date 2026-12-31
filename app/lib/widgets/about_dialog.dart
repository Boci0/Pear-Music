import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:provider/provider.dart';

import '../services/player_service.dart';
import '../services/update_service.dart';
import 'pear_app_bar.dart';
import 'player/playback_tool.dart';

void showPearMusicAboutDialog(BuildContext context) {
  showPlaybackTool(
    context,
    width: 480,
    child: Builder(
      builder: (ctx) {
        final player = ctx.read<PlayerService?>();
        return Stack(
          children: [
            Positioned.fill(
              child: ColoredBox(
                color: const Color(0xff10141b),
                child: player == null ? null : ToolDots(player),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(26, 24, 26, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [PearMark(size: 62), Spacer(), ToolClose()],
                  ),
                  const SizedBox(height: 16),
                  const Text(
                    'Pear Music',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 36,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -1.5,
                    ),
                  ),
                  Text(
                    'Version ${UpdateService.displayVersion}',
                    style: const TextStyle(
                      color: Color(0xff8aeec9),
                      fontSize: 16,
                    ),
                  ),
                  const SizedBox(height: 24),
                  const Text(
                    'Play your own collection and discover music online. No account required.',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 18),
                  const Text(
                    'Copyright (c) 2026 Boci0\nLicensed under the MIT License.',
                    style: TextStyle(color: Colors.white70, height: 1.5),
                  ),
                  const SizedBox(height: 10),
                  const SelectableText(
                    'https://github.com/Boci0/Pear-Music',
                    style: TextStyle(color: Color(0xff85d9ff)),
                  ),
                  const SizedBox(height: 20),
                  TextButton.icon(
                    onPressed: () => openPearLicenses(ctx),
                    icon: const Icon(Icons.article_outlined),
                    label: const Text('View licenses'),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    ),
  );
}

void openPearLicenses(BuildContext context) {
  Navigator.of(
    context,
  ).push(MaterialPageRoute<void>(builder: (_) => const _Licenses()));
}

class _Licenses extends StatefulWidget {
  const _Licenses();
  @override
  State<_Licenses> createState() => _LicensesState();
}

class _LicensesState extends State<_Licenses> {
  final entries = <String, List<LicenseEntry>>{};
  String query = '';
  late final packages = _load();
  Future<List<String>> _load() async {
    await for (final entry in LicenseRegistry.licenses) {
      if (!mounted) return [];
      final names = entry.packages.toList();
      for (final name in names.isEmpty ? ['Other notices'] : names) {
        (entries[name] ??= []).add(entry);
      }
    }
    return entries.keys.toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: const Color(0xff10171e),
    appBar: AppBar(
      title: const Text('Open source licenses'),
      backgroundColor: Colors.transparent,
    ),
    body: Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
              child: TextField(
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search_rounded),
                  hintText: 'Find a package',
                ),
                onChanged: (s) =>
                    setState(() => query = s.trim().toLowerCase()),
              ),
            ),
            Expanded(
              child: FutureBuilder<List<String>>(
                future: packages,
                builder: (ctx, snap) {
                  if (snap.hasError) {
                    return Center(
                      child: TextButton(
                        onPressed: () => showLicensePage(
                          context: ctx,
                          applicationName: 'Pear Music',
                        ),
                        child: const Text('Open license notices'),
                      ),
                    );
                  }
                  if (!snap.hasData) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  final results = snap.data!
                      .where((p) => p.toLowerCase().contains(query))
                      .toList();
                  if (results.isEmpty) {
                    return const Center(child: Text('No matching packages'));
                  }
                  return ListView.builder(
                    itemCount: results.length,
                    itemBuilder: (c, i) {
                      final name = results[i];
                      return ExpansionTile(
                        key: PageStorageKey(name),
                        title: Text(name),
                        shape: const Border(),
                        collapsedShape: const Border(),
                        childrenPadding: const EdgeInsets.fromLTRB(
                          20,
                          4,
                          20,
                          24,
                        ),
                        children: [
                          for (final item in entries[name]!)
                            SelectableText(
                              item.paragraphs.map((p) => p.text).join('\n\n'),
                              style: const TextStyle(
                                color: Colors.white70,
                                height: 1.48,
                              ),
                            ),
                        ],
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
