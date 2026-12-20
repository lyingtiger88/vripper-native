// ignore_for_file: deprecated_member_use
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider/path_provider.dart';
import 'native_engine.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  NativeEngine.instance.load();
  runApp(const VripperApp());
}

const _ink = Color(0xFF263238);
const _muted = Color(0xFF607D8B);
const _line = Color(0xFFE1E6EA);
const _surface = Color(0xFFF7F8FA);
const _accent = Color(0xFF2878C8);
final ValueNotifier<ThemeMode> _appThemeMode = ValueNotifier(ThemeMode.light);

class VripperApp extends StatelessWidget {
  const VripperApp({super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ThemeMode>(
        valueListenable: _appThemeMode,
        builder: (context, mode, _) => MaterialApp(
        title: 'VRipper',
        themeMode: mode,
        darkTheme: ThemeData(
          useMaterial3: false,
          brightness: Brightness.dark,
          colorScheme: ColorScheme.dark(primary: _accent, secondary: _accent, surface: const Color(0xFF20252B)),
          scaffoldBackgroundColor: const Color(0xFF171B20),
          dividerColor: const Color(0xFF343B43),
          textTheme: const TextTheme(bodyMedium: TextStyle(fontSize: 13), bodySmall: TextStyle(fontSize: 12)),
        ),
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          useMaterial3: false,
          brightness: Brightness.light,
          scaffoldBackgroundColor: Colors.white,
          colorScheme: const ColorScheme.light(
            primary: _accent,
            secondary: _accent,
            surface: Colors.white,
            onSurface: _ink,
          ),
          dividerColor: _line,
          fontFamily: 'Arial',
          textTheme: const TextTheme(
            bodyMedium: TextStyle(fontSize: 13, color: _ink),
            bodySmall: TextStyle(fontSize: 12, color: _muted),
            titleMedium: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          ),
        ),
        home: const HomePage(),
        ),
      );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _search = TextEditingController();
  bool _showToolbar = true;
  bool _showStatus = true;
  String _scanSummary = '';
  String _session = 'Local';
  int? _coordinatorHandle;
  String? _coordinatorError;
  Map<String, dynamic> _queueSnapshot = const {};
  List<Map<String, dynamic>> _posts = [];
  List<Map<String, dynamic>> _threads = [];
  Map<String, dynamic> _legacyCatalogExtras = {};
  String? _databasePath;
  String? _downloadPath;
  String? _temporaryPath;
  int _maxLogEntries = 2000;
  Map<String, dynamic> _downloadOptions = {};
  String? _queueDatabasePath;
  List<String> _logs = [];
  final Map<int, String> _lastStatuses = {};
  bool _startupAutomationApplied = false;
  String? _nativeCatalogPath;
  Future<void> _catalogWrites = Future.value();
  final Set<String> _selectedPostKeys = <String>{};
  Map<String, dynamic> _networkSettings = {
    'mode': 'disabled', 'manual_proxy': null, 'bypass_hosts': <String>[],
  };
  Map<String, dynamic>? _proxyCredentials;
  Map<String, dynamic>? _viperCredentials;
  static const _secureStorage = FlutterSecureStorage();

  @override
  void initState() {
    super.initState();
    _loadSettingsAndInitialize();
  }

  @override
  void dispose() {
    final handle = _coordinatorHandle;
    if (handle != null && NativeEngine.instance.isLoaded) {
      NativeEngine.instance.destroyCoordinator(handle);
    }
    _search.dispose();
    super.dispose();
  }

  Future<Directory> _portableDataDirectory() async {
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      final executableDirectory = File(Platform.resolvedExecutable).parent;
      final data = Directory('${executableDirectory.path}${Platform.pathSeparator}data');
      try {
        await data.create(recursive: true);
        final probe = File('${data.path}${Platform.pathSeparator}.write-test');
        await probe.writeAsString('ok', flush: true);
        await probe.delete();
        return data;
      } catch (error) {
        throw StateError(
          'Portable storage is not writable at ${data.path}. '
          'Move the application to a writable folder and try again. Details: $error',
        );
      }
    }
    // Mobile platforms do not expose a writable executable directory.
    return getApplicationSupportDirectory();
  }

  Future<void> _copyIfMissing(File source, File destination) async {
    if (await destination.exists() || !await source.exists()) return;
    await destination.parent.create(recursive: true);
    await source.copy(destination.path);
  }

  Future<void> _loadSettingsAndInitialize() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final encoded = preferences.getString('vripper.network.settings');
      if (encoded != null) {
        final decoded = jsonDecode(encoded);
        if (decoded is Map) _networkSettings = Map<String, dynamic>.from(decoded);
      }
      _databasePath = preferences.getString('vripper.database.path');
      _downloadPath = preferences.getString('vripper.download.path');
      _temporaryPath = preferences.getString('vripper.temporary.path');
      _maxLogEntries = preferences.getInt('vripper.max.log.entries') ?? 2000;
      _appThemeMode.value = switch (preferences.getString('vripper.theme.mode')) { 'dark' => ThemeMode.dark, 'system' => ThemeMode.system, _ => ThemeMode.light };
      _downloadOptions = Map<String, dynamic>.from(jsonDecode(preferences.getString('vripper.download.options') ?? '{}') as Map);
      _logs = preferences.getStringList('vripper.logs') ?? [];
      if (_logs.length > _maxLogEntries) _logs = _logs.sublist(_logs.length - _maxLogEntries);
      final savedPosts = preferences.getString('vripper.posts');
      final savedThreads = preferences.getString('vripper.threads');
      if (savedPosts != null) {
        final decoded = jsonDecode(savedPosts);
        if (decoded is List) _posts = decoded.whereType<Map>().map((item) => Map<String, dynamic>.from(item)).toList();
      }
      if (savedThreads != null) {
        final decoded = jsonDecode(savedThreads);
        if (decoded is List) _threads = decoded.whereType<Map>().map((item) => Map<String, dynamic>.from(item)).toList();
      }
      final storageRoot = await _portableDataDirectory();
      final databaseDirectory = Directory('${storageRoot.path}${Platform.pathSeparator}database');
      await databaseDirectory.create(recursive: true);
      final queuePath = '${databaseDirectory.path}${Platform.pathSeparator}queue-history.db';
      final catalogPath = '${databaseDirectory.path}${Platform.pathSeparator}native-catalog.db';

      // One-time migration: preserve the old AppData databases when moving
      // an existing installation to portable storage. Never overwrite data.
      final oldSupport = await getApplicationSupportDirectory();
      await _copyIfMissing(
        File('${oldSupport.path}${Platform.pathSeparator}queue-history.db'),
        File(queuePath),
      );
      await _copyIfMissing(
        File('${oldSupport.path}${Platform.pathSeparator}native-catalog.db'),
        File(catalogPath),
      );
      _queueDatabasePath = queuePath;

