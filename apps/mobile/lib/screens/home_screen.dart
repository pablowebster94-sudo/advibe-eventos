import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../services/upload_service.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({Key? key}) : super(key: key);

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final serverController = TextEditingController();
  final tokenController = TextEditingController();
  final slugController = TextEditingController();
  bool hideToken = true;
  String? testResult;
  bool testing = false;

  static const _defaultServer = 'https://backend-production-09a24.up.railway.app';
  static const _defaultSlug = 'pase-del-nino-viajero';

  static const _defaultPath = '/storage/emulated/0/DCIM/Imaging Edge Mobile';

  String? selectedPath;
  bool onlyNew = true;
  bool isRunning = false;
  int uploaded = 0;
  int queue = 0;
  String? lastError;

  SharedPreferences? prefs;

  @override
  void initState() {
    super.initState();
    FlutterForegroundTask.addTaskDataCallback(_onData);
    _init();
  }

  void _onData(Object data) {
    if (data is Map) {
      setState(() {
        uploaded = data['uploaded'] ?? uploaded;
        queue = data['queue'] ?? queue;
        lastError = data['error'];
      });
    }
  }

  Future<void> _init() async {
    prefs = await SharedPreferences.getInstance();
    // El token NO viene en el codigo: se escribe en la app y queda guardado.
    serverController.text = prefs!.getString('cfg_server') ?? _defaultServer;
    tokenController.text = prefs!.getString('cfg_token') ?? '';
    slugController.text = prefs!.getString('cfg_slug') ?? _defaultSlug;
    if (prefs!.getString('cfg_client_id') == null) {
      await prefs!.setString('cfg_client_id', const Uuid().v4());
    }
    final running = await FlutterForegroundTask.isRunningService;
    setState(() {
      selectedPath = prefs!.getString('cfg_path') ?? _defaultPath;
      onlyNew = prefs!.getBool('cfg_only_new') ?? true;
      uploaded = prefs!.getInt('stat_uploaded') ?? 0;
      isRunning = running;
    });
    _initService();
  }

  void _initService() {
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'advibe_upload',
        channelName: 'AdVibe Auto Upload',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.repeat(3000),
        autoRunOnBoot: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
  }

  Future<void> _saveConfig() async {
    await prefs!.setString('cfg_server', serverController.text.trim());
    await prefs!.setString('cfg_token', tokenController.text.trim());
    await prefs!.setString('cfg_slug', slugController.text.trim());
    if (selectedPath != null) await prefs!.setString('cfg_path', selectedPath!);
    await prefs!.setBool('cfg_only_new', onlyNew);
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  String get _base => serverController.text.trim().replaceAll(RegExp(r'/+$'), '');

  /// Prueba: servidor vivo, evento existe, y el token es aceptado por /api/ingest
  /// (sin foto: 422 missing_field = token valido; 401 = token invalido).
  Future<void> _testConnection() async {
    setState(() { testing = true; testResult = null; });
    final out = StringBuffer();
    try {
      final h = await http.get(Uri.parse('$_base/api/health')).timeout(const Duration(seconds: 15));
      out.writeln(h.statusCode == 200 ? 'OK Servidor responde' : 'FALLO Servidor: ${h.statusCode}');
      final slug = slugController.text.trim();
      final g = await http.get(Uri.parse('$_base/api/events/$slug/photos?limit=1')).timeout(const Duration(seconds: 15));
      if (g.statusCode == 200) {
        final name = (jsonDecode(g.body)['event']?['name'] ?? slug);
        out.writeln('OK Evento encontrado: $name');
      } else {
        out.writeln('FALLO Evento "$slug" no existe (${g.statusCode})');
      }
      final token = tokenController.text.trim();
      if (token.isEmpty) {
        out.writeln('FALLO Falta el token');
      } else {
        final r = http.MultipartRequest('POST', Uri.parse('$_base/api/ingest'))
          ..headers['Authorization'] = 'Bearer $token';
        final res = await r.send().timeout(const Duration(seconds: 15));
        out.writeln(res.statusCode == 401
            ? 'FALLO Token invalido'
            : (res.statusCode == 422 ? 'OK Token valido' : 'Token: respuesta ${res.statusCode}'));
      }
    } catch (e) {
      out.writeln('FALLO Sin conexion: $e');
    }
    if (mounted) setState(() { testing = false; testResult = out.toString().trim(); });
  }

  Future<void> _start() async {
    if (tokenController.text.trim().isEmpty || slugController.text.trim().isEmpty) {
      _snack('Escribe el token y el slug del evento');
      return;
    }
    // Sin "Acceso a todos los archivos" Android no deja leer DCIM/Imaging Edge Mobile.
    if (!await Permission.manageExternalStorage.isGranted) {
      _snack('Activa "Permitir acceso a todos los archivos" y vuelve a tocar Iniciar');
      await Permission.manageExternalStorage.request();
      if (!await Permission.manageExternalStorage.isGranted) return;
    }
    await _saveConfig();
    await FlutterForegroundTask.requestNotificationPermission();
    await FlutterForegroundTask.startService(
      serviceTypes: [ForegroundServiceTypes.dataSync],
      notificationTitle: 'AdVibe Auto Upload',
      notificationText: 'Vigilando la carpeta...',
      callback: startCallback,
    );
    setState(() => isRunning = true);
  }

  Future<void> _stop() async {
    await FlutterForegroundTask.stopService();
    setState(() => isRunning = false);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('AdVibe Auto Upload'),
        backgroundColor: Colors.blue[600],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: isRunning ? Colors.green[50] : Colors.grey[100],
                border: Border.all(color: isRunning ? Colors.green : Colors.grey),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    isRunning ? 'Monitoreo activo' : 'Monitoreo detenido',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                      color: isRunning ? Colors.green[700] : Colors.grey[700],
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text('En cola: $queue'),
                  Text('Subidas: $uploaded'),
                  if (selectedPath != null) ...[
                    const SizedBox(height: 8),
                    Text('Carpeta: ${selectedPath!.split('/').last}',
                        style: const TextStyle(fontSize: 12)),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 16),

            if (lastError != null)
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.orange[50],
                  border: Border.all(color: Colors.orange),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text('Ultimo error: $lastError',
                    style: TextStyle(color: Colors.orange[900], fontSize: 12)),
              ),
            const SizedBox(height: 16),

            const Text('Configuracion',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            const SizedBox(height: 12),
            TextField(
              controller: serverController,
              enabled: !isRunning,
              decoration: InputDecoration(
                labelText: 'Backend',
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: tokenController,
              enabled: !isRunning,
              obscureText: hideToken,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: 'Token del evento',
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                suffixIcon: IconButton(
                  icon: Icon(hideToken ? Icons.visibility : Icons.visibility_off),
                  onPressed: () => setState(() => hideToken = !hideToken),
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: slugController,
              enabled: !isRunning,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: 'Slug del evento',
                helperText: 'Galeria: $_base/g/${slugController.text.trim()}',
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: testing ? null : _testConnection,
              icon: const Icon(Icons.wifi_tethering),
              label: Text(testing ? 'Probando...' : 'Probar conexion'),
            ),
            if (testResult != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(testResult!, style: const TextStyle(fontSize: 12)),
              ),
            const SizedBox(height: 24),

            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: isRunning
                    ? null
                    : () async {
                        final path = await FilePicker.getDirectoryPath();
                        if (path != null) {
                          setState(() => selectedPath = path);
                          await prefs!.setString('cfg_path', path);
                        }
                      },
                icon: const Icon(Icons.folder_open),
                label: const Text('Elegir carpeta'),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.all(16),
                  backgroundColor: Colors.blue[600],
                ),
              ),
            ),
            if (selectedPath != null) ...[
              const SizedBox(height: 8),
              Text(selectedPath!,
                  style: TextStyle(fontSize: 12, color: Colors.grey[600])),
            ],
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Solo fotos nuevas'),
              subtitle: const Text('Ignora las fotos que ya estaban en la carpeta al iniciar el evento'),
              value: onlyNew,
              onChanged: isRunning ? null : (v) => setState(() => onlyNew = v),
            ),
            const SizedBox(height: 16),

            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: (selectedPath == null || isRunning) ? null : _start,
                    icon: const Icon(Icons.play_arrow),
                    label: const Text('Iniciar'),
                    style: ElevatedButton.styleFrom(
                      padding: const EdgeInsets.all(16),
                      backgroundColor: Colors.green[600],
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: !isRunning ? null : _stop,
                    icon: const Icon(Icons.stop),
                    label: const Text('Detener'),
                    style: ElevatedButton.styleFrom(
                      padding: const EdgeInsets.all(16),
                      backgroundColor: Colors.red[600],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 24),

            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.blue[50],
                border: Border.all(color: Colors.blue[200]!),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Como funciona:', style: TextStyle(fontWeight: FontWeight.bold)),
                  SizedBox(height: 8),
                  Text('1. Elige la carpeta donde caen las fotos'),
                  Text('2. Toca Iniciar'),
                  Text('3. Pasa fotos desde la camara'),
                  Text('4. Suben solas, aunque cambies de app'),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    FlutterForegroundTask.removeTaskDataCallback(_onData);
    serverController.dispose();
    tokenController.dispose();
    slugController.dispose();
    super.dispose();
  }
}
