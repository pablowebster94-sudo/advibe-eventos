import 'dart:async';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

enum _Result { ok, rejected, retry }

@pragma('vm:entry-point')
void startCallback() {
  FlutterForegroundTask.setTaskHandler(UploadTaskHandler());
}

class UploadTaskHandler extends TaskHandler {
  String _serverUrl = '';
  String _eventToken = '';
  String _eventSlug = '';
  String _clientId = 'android';
  String _watchPath = '';

  int _uploaded = 0;
  int _queue = 0;
  String? _lastError;
  bool _busy = false;

  Set<String> _uploadedHashes = {};
  // "ruta|tamaño" de archivos ya resueltos (subidos u omitidos): no se vuelven a leer.
  Set<String> _doneFiles = {};
  SharedPreferences? _prefs;

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    _prefs = await SharedPreferences.getInstance();
    await _prefs!.reload();
    _serverUrl = _prefs!.getString('cfg_server') ?? '';
    _eventToken = _prefs!.getString('cfg_token') ?? '';
    _eventSlug = _prefs!.getString('cfg_slug') ?? '';
    _clientId = _prefs!.getString('cfg_client_id') ?? 'android';
    _watchPath = _prefs!.getString('cfg_path') ?? '';
    _uploadedHashes = (_prefs!.getStringList('uploaded_hashes') ?? []).toSet();
    _doneFiles = (_prefs!.getStringList('done_files') ?? []).toSet();
    _uploaded = _prefs!.getInt('stat_uploaded') ?? 0;
    await _baselineIfNeeded();
  }

  String _fileKey(File f) => '${f.path}|${f.lengthSync()}';

  List<File> _listPhotos(Directory dir) => dir
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => _isPhoto(f.path))
      .toList();

  /// La primera vez que se inicia un evento, las fotos que YA estaban en la
  /// carpeta (de eventos anteriores) se marcan como vistas y no se suben.
  Future<void> _baselineIfNeeded() async {
    final onlyNew = _prefs!.getBool('cfg_only_new') ?? true;
    final flag = 'baseline_$_eventSlug';
    if (!onlyNew || (_prefs!.getBool(flag) ?? false)) return;
    try {
      final dir = _resolveDir();
      if (dir.existsSync()) {
        for (final f in _listPhotos(dir)) {
          _doneFiles.add(_fileKey(f));
        }
        await _prefs!.setStringList('done_files', _doneFiles.toList());
      }
      await _prefs!.setBool(flag, true);
    } catch (e) {
      _lastError = 'Baseline: $e';
    }
  }

  @override
  Future<void> onRepeatEvent(DateTime timestamp) async {
    if (_busy) return;
    _busy = true;
    try {
      await _scan();
    } catch (e) {
      _lastError = e.toString();
    }
    _busy = false;
    _send();
  }

  void _send() {
    FlutterForegroundTask.sendDataToMain({
      'uploaded': _uploaded,
      'queue': _queue,
      'error': _lastError,
    });
    FlutterForegroundTask.updateService(
      notificationTitle: 'AdVibe Auto Upload',
      notificationText: 'Subidas: $_uploaded  ·  En cola: $_queue',
    );
  }

  Directory _resolveDir() {
    final withDcim = Directory('$_watchPath/DCIM');
    if (withDcim.existsSync()) return withDcim;
    return Directory(_watchPath);
  }

  bool _isPhoto(String path) {
    final name = path.split('/').last.toLowerCase();
    if (name.startsWith('.') || name.contains('.pending-')) return false;
    if (name.endsWith('.arw') || name.endsWith('.raw') || name.endsWith('.dng')) return false;
    return name.endsWith('.jpg') || name.endsWith('.jpeg') ||
           name.endsWith('.png') || name.endsWith('.webp') || name.endsWith('.heic');
  }

  Future<void> _scan() async {
    final dir = _resolveDir();
    if (!dir.existsSync()) {
      _lastError = 'Carpeta no encontrada: ${dir.path}';
      return;
    }

    final photos = _listPhotos(dir);

    for (final photo in photos) {
      String? key;
      try {
        key = _fileKey(photo);
      } catch (_) {
        key = null; // el archivo desapareció entre el listado y la lectura
      }
      if (key == null || _doneFiles.contains(key)) continue;

      // Archivo vacio o modificado hace menos de 3 s: aun se esta escribiendo.
      try {
        if (photo.lengthSync() == 0 ||
            DateTime.now().difference(photo.lastModifiedSync()).inSeconds < 3) {
          continue;
        }
      } catch (_) {
        continue;
      }

      final List<int> bytes;
      try {
        bytes = await photo.readAsBytes();
      } catch (_) {
        continue;
      }
      final hash = sha256.convert(bytes).toString();
      if (_uploadedHashes.contains(hash)) {
        _doneFiles.add(key);
        await _prefs!.setStringList('done_files', _doneFiles.toList());
        continue;
      }

      _queue++;
      _send();
      final result = await _upload(photo, bytes, hash);
      _queue--;
      if (result == _Result.retry) {
        _send();
        break; // sin red / servidor caido: reintentar en el siguiente ciclo
      }
      if (result == _Result.ok || result == _Result.rejected) {
        // 'rejected' = el servidor dijo que esta foto nunca sera valida: no reintentar.
        final ok = result == _Result.ok;
        if (!ok) _uploadedHashes.add(hash);
        if (ok) {
          _uploaded++;
          _uploadedHashes.add(hash);
          _lastError = null;
        }
        _doneFiles.add(key);
        await _prefs!.setStringList('uploaded_hashes', _uploadedHashes.toList());
        await _prefs!.setStringList('done_files', _doneFiles.toList());
        await _prefs!.setInt('stat_uploaded', _uploaded);
      }
      _send();
    }
  }

  Future<_Result> _upload(File photo, List<int> bytes, String hash) async {
    try {
      final fname = photo.path.split('/').last;
      final lower = fname.toLowerCase();
      final mime = lower.endsWith('.png')
          ? 'image/png'
          : lower.endsWith('.webp')
              ? 'image/webp'
              : lower.endsWith('.heic')
                  ? 'image/heic'
                  : 'image/jpeg';

      final request = http.MultipartRequest('POST', Uri.parse('$_serverUrl/api/ingest'));
      request.headers['Authorization'] = 'Bearer $_eventToken';
      // El evento se identifica solo por el token (Bearer). La idempotencyKey sale
      // del hash de la foto: si se pierde la respuesta y se reintenta, el servidor
      // la reconoce (duplicate:true) y no crea otra copia.
      request.fields['idempotencyKey'] = const Uuid().v5(Namespace.url.value, hash);
      request.fields['clientId'] = _clientId;
      try {
        request.fields['capturedAt'] =
            photo.lastModifiedSync().toUtc().toIso8601String();
      } catch (_) {}
      request.files.add(http.MultipartFile.fromBytes(
        'photo', bytes, filename: fname, contentType: MediaType.parse(mime),
      ));

      final response = await request.send().timeout(const Duration(seconds: 60));
      final code = response.statusCode;
      if (code == 200 || code == 201) return _Result.ok;

      final body = await response.stream.bytesToString();
      _lastError = '$code $body';
      if (code == 413 || code == 415 || code == 422) return _Result.rejected;
      return _Result.retry; // 401 token malo, 5xx, etc.
    } catch (e) {
      _lastError = e.toString();
      return _Result.retry;
    }
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}
}