      // Keep an explicitly selected/imported Java database active. Otherwise
      // the portable catalog beside the executable is the primary catalog.
      if (_databasePath != null && _databasePath!.isNotEmpty) {
        final selectedDatabase = File(_databasePath!);
        if (!await selectedDatabase.exists()) {
          _databasePath = null;
          await preferences.remove('vripper.database.path');
        } else {
          // Imported/selected catalog databases also travel with the portable
          // application. Preserve the source and copy it only once.
          final portableImported = File(
            '${databaseDirectory.path}${Platform.pathSeparator}imported'
            '${Platform.pathSeparator}active-catalog.db',
          );
          if (selectedDatabase.absolute.path != portableImported.absolute.path) {
            await _copyIfMissing(selectedDatabase, portableImported);
            _databasePath = portableImported.path;
            await preferences.setString('vripper.database.path', _databasePath!);
          }
        }
      }
      if (_databasePath == null || _databasePath!.isEmpty) {
        final portableImported = File(
          '${databaseDirectory.path}${Platform.pathSeparator}imported'
          '${Platform.pathSeparator}active-catalog.db',
        );
        if (await portableImported.exists()) {
          _databasePath = portableImported.path;
          await preferences.setString('vripper.database.path', _databasePath!);
        }
      }
      _nativeCatalogPath = (_databasePath != null && _databasePath!.isNotEmpty)
          ? _databasePath
          : catalogPath;
      final saved = await NativeEngine.instance.nativeCatalogInBackground(_nativeCatalogPath!);
      final catalog = saved['catalog'];
      if (catalog is Map) {
        _posts = (catalog['posts'] as List).cast<Map<String, dynamic>>();
        _threads = (catalog['threads'] as List).cast<Map<String, dynamic>>();
        _legacyCatalogExtras = Map<String, dynamic>.from(catalog)..remove('posts')..remove('threads')..remove('catalog');
      } else {
        await _persistPostData();
      }
      if (mounted) setState(() {});
      final proxyUser = await _secureStorage.read(key: 'vripper.proxy.username');
      final proxyPassword = await _secureStorage.read(key: 'vripper.proxy.password');
      if (proxyUser != null && proxyPassword != null) {
        _proxyCredentials = {'username': proxyUser, 'password': proxyPassword};
      }
      final viperUser = await _secureStorage.read(key: 'vripper.viper.username');
      final viperPassword = await _secureStorage.read(key: 'vripper.viper.password');
      if (viperUser != null && viperPassword != null) {
        _viperCredentials = {'username': viperUser, 'password': viperPassword};
      }
    } catch (error) {
      if (mounted) setState(() => _coordinatorError = 'Could not load saved settings: $error');
    }
    await _initializeCoordinator();
  }

  Map<String, dynamic>? _environmentProxyEndpoint() {
    final environment = Platform.environment;
    final raw = environment['HTTPS_PROXY'] ??
        environment['https_proxy'] ??
        environment['HTTP_PROXY'] ??
        environment['http_proxy'] ??
        environment['ALL_PROXY'] ??
        environment['all_proxy'];
    if (raw == null || raw.trim().isEmpty) return null;
    final value = raw.contains('://') ? raw : 'http://$raw';
    final uri = Uri.tryParse(value);
    if (uri == null || uri.host.isEmpty) return null;
    final scheme = uri.scheme.toLowerCase();
    final protocol = switch (scheme) {
      'https' => 'https',
      'socks5' || 'socks5h' => 'socks5',
      'http' => 'http',
      _ => null,
    };
    if (protocol == null) return null;
    final defaultPort = protocol == 'https' ? 443 : (protocol == 'socks5' ? 1080 : 80);
    return {'protocol': protocol, 'host': uri.host, 'port': uri.hasPort ? uri.port : defaultPort};
  }

  Map<String, dynamic>? _environmentProxyCredentials() {
    final environment = Platform.environment;
    final raw = environment['HTTPS_PROXY'] ??
        environment['https_proxy'] ??
        environment['HTTP_PROXY'] ??
        environment['http_proxy'] ??
        environment['ALL_PROXY'] ??
        environment['all_proxy'];
    if (raw == null || raw.trim().isEmpty) return null;
    final value = raw.contains('://') ? raw : 'http://$raw';
    final uri = Uri.tryParse(value);
    if (uri == null || uri.userInfo.isEmpty) return null;
    final parts = uri.userInfo.split(':');
    if (parts.length < 2) return null;
    final username = Uri.decodeComponent(parts.first);
    final password = Uri.decodeComponent(parts.sublist(1).join(':'));
    if (username.isEmpty || password.isEmpty) return null;
    return {'username': username, 'password': password};
  }

  Future<void> _initializeCoordinator() async {
    if (mounted) {
      setState(() => _coordinatorError = 'Initializing native download engine…');
    }
    try {
      NativeEngine.instance.load();
      if (!NativeEngine.instance.isLoaded) {
        throw StateError(NativeEngine.instance.loadError ?? 'Native engine is unavailable');
      }
      final portableRoot = await _portableDataDirectory();
      final downloads = _downloadPath == null
          ? Directory('${portableRoot.path}${Platform.pathSeparator}downloads')
          : Directory(_downloadPath!);
      final temporary = _temporaryPath == null
          ? Directory('${portableRoot.path}${Platform.pathSeparator}temp')
          : Directory(_temporaryPath!);
      await Directory(downloads.path).create(recursive: true);
      await Directory(temporary.path).create(recursive: true);
      final config = <String, dynamic>{
        'network': _networkSettings,
        'system_proxy': _networkSettings['mode'] == 'system'
            ? _environmentProxyEndpoint()
            : null,
        'proxy_credentials': (_networkSettings['mode'] == 'system'
            ? _environmentProxyCredentials()
            : _proxyCredentials),
        'viper_host': 'https://vipergirls.to',
        'site_proxy': 'https://vipergirls.to',
        'viper_credentials': _viperCredentials,
        'request_limit_per_second': _downloadOptions['request_limit'] ?? 2,
        'max_attempts': _downloadOptions['max_attempts'] ?? 3,
        'connection_timeout_secs': _downloadOptions['timeout'] ?? 30,
        'queue_settings': {'max_global_concurrent': _downloadOptions['global'] ?? 0, 'max_per_host_concurrent': _downloadOptions['per_host'] ?? 2},
        'download_path': downloads.path,
        'temp_path': temporary.path,
        'queue_database_path': _queueDatabasePath,
        'legacy_database_path': _databasePath,
        'forum_subdirectory': _downloadOptions['forum_subdirectory'] == true,
        'thread_sublocation': _downloadOptions['thread_sublocation'] == true,
        'append_post_id': _downloadOptions['append_post_id'] == true,
        'force_order': _downloadOptions['force_order'] == true,
        'fetch_original_imx_filename': _downloadOptions['fetch_original_imx_filename'] == true,
      };
      // Coordinator creation may perform a remote login when Viper credentials
      // are configured. Never leave the UI in an indefinite "initializing" state.
      final handle = await NativeEngine.instance
          .createCoordinatorInBackground(config)
          .timeout(
            const Duration(seconds: 45),
            onTimeout: () => throw TimeoutException(
              'Native engine initialization exceeded 45 seconds. Check Viper login credentials and network/proxy settings.',
            ),
          );
      if (!mounted) {
        NativeEngine.instance.destroyCoordinator(handle);
        return;
      }
      final restoredSnapshot = NativeEngine.instance.queueSnapshot(handle);
      // Seed the in-memory status index from the durable queue journal. Existing
      // tasks must remain visible after restart without being re-logged as new
      // transitions on every application launch.
      _lastStatuses
        ..clear()
        ..addEntries(
          (restoredSnapshot['items'] as List? ?? [])
              .whereType<Map>()
              .where((item) => item['id'] is int)
              .map((item) => MapEntry(item['id'] as int, item['status'].toString())),
        );
      setState(() {
        _coordinatorHandle = handle;
        _coordinatorError = null;
        _queueSnapshot = restoredSnapshot;
      });
      await _recordQueueChanges();
      if (!_startupAutomationApplied && _downloadOptions['retry_errors_on_launch'] == true) {
        _startupAutomationApplied = true;
        for (final item in (restoredSnapshot['items'] as List? ?? []).whereType<Map>()) {
          if (item['status'] == 'ERROR' && item['id'] is int) {
            NativeEngine.instance.retryJob(handle, item['id'] as int);
          }
        }
      }
      _pollQueueEvents(handle);
    } catch (error) {
      if (mounted) setState(() => _coordinatorError = error.toString());
    }
  }

  Future<void> _pollQueueEvents(int handle) async {
    while (mounted && _coordinatorHandle == handle) {
      try {
        final event = await NativeEngine.instance.pollEventInBackground(handle, 900);
        if (!mounted || _coordinatorHandle != handle) break;
        // A timeout means no queue state changed. Do not fetch and decode the
        // entire (potentially thousands-item) queue on every idle poll.
        if (event['timeout'] == true) continue;
        final eventSnapshot = event['snapshot'];
        if (eventSnapshot is Map && mounted && _coordinatorHandle == handle) {
          // The event stream carries the latest changed item plus counters.
          // Preserve the cached item list rather than rebuilding it from a
          // complete snapshot on every progress notification.
          final currentItems = (_queueSnapshot['items'] as List? ?? [])
              .whereType<Map>()
              .map((item) => Map<String, dynamic>.from(item))
              .toList();
          final changedItem = event['item'];
          if (changedItem is Map && changedItem['id'] is int) {
            final changed = Map<String, dynamic>.from(changedItem);
            final index = currentItems.indexWhere((item) => item['id'] == changed['id']);
            if (index >= 0) {
              currentItems[index] = changed;
            } else {
              currentItems.add(changed);
            }
          } else {
            // Bulk import/clear events do not identify one item; refresh once.
            final refreshed = NativeEngine.instance.queueSnapshot(handle);
            currentItems
              ..clear()
              ..addAll((refreshed['items'] as List? ?? [])
                  .whereType<Map>()
                  .map((item) => Map<String, dynamic>.from(item)));
          }
          setState(() => _queueSnapshot = {
            ...Map<String, dynamic>.from(eventSnapshot),
            'items': currentItems,
          });
          // Byte-progress events do not change per-image completion state.
          // Avoid scanning all imported posts (often several thousand) for them.
          if (event['kind'] != 'PROGRESS') {
            await _recordQueueChanges();
          }
        }
      } catch (error) {
        if (!mounted || _coordinatorHandle != handle) break;
        if (error.toString().contains('event receiver lagged')) {
          // A burst of progress events can overflow the bounded event channel.
          // Recover once from the authoritative snapshot instead of stopping
          // the polling loop permanently.
          try {
            final refreshed = NativeEngine.instance.queueSnapshot(handle);
            if (mounted && _coordinatorHandle == handle) {
              setState(() => _queueSnapshot = refreshed);
              await _recordQueueChanges();
            }
            continue;
          } catch (refreshError) {
            if (mounted) setState(() => _coordinatorError = refreshError.toString());
            break;
          }
        }
        setState(() => _coordinatorError = error.toString());
        break;
      }
    }
  }

  Future<void> _recordQueueChanges() async {
    if (!mounted) return;
    final additions = <String>[];
    final items = (_queueSnapshot['items'] as List? ?? []).whereType<Map>().toList();
    final byId = {for (final item in items) item['id']: item};
    for (final item in items) {
      final id = item['id'];
      final status = item['status'].toString();
      if (id is int && _lastStatuses[id] != status) {
        _lastStatuses[id] = status;
        additions.add('${DateTime.now().toIso8601String()} | Task $id | $status');
      }
    }
    bool changed = false;
    for (final post in _posts) {
      final ids = (post['queue_job_ids'] as List? ?? []);
      if (ids.isEmpty) continue;
      final linked = ids.map((id) => byId[id]).whereType<Map>().toList();
      if (linked.isEmpty) continue;
      final previous = (post['completed_job_ids'] as List? ?? []).where(ids.contains).toSet();
      final imageStates = Map<String, dynamic>.from(post['image_job_states'] as Map? ?? {});
      for (final job in linked) {
        final id = job['id'].toString();
        final stored = <String, dynamic>{
          'status': job['status'],
          'destination_path': job['destination_path'],
          'filename': job['filename'],
        };
        if (jsonEncode(imageStates[id]) != jsonEncode(stored)) {
          imageStates[id] = stored;
          changed = true;
        }
      }
      post['image_job_states'] = imageStates;
      for (final job in linked) {
        if (job['status'] == 'FINISHED') {
          previous.add(job['id']);
        } else {
          previous.remove(job['id']);
        }
      }
      final done = previous.length;
      final total = (post['image_count'] as num?)?.toInt() ?? ids.length;
      final status = linked.any((j) => j['status'] == 'RUNNING') ? 'RUNNING'
        : linked.any((j) => j['status'] == 'PENDING') ? 'PENDING'
        : total > 0 && done >= total ? 'FINISHED'
        : linked.any((j) => j['status'] == 'ERROR') ? 'ERROR' : 'STOPPED';
      if (post['done'] != done || post['status'] != status || (post['completed_job_ids'] as List? ?? []).length != done) {
        post['done'] = done;
        post['status'] = status;
        post['completed_job_ids'] = previous.toList();
        changed = true;
      }
    }
    if (changed || additions.isNotEmpty) setState(() {
      _logs.addAll(additions);
      if (_logs.length > _maxLogEntries) _logs = _logs.sublist(_logs.length - _maxLogEntries);
    });
    if (changed) await _persistPostData();
    if (additions.isNotEmpty) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('vripper.logs', List.of(_logs));
    }
  }

  Future<void> _clearLogs() async {
    setState(() => _logs = []);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('vripper.logs');
  }

  Future<void> _stopAllDownloads() async {
    final handle = _coordinatorHandle;
    if (handle == null) return;
    try {
      NativeEngine.instance.stopAll(handle);
      setState(() => _queueSnapshot = NativeEngine.instance.queueSnapshot(handle));
    } catch (error) {
      _showMessage('Could not stop downloads: $error');
    }
  }

  Future<void> _retryJob(int jobId) async {
    final handle = _coordinatorHandle;
    if (handle == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Retry download?'),
        content: const Text('The image will be downloaded again from the beginning. An existing file with the same name may be replaced.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Retry')),
        ],
      ),
    );
    if (!mounted || confirmed != true || _coordinatorHandle != handle) return;
    try {
      final result = NativeEngine.instance.retryJob(handle, jobId);
      if (mounted) {
        setState(() => _queueSnapshot = NativeEngine.instance.queueSnapshot(handle));
        if (result['retried'] != true) _showMessage('Task is not eligible for retry.');
      }
    } catch (error) {
      if (mounted) _showMessage('Retry failed: $error');
    }
  }

  Future<void> _stopJob(int jobId) async {
    final handle = _coordinatorHandle;
    if (handle == null) return;
    try {
      NativeEngine.instance.stopJob(handle, jobId);
      if (mounted) setState(() => _queueSnapshot = NativeEngine.instance.queueSnapshot(handle));
    } catch (error) {
      _showMessage('Could not stop task $jobId: $error');
    }
  }

  Future<void> _postQueueAction(Map<String, dynamic> post, String action) async {
    final handle = _coordinatorHandle;
    if (handle == null) return;
    final ids = (post['queue_job_ids'] as List? ?? []).whereType<num>().map((v) => v.toInt()).toSet();
    final items = (NativeEngine.instance.queueSnapshot(handle)['items'] as List? ?? []).whereType<Map>().where((item) => ids.contains(item['id'])).toList();
    try {
      if (action == 'stop') {
        for (final item in items.where((item) => item['status'] == 'RUNNING' || item['status'] == 'PENDING')) {
          NativeEngine.instance.stopJob(handle, (item['id'] as num).toInt());
        }
      } else if (action == 'resume') {
        // Resume/retry only unfinished jobs. The current native retry API
        // restarts a stopped/error item from byte zero; true HTTP Range resume
        // is not yet implemented and must not be misrepresented.
        for (final item in items.where((item) => item['status'] == 'STOPPED' || item['status'] == 'ERROR')) {
          NativeEngine.instance.retryJob(handle, (item['id'] as num).toInt());
        }
      } else if (action == 'start') {
        for (final item in items.where((item) => item['status'] == 'STOPPED' || item['status'] == 'ERROR')) {
          NativeEngine.instance.retryJob(handle, (item['id'] as num).toInt());
        }
      } else if (action == 'redownload') {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Redownload post?'),
            content: const Text('The post link will be scanned again. Existing queue entries may be recognized as duplicates; completed files are not forcibly overwritten by this action.'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
              FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Redownload')),
            ],
          ),
        );
        if (!mounted || confirmed != true || _coordinatorHandle != handle) return;
        final url = (post['url'] ?? '').toString().trim();
        if (url.isEmpty) throw StateError('Post URL is unavailable');
        await NativeEngine.instance.scanAndQueueInBackground(handle, url, const ['https://vipergirls.to', 'https://www.vipergirls.to']);
      }
      if (mounted && _coordinatorHandle == handle) {
        setState(() => _queueSnapshot = NativeEngine.instance.queueSnapshot(handle));
      }
    } catch (error) {
      if (mounted) _showMessage('Post action failed: $error');
    }
  }

  Future<void> _moveJob(int jobId, String direction) async {
    final handle = _coordinatorHandle;
    if (handle == null) return;
    try {
      NativeEngine.instance.moveJob(handle, jobId, direction);
      if (mounted) setState(() => _queueSnapshot = NativeEngine.instance.queueSnapshot(handle));
    } catch (error) {
      _showMessage('Could not reorder task $jobId: $error');
    }
  }

  Future<void> _clearFinished() async {
    final handle = _coordinatorHandle;
    if (handle == null) return;
    try {
      await _recordQueueChanges();
      NativeEngine.instance.clearFinished(handle);
      setState(() => _queueSnapshot = NativeEngine.instance.queueSnapshot(handle));
    } catch (error) {
      _showMessage('Could not clear completed downloads: $error');
    }
  }

  Future<void> _addLinks() async {
    final text = await showDialog<String>(
      context: context,
      builder: (_) => const AddLinksDialog(),
    );
    if (!mounted || text == null || text.trim().isEmpty) return;
    final handle = _coordinatorHandle;
    if (handle == null) {
      _showMessage('Native download engine is not ready: ${_coordinatorError ?? "initializing"}');
      return;
    }
    try {
      final result = await NativeEngine.instance.scanAndQueueInBackground(
        handle,
        text,
        const ['https://vipergirls.to', 'https://www.vipergirls.to'],
      );
      if (!mounted || _coordinatorHandle != handle) return;
      final threads = result['thread_lookups'] ?? 0;
      final posts = result['posts_discovered'] ?? 0;
      final images = result['images_queued'] ?? 0;
      final invalid = (result['invalid_links'] as List? ?? []).length;
      final errors = (result['errors'] as List? ?? []).length;
      final discoveredPosts = (result['posts'] as List? ?? const [])
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
      final discoveredThreads = (result['threads'] as List? ?? const [])
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
      final postMap = <String, Map<String, dynamic>>{
        for (final item in _posts) _postKey(item): item,
      };
      for (final item in discoveredPosts) {
        final old = postMap[_postKey(item)];
        postMap[_postKey(item)] = {...?old, ...item};
      }
      final threadMap = <String, Map<String, dynamic>>{
        for (final item in _threads) item['thread_id'].toString(): item,
      };
      for (final item in discoveredThreads) {
        threadMap[item['thread_id'].toString()] = item;
      }
      setState(() {
        _posts = postMap.values.toList()
          ..sort((a, b) => (b['post_id'] as int? ?? 0).compareTo(a['post_id'] as int? ?? 0));
        _threads = threadMap.values.toList()
          ..sort((a, b) => (b['thread_id'] as int? ?? 0).compareTo(a['thread_id'] as int? ?? 0));
        _scanSummary = 'Lookups: $threads thread(s); $posts post(s); $images image(s) queued; '
            '$invalid invalid link(s); $errors error(s).';
        _queueSnapshot = NativeEngine.instance.queueSnapshot(handle);
      });
      await _persistPostData();
      await _recordQueueChanges();
    } catch (error) {
      _showMessage('Link scan or extraction failed: $error');
    }
  }


  String _postKey(Map<String, dynamic> post) =>
      post['thread_id'].toString() + ':' + post['post_id'].toString();

  Future<void> _persistPostData() async {
    final path = _nativeCatalogPath;
    if (path == null) throw StateError('SQLite catalog is not initialized');
    final data = <String, dynamic>{
      'posts': jsonDecode(jsonEncode(_posts)),
      'threads': jsonDecode(jsonEncode(_threads)),
      ..._legacyCatalogExtras,
    };
    final write = _catalogWrites.then((_) async {
      await NativeEngine.instance.nativeCatalogInBackground(path, data);
    });
    _catalogWrites = write.then<void>((_) {}, onError: (Object error, StackTrace stack) {
      if (mounted) _showMessage('SQLite catalog write failed: $error');
    });
    await write;
  }

  void _togglePostSelection(String key, bool selected) {
    setState(() {
      if (selected) {
        _selectedPostKeys.add(key);
      } else {
        _selectedPostKeys.remove(key);
      }
    });
  }

  Future<void> _removeSelectedPosts() async {
    if (_selectedPostKeys.isEmpty) return;
    setState(() {
      _posts.removeWhere((post) => _selectedPostKeys.contains(_postKey(post)));
      _selectedPostKeys.clear();
    });
    await _persistPostData();
  }

  Future<void> _clearPosts() async {
    if (_posts.isEmpty) return;
    setState(() {
      _posts.clear();
      _selectedPostKeys.clear();
    });
    await _persistPostData();
  }

  Future<void> _removeThread(int threadId) async {
    setState(() {
      _threads.removeWhere((thread) => thread['thread_id'] == threadId);
    });
    await _persistPostData();
  }

  Future<void> _clearThreads() async {
    setState(() => _threads.clear());
    await _persistPostData();
  }

  Future<void> _copyPostUrl(String url) async {
    await Clipboard.setData(ClipboardData(text: url));
    if (mounted) _showMessage('Post URL copied.');
  }

  Future<void> _storeCredentialPair(
    String prefix,
    Map<String, dynamic>? credentials,
  ) async {
    final username = credentials?['username']?.toString();
    final password = credentials?['password']?.toString();
    if (username == null || username.isEmpty || password == null || password.isEmpty) {
      await _secureStorage.delete(key: '$prefix.username');
      await _secureStorage.delete(key: '$prefix.password');
      return;
    }
    await _secureStorage.write(key: '$prefix.username', value: username);
    await _secureStorage.write(key: '$prefix.password', value: password);
  }

  Future<void> _openSettings() async {
    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => SettingsDialog(
        initialNetworkSettings: _networkSettings,
        initialProxyCredentials: _proxyCredentials,
        initialViperCredentials: _viperCredentials,
        initialDatabasePath: _databasePath,
        initialDownloadPath: _downloadPath,
        initialDownloadOptions: _downloadOptions,
        initialTemporaryPath: _temporaryPath,
        initialMaxLogEntries: _maxLogEntries,
        initialThemeMode: _appThemeMode.value,
      ),
    );
    if (!mounted || result == null) return;
    final network = Map<String, dynamic>.from(result['network'] as Map);
    final proxyCredentials = result['proxy_credentials'] as Map<String, dynamic>?;
    final viperCredentials = result['viper_credentials'] as Map<String, dynamic>?;
    final nextDownloadPath = result['download_path'] as String?;
    final nextTemporaryPath = result['temporary_path'] as String?;
    final nextDownloadOptions = Map<String, dynamic>.from(result['download_options'] as Map);
    final nextDatabasePath = result['database_path'] as String?;
    final requiresRestart =
        jsonEncode(network) != jsonEncode(_networkSettings) ||
        jsonEncode(proxyCredentials) != jsonEncode(_proxyCredentials) ||
        jsonEncode(viperCredentials) != jsonEncode(_viperCredentials) ||
        nextDownloadPath != _downloadPath ||
        nextTemporaryPath != _temporaryPath ||
        jsonEncode(nextDownloadOptions) != jsonEncode(_downloadOptions) ||
        nextDatabasePath != _databasePath;
    if (requiresRestart && ((_queueSnapshot['running'] as int? ?? 0) > 0 || (_queueSnapshot['pending'] as int? ?? 0) > 0)) {
      final proceed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Apply download settings?'),
          content: const Text('Applying network, storage or queue settings requires restarting the native coordinator. Active and pending downloads will be preserved in history as stopped and can be retried. Continue?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Keep current settings')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Apply and restart')),
          ],
        ),
      );
      if (!mounted || proceed != true) return;
    }
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString('vripper.network.settings', jsonEncode(network));
    _downloadPath = nextDownloadPath;
    _temporaryPath = nextTemporaryPath;
    _maxLogEntries = result['max_log_entries'] as int? ?? 2000;
    final themeMode = result['theme_mode'] as String? ?? 'light';
    _appThemeMode.value = switch (themeMode) { 'dark' => ThemeMode.dark, 'system' => ThemeMode.system, _ => ThemeMode.light };
    _downloadOptions = nextDownloadOptions;
    await preferences.setString('vripper.download.options', jsonEncode(_downloadOptions));
    if (_temporaryPath != null && _temporaryPath!.isNotEmpty) { await preferences.setString('vripper.temporary.path', _temporaryPath!); } else { await preferences.remove('vripper.temporary.path'); }
    await preferences.setInt('vripper.max.log.entries', _maxLogEntries);
    await preferences.setString('vripper.theme.mode', themeMode);
    if (_downloadPath != null) { await preferences.setString('vripper.download.path', _downloadPath!); } else { await preferences.remove('vripper.download.path'); }
    final databasePath = result['database_path'] as String?;
    if (databasePath != null && databasePath.isNotEmpty &&
        databasePath != _databasePath) {
      try {
        final catalog = await NativeEngine.instance.readLegacyCatalogInBackground(databasePath);
        if (!mounted) return;
        final posts = (catalog['posts'] as List).cast<Map<String, dynamic>>();
        final threads = (catalog['threads'] as List).cast<Map<String, dynamic>>();
        _legacyCatalogExtras = Map<String, dynamic>.from(catalog)..remove('posts')..remove('threads')..remove('catalog');
        final postMap = {for (final post in posts) _postKey(post): post};
        for (final post in _posts) {
          postMap.putIfAbsent(_postKey(post), () => post);
        }
        final threadMap = {for (final thread in threads) thread['thread_id']: thread};
        for (final thread in _threads) {
          threadMap.putIfAbsent(thread['thread_id'], () => thread);
        }
        setState(() {
          _posts = postMap.values.toList();
          _threads = threadMap.values.toList();
          _selectedPostKeys.clear();
        });
        // Make the imported copy the active writable catalog before persisting
        // the merged list. The original Java source remains untouched.
        _databasePath = databasePath;
        _nativeCatalogPath = databasePath;
        await _persistPostData();
        await preferences.setString('vripper.database.path', databasePath);
      } catch (error) {
        if (mounted) _showMessage('Could not open imported catalog: $error');
        return;
      }
    }
    await _storeCredentialPair('vripper.proxy', proxyCredentials);
    await _storeCredentialPair('vripper.viper', viperCredentials);
    setState(() {
      _networkSettings = network;
      _proxyCredentials = proxyCredentials;
      _viperCredentials = viperCredentials;
      if (_logs.length > _maxLogEntries) _logs = _logs.sublist(_logs.length - _maxLogEntries);
    });
    await preferences.setStringList('vripper.logs', List.of(_logs));
    if (requiresRestart) {
      final oldHandle = _coordinatorHandle;
      setState(() {
        _coordinatorHandle = null;
        _queueSnapshot = const {};
      });
      if (oldHandle != null) NativeEngine.instance.destroyCoordinator(oldHandle);
      await _initializeCoordinator();
    }
  }

  Future<void> _changeSession() async {
    final result = await showDialog<String>(
      context: context,
      builder: (_) => SessionDialog(initialSession: _session),
    );
    if (!mounted) return;
    if (result != null) {
      setState(() => _session = result);
      _showMessage('Session selected: $result. Session transport is not connected yet.');
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 4,
      child: Scaffold(
        body: Column(
          children: [
            _MenuStrip(
              onAddLinks: _addLinks,
              onSettings: _openSettings,
              onChangeSession: _changeSession,
              onToggleToolbar: () => setState(() => _showToolbar = !_showToolbar),
              onToggleStatus: () => setState(() => _showStatus = !_showStatus),
            ),
            if (_showToolbar)
              _ActionToolbar(
                search: _search,
                onAddLinks: _addLinks,
                onStart: () => _showMessage('Downloads start automatically when links are added.'),
                onStop: _stopAllDownloads,
                onClear: _clearFinished,
                onSettings: _openSettings,
              ),
            Container(
              alignment: Alignment.centerLeft,
              decoration: const BoxDecoration(
                color: _surface,
                border: Border(bottom: BorderSide(color: _line)),
              ),
              child: const TabBar(
                isScrollable: true,
                labelColor: _accent,
                unselectedLabelColor: _muted,
                indicatorColor: _accent,
                indicatorWeight: 2,
                tabs: [
                  Tab(icon: Icon(Icons.photo_library_outlined, size: 17), text: 'Posts'),
                  Tab(icon: Icon(Icons.forum_outlined, size: 17), text: 'Threads'),
                  Tab(icon: Icon(Icons.task_alt_outlined, size: 17), text: 'Tasks'),
                  Tab(icon: Icon(Icons.receipt_long_outlined, size: 17), text: 'Logs'),
                ],
              ),
            ),
            Expanded(
              child: TabBarView(
                children: [
                  PostsTab(
                    search: _search,
                    summary: _scanSummary,
                    posts: _posts,
                    legacyImages: _legacyCatalogExtras['images'] as List? ?? const [],
                    defaultGrid: _downloadOptions['posts_grid'] == true,
                    viewerGrid: _downloadOptions['viewer_grid'] == true,
                    snapshot: _queueSnapshot,
                    selectedKeys: _selectedPostKeys,
                    onAddLinks: _addLinks,
                    onToggleSelection: _togglePostSelection,
                    onRemoveSelected: _removeSelectedPosts,
                    onClear: _clearPosts,
                    onCopyUrl: _copyPostUrl,
                    onRetry: _retryJob,
                    onStop: _stopJob,
                    onPostAction: _postQueueAction,
                  ),
                  ThreadsTab(threads: _threads, onRemove: _removeThread, onClear: _clearThreads),
                  TasksTab(snapshot: _queueSnapshot, onClear: _clearFinished, onStop: _stopJob, onMove: _moveJob, onRetry: _retryJob),
                  LogsTab(logs: _logs, onClear: _clearLogs),
                ],
              ),
            ),
            if (_showStatus)
              _StatusStrip(
                session: _session,
                engineLoaded: NativeEngine.instance.isLoaded,
                engineError: _coordinatorError ?? NativeEngine.instance.loadError,
                queueSnapshot: _queueSnapshot,
                onChangeSession: _changeSession,
              ),
          ],
        ),
      ),
    );
  }
}

