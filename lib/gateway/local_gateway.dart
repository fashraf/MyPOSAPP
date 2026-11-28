import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// The till, served from the phone, so it starts without internet.
///
/// The WebView opens `http://127.0.0.1:<port>`, and this gateway forwards every
/// request to the POS server. On the way it keeps the web app's own files —
/// the page and its built /assets/ — on the phone:
///
///   - the page, network first (online, every start gets the latest deploy;
///     offline, the last one seen);
///   - /assets/*, cache first: their names carry a content hash, so a kept
///     copy is never stale. Once a new page is seen, every file it can load
///     (including screens not opened yet) is fetched in the background, so
///     the whole till works offline, not only the screens already visited.
///
/// The API is never kept here: sales, prices and stock are the server's, and
/// the till keeps its own offline copies where it can say how old they are.
/// With no server an API request fails as a network error, at once, so the
/// till queues the order instead of waiting.
///
/// Why not the page's own service worker (public/sw.js): browsers allow one
/// only on https:// or localhost. The server is plain http, so it never
/// registered, nothing was cached, and the app showed «Cannot reach the POS»
/// whenever it opened without internet.
class LocalGateway {
  LocalGateway._(this._server, this.remote, this._cache);

  /// Fixed, because the page's storage (the offline order queue, the saved
  /// catalog) belongs to its origin, port included: a different port would
  /// be a till with an empty queue.
  static const ports = [47231, 47232, 47233];

  static LocalGateway? _current;

  final HttpServer _server;

  /// The POS server, e.g. http://8.213.87.134.
  final Uri remote;

