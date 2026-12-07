import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

const _cookieChannel = MethodChannel('nazel/cookies');

Future<String> webviewCookies(String url) async {
  try {
    return (await _cookieChannel.invokeMethod<String>('getCookie', {'url': url})) ?? '';
  } catch (_) {
    return '';
  }
}

String siteName(String url) {
  final h = Uri.tryParse(url)?.host ?? '';
  for (final k in ['tiktok', 'instagram', 'facebook', 'twitter', 'x.com', 'vimeo', 'dailymotion', 'reddit']) {
    if (h.contains(k)) return k == 'x.com' ? 'X' : k[0].toUpperCase() + k.substring(1);
  }
  return h.isEmpty ? 'الموقع' : h;
}

String arabicError(String site, Object e) {
  final m = e.toString().replaceAll(RegExp(r'https?://\S+'), '<link>');
  final code = RegExp(r'HTTP (\d{3})').firstMatch(m)?.group(1);
  if (code == '403') return 'فشل التنزيل من $site: السيرفر رفض الطلب (403). شغّل الفيديو في المتصفح لحظة وجرب تاني.';
  if (code == '404' || code == '410') return 'فشل التنزيل من $site: رابط الفيديو انتهت صلاحيته ($code). حدّث الصفحة وجرب تاني.';
  if (code != null) return 'فشل التنزيل من $site: السيرفر رد بخطأ $code.';
  if (m.contains('SocketException') || m.contains('Failed host lookup')) return 'فشل التنزيل من $site: مفيش اتصال بالإنترنت.';
  if (m.contains('Empty file')) return 'فشل التنزيل من $site: الملف رجع فاضي.';
  return 'فشل التنزيل من $site: $m';
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const NazelApp());
}

class NazelApp extends StatelessWidget {
  const NazelApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Nazel',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
        darkTheme: ThemeData(
            colorSchemeSeed: Colors.teal,
            brightness: Brightness.dark,
            useMaterial3: true),
        home: const Shell(),
      );
}

/// One finished or running download shown on the Downloads tab.
class DlItem {
  DlItem(this.name, this.mime);
  final String name;
  final String mime;
  double? progress = 0;
  String state = 'Starting...';
  String? path; // public path (or app path if copy failed)
  bool inDownloads = false;
  bool done = false;
  bool failed = false;
}

/// A downloadable thing: a direct URL or a YouTube stream.
class Choice {
  Choice(this.label, this.filename, this.mime,
      {this.url, this.ytStream, this.headers, this.site = ''});
  final String label;
  final String filename;
  final String mime;
  final String? url;
  final StreamInfo? ytStream;
  final Map<String, String>? headers;
  final String site;
}

String mimeFor(String filename) {
  final ext = filename.contains('.') ? filename.split('.').last.toLowerCase() : '';
  const m = {
    'mp4': 'video/mp4',
    'm4v': 'video/x-m4v',
    'webm': 'video/webm',
    'mkv': 'video/x-matroska',
    'mov': 'video/quicktime',
    'm4a': 'audio/mp4',
    'mp3': 'audio/mpeg',
    'opus': 'audio/opus',
    'ogg': 'audio/ogg',
    'wav': 'audio/wav',
    'jpg': 'image/jpeg',
    'jpeg': 'image/jpeg',
    'png': 'image/png',
  };
  return m[ext] ?? 'application/octet-stream';
}

String safeName(String s) {
  var t = s.replaceAll(RegExp(r'[\\/:*?"<>|\r\n]'), '_').trim();
  if (t.isEmpty) t = 'media';
  return t.length > 80 ? t.substring(0, 80) : t;
}

class Shell extends StatefulWidget {
  const Shell({super.key});
  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  int tab = 0;
  final items = <DlItem>[];
  final yt = YoutubeExplode();

  @override
  void dispose() {
    yt.close();
    super.dispose();
  }