class _MenuAction {
  const _MenuAction(this.label, this.action);
  final String label;
  final VoidCallback action;
}

class _MenuStrip extends StatelessWidget {
  const _MenuStrip({
    required this.onAddLinks,
    required this.onSettings,
    required this.onChangeSession,
    required this.onToggleToolbar,
    required this.onToggleStatus,
  });

  final VoidCallback onAddLinks;
  final VoidCallback onSettings;
  final VoidCallback onChangeSession;
  final VoidCallback onToggleToolbar;
  final VoidCallback onToggleStatus;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 34,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: const BoxDecoration(
        color: Colors.white,
        border: Border(bottom: BorderSide(color: _line)),
      ),
      child: Row(
        children: [
          _MenuButton(label: 'File', items: [
            _MenuAction('Add links   Ctrl+L', onAddLinks),
            _MenuAction('Start All   Ctrl+S', () {}),
            _MenuAction('Stop All   Ctrl+Q', () {}),
            _MenuAction('Clear   Ctrl+Delete', () {}),
            _MenuAction('Settings   Ctrl+P', onSettings),
            _MenuAction('Change session   Shift+S', onChangeSession),
            _MenuAction('Exit   Ctrl+X', () {}),
          ]),
          _MenuButton(label: 'View', items: [
            _MenuAction('Toolbar   F6', onToggleToolbar),
            _MenuAction('Status Bar', onToggleStatus),
          ]),
          _MenuButton(label: 'Help', items: [
            _MenuAction('About VRipper', () {
              showAboutDialog(context: context, applicationName: 'VRipper Native');
            }),
          ]),
          const Spacer(),
          const Text('VRipper Native', style: TextStyle(fontSize: 11, color: _muted)),
        ],
      ),
    );
  }
}