  final Directory _cache;

  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6)
    ..idleTimeout = const Duration(seconds: 15)
    ..autoUncompress = false;

  /// What the WebView opens.
  Uri get local => Uri(
    scheme: 'http',
    host: InternetAddress.loopbackIPv4.address,
    port: _server.port,
    path: remote.path.isEmpty ? '/' : remote.path,
  );

  /// The gateway for [remote], started once and reused.
  static Future<LocalGateway> start(Uri remote) async {
    final current = _current;
    if (current != null && current.remote == remote) return current;
    await current?.stop();

    HttpServer? server;
    Object? lastError;
    for (final port in ports) {
      try {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
        break;
      } catch (error) {
        lastError = error;
      }
    }
    if (server == null) throw StateError('No free local port: $lastError');

    final support = await getApplicationSupportDirectory();
    final name = '${remote.host}_${remote.port}'.replaceAll(
      RegExp(r'[^A-Za-z0-9_.-]'),
      '_',
    );
    final cache = Directory('${support.path}/shell/$name');
    await cache.create(recursive: true);

    /* Only what the server itself sends. */
    server.defaultResponseHeaders.clear();
    final gateway = LocalGateway._(server, remote, cache);
    server.listen(gateway._handle, onError: (Object _) {});
    return _current = gateway;
  }

  Future<void> stop() async {
    await _server.close(force: true);
    _client.close(force: true);
    if (identical(_current, this)) _current = null;
  }

  /*──────────────────────────────────────────────────────── requests ──*/

  static bool _isServerPath(String path) =>
      path == '/api' ||
      path.startsWith('/api/') ||
      path == '/health' ||
      path.startsWith('/swagger') ||
      path.startsWith('/admin');

  Future<void> _handle(HttpRequest request) async {
    try {
      final path = request.uri.path;
      if (request.method == 'GET' && !_isServerPath(path)) {
        await _shell(request);
      } else {
        await _forward(request);
      }
    } catch (error) {
      debugPrint('Gateway ${request.method} ${request.uri}: $error');
      await _fail(request);
    }
  }

  /// Passed through to the server as it is, streamed both ways.
  Future<void> _forward(HttpRequest request) async {
    final upstream = await _client.openUrl(
      request.method,
      _remoteUri(request.uri),
    );
    upstream.followRedirects = false;
    _copyRequestHeaders(request, upstream);
    upstream.contentLength =
        request.contentLength < 0 && !request.headers.chunkedTransferEncoding
        ? 0
        : request.contentLength;
    await upstream.addStream(request);

    /* A request lost on a dropped connection would otherwise wait forever,
       and the till's sync with it. */
    final response = await upstream.close().timeout(
      const Duration(seconds: 60),
      onTimeout: () {
        upstream.abort();
        throw TimeoutException('No answer from the server');
      },
    );

    final out = request.response;
    out.statusCode = response.statusCode;
    response.headers.forEach((name, values) {
      if (_hopByHop.contains(name)) return;
      out.headers.set(
        name,
        name == HttpHeaders.locationHeader ? values.map(_toLocal) : values,
      );
    });
    out.contentLength = response.contentLength;
    await response.pipe(out);
  }

  /// The web app's own files: the page, its assets, the icon.
  Future<void> _shell(HttpRequest request) async {
    final path = request.uri.path;

    /* The page's service worker would be a second cache over this one, and
       an older copy of the till could outlive a deploy in it. */
    if (path == '/sw.js') {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    final isAsset = path.startsWith('/assets/');
    final accept = request.headers.value(HttpHeaders.acceptHeader) ?? '';
    final isPage =
        !isAsset &&
        (accept.contains('text/html') || !path.split('/').last.contains('.'));
    final key = isPage ? '/index.html' : path;

    if (isAsset) {
      final kept = await _read(key);
      if (kept != null) return _send(request, kept, immutable: true);
    }

    _Kept? fresh;
    int? status;
    try {
      final got = await _fetch(request.uri).timeout(const Duration(seconds: 8));
      status = got.$1;
      if (status == HttpStatus.ok) {
        final body = got.$2!;
        fresh = body;
        await _write(key, body);
        if (isPage) unawaited(_keepWholeApp(body));
      } else if (status < 500) {
        /* A real answer (404 for a missing file): the page should see it. */
        request.response.statusCode = status;
        await request.response.close();
        return;
      }
    } catch (error) {
      debugPrint('Gateway offline for $path: $error');
    }

    final body = fresh ?? await _read(key);
    if (body == null) {
      /* Never loaded online on this phone: nothing to offer. The WebView
         reports the failure and the app shows its offline page. */
      if (status != null) {
        request.response.statusCode = status;
        await request.response.close();
        return;
      }
      return _fail(request);
    }
    await _send(request, body, immutable: isAsset);
  }

  /// One shell file from the server, uncompressed, whole.
  Future<(int, _Kept?)> _fetch(Uri uri) async {
    final upstream = await _client.getUrl(_remoteUri(uri));
    upstream.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    final response = await upstream.close();
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      return (response.statusCode, null);
    }
    final bytes = await response.fold<BytesBuilder>(
      BytesBuilder(copy: false),
      (all, chunk) => all..add(chunk),
    );
    return (
      HttpStatus.ok,
      _Kept(
        response.headers.contentType?.toString() ?? 'application/octet-stream',
        bytes.takeBytes(),
      ),
    );
  }

  Future<void> _send(
    HttpRequest request,
    _Kept body, {
    required bool immutable,
  }) async {
    final out = request.response;
    out.statusCode = HttpStatus.ok;
    out.headers.set(HttpHeaders.contentTypeHeader, body.type);
    out.headers.set(
      HttpHeaders.cacheControlHeader,
      immutable ? 'public, max-age=31536000, immutable' : 'no-cache',
    );
    out.contentLength = body.bytes.length;
    out.add(body.bytes);
    await out.close();
  }

  /// Fails the way a dead network does, so fetch() rejects and the page
  /// treats it as offline (not as a server error).
  Future<void> _fail(HttpRequest request) async {
    try {
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.destroy();
    } catch (_) {
      /* Headers already sent: the stream is cut instead. */
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  /*───────────────────────────────────────────────── the whole app ──*/

  String? _keptVersion;
  bool _keeping = false;

  static final _assetRef = RegExp(
    r'''assets/[A-Za-z0-9_\-.]+\.(?:js|css|woff2?|ttf|svg|png|jpe?g|webp|json)''',
  );

  /// Every file the page can load, fetched once per deploy, and files from
  /// older deploys removed. Screens split into their own files (Orders,
  /// Settings…) then open offline too, even if never opened online.
  Future<void> _keepWholeApp(_Kept page) async {
    final version = '${page.bytes.length}:${Object.hashAll(page.bytes)}';
    if (_keeping || version == _keptVersion) return;
    _keeping = true;
    try {
      final wanted = <String>{};
      final queue = <String>[utf8.decode(page.bytes, allowMalformed: true)];
      while (queue.isNotEmpty) {
        for (final match in _assetRef.allMatches(queue.removeLast())) {
          final path = '/${match.group(0)}';
          if (!wanted.add(path)) continue;
          var kept = await _read(path);
          if (kept == null) {
            final got = await _fetch(Uri(path: path));
            if (got.$2 == null) continue;
            kept = got.$2!;
            await _write(path, kept);
          }
          if (path.endsWith('.js') || path.endsWith('.css')) {
            queue.add(utf8.decode(kept.bytes, allowMalformed: true));
          }
        }
      }

      final assets = Directory('${_cache.path}/assets');
      if (await assets.exists()) {
        await for (final file in assets.list()) {
          final name = file.uri.pathSegments.last;
          final path = '/assets/${name.replaceAll(RegExp(r'\.type$'), '')}';
          if (!wanted.contains(path)) await file.delete();
        }
      }
      _keptVersion = version;
      debugPrint('Gateway: ${wanted.length} files kept for offline');
    } catch (error) {
      /* Tried again on the next start, or the next page load. */
      debugPrint('Gateway: keeping the app offline failed: $error');
    } finally {
      _keeping = false;
    }
  }

  /*──────────────────────────────────────────────────────── storage ──*/

  File _file(String path) =>
      File('${_cache.path}${path.replaceAll('..', '_')}');

  Future<_Kept?> _read(String path) async {
    final file = _file(path);
    final type = File('${file.path}.type');
    try {
      if (!await file.exists()) return null;
      return _Kept(
        await type.exists()
            ? await type.readAsString()
            : 'application/octet-stream',
        await file.readAsBytes(),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _write(String path, _Kept body) async {
    final file = _file(path);
    await file.parent.create(recursive: true);
    /* Written aside and renamed, so a half-written file is never served. */
    final part = File('${file.path}.part');
    await part.writeAsBytes(body.bytes, flush: true);
    await part.rename(file.path);
    await File('${file.path}.type').writeAsString(body.type);
  }

  /*──────────────────────────────────────────────────────── helpers ──*/

  static const _hopByHop = {
    'connection',
    'keep-alive',
    'transfer-encoding',
    'content-length',
    'upgrade',
    'proxy-connection',
  };

  Uri _remoteUri(Uri local) => remote.replace(
    path: local.path,
    query: local.hasQuery ? local.query : null,
  );

  String get _localOrigin =>
      'http://${InternetAddress.loopbackIPv4.address}:${_server.port}';

  String get _remoteOrigin => remote.origin;

  /// A redirect to the server stays inside the gateway.
  String _toLocal(String url) => url.startsWith(_remoteOrigin)
      ? '$_localOrigin${url.substring(_remoteOrigin.length)}'
      : url;

  void _copyRequestHeaders(HttpRequest from, HttpClientRequest to) {
    from.headers.forEach((name, values) {
      if (_hopByHop.contains(name) || name == HttpHeaders.hostHeader) return;
      for (final value in values) {
        /* The server sees its own origin, as if the page were loaded from it. */
        final v = (name == 'origin' || name == HttpHeaders.refererHeader)
            ? value.replaceFirst(_localOrigin, _remoteOrigin)
            : value;
        to.headers.add(name, v, preserveHeaderCase: true);
      }
    });
  }
}

class _Kept {
  _Kept(this.type, this.bytes);
  final String type;
  final Uint8List bytes;
}