  /// Streams [c] to app storage on the phone, then publishes it to the public
  /// Downloads collection (MediaStore on Android 10+).
  Future<void> startDownload(Choice c) async {
    final item = DlItem(c.filename, c.mime);
    setState(() => items.insert(0, item));
    final tmpDir = await getApplicationSupportDirectory();
    final file = File('${tmpDir.path}/${DateTime.now().millisecondsSinceEpoch}_${c.filename}');
    IOSink? sink;
    try {
      sink = file.openWrite();
      int received = 0;
      int? total;
      Stream<List<int>> stream;
      http.Client? client;
      if (c.ytStream != null) {
        total = c.ytStream!.size.totalBytes;
        stream = yt.videos.streamsClient.get(c.ytStream!);
      } else {
        client = http.Client();
        final req = http.Request('GET', Uri.parse(c.url!));
        final hdrs = Map<String, String>.from(c.headers ?? {});
        // Merge the page's readable cookies with the WebView cookie jar
        // (which also holds HttpOnly cookies the CDN checks).
        // The page's own readable cookies go only to the page's host or its
        // subdomains; every other host gets just the scoped WebView jar.
        final pageHost = (Uri.tryParse(hdrs['Referer'] ?? '')?.host ?? '')
            .replaceFirst(RegExp(r'^(www|m)\.'), '');
        final mediaHost = Uri.parse(c.url!).host;
        final sameSite = pageHost.isNotEmpty &&
            (mediaHost == pageHost || mediaHost.endsWith('.$pageHost'));
        if (!sameSite) hdrs.remove('Cookie');
        final jar = await webviewCookies(c.url!);
        final merged = <String, String>{};
        for (final part in [hdrs['Cookie'] ?? '', jar].join(';').split(';')) {
          final i = part.indexOf('=');
          if (i > 0) merged[part.substring(0, i).trim()] = part.substring(i + 1).trim();
        }
        if (merged.isNotEmpty) {
          hdrs['Cookie'] = merged.entries.map((e) => '${e.key}=${e.value}').join('; ');
        }
        req.headers.addAll(hdrs);
        final resp = await client.send(req);
        if (resp.statusCode >= 400) {
          throw Exception('HTTP ${resp.statusCode}');
        }
        total = (resp.contentLength != null && resp.contentLength! > 0)
            ? resp.contentLength
            : null;
        stream = resp.stream;
      }
      var lastUi = DateTime.now();
      await for (final chunk in stream) {
        sink.add(chunk);
        received += chunk.length;
        if (DateTime.now().difference(lastUi).inMilliseconds > 300 && mounted) {
          lastUi = DateTime.now();
          setState(() {
            item.progress = total != null && total > 0 ? received / total : null;
            item.state = 'Downloading ${(received / 1048576).toStringAsFixed(1)} MB';
          });
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;
      client?.close();
      if (received == 0) throw Exception('Empty file');
      if (mounted) setState(() => item.state = 'Saving to Downloads...');

      // Rename to the clean filename inside app storage, then publish.
      final clean = File('${tmpDir.path}/${c.filename}');
      if (await clean.exists()) await clean.delete();
      final ready = await file.rename(clean.path);
      String? pub;
      try {
        pub = await FileDownloader().moveFileToSharedStorage(
            ready.path, SharedStorage.downloads,
            mimeType: c.mime);
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        item.done = true;
        item.progress = 1;
        item.path = pub ?? ready.path;
        item.inDownloads = pub != null;
        item.state = pub != null
            ? 'Saved in Downloads'
            : 'Saved inside the app (could not copy to Downloads)';
      });
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      if (file.existsSync()) file.deleteSync();
      if (!mounted) return;
      setState(() {
        item.failed = true;
        item.progress = null;
        item.state = arabicError(c.site, e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(index: tab, children: [
        BrowserPage(yt: yt, onDownload: (c) {
          startDownload(c);
          ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Downloading ${c.filename}')));
        }),
        DownloadsPage(items: items),
      ]),
      bottomNavigationBar: NavigationBar(
        selectedIndex: tab,
        onDestinationSelected: (i) => setState(() => tab = i),
        destinations: [
          const NavigationDestination(icon: Icon(Icons.public), label: 'Browser'),
          NavigationDestination(
              icon: Badge(
                  isLabelVisible: items.any((e) => !e.done && !e.failed),
                  child: const Icon(Icons.download)),
              label: 'Downloads'),
        ],
      ),
    );
  }
}

class DownloadsPage extends StatelessWidget {
  const DownloadsPage({super.key, required this.items});
  final List<DlItem> items;

  Future<void> _open(BuildContext context, DlItem it) async {
    if (it.path == null) return;
    final ok = await FileDownloader().openFile(filePath: it.path, mimeType: it.mime);
    if (!ok && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No app on this phone can open that file.')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Text('Downloads', style: Theme.of(context).textTheme.headlineSmall)),
        Expanded(
          child: items.isEmpty
              ? const Center(child: Text('Nothing downloaded yet.\nOpen a site in Browser and tap the download button.', textAlign: TextAlign.center))
              : ListView.builder(
                  itemCount: items.length,
                  itemBuilder: (context, i) {
                    final it = items[i];
                    return Card(
                      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      child: ListTile(
                        leading: Icon(
                          it.failed
                              ? Icons.error
                              : it.done
                                  ? Icons.check_circle
                                  : Icons.downloading,
                          color: it.failed
                              ? Colors.red
                              : it.done
                                  ? Colors.green
                                  : null,
                        ),
                        title: Text(it.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                        subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(it.state),
                          if (!it.done && !it.failed)
                            Padding(
                                padding: const EdgeInsets.only(top: 6),
                                child: LinearProgressIndicator(value: it.progress)),
                        ]),
                        trailing: it.done
                            ? TextButton(onPressed: () => _open(context, it), child: const Text('Open'))
                            : null,
                        onTap: it.done ? () => _open(context, it) : null,
                      ),
                    );
                  },
                ),
        ),
      ]),
    );
  }
}

const _sites = <(String, String, IconData)>[
  ('YouTube', 'https://m.youtube.com', Icons.smart_display),
  ('TikTok', 'https://www.tiktok.com', Icons.music_video),
  ('Facebook', 'https://m.facebook.com', Icons.facebook),
  ('Instagram', 'https://www.instagram.com', Icons.photo_camera),
  ('X', 'https://x.com', Icons.alternate_email),
  ('Vimeo', 'https://vimeo.com', Icons.movie),
  ('Dailymotion', 'https://www.dailymotion.com', Icons.play_circle),
  ('Reddit', 'https://www.reddit.com', Icons.forum),
];

// Hosts whose page navigations are blocked (ads/trackers).
const _blockedHosts = [
  'doubleclick.net',
  'googlesyndication.com',
  'googleadservices.com',
  'adservice.google.com',
  'adnxs.com',
  'taboola.com',
  'outbrain.com',
  'popads.net',
  'propellerads.com',
  'exoclick.com',
  'adsterra.com',
  'mgid.com',
];

const _js = r'''
(function(){
  if (window.__nz) return; window.__nz = 1;
  function send(u,k){
    try{
      if(!u || u.indexOf('http') !== 0) return;
      Nazel.postMessage(JSON.stringify({url:u,kind:k,title:document.title,page:location.href,cookie:document.cookie}));
    }catch(e){}
  }
  function scan(){
    document.querySelectorAll('video,audio').forEach(function(v){
      send(v.currentSrc || v.src, v.tagName.toLowerCase());
      v.querySelectorAll('source').forEach(function(s){ send(s.src, v.tagName.toLowerCase()); });
    });
    var og = document.querySelector('meta[property="og:video"],meta[property="og:video:url"]');
    if (og) send(og.content, 'video');
  }
  function jsonScan(){
    try{
      var el = document.getElementById('__UNIVERSAL_DATA_FOR_REHYDRATION__');
      if(!el) return;
      var d = JSON.parse(el.textContent);
      var seen = {};
      (function walk(o){
        if(!o || typeof o !== 'object') return;
        if(Array.isArray(o)){ o.forEach(walk); return; }
        for(var k in o){
          var v = o[k];
          if((k === 'playAddr' || k === 'downloadAddr') && typeof v === 'string' && v.indexOf('http') === 0 && !seen[v]){
            seen[v] = 1;
            try{ Nazel.postMessage(JSON.stringify({url:v,kind:'video',json:true,title:document.title,page:location.href,cookie:document.cookie})); }catch(e){}
          } else walk(v);
        }
      })(d);
    }catch(e){}
  }
  setInterval(function(){ scan(); jsonScan(); }, 1500); scan(); jsonScan();
  var st = document.createElement('style');
  st.textContent = 'ins.adsbygoogle,.adsbygoogle,[id^="google_ads"],[class*="ad-banner"],[class*="adslot"],ytd-ad-slot-renderer,.ytp-ad-module,.video-ads,ytm-promoted-sparkles-web-renderer,ytm-companion-slot{display:none !important}';
  (document.head || document.documentElement).appendChild(st);
})();
''';

class BrowserPage extends StatefulWidget {
  const BrowserPage({super.key, required this.yt, required this.onDownload});
  final YoutubeExplode yt;
  final void Function(Choice) onDownload;
  @override
  State<BrowserPage> createState() => _BrowserPageState();
}

class _BrowserPageState extends State<BrowserPage> {
  late final WebViewController web;
  final urlCtl = TextEditingController();
  bool showHome = true;
  bool canBack = false;
  int progress = 100;
  String currentUrl = '';
  String ua = '';
  final detected = <String, Map<String, dynamic>>{};