class _MenuButton extends StatelessWidget {
  const _MenuButton({required this.label, required this.items});
  final String label;
  final List<_MenuAction> items;

  @override
  Widget build(BuildContext context) => PopupMenuButton<_MenuAction>(
        tooltip: '',
        padding: EdgeInsets.zero,
        onSelected: (item) => item.action(),
        itemBuilder: (_) => items
            .map((item) => PopupMenuItem<_MenuAction>(
                  value: item,
                  height: 34,
                  child: Text(item.label, style: const TextStyle(fontSize: 12)),
                ))
            .toList(),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Text(label, style: const TextStyle(fontSize: 12, color: _ink)),
        ),
      );
}

class _ActionToolbar extends StatelessWidget {
  const _ActionToolbar({
    required this.search,
    required this.onAddLinks,
    required this.onStart,
    required this.onStop,
    required this.onClear,
    required this.onSettings,
  });

  final TextEditingController search;
  final VoidCallback onAddLinks;
  final VoidCallback onStart;
  final VoidCallback onStop;
  final VoidCallback onClear;
  final VoidCallback onSettings;

  @override
  Widget build(BuildContext context) => Container(
        height: 54,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: const BoxDecoration(
          color: Colors.white,
          border: Border(bottom: BorderSide(color: _line)),
        ),
        child: Row(
          children: [
            const Icon(Icons.downloading, size: 22, color: _accent),
            const SizedBox(width: 8),
            const Text('VRipper', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
            const SizedBox(width: 18),
            Expanded(
              child: SizedBox(
                height: 34,
                child: TextField(
                  controller: search,
                  decoration: const InputDecoration(
                    hintText: 'Search posts',
                    hintStyle: TextStyle(fontSize: 12),
                    prefixIcon: Icon(Icons.search, size: 17),
                    contentPadding: EdgeInsets.symmetric(vertical: 6),
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ),
            const SizedBox(width: 10),
            _ToolbarButton(icon: Icons.add, tooltip: 'Add links [Ctrl+L]', onPressed: onAddLinks),
            _ToolbarButton(icon: Icons.play_arrow, tooltip: 'Start downloads [Ctrl+S]', onPressed: onStart),
            _ToolbarButton(icon: Icons.stop, tooltip: 'Stop downloads [Ctrl+Q]', onPressed: onStop),
            _ToolbarButton(icon: Icons.delete_outline, tooltip: 'Clear finished [Ctrl+Del]', onPressed: onClear),
            _ToolbarButton(icon: Icons.settings_outlined, tooltip: 'Settings [Ctrl+P]', onPressed: onSettings),
          ],
        ),
      );
}

class _ToolbarButton extends StatelessWidget {
  const _ToolbarButton({required this.icon, required this.tooltip, required this.onPressed});
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
        visualDensity: VisualDensity.compact,
        tooltip: tooltip,
        icon: Icon(icon, size: 19),
        onPressed: onPressed,
      );
}

class PostsTab extends StatefulWidget {
  const PostsTab({
    required this.search, required this.summary, required this.posts,
    this.snapshot = const {}, this.legacyImages = const [], this.onRetry, this.onStop,
    this.defaultGrid = false, this.viewerGrid = false,
    required this.selectedKeys, required this.onAddLinks,
    required this.onToggleSelection, required this.onRemoveSelected,
    required this.onClear, required this.onCopyUrl,
    required this.onPostAction,
  });
  final TextEditingController search;
  final String summary;
  final Map<String, dynamic> snapshot;
  final List<dynamic> legacyImages;
  final bool defaultGrid;
  final bool viewerGrid;
  final ValueChanged<int>? onRetry;
  final ValueChanged<int>? onStop;
  final List<Map<String, dynamic>> posts;
  final Set<String> selectedKeys;
  final VoidCallback onAddLinks;
  final void Function(String, bool) onToggleSelection;
  final VoidCallback onRemoveSelected;
  final VoidCallback onClear;
  final ValueChanged<String> onCopyUrl;
  final void Function(Map<String, dynamic>, String) onPostAction;

  @override
  State<PostsTab> createState() => _PostsTabState();
}

class _PostsTabState extends State<PostsTab> with AutomaticKeepAliveClientMixin {
  late bool _grid = widget.defaultGrid;
  String _filter = 'All';
  @override
  void didUpdateWidget(covariant PostsTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.defaultGrid != widget.defaultGrid) _grid = widget.defaultGrid;
  }
  @override
  bool get wantKeepAlive => true;

  String _key(Map<String, dynamic> post) =>
      '${post['thread_id']}:${post['post_id']}';

  List<Map> _jobs(Map post) {
    final ids = (post['queue_job_ids'] as List? ?? []).toSet();
    return (widget.snapshot['items'] as List? ?? []).whereType<Map>().where((j) => ids.contains(j['id'])).toList();
  }

  List<Map> _images(Map post) {
    final embedded = (post['images'] as List? ?? []).whereType<Map>().toList();
    if (embedded.isNotEmpty) return embedded;
    final legacyId = post['legacy_id'];
    if (legacyId == null) return [];
    return widget.legacyImages.whereType<Map>().where((image) => image['post_legacy_id'] == legacyId).toList();
  }

  int _total(Map post) {
    final declared = (post['image_count'] as num?)?.toInt() ?? 0;
    final jobs = _jobs(post).length;
    final images = _images(post).length;
    return [declared, jobs, images].reduce((a, b) => a > b ? a : b);
  }

  int _done(Map post) {
    // The Java POST.DONE counter can be stale or inconsistent with its IMAGE
    // rows. For native jobs use the live queue states; for imported Java
    // records use per-image states already validated against files on disk.
    final jobs = _jobs(post);
    if (jobs.isNotEmpty) {
      return jobs.where((job) => job['status'] == 'FINISHED').length
          .clamp(0, _total(post)).toInt();
    }
    final images = _images(post);
    return images.where((image) => image['status'] == 'FINISHED').length
        .clamp(0, _total(post)).toInt();
  }

  double _fraction(Map post) {
    final total = _total(post);
    if (total == 0) return 0;
    final partial = _jobs(post).where((j) => j['status'] == 'RUNNING').fold<double>(0, (sum, j) {
      final bytes = j['bytes_written'];
      final expected = j['expected_bytes'];
      return sum + (bytes is num && expected is num && expected > 0 ? (bytes / expected).clamp(0.0, 1.0) : 0);
    });
    return ((_done(post) + partial) / total).clamp(0.0, 1.0).toDouble();
  }

  bool _matches(Map post) {
    final jobs = _jobs(post);
    return switch (_filter) {
      'Active' => jobs.any((j) => j['status'] == 'RUNNING' || j['status'] == 'PENDING'),
      'Finished' => _total(post) > 0 && _done(post) == _total(post),
      'Errors' => jobs.any((j) => j['status'] == 'ERROR') || post['status'] == 'ERROR',
      _ => true,
    };
  }

  Widget _statusBadge(Map post) {
    final jobs = _jobs(post);
    final manuallyCompleted = post['status'] == 'COMPLETED_MANUALLY';
    final completed = manuallyCompleted ||
        (post['status'] == 'FINISHED' || post['status'] == 'COMPLETED') ||
        (_total(post) > 0 && _done(post) == _total(post));
    final failed = jobs.any((job) => job['status'] == 'ERROR') ||
        post['status'] == 'ERROR';
    final active = jobs.any((job) =>
        job['status'] == 'RUNNING' || job['status'] == 'PENDING');

    final String label;
    final IconData icon;
    final Color color;
    if (manuallyCompleted) {
      label = 'Manual complete';
      icon = Icons.fact_check_outlined;
      color = Colors.teal;
    } else if (completed) {
      label = 'Completed';
      icon = Icons.check_circle_outline;
      color = Colors.green;
    } else if (failed) {
      label = 'Needs attention';
      icon = Icons.error_outline;
      color = Theme.of(context).colorScheme.error;
    } else if (active) {
      label = 'Downloading';
      icon = Icons.downloading_outlined;
      color = Theme.of(context).colorScheme.primary;
    } else {
      label = 'Queued';
      icon = Icons.schedule_outlined;
      color = Theme.of(context).colorScheme.onSurfaceVariant;
    }

    return Tooltip(
      message: label,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
        decoration: BoxDecoration(
          color: color.withOpacity(0.10),
          border: Border.all(color: color.withOpacity(0.25)),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 13, color: color),
          const SizedBox(width: 4),
          Text(label, style: TextStyle(fontSize: 10, color: color, fontWeight: FontWeight.w600)),
        ]),
      ),
    );
  }

  Widget _progress(Map post) => Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
    LinearProgressIndicator(value: _fraction(post)),
    Text('${_done(post)} / ${_total(post)} images • ${(_fraction(post) * 100).round()}%', style: const TextStyle(fontSize: 10)),
  ]);

  void _details(Map post) {
    final images = _images(post);
    final jobs = _jobs(post);
    final records = <Map<String, dynamic>>[];
    for (var index = 0; index < images.length; index++) {
      final image = images[index];
      final explicitIds = post['image_job_ids'] as List?;
      final oldIds = post['queue_job_ids'] as List? ?? [];
      final ids = explicitIds ?? (oldIds.length == images.length ? oldIds : const []);
      final id = index < ids.length ? ids[index] : null;
      final matches = jobs.where((j) => j['id'] == id);
      final savedStates = post['image_job_states'] as Map? ?? {};
      final job = matches.isEmpty ? savedStates[id.toString()] as Map? : matches.first;
      String? localPath = job?['destination_path'] as String?;
      if (localPath == null && image['legacy'] == true && image['filename'] is String && post['output_path'] is String) {
        final filename = image['filename'] as String;
        if (filename.isNotEmpty && !filename.contains('/') && !filename.contains(Platform.pathSeparator) && !filename.contains(String.fromCharCode(92)) && filename != '.' && filename != '..') {
          final folder = (post['folder_name'] ?? '').toString();
          if (!folder.contains('/') && !folder.contains(String.fromCharCode(92)) && folder != '..' && folder != '.') {
            final base = folder.isEmpty ? post['output_path'] : '${post['output_path']}${Platform.pathSeparator}$folder';
            localPath = '$base${Platform.pathSeparator}$filename';
          }
        }
      }
      records.add({
        ...Map<String, dynamic>.from(image),
        'job_id': id,
        'local_path': localPath,
        'filename': job?['filename'] ?? image['filename'],
        'status': job?['status'] ?? image['status'] ?? 'Discovered',
        'bytes_written': job?['bytes_written'] ?? image['downloaded'],
        'expected_bytes': job?['expected_bytes'] ?? image['size'],
      });
    }
    showDialog<void>(context: context, builder: (_) => ImageWorkspace(
      title: (post['title'] ?? 'Post images').toString(),
      images: records,
      defaultGrid: widget.viewerGrid,
      onCopyUrl: widget.onCopyUrl,
      onRetry: widget.onRetry,
      onStop: widget.onStop,
    ));
  }

  Widget _postTile(Map<String, dynamic> post) {
    final key = _key(post);
    final subtitle = 'Thread: ${post['thread_title'] ?? post['thread_id']} • Post #${post['post_number'] ?? '-'} • ${_total(post)} images';
    final selection = Checkbox(value: widget.selectedKeys.contains(key), onChanged: (value) => widget.onToggleSelection(key, value ?? false));
    final title = Text((post['title'] ?? 'Untitled post').toString(), maxLines: 2, overflow: TextOverflow.ellipsis);
    final actions = Row(mainAxisSize: MainAxisSize.min, children: [
      IconButton(tooltip: 'View images', onPressed: () => _details(post), icon: const Icon(Icons.image_outlined)),
      IconButton(tooltip: 'Copy post URL', onPressed: () => widget.onCopyUrl((post['url'] ?? '').toString()), icon: const Icon(Icons.link)),
    ]);
    final menu = <PopupMenuEntry<String>>[
      const PopupMenuItem(value: 'start', child: ListTile(leading: Icon(Icons.play_arrow), title: Text('Start downloads'), dense: true)),
      const PopupMenuItem(value: 'stop', child: ListTile(leading: Icon(Icons.stop), title: Text('Stop downloads'), dense: true)),
      const PopupMenuItem(value: 'resume', child: ListTile(leading: Icon(Icons.replay), title: Text('Resume incomplete downloads'), dense: true)),
      const PopupMenuDivider(),
      const PopupMenuItem(value: 'redownload', child: ListTile(leading: Icon(Icons.download), title: Text('Redownload post'), dense: true)),
    ];
    final contextMenu = PopupMenuButton<String>(
      tooltip: 'Post actions',
      onSelected: (action) => widget.onPostAction(post, action),
      itemBuilder: (_) => menu,
      child: const Padding(padding: EdgeInsets.all(8), child: Icon(Icons.more_vert)),
    );
    if (!_grid) return ListTile(dense: true, leading: selection, title: Row(mainAxisSize: MainAxisSize.min, children: [Expanded(child: title), const SizedBox(width: 8), _statusBadge(post)]),
      subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text(subtitle, maxLines: 2, overflow: TextOverflow.ellipsis), _progress(post)]),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [actions, contextMenu]), onTap: () => _details(post));
    return Card(child: Padding(padding: const EdgeInsets.all(8), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [selection, Expanded(child: title), _statusBadge(post), const SizedBox(width: 6), contextMenu]),
      Expanded(child: Center(child: Icon(Icons.collections_outlined, size: 36, color: Theme.of(context).colorScheme.primary))),
      Text(subtitle, maxLines: 2, overflow: TextOverflow.ellipsis), _progress(post),
      Align(alignment: Alignment.centerRight, child: actions),
    ])));
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return ValueListenableBuilder<TextEditingValue>(valueListenable: widget.search, builder: (context, value, _) {
      final query = value.text.trim().toLowerCase();
      final visible = widget.posts.where((post) {
        final title = '${post['title']} ${post['thread_title']} ${post['post_id']} ${post['forum']}'.toLowerCase();
        return _matches(post) && (query.isEmpty || title.contains(query));
      }).toList();
      return Column(children: [
        Padding(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4), child: Wrap(spacing: 6, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
          DropdownButton<String>(value: _filter, items: ['All', 'Active', 'Finished', 'Errors'].map((s) => DropdownMenuItem(value: s, child: Text(s))).toList(), onChanged: (s) { if (s != null) setState(() => _filter = s); }),
          Text('${visible.length} / ${widget.posts.length}'),
          IconButton(tooltip: _grid ? 'List view' : 'Grid view', onPressed: () => setState(() => _grid = !_grid), icon: Icon(_grid ? Icons.view_list : Icons.grid_view)),
          TextButton(onPressed: widget.selectedKeys.isEmpty ? null : widget.onRemoveSelected, child: Text('Remove selected (${widget.selectedKeys.length})')),
          TextButton(onPressed: widget.posts.isEmpty ? null : widget.onClear, child: const Text('Clear list')),
          OutlinedButton.icon(onPressed: widget.onAddLinks, icon: const Icon(Icons.add, size: 16), label: const Text('Add links')),
        ])),
        if (widget.summary.isNotEmpty) Padding(padding: const EdgeInsets.all(8), child: Text(widget.summary)),
        Expanded(child: visible.isEmpty
          ? Center(child: Text(widget.posts.isEmpty ? 'No posts yet' : 'No matching posts'))
          : _grid
            ? GridView.builder(gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 320, mainAxisExtent: 220), itemCount: visible.length, itemBuilder: (_, i) => _postTile(visible[i]))
            : ListView.builder(itemCount: visible.length, itemBuilder: (_, i) => _postTile(visible[i]))),
      ]);
    });
  }
}

