import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:background_downloader/background_downloader.dart';
import 'package:path_provider/path_provider.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FileDownloader().configure(globalConfig: [
    (Config.requestTimeout, const Duration(minutes: 5)),
  ]);
  runApp(const DownloaderApp());
}

class DownloaderApp extends StatelessWidget {
  const DownloaderApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Media Downloader',
        theme: ThemeData(colorSchemeSeed: Colors.blueGrey, useMaterial3: true),
        home: const HomePage(),
      );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  // Override at build time with: --dart-define=API_BASE_URL=https://api.example.com
  static const String api = String.fromEnvironment(
    'API_BASE_URL',
    defaultValue: 'http://10.0.2.2:8000',
  );

  final input = TextEditingController();
  final batchInput = TextEditingController();

  StreamSubscription<List<SharedMediaFile>>? _shareSub;
  StreamSubscription<TaskUpdate>? _downloadSub;

  Map<String, dynamic>? media;
  List<Map<String, dynamic>> batchResults = [];
  String selectedFormat = 'best';
  String status = 'Paste a URL or use Android Share from another app.';
  bool audioOnly = false;
  bool busy = false;
  bool queueing = false;
  double? downloadProgress;

  @override
  void initState() {
    super.initState();
    _shareSub = ReceiveSharingIntent.instance.getMediaStream().listen(
      _handleSharedItems,
      onError: (_) {},
    );
    ReceiveSharingIntent.instance.getInitialMedia().then(
      _handleSharedItems,
      onError: (_) {},
    );
    _downloadSub = FileDownloader().updates.listen((update) {
      if (!mounted) return;
      if (update is TaskProgressUpdate) {
        setState(() {
          downloadProgress = update.progress >= 0 ? update.progress : null;
        });
      } else if (update is TaskStatusUpdate) {
        setState(() {
          switch (update.status) {
            case TaskStatus.enqueued:
              status = 'Download queued.';
              downloadProgress = 0;
              break;
            case TaskStatus.running:
              status = 'Downloading in background…';
              break;
            case TaskStatus.complete:
              downloadProgress = 1.0;
              status = 'Download complete: ${update.task.filename}';
              break;
            case TaskStatus.failed:
              downloadProgress = null;
              status = 'Download failed: ${update.exception?.description ?? 'Unknown error'}';
              break;
            case TaskStatus.canceled:
              downloadProgress = null;
              status = 'Download canceled.';
              break;
            case TaskStatus.paused:
              status = 'Download paused.';
              break;
            default:
              break;
          }
        });
      }
    });
  }

  @override
  void dispose() {
    _shareSub?.cancel();
    _downloadSub?.cancel();
    input.dispose();
    batchInput.dispose();
    super.dispose();
  }

  void _handleSharedItems(List<SharedMediaFile> items) {
    if (items.isEmpty || !mounted) return;
    final urlRegex = RegExp(r'https?://[^\s<>"]+');
    final extracted = <String>{};
    for (final item in items) {
      for (final match in urlRegex.allMatches(item.path)) {
        final url = match.group(0);
        if (url != null && url.isNotEmpty) {
          extracted.add(url);
        }
      }
    }

    if (extracted.isEmpty) {
      setState(() {
        status = 'Shared content does not contain a valid http/https link.';
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No valid link found in shared content.')),
      );
      return;
    }

    final urls = extracted.toList();
    setState(() {
      if (urls.length == 1) {
        input.text = urls.first;
        status = 'Link received from Share.';
      } else {
        batchInput.text = urls.join('\n');
        status = 'Received ${urls.length} shared links in Batch links.';
      }
    });
  }

  Future<void> analyze() async {
    final target = input.text.trim();
    if (target.isEmpty) {
      setState(() => status = 'Please enter a valid media URL.');
      return;
    }
    setState(() {
      busy = true;
      media = null;
      status = 'Analyzing link…';
    });
    try {
      final r = await http
          .post(
            Uri.parse('$api/info'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'url': target}),
          )
          .timeout(const Duration(minutes: 2));
      if (r.statusCode != 200) throw Exception(r.body);
      final decoded = jsonDecode(r.body) as Map<String, dynamic>;
      setState(() {
        media = decoded;
        selectedFormat = 'best';
        status = 'Ready';
      });
    } catch (e) {
      setState(() => status = 'Could not analyze: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> analyzeBatch() async {
    final tokens = batchInput.text
        .split(RegExp(r'\s+'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();

    final seen = <String>{};
    int invalidCount = 0;
    int duplicateCount = 0;

    for (final token in tokens) {
      final uri = Uri.tryParse(token);
      final isValid = uri != null &&
          (uri.scheme == 'http' || uri.scheme == 'https') &&
          uri.host.isNotEmpty;
      if (!isValid) {
        invalidCount++;
        continue;
      }
      if (!seen.add(token)) {
        duplicateCount++;
      }
    }

    final urls = seen.toList();
    if (urls.isEmpty) {
      setState(() => status = 'Enter one valid http/https URL per line.');
      return;
    }
    if (urls.length > 30) {
      setState(() => status =
          'Maximum 30 URLs per batch (found ${urls.length}). Please remove ${urls.length - 30} URL(s).');
      return;
    }

    setState(() {
      busy = true;
      batchResults = [];
      status = 'Analyzing ${urls.length} link(s)…';
    });
    try {
      final r = await http
          .post(
            Uri.parse('$api/batch/info'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'urls': urls}),
          )
          .timeout(const Duration(minutes: 5));
      if (r.statusCode != 200) throw Exception(r.body);
      final data = jsonDecode(r.body) as Map<String, dynamic>;
      final items = (data['items'] as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      final good = items.where((x) => x['ok'] == true).length;
      final notes = <String>[];
      if (duplicateCount > 0) notes.add('$duplicateCount duplicate(s) removed');
      if (invalidCount > 0) notes.add('$invalidCount invalid line(s) skipped');
      final suffix = notes.isEmpty ? '' : ' (${notes.join(', ')})';
      setState(() {
        batchResults = items;
        status =
            'Batch analysis: $good/${urls.length} links succeeded$suffix. Select an item below to download.';
      });
    } catch (e) {
      setState(() => status = 'Batch error: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  String sizeText(dynamic bytes) {
    if (bytes == null) return 'Size unknown';
    final n = (bytes as num).toDouble();
    if (n < 1024) return '${n.toStringAsFixed(0)} B';
    if (n < 1048576) return '${(n / 1024).toStringAsFixed(1)} KB';
    return '${(n / 1048576).toStringAsFixed(1)} MB';
  }

  String _sanitizeExt(dynamic raw) {
    final cleaned = (raw ?? '')
        .toString()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]'), '');
    return (cleaned.isNotEmpty && cleaned != 'unknown') ? cleaned : '';
  }

  String _resolveExtension() {
    if (audioOnly) return 'm4a';
    final formats = (media?['formats'] as List?) ?? const [];
    if (selectedFormat != 'best') {
      for (final f in formats) {
        if (f['format_id'].toString() == selectedFormat) {
          final ext = _sanitizeExt(f['ext']);
          if (ext.isNotEmpty) return ext;
        }
      }
    } else if (formats.length == 1) {
      final ext = _sanitizeExt(formats.first['ext']);
      if (ext.isNotEmpty) return ext;
    } else if (formats.isNotEmpty) {
      final exts = formats.map((f) => _sanitizeExt(f['ext'])).where((e) => e.isNotEmpty).toSet();
      if (exts.length == 1) return exts.first;
    }
    return 'mp4';
  }

  List<Map<String, dynamic>> _uniqueFormats() {
    final raw = (media?['formats'] as List?) ?? const [];
    final seen = <String>{};
    final result = <Map<String, dynamic>>[];
    for (final item in raw) {
      final f = Map<String, dynamic>.from(item as Map);
      final id = f['format_id'].toString();
      if (id == 'best' || !seen.add(id)) continue;
      result.add(f);
    }
    return result;
  }

  Future<void> startDownload() async {
    if (media == null || queueing) return;
    setState(() => queueing = true);
    final uri = Uri.parse('$api/download').replace(queryParameters: {
      'url': input.text.trim(),
      'format_id': selectedFormat,
      'audio_only': audioOnly.toString(),
    });
    try {
      final dir = await getDownloadsDirectory() ?? await getApplicationDocumentsDirectory();
      final title = (media!['title'] ?? 'media')
          .toString()
          .replaceAll(RegExp(r'[\\/:*?"<>|\r\n]'), '_')
          .trim();
      final safeBase = (title.isEmpty ? 'media' : title).substring(0, title.length.clamp(0, 90));
      final ext = _resolveExtension();
      final task = DownloadTask(
        url: uri.toString(),
        filename: '$safeBase.$ext',
        directory: dir.path,
        baseDirectory: BaseDirectory.root,
        updates: Updates.statusAndProgress,
        allowPause: true,
        retries: 3,
        displayName: title.isEmpty ? 'media' : title,
      );
      await FileDownloader().enqueue(task);
      if (mounted) {
        setState(() {
          downloadProgress = 0;
          status = 'Download queued in Android background downloader.';
        });
      }
    } catch (e) {
      if (mounted) setState(() => status = 'Queue error: $e');
    } finally {
      if (mounted) setState(() => queueing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final uniqueFormats = _uniqueFormats();
    final validIds = {'best', ...uniqueFormats.map((f) => f['format_id'].toString())};
    final effectiveFormat = validIds.contains(selectedFormat) ? selectedFormat : 'best';

    return Scaffold(
      appBar: AppBar(title: const Text('Media Downloader')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: input,
            decoration: const InputDecoration(
              labelText: 'Media URL',
              hintText: 'https://…',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          Semantics(
            button: true,
            label: 'Analyze media link',
            child: FilledButton.icon(
              onPressed: busy ? null : analyze,
              icon: busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.search),
              label: const Text('Analyze link'),
            ),
          ),
          if (media != null) ...[
            const SizedBox(height: 18),
            Text(media!['title'] ?? 'Media', style: Theme.of(context).textTheme.titleLarge),
            Text('Source: ${media!['extractor'] ?? 'Unknown'}'),
            Semantics(
              toggled: audioOnly,
              label: 'Audio only toggle',
              child: SwitchListTile(
                title: const Text('Audio only'),
                value: audioOnly,
                onChanged: (v) => setState(() => audioOnly = v),
              ),
            ),
            if (!audioOnly)
              DropdownButtonFormField<String>(
                value: effectiveFormat,
                decoration: const InputDecoration(labelText: 'Quality / format'),
                items: [
                  const DropdownMenuItem(value: 'best', child: Text('Best available')),
                  ...uniqueFormats.map((f) {
                    return DropdownMenuItem<String>(
                      value: f['format_id'].toString(),
                      child: Text(
                        '${f['resolution']} • ${f['ext']} • ${sizeText(f['filesize'])} • ${f['has_audio'] == true ? 'Audio' : 'Video'}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    );
                  }),
                ],
                onChanged: (v) => setState(() => selectedFormat = v ?? 'best'),
              ),
            const SizedBox(height: 12),
            Semantics(
              button: true,
              label: 'Download media in background',
              child: FilledButton.icon(
                onPressed: (busy || queueing) ? null : startDownload,
                icon: const Icon(Icons.download),
                label: const Text('Download in background'),
              ),
            ),
          ],
          if (downloadProgress != null) ...[
            const SizedBox(height: 12),
            LinearProgressIndicator(value: downloadProgress),
          ],
          const Divider(height: 32),
          Text('Batch links', style: Theme.of(context).textTheme.titleMedium),
          TextField(
            controller: batchInput,
            maxLines: 4,
            decoration: const InputDecoration(
              hintText: 'Paste multiple URLs, one per line',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          Semantics(
            button: true,
            label: 'Analyze batch links',
            child: OutlinedButton.icon(
              onPressed: busy ? null : analyzeBatch,
              icon: const Icon(Icons.playlist_add),
              label: const Text('Analyze batch'),
            ),
          ),
          if (batchResults.isNotEmpty) ...[
            const SizedBox(height: 12),
            ...batchResults.map((item) {
              final ok = item['ok'] == true;
              final data = ok ? Map<String, dynamic>.from(item['data'] as Map) : null;
              final title = ok ? (data!['title'] ?? item['url']).toString() : item['url'].toString();
              final subtitle = ok
                  ? '${data!['extractor'] ?? 'Media'} • ${(data['formats'] as List?)?.length ?? 0} format(s)'
                  : 'Error: ${item['error'] ?? 'Failed'}';
              return ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(ok ? Icons.check_circle : Icons.error, color: ok ? Colors.green : Colors.red),
                title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: ok
                    ? TextButton(
                        onPressed: () {
                          setState(() {
                            input.text = item['url'].toString();
                            media = data;
                            selectedFormat = 'best';
                            status = 'Loaded "$title" from batch.';
                          });
                        },
                        child: const Text('Select'),
                      )
                    : null,
              );
            }),
          ],
          const SizedBox(height: 18),
          Text(status),
          const SizedBox(height: 10),
          const Text(
            'Resume and segmented downloading depend on the source server and are not guaranteed in this MVP.',
            style: TextStyle(fontSize: 12, color: Colors.grey),
          ),
        ],
      ),
    );
  }
}