  bool get isYoutube {
    final u = Uri.tryParse(currentUrl);
    if (u == null) return false;
    final h = u.host;
    return (h.endsWith('youtube.com') &&
            (u.path.startsWith('/watch') || u.path.startsWith('/shorts/'))) ||
        h == 'youtu.be';
  }

  @override
  void initState() {
    super.initState();
    web = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel('Nazel', onMessageReceived: _onMedia)
      ..setNavigationDelegate(NavigationDelegate(
        onNavigationRequest: (req) {
          final h = Uri.tryParse(req.url)?.host ?? '';
          if (_blockedHosts.any((b) => h == b || h.endsWith('.$b'))) {
            return NavigationDecision.prevent;
          }
          if (!req.url.startsWith('http')) return NavigationDecision.prevent;
          return NavigationDecision.navigate;
        },
        onPageStarted: (u) => setState(() {
          currentUrl = u;
          urlCtl.text = u;
          detected.clear();
        }),
        onProgress: (p) => setState(() => progress = p),
        onPageFinished: (u) async {
          currentUrl = u;
          await web.runJavaScript(_js);
          final b = await web.canGoBack();
          if (mounted) setState(() => canBack = b);
        },
        onUrlChange: (c) {
          if (c.url != null && mounted) {
            setState(() {
              currentUrl = c.url!;
              urlCtl.text = c.url!;
            });
          }
        },
      ));
    web.runJavaScriptReturningResult('navigator.userAgent').then((v) {
      ua = v.toString().replaceAll('"', '');
    }, onError: (_) {});
  }