// Preview only local downloaded files; opening an image never sends a network request.
class ImageWorkspace extends StatefulWidget {
  const ImageWorkspace({super.key, required this.title, required this.images, required this.onCopyUrl, this.onRetry, this.onStop, this.defaultGrid = false});
  final String title;
  final bool defaultGrid;
  final List<Map<String, dynamic>> images;
  final ValueChanged<String> onCopyUrl;
  final ValueChanged<int>? onRetry;
  final ValueChanged<int>? onStop;
  @override
  State<ImageWorkspace> createState() => _ImageWorkspaceState();
}

class _ImageWorkspaceState extends State<ImageWorkspace> {
  int _index = 0;
  late bool _grid = widget.defaultGrid;
  Widget _preview(Map image, {bool thumbnail = false}) {
    final path = image['local_path'];
    if (path is! String || path.isEmpty) return const Center(child: Icon(Icons.image_not_supported_outlined, size: 36));
    return Image.file(File(path), fit: BoxFit.contain, cacheWidth: thumbnail ? 240 : null,
      errorBuilder: (_, __, ___) => const Center(child: Text('Local image unavailable')));
  }

  void _fullScreen(Map image) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (context) => Scaffold(
      appBar: AppBar(title: Text((image['filename'] ?? 'Image preview').toString())),
      body: Center(child: InteractiveViewer(minScale: 0.5, maxScale: 5, child: _preview(image))),
    )));
  }

  @override
  Widget build(BuildContext context) {
    final images = widget.images;
    final selected = images.isEmpty ? null : images[_index];
    final status = selected?['status'];
    final id = selected?['job_id'];
    final url = (selected?['main_url'] ?? selected?['url'] ?? '').toString();
    return Dialog(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 960, maxHeight: 720), child: Padding(
      padding: const EdgeInsets.all(12), child: Column(children: [
        Row(children: [
          Expanded(child: Text(widget.title, style: Theme.of(context).textTheme.titleMedium, maxLines: 1, overflow: TextOverflow.ellipsis)),
          IconButton(tooltip: _grid ? 'Image list' : 'Image grid', onPressed: () => setState(() => _grid = !_grid), icon: Icon(_grid ? Icons.view_list : Icons.grid_view)),
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
        ]),
        if (selected == null) const Expanded(child: Center(child: Text('No image records available'))) else ...[
          Expanded(flex: 3, child: InkWell(onTap: () => _fullScreen(selected), child: _preview(selected))),
          Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
            IconButton(tooltip: 'Previous image', onPressed: _index > 0 ? () => setState(() => _index--) : null, icon: const Icon(Icons.chevron_left)),
            Text('${_index + 1} / ${images.length} • $status'),
            IconButton(tooltip: 'Next image', onPressed: _index + 1 < images.length ? () => setState(() => _index++) : null, icon: const Icon(Icons.chevron_right)),
            IconButton(tooltip: 'Full screen image', onPressed: () => _fullScreen(selected), icon: const Icon(Icons.fullscreen)),
            IconButton(tooltip: 'Copy image URL', onPressed: url.isEmpty ? null : () => widget.onCopyUrl(url), icon: const Icon(Icons.copy)),
            if (id is int && (status == 'ERROR' || status == 'STOPPED') && widget.onRetry != null)
              TextButton(onPressed: () => widget.onRetry!(id), child: const Text('Retry image')),
            if (id is int && (status == 'RUNNING' || status == 'PENDING') && widget.onStop != null)
              TextButton(onPressed: () => widget.onStop!(id), child: const Text('Stop image')),
          ]),
          const Divider(),
          Expanded(flex: 2, child: _grid ? GridView.builder(
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 110, mainAxisExtent: 100),
            itemCount: images.length, itemBuilder: (_, i) => InkWell(onTap: () => setState(() => _index = i), child: Card(
              color: i == _index ? Theme.of(context).colorScheme.primary.withAlpha(35) : null,
              child: Column(children: [Expanded(child: _preview(images[i], thumbnail: true)), Text('${i+1}')]),
            )),
          ) : ListView.builder(itemCount: images.length, itemBuilder: (_, i) => ListTile(
            dense: true, selected: i == _index, onTap: () => setState(() => _index = i),
            leading: SizedBox(width: 48, height: 38, child: _preview(images[i], thumbnail: true)),
            title: Text((images[i]['filename']?.toString().isNotEmpty == true ? images[i]['filename'] : 'Image ${i + 1}').toString()),
            subtitle: Text((images[i]['status'] ?? '').toString()),
          ))),
        ],
      ]),
    )));
  }
}

class ThreadsTab extends StatelessWidget {
  const ThreadsTab({super.key, required this.threads, required this.onRemove, required this.onClear});
  final List<Map<String, dynamic>> threads;
  final ValueChanged<int> onRemove;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Container(
        height: 42,
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          children: [
            Text('Threads (' + threads.length.toString() + ')', style: const TextStyle(color: _accent, fontSize: 12)),
            const Spacer(),
            TextButton(onPressed: threads.isEmpty ? null : onClear, child: const Text('Clear threads')),
          ],
        ),
      ),
      const Divider(height: 1),
      if (threads.isEmpty)
        const Expanded(child: Center(child: Text('No threads yet', style: TextStyle(color: _muted))))
      else
        Expanded(
          child: ListView.separated(
            itemCount: threads.length,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: (context, index) {
              final thread = threads[index];
              final id = thread['thread_id'] as int? ?? 0;
              return ListTile(
                dense: true,
                title: Text((thread['title'] ?? 'Untitled thread').toString(), maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text((thread['forum'] ?? '').toString() + '  •  ' + id.toString() +
                    '  •  ' + (thread['post_count'] ?? 0).toString() + ' posts'),
                trailing: IconButton(
                  tooltip: 'Remove thread',
                  onPressed: () => onRemove(id),
                  icon: const Icon(Icons.delete_outline, size: 18),
                ),
              );
            },
          ),
        ),
    ],
  );
}

class TasksTab extends StatefulWidget {
  const TasksTab({super.key, required this.snapshot, required this.onClear, required this.onStop, required this.onMove, required this.onRetry});
  final Map<String, dynamic> snapshot;
  final VoidCallback onClear;
  final ValueChanged<int> onStop;
  final ValueChanged<int> onRetry;
  final void Function(int, String) onMove;

  @override
  State<TasksTab> createState() => _TasksTabState();
}

class _TasksTabState extends State<TasksTab> with AutomaticKeepAliveClientMixin {
  String _filter = 'All';
  String _query = '';
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final all = (widget.snapshot['items'] as List? ?? const []).whereType<Map>().toList();
    final items = all.where((item) => (_filter == 'All' || item['status'] == _filter) &&
      ['id', 'host', 'filename', 'destination_path', 'error'].any((key) => (item[key] ?? '').toString().toLowerCase().contains(_query))).toList();
    return Column(children: [
      Padding(padding: const EdgeInsets.all(8), child: Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
        DropdownButton<String>(value: _filter, items: ['All', 'PENDING', 'RUNNING', 'FINISHED', 'ERROR', 'STOPPED'].map((s) => DropdownMenuItem(value: s, child: Text(s))).toList(), onChanged: (s) { if (s != null) setState(() => _filter = s); }),
        SizedBox(width: 180, child: TextField(decoration: const InputDecoration(isDense: true, hintText: 'Search tasks'), onChanged: (v) => setState(() => _query = v.trim().toLowerCase()))),
        Text('${items.length} / ${all.length}'),
        TextButton(onPressed: widget.onClear, child: const Text('Clear finished tasks')),
      ])),
      const Divider(height: 1),
      Expanded(child: items.isEmpty ? Center(child: Text(all.isEmpty ? 'No tasks yet' : 'No matching tasks')) : ListView.separated(
        itemCount: items.length, separatorBuilder: (_, __) => const Divider(height: 1),
        itemBuilder: (context, index) {
          final item = items[index];
          final id = item['id'];
          final status = item['status'];
          final bytes = item['bytes_written'] ?? 0;
          final expected = item['expected_bytes'];
          final fraction = status == 'FINISHED' ? 1.0 : (expected is num && expected > 0 && bytes is num ? (bytes / expected).clamp(0.0, 1.0).toDouble() : (status == 'RUNNING' ? null : 0.0));
          return ListTile(
            title: Text((item['filename'] ?? 'Resolving image…').toString(), maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('#$id • ${item['host']} • $status'),
              if (item['destination_path'] != null) Text(item['destination_path'].toString(), maxLines: 1, overflow: TextOverflow.ellipsis),
              if (item['error'] != null) Text(item['error'].toString(), style: const TextStyle(color: Colors.red), maxLines: 2, overflow: TextOverflow.ellipsis),
              LinearProgressIndicator(value: fraction),
              Text(expected == null ? '$bytes bytes' : '$bytes / $expected bytes'),
            ]),
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              if (id is int && status == 'PENDING') PopupMenuButton<String>(tooltip: 'Move task', onSelected: (v) => widget.onMove(id, v), itemBuilder: (_) => const [
                PopupMenuItem(value: 'top', child: Text('Move to top')), PopupMenuItem(value: 'up', child: Text('Move up')),
                PopupMenuItem(value: 'down', child: Text('Move down')), PopupMenuItem(value: 'bottom', child: Text('Move to bottom')),
              ]),
              if (id is int && (status == 'STOPPED' || status == 'ERROR')) IconButton(tooltip: 'Retry task', onPressed: () => widget.onRetry(id), icon: const Icon(Icons.refresh)),
              if (id is int && (status == 'PENDING' || status == 'RUNNING')) IconButton(tooltip: 'Stop task', onPressed: () => widget.onStop(id), icon: const Icon(Icons.stop_circle_outlined)),
            ]),
          );
        },
      )),
    ]);
  }
}

class LogsTab extends StatefulWidget {
  const LogsTab({super.key, this.logs = const [], this.onClear});
  final List<String> logs;
  final VoidCallback? onClear;
  @override
  State<LogsTab> createState() => _LogsTabState();
}

class _LogsTabState extends State<LogsTab> {
  String _query = '';
  bool _errorsOnly = false;
  @override
  Widget build(BuildContext context) {
    final visible = widget.logs.reversed.where((log) => log.toLowerCase().contains(_query) &&
      (!_errorsOnly || RegExp(r'error|failed', caseSensitive: false).hasMatch(log))).toList();
    return Column(children: [
      Padding(padding: const EdgeInsets.all(8), child: Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
        SizedBox(width: 180, child: TextField(decoration: const InputDecoration(isDense: true, hintText: 'Search logs'), onChanged: (v) => setState(() => _query = v.trim().toLowerCase()))),
        FilterChip(label: const Text('Errors only'), selected: _errorsOnly, onSelected: (v) => setState(() => _errorsOnly = v)),
        TextButton(onPressed: visible.isEmpty ? null : () => Clipboard.setData(ClipboardData(text: visible.join('\\n'))), child: const Text('Copy visible logs')),
        TextButton(onPressed: widget.onClear, child: const Text('Clear logs')),
      ])),
      Expanded(child: visible.isEmpty ? Center(child: Text(widget.logs.isEmpty ? 'No logs yet' : 'No matching logs')) : ListView.builder(itemCount: visible.length, itemBuilder: (_, i) => ListTile(dense: true, title: SelectableText(visible[i])))),
    ]);
  }
}

class _StatusStrip extends StatelessWidget {
  const _StatusStrip({
    required this.session,
    required this.engineLoaded,
    required this.engineError,
    required this.queueSnapshot,
    required this.onChangeSession,
  });

  final String session;
  final bool engineLoaded;
  final String? engineError;
  final Map<String, dynamic> queueSnapshot;
  final VoidCallback onChangeSession;

  @override
  Widget build(BuildContext context) => Container(
        height: 27,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: const BoxDecoration(
          color: _surface,
          border: Border(top: BorderSide(color: _line)),
        ),
        child: Row(
          children: [
            Icon(engineLoaded ? Icons.circle : Icons.circle_outlined,
                size: 9, color: engineLoaded ? Colors.green : Colors.orange),
            const SizedBox(width: 6),
            Text('$session session', style: const TextStyle(fontSize: 11, color: _muted)),
            const SizedBox(width: 14),
            Flexible(
              child: Text(
                engineLoaded ? 'Engine ' + NativeEngine.instance.version : 'Native engine unavailable',
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
                style: const TextStyle(fontSize: 11, color: _muted),
              ),
            ),
            if (MediaQuery.sizeOf(context).width >= 900) ...[
              const SizedBox(width: 14),
              Text(
                'Running: ' + (queueSnapshot['running']?.toString() ?? '0') +
                    '  Pending: ' + (queueSnapshot['pending']?.toString() ?? '0') +
                    '  Done: ' + (queueSnapshot['completed']?.toString() ?? '0'),
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11, color: _muted),
              ),
            ],
            if (engineError != null && MediaQuery.sizeOf(context).width >= 1050) ...[
              const SizedBox(width: 8),
              Flexible(
                child: Text(engineError!, overflow: TextOverflow.ellipsis, maxLines: 1,
                    style: const TextStyle(fontSize: 10, color: Colors.deepOrange)),
              ),
            ],
            const Spacer(),
            InkWell(
              onTap: onChangeSession,
              child: const Text('Change session', style: TextStyle(fontSize: 11, color: _accent)),
            ),
          ],
        ),
      );
}

class AddLinksDialog extends StatefulWidget {
  const AddLinksDialog({super.key});
  @override
  State<AddLinksDialog> createState() => _AddLinksDialogState();
}

class _AddLinksDialogState extends State<AddLinksDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Add links'),
        content: SizedBox(
          width: 520,
          child: TextField(
            controller: _controller,
            onChanged: (_) => setState(() {}),
            minLines: 6,
            maxLines: 12,
            decoration: const InputDecoration(
              hintText: 'Paste one thread or post URL per line',
              border: OutlineInputBorder(),
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(
            onPressed: _controller.text.trim().isEmpty ? null : () => Navigator.pop(context, _controller.text),
            child: const Text('Scan'),
          ),
        ],
      );
}

class SessionDialog extends StatefulWidget {
  const SessionDialog({required this.initialSession});
  final String initialSession;
  @override
  State<SessionDialog> createState() => _SessionDialogState();
}

class _SessionDialogState extends State<SessionDialog> {
  late String _mode = widget.initialSession;
  final _host = TextEditingController();
  final _port = TextEditingController(text: '30000');
  final _passphrase = TextEditingController();

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _passphrase.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Change session'),
        content: SizedBox(
          width: 420,
          child: RadioGroup<String>(
            groupValue: _mode,
            onChanged: (value) {
              if (value != null) setState(() => _mode = value);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const RadioListTile<String>(
                  value: 'Local',
                  title: Text('Local'),
                ),
                const RadioListTile<String>(
                  value: 'Remote',
                  title: Text('Remote'),
                ),
              if (_mode == 'Remote') ...[
                TextField(controller: _host, decoration: const InputDecoration(labelText: 'Server host')),
                TextField(controller: _port, decoration: const InputDecoration(labelText: 'Port')),
                TextField(controller: _passphrase, obscureText: true,
                    decoration: const InputDecoration(labelText: 'Passphrase')),
              ],
            ],
          ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, _mode), child: const Text('Connect')),
        ],
      );
}