  void _onMedia(JavaScriptMessage m) {
    try {
      final d = jsonDecode(m.message) as Map<String, dynamic>;
      final u = d['url'] as String;
      if (u.contains('.m3u8') || u.contains('.mpd')) return; // streaming playlists unsupported
      if (u.contains('googlevideo.com') && isYoutube) return; // handled by YouTube path
      if (!detected.containsKey(u) && mounted) {
        setState(() => detected[u] = d);
      }
    } catch (_) {}
  }

  void go(String text) {
    var t = text.trim();
    if (t.isEmpty) return;
    Uri uri;
    if (t.contains(' ') || !t.contains('.')) {
      uri = Uri.https('www.google.com', '/search', {'q': t});
    } else {
      uri = Uri.parse(t.startsWith('http') ? t : 'https://$t');
    }
    setState(() => showHome = false);
    web.loadRequest(uri);
  }

  String _ext(String url, String kind) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    final m = RegExp(r'\.(mp4|webm|mkv|mov|m4v|m4a|mp3|ogg|opus|wav)$').firstMatch(path);
    if (m != null) return m.group(1)!;
    return kind == 'audio' ? 'm4a' : 'mp4';
  }

  Future<void> _showDownloads() async {
    final choices = <Choice>[];
    String? error;
    if (isYoutube) {
      showDialog(
          context: context,
          barrierDismissible: false,
          builder: (_) => const Center(child: CircularProgressIndicator()));
      try {
        final video = await widget.yt.videos.get(currentUrl);
        final man = await widget.yt.videos.streamsClient.getManifest(video.id);
        final base = safeName(video.title);
        final muxed = man.muxed.toList()
          ..sort((a, b) => b.videoResolution.height.compareTo(a.videoResolution.height));
        for (final s in muxed) {
          choices.add(Choice(
              'Video ${s.videoQuality.name} (${s.container.name}) - ${(s.size.totalBytes / 1048576).toStringAsFixed(1)} MB',
              '$base ${s.videoResolution.height}p.${s.container.name}',
              mimeFor('x.${s.container.name}'),
              ytStream: s));
        }
        final audio = man.audioOnly.toList()
          ..sort((a, b) => b.bitrate.compareTo(a.bitrate));
        if (audio.isNotEmpty) {
          final s = audio.first;
          choices.add(Choice(
              'Audio only (${s.container.name}) - ${(s.size.totalBytes / 1048576).toStringAsFixed(1)} MB',
              '$base.${s.container.name == 'mp4' ? 'm4a' : s.container.name}',
              mimeFor('x.${s.container.name == 'mp4' ? 'm4a' : s.container.name}'),
              ytStream: s));
        }
        if (choices.isEmpty) error = 'YouTube returned no downloadable streams for this video.';
      } catch (e) {
        error = 'Could not read this YouTube video: $e';
      }
      if (mounted) Navigator.of(context).pop();
    } else {
      var n = 1;
      final all = detected.values.toList();
      final jsonOnes = all.where((d) => d['json'] == true).toList();
      final usable = jsonOnes.isNotEmpty ? jsonOnes : all;
      for (final d in usable) {
        final u = d['url'] as String;
        final kind = d['kind'] as String;
        final ext = _ext(u, kind);
        final title = safeName((d['title'] as String?) ?? 'media');
        final headers = <String, String>{
          if (ua.isNotEmpty) 'User-Agent': ua,
          'Referer': (d['page'] as String?) ?? currentUrl,
          if ((d['cookie'] as String?)?.isNotEmpty ?? false) 'Cookie': d['cookie'] as String,
        };
        choices.add(Choice(
            '${kind == 'audio' ? 'Audio' : 'Video'} $n - ${Uri.parse(u).host}',
            '$title${usable.length > 1 ? ' $n' : ''}.$ext',
            mimeFor('x.$ext'),
            url: u,
            site: siteName(currentUrl),
            headers: headers));
        n++;
      }
      if (choices.isEmpty) {
        error = 'No downloadable media found on this page yet. Start playing the video, then tap again.';
      }
    }
    if (!mounted) return;
    if (error != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
      return;
    }
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text('Choose what to download',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600))),
          for (final c in choices)
            ListTile(
              leading: const Icon(Icons.download),
              title: Text(c.label),
              subtitle: Text(c.filename, maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: () {
                Navigator.pop(ctx);
                widget.onDownload(c);
              },
            ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final count = isYoutube ? 1 : detected.length;
    return PopScope(
      canPop: !(canBack && !showHome),
      onPopInvokedWithResult: (didPop, _) async {
        if (!didPop && await web.canGoBack()) web.goBack();
      },
      child: Scaffold(
        appBar: AppBar(
          titleSpacing: 8,
          title: TextField(
            controller: urlCtl,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.go,
            onSubmitted: go,
            decoration: InputDecoration(
              hintText: 'Search or type a link',
              isDense: true,
              filled: true,
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
              prefixIcon: const Icon(Icons.search),
            ),
          ),
          actions: [
            IconButton(
                icon: const Icon(Icons.home),
                onPressed: () => setState(() => showHome = true)),
            IconButton(
                icon: const Icon(Icons.refresh),
                onPressed: showHome ? null : () => web.reload()),
          ],
          bottom: (!showHome && progress < 100)
              ? PreferredSize(
                  preferredSize: const Size.fromHeight(2),
                  child: LinearProgressIndicator(value: progress / 100))
              : null,
        ),
        body: Stack(children: [
          Offstage(offstage: showHome, child: WebViewWidget(controller: web)),
          if (showHome)
            GridView.count(
              crossAxisCount: 4,
              padding: const EdgeInsets.all(16),
              children: [
                for (final s in _sites)
                  InkWell(
                    onTap: () => go(s.$2),
                    child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                      CircleAvatar(radius: 26, child: Icon(s.$3)),
                      const SizedBox(height: 6),
                      Text(s.$1, style: const TextStyle(fontSize: 12)),
                    ]),
                  ),
              ],
            ),
        ]),
        floatingActionButton: showHome
            ? null
            : FloatingActionButton.extended(
                onPressed: _showDownloads,
                icon: Badge(
                    isLabelVisible: count > 0,
                    label: Text('$count'),
                    child: const Icon(Icons.download)),
                label: const Text('Download'),
              ),
      ),
    );
  }
}