class SettingsDialog extends StatefulWidget {
  const SettingsDialog({super.key, required this.initialNetworkSettings, this.initialProxyCredentials, this.initialViperCredentials, this.initialDatabasePath, this.initialDownloadPath, this.initialDownloadOptions = const {}, this.initialTemporaryPath, this.initialMaxLogEntries = 2000, this.initialThemeMode = ThemeMode.light});
  final Map<String, dynamic> initialNetworkSettings;
  final Map<String, dynamic>? initialProxyCredentials;
  final Map<String, dynamic>? initialViperCredentials;
  final String? initialDatabasePath;
  final String? initialDownloadPath;
  final Map<String, dynamic> initialDownloadOptions;
  final String? initialTemporaryPath;
  final int initialMaxLogEntries;
  final ThemeMode initialThemeMode;

  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog> {
  final _sections = const [
    'Appearance', 'Downloads', 'Connection', 'Network', 'System',
    'Automation', 'Viper', 'Hosts', 'Posts', 'Viewers', 'Database',
  ];
  int _selected = 1;
  final _downloadDirectory = TextEditingController();
  final _temporaryDirectory = TextEditingController();
  int _maxLogEntries = 2000;
  late ThemeMode _themeMode;
  late Map<String, dynamic> _options;
  late String _proxyMode;
  late String _proxyProtocol;
  final _proxyHost = TextEditingController();
  final _proxyPort = TextEditingController();
  final _proxyUser = TextEditingController();
  final _proxyPassword = TextEditingController();
  final _bypass = TextEditingController();
  final _viperUser = TextEditingController();
  final _viperPassword = TextEditingController();
  String? _legacyDatabasePath;
  String? _activeDatabasePath;
  Map<String, dynamic>? _legacyDatabaseReport;
  List<String> _legacyOutputPaths = <String>[];
  bool _databaseBusy = false;

  @override
  void initState() {
    super.initState();
    final network = widget.initialNetworkSettings;
    final mode = network['mode']?.toString() ?? 'disabled';
    _proxyMode = switch (mode) {
      'system' => 'System',
      'manual' => 'Manual',
      _ => 'Disabled',
    };
    final manual = network['manual_proxy'] as Map? ?? const {};
    final protocol = manual['protocol']?.toString() ?? 'http';
    _proxyProtocol = protocol.toUpperCase();
    _proxyHost.text = manual['host']?.toString() ?? '';
    _proxyPort.text = manual['port']?.toString() ?? '';
    _proxyUser.text = widget.initialProxyCredentials?['username']?.toString() ?? '';
    _proxyPassword.text = widget.initialProxyCredentials?['password']?.toString() ?? '';
    _viperUser.text = widget.initialViperCredentials?['username']?.toString() ?? '';
    _viperPassword.text = widget.initialViperCredentials?['password']?.toString() ?? '';
    _bypass.text = (network['bypass_hosts'] as List? ?? const []).join('\n');
    _activeDatabasePath = widget.initialDatabasePath;
    _downloadDirectory.text = widget.initialDownloadPath ?? '';
    _temporaryDirectory.text = widget.initialTemporaryPath ?? '';
    _maxLogEntries = widget.initialMaxLogEntries;
    _themeMode = widget.initialThemeMode;
    _options = Map.of(widget.initialDownloadOptions);
  }

  @override
  void dispose() {
    _downloadDirectory.dispose();
    _temporaryDirectory.dispose();
    _proxyHost.dispose();
    _proxyPort.dispose();
    _proxyUser.dispose();
    _proxyPassword.dispose();
    _bypass.dispose();
    _viperUser.dispose();
    _viperPassword.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Dialog(
        child: SizedBox(
          width: 940,
          height: 620,
          child: Column(
            children: [
              Expanded(
                child: Row(
                  children: [
                    Container(
                      width: 205,
                      color: _surface,
                      padding: const EdgeInsets.all(10),
                      child: ListView.builder(
                        itemCount: _sections.length,
                        itemBuilder: (context, index) => Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Material(
                            color: _surface,
                            child: ListTile(
                              dense: true,
                              selected: index == _selected,
                              selectedTileColor: const Color(0xFFE5F0FA),
                              title: Text(_sections[index], style: const TextStyle(fontSize: 12)),
                              onTap: () => setState(() => _selected = index),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const VerticalDivider(width: 1),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 18, 20, 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(_sections[_selected],
                                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                            const SizedBox(height: 14),
                            Expanded(
                              child: SingleChildScrollView(
                                child: _selected == 0 ? _appearanceSettings() : _selected == 1 ? _downloadsSettings() : _selected == 2 ? _connectionSettings() : _selected == 4 ? _systemSettings() : _selected == 5 ? _automationSettings() : _selected == 8 ? _optionToggle('Default to grid view', 'posts_grid') : _selected == 9 ? _optionToggle('Default to image grid', 'viewer_grid') : _selected == 7 ? _hostSettings() : _selected == 3 ? _networkSettings() : (_selected == 6 ? _viperSettings() : (_selected == 10 ? _databaseSettings() : _placeholderSettings(_sections[_selected]))),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
                    const SizedBox(width: 8),
                    FilledButton(onPressed: _saveSettings, child: const Text('Save')),
                  ],
                ),
              ),
            ],
          ),
        ),
      );


  void _saveSettings() {
    final host = _proxyHost.text.trim();
    final port = int.tryParse(_proxyPort.text.trim());
    final username = _proxyUser.text.trim();
    final password = _proxyPassword.text;
    if (_proxyMode == 'Manual') {
      if (host.isEmpty || port == null || port < 1 || port > 65535) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Enter a valid proxy host and port (1–65535).')),
        );
        return;
      }
      if (username.isEmpty != password.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Proxy username and password must be provided together.')),
        );
        return;
      }
    }
    final mode = switch (_proxyMode) {
      'System' => 'system',
      'Manual' => 'manual',
      _ => 'disabled',
    };
    final bypass = _bypass.text
        .split(RegExp(r'[,\n]'))
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toList();
    final manualProxy = host.isEmpty || port == null
        ? null
        : {
            'protocol': _proxyProtocol.toLowerCase(),
            'host': host,
            'port': port,
          };
    final credentials = username.isNotEmpty && password.isNotEmpty
        ? {'username': username, 'password': password}
        : null;
    final viperUsername = _viperUser.text.trim();
    final viperPassword = _viperPassword.text;
    if (viperUsername.isEmpty != viperPassword.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Viper username and password must be provided together.')),
      );
      return;
    }
    Navigator.pop(context, {
      'database_path': _activeDatabasePath,
      'download_path': _downloadDirectory.text.trim().isEmpty ? null : _downloadDirectory.text.trim(),
      'download_options': _options,
      'temporary_path': _temporaryDirectory.text.trim().isEmpty ? null : _temporaryDirectory.text.trim(),
      'max_log_entries': _maxLogEntries,
      'theme_mode': switch (_themeMode) { ThemeMode.dark => 'dark', ThemeMode.system => 'system', _ => 'light' },
      'network': {
        'mode': mode,
        'manual_proxy': manualProxy,
        'bypass_hosts': bypass,
      },
      'proxy_credentials': credentials,
      'viper_credentials': viperUsername.isNotEmpty && viperPassword.isNotEmpty
          ? {'username': viperUsername, 'password': viperPassword}
          : null,
    });
  }

  Widget _downloadsSettings() => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    TextField(controller: _downloadDirectory, decoration: const InputDecoration(labelText: 'Download path', hintText: 'System Downloads (default)')),
    const SizedBox(height: 12),
    OutlinedButton.icon(onPressed: () async {
      final path = await FilePicker.platform.getDirectoryPath();
      if (mounted && path != null) setState(() => _downloadDirectory.text = path);
    }, icon: const Icon(Icons.folder_open), label: const Text('Choose download folder')),
    _optionToggle('Organize by forum', 'forum_subdirectory'),
    _optionToggle('Organize by thread', 'thread_sublocation'),
    _optionToggle('Append post ID to folder', 'append_post_id'),
    _optionToggle('Order images', 'force_order'),
    TextButton(onPressed: () => setState(() => _selected = 10), child: const Text('Import Java database')),
  ]);

  Widget _optionToggle(String label, String key) => SwitchListTile(title: Text(label), value: _options[key] == true, onChanged: (value) => setState(() => _options[key] = value));
  Widget _numberOption(String label, String key, int fallback, List<int> values) => ListTile(
    title: Text(label),
    trailing: DropdownButton<int>(
      value: values.contains(key == 'max_logs' ? _maxLogEntries : _options[key])
          ? (key == 'max_logs' ? _maxLogEntries : _options[key] as int)
          : fallback,
      items: values.map((v) => DropdownMenuItem(value: v, child: Text(v.toString()))).toList(),
      onChanged: (v) {
        if (v != null) setState(() {
          if (key == 'max_logs') { _maxLogEntries = v; } else { _options[key] = v; }
        });
      },
    ),
  );
  Widget _connectionSettings() => Column(children: [
    _numberOption('Global concurrent downloads (0 = default)', 'global', 0, [0, 1, 2, 4, 8, 16]),
    _numberOption('Concurrent downloads per host', 'per_host', 2, [1, 2, 3, 4]),
    _numberOption('Connection timeout (seconds)', 'timeout', 30, [10, 30, 60, 120]),
    _numberOption('Maximum attempts', 'max_attempts', 3, [1, 2, 3, 4, 5]),
    _numberOption('Requests per second', 'request_limit', 2, [1, 2, 3, 4, 5]),
  ]);
  Widget _automationSettings() => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    _optionToggle('Retry failed downloads once on next launch', 'retry_errors_on_launch'),
    const Text('Opt-in only. Failed downloads restart from the beginning and may replace existing files. Manually stopped jobs are never automatically retried.'),
  ]);

  Widget _hostSettings() => _optionToggle('Fetch original IMX filename', 'fetch_original_imx_filename');

  Widget _appearanceSettings() => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    DropdownButtonFormField<ThemeMode>(
      value: _themeMode,
      decoration: const InputDecoration(labelText: 'Application theme', border: OutlineInputBorder()),
      items: const [
        DropdownMenuItem(value: ThemeMode.light, child: Text('Light')),
        DropdownMenuItem(value: ThemeMode.dark, child: Text('Dark')),
        DropdownMenuItem(value: ThemeMode.system, child: Text('Follow system')),
      ],
      onChanged: (value) { if (value != null) setState(() => _themeMode = value); },
    ),
    const SizedBox(height: 10),
    const Text('Theme changes are applied immediately after saving settings.', style: TextStyle(fontSize: 11, color: _muted)),
  ]);

  Widget _systemSettings() => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    TextField(controller: _temporaryDirectory, decoration: const InputDecoration(labelText: 'Temporary files directory', hintText: 'System temporary directory')),
    const SizedBox(height: 8),
    OutlinedButton.icon(onPressed: () async {
      final path = await FilePicker.platform.getDirectoryPath();
      if (mounted && path != null) setState(() => _temporaryDirectory.text = path);
    }, icon: const Icon(Icons.folder_open), label: const Text('Choose temporary folder')),
    const SizedBox(height: 12),
    _numberOption('Maximum retained log entries', 'max_logs', _maxLogEntries, [250, 500, 1000, 2000, 5000, 10000]),
    const SizedBox(height: 8),
    const Text('The temporary directory is used for incomplete downloads and staging files. Log entries are trimmed to the selected limit.', style: TextStyle(fontSize: 11, color: _muted)),
  ]);

  Widget _networkSettings() => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Proxy mode', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            initialValue: _proxyMode,
            decoration: const InputDecoration(border: OutlineInputBorder(), isDense: true),
            items: const [
              DropdownMenuItem(value: 'Disabled', child: Text('Disabled — direct connection')),
              DropdownMenuItem(value: 'System', child: Text('Use system proxy')),
              DropdownMenuItem(value: 'Manual', child: Text('Manual proxy')),
            ],
            onChanged: (value) => setState(() => _proxyMode = value ?? 'Disabled'),
          ),
          if (_proxyMode == 'System') ...[
            const SizedBox(height: 10),
            const Text(
              'System mode currently reads HTTPS_PROXY / HTTP_PROXY / ALL_PROXY environment variables. Native OS proxy discovery is still pending; if none are configured, the connection fails rather than switching to direct mode.',
              style: TextStyle(fontSize: 11, color: _muted),
            ),
          ],
          if (_proxyMode == 'Manual') ...[
            const SizedBox(height: 18),
            const Text('Manual proxy', style: TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            DropdownButtonFormField<String>(
              initialValue: _proxyProtocol,
              decoration: const InputDecoration(labelText: 'Protocol', border: OutlineInputBorder()),
              items: const ['HTTP', 'HTTPS', 'SOCKS5']
                  .map((value) => DropdownMenuItem(value: value, child: Text(value)))
                  .toList(),
              onChanged: (value) => setState(() => _proxyProtocol = value ?? 'HTTP'),
            ),
            const SizedBox(height: 10),
            TextField(controller: _proxyHost, decoration: const InputDecoration(labelText: 'Server / Hostname', border: OutlineInputBorder())),
            const SizedBox(height: 10),
            TextField(controller: _proxyPort, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'Port', border: OutlineInputBorder())),
            const SizedBox(height: 10),
            TextField(controller: _proxyUser, decoration: const InputDecoration(labelText: 'Username (optional)', border: OutlineInputBorder())),
            const SizedBox(height: 10),
            TextField(controller: _proxyPassword, obscureText: true, decoration: const InputDecoration(labelText: 'Password (optional)', border: OutlineInputBorder())),
            const SizedBox(height: 10),
            TextField(controller: _bypass, minLines: 2, maxLines: 4, decoration: const InputDecoration(labelText: 'Bypass list', hintText: 'One host or domain per line', border: OutlineInputBorder())),
            const SizedBox(height: 12),
            const Text('Connection test is not available yet; the selected proxy configuration is applied when settings are saved.', style: TextStyle(fontSize: 11, color: _muted)),
          ],
          const SizedBox(height: 14),
          const Text(
            'Proxy credentials are stored in the platform secure-storage service; they are not written to the preferences file.',
            style: TextStyle(fontSize: 11, color: _muted),
          ),
        ],
      );

  Widget _viperSettings() => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Viper account', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          const Text(
            'Credentials are stored using the platform secure-storage service and are supplied only to the native authentication flow.',
            style: TextStyle(fontSize: 11, color: _muted),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _viperUser,
            decoration: const InputDecoration(labelText: 'Username', border: OutlineInputBorder()),
            textInputAction: TextInputAction.next,
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _viperPassword,
            obscureText: true,
            decoration: const InputDecoration(labelText: 'Password', border: OutlineInputBorder()),
            onSubmitted: (_) => _saveSettings(),
          ),
        ],
      );

  Future<void> _pickLegacyDatabase() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['db', 'sqlite', 'sqlite3'],
      allowMultiple: false,
      withData: false,
    );
    if (result == null || result.files.isEmpty) return;
    final path = result.files.single.path;
    if (path == null || path.isEmpty) {
      _showDatabaseMessage('The selected file is not available as a local filesystem path on this device.');
      return;
    }
    setState(() {
      _legacyDatabasePath = path;
      _legacyDatabaseReport = null;
    });
  }

  Future<void> _inspectLegacyDatabase() async {
    final path = _legacyDatabasePath;
    if (path == null) return;
    setState(() => _databaseBusy = true);
    try {
      final report = await NativeEngine.instance.inspectLegacyDatabaseInBackground(path);
      if (!mounted) return;
      setState(() => _legacyDatabaseReport = report);
      if (report['compatible'] != true) {
        _showDatabaseMessage('This SQLite file does not contain the required VRipper tables.');
      }
    } catch (error) {
      _showDatabaseMessage('Database inspection failed: $error');
    } finally {
      if (mounted) setState(() => _databaseBusy = false);
    }
  }

  Future<void> _importLegacyDatabase() async {
    final source = _legacyDatabasePath;
    if (source == null || _legacyDatabaseReport?['compatible'] != true) return;
    setState(() => _databaseBusy = true);
    try {
      final portableRoot = await _portableDataDirectory();
      final directory = Directory('${portableRoot.path}${Platform.pathSeparator}database${Platform.pathSeparator}imported');
      await directory.create(recursive: true);
      final destination = '${directory.path}${Platform.pathSeparator}vripper-imported-${DateTime.now().millisecondsSinceEpoch}.db';
      final report = await NativeEngine.instance.importLegacyDatabaseInBackground(source, destination);
      if (!mounted) return;
      final importedPath = report['destination'] as String? ?? destination;
      final catalog = await NativeEngine.instance.readLegacyCatalogInBackground(importedPath);
      final outputPaths = (catalog['posts'] as List? ?? const [])
          .whereType<Map>()
          .map((post) => post['output_path']?.toString().trim() ?? '')
          .where((path) => path.isNotEmpty && Directory(path).isAbsolute)
          .toSet()
          .toList()
        ..sort();
      setState(() {
        _activeDatabasePath = importedPath;
        _legacyOutputPaths = outputPaths;
      });
      _showDatabaseMessage(
        'Import verified. ${report['imported']?['total_rows'] ?? 0} rows copied. '
        '${outputPaths.length} distinct download path(s) found in POST.OUTPUT_PATH. '
        'Choose one below to use it as the download folder.',
      );
    } catch (error) {
      _showDatabaseMessage('Database import failed: $error');
    } finally {
      if (mounted) setState(() => _databaseBusy = false);
    }
  }

  void _showDatabaseMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 5)),
    );
  }

  Widget _databaseSettings() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Text('Legacy Java database', style: TextStyle(fontWeight: FontWeight.w600)),
      const SizedBox(height: 8),
      const Text(
        'Select the vripper.db file from the Java edition. Inspection is read-only. Import creates a separate verified SQLite copy and never overwrites the original file.',
        style: TextStyle(fontSize: 12, color: _muted),
      ),
      const SizedBox(height: 14),
      OutlinedButton.icon(
        onPressed: _databaseBusy ? null : _pickLegacyDatabase,
        icon: const Icon(Icons.folder_open),
        label: const Text('Choose Java database'),
      ),
      if (_legacyDatabasePath != null) ...[
        const SizedBox(height: 8),
        SelectableText(_legacyDatabasePath!, style: const TextStyle(fontSize: 11)),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: _databaseBusy ? null : _inspectLegacyDatabase,
          icon: const Icon(Icons.fact_check_outlined),
          label: const Text('Inspect database'),
        ),
      ],
      if (_legacyDatabaseReport != null) ...[
        const SizedBox(height: 12),
        Text(
          (_legacyDatabaseReport!['compatible'] == true ? 'Compatible VRipper database' : 'Database not compatible'),
          style: TextStyle(
            fontWeight: FontWeight.w600,
            color: _legacyDatabaseReport!['compatible'] == true ? Colors.green : Colors.red,
          ),
        ),
        const SizedBox(height: 6),
        Text('Integrity: ${_legacyDatabaseReport!['integrity_check'] ?? 'unknown'}'),
        Text('Tables: ${(_legacyDatabaseReport!['tables'] as List? ?? const []).length}'),
        Text('Total rows: ${_legacyDatabaseReport!['total_rows'] ?? 0}'),
        Text('Liquibase history: ${_legacyDatabaseReport!['has_liquibase_history'] == true ? 'found' : 'not found'}'),
        if ((_legacyDatabaseReport!['missing_required_tables'] as List? ?? const []).isNotEmpty)
          Text('Missing: ${(_legacyDatabaseReport!['missing_required_tables'] as List).join(', ')}',
              style: const TextStyle(color: Colors.red)),
        if ((_legacyDatabaseReport!['missing_required_columns'] as List? ?? const []).isNotEmpty)
          Text('Missing columns: ${(_legacyDatabaseReport!['missing_required_columns'] as List).join(', ')}',
              style: const TextStyle(color: Colors.red)),
        const SizedBox(height: 10),
        FilledButton.icon(
          onPressed: _databaseBusy || _legacyDatabaseReport!['compatible'] != true ? null : _importLegacyDatabase,
          icon: const Icon(Icons.file_download_outlined),
          label: const Text('Import a verified copy'),
        ),
      ],
      const Divider(height: 24),
      const Text('Selected database copy', style: TextStyle(fontWeight: FontWeight.w600)),
      const SizedBox(height: 6),
      SelectableText(_activeDatabasePath ?? 'No legacy database imported', style: const TextStyle(fontSize: 11)),
      if (_legacyOutputPaths.isNotEmpty) ...[
        const SizedBox(height: 12),
        const Text('Download locations found in imported database (POST.OUTPUT_PATH)',
            style: TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        ..._legacyOutputPaths.map((path) => Card(
          child: ListTile(
            dense: true,
            leading: const Icon(Icons.folder_outlined),
            title: SelectableText(path, style: const TextStyle(fontSize: 11)),
            trailing: IconButton(
              tooltip: 'Use as download folder',
              icon: const Icon(Icons.drive_file_move_outline),
              onPressed: () => setState(() {
                _downloadDirectory.text = path;
                _selected = 1;
              }),
            ),
          ),
        )),
        const Text('Selecting a path only changes the download destination. Existing files are not moved or modified.',
            style: TextStyle(fontSize: 11, color: _muted)),
      ] else if (_activeDatabasePath != null) ...[
        const SizedBox(height: 8),
        const Text('No non-empty download paths were found in POST.OUTPUT_PATH for this database.',
            style: TextStyle(fontSize: 11, color: _muted)),
      ],
      if (_databaseBusy) ...[
        const SizedBox(height: 12),
        const LinearProgressIndicator(),
      ],
      const SizedBox(height: 14),
      const Text(
        'The importer currently validates and copies the legacy SQLite schema and records. Saving settings also loads the imported posts and threads into the catalog. Live SQLite status writes and download resumption are not yet enabled.',
        style: TextStyle(fontSize: 11, color: _muted),
      ),
    ],
  );

  Widget _placeholderSettings(String section) {
    final items = switch (section) {
      'Appearance' => ['Theme', 'Dark mode', 'Accent color', 'Font family', 'Font size'],
      'Downloads' => ['Download path', 'Auto start downloads', 'Auto queue threshold', 'Organize by category', 'Organize by thread', 'Order images', 'Append post ID to download folder', 'Clear finished'],
      'Connection' => ['Concurrent downloads per host', 'Global concurrent downloads', 'Connection timeout', 'Maximum attempts'],
      'System' => ['Temporary path', 'Maximum log entries', 'Clipboard monitoring', 'Clipboard polling rate'],
      'Automation' => ['Enable post automation', 'Mode', 'Required custom fields', 'Compress post folder', 'Trigger action'],
      'Viper' => ['Optional account configuration; authentication is not required for the current local development workflow.'],
      'Hosts' => ['Host-specific settings'],
      'Posts' => ['Default layout', 'Grid tile size', 'Preview popups'],
      'Viewers' => ['Overview layout', 'Tile size', 'Details panel', 'Image cache', 'Preload settings'],
      _ => <String>[],
    };
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Icon(Icons.construction_outlined, size: 32, color: _muted),
      const SizedBox(height: 10),
      Text('$section settings are not implemented yet.', style: const TextStyle(fontWeight: FontWeight.w600)),
      const SizedBox(height: 6),
      const Text('Inactive controls are intentionally not displayed. These options will be added only when their behavior is connected and tested.', style: TextStyle(fontSize: 12, color: _muted)),
      if (items.isNotEmpty) ...[
        const SizedBox(height: 14),
        Text('Planned options: ${items.join(' • ')}', style: const TextStyle(fontSize: 11, color: _muted)),
      ],
    ]);
  }
}
