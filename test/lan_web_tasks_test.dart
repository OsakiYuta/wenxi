import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:asterlink/core/json.dart';
import 'package:asterlink/data/parser_rules/hub.dart';
import 'package:asterlink/data/state_store.dart';
import 'package:asterlink/domain/auth.dart';
import 'package:asterlink/domain/ctfile_captcha.dart';
import 'package:asterlink/domain/downloads.dart';
import 'package:asterlink/domain/models.dart';
import 'package:asterlink/download/space_budget.dart';
import 'package:asterlink/lan/lan_files.dart';
import 'package:asterlink/lan/lan_models.dart';
import 'package:asterlink/lan/lan_service.dart';
import 'package:asterlink/lan/lan_web_tasks.dart';

import 'support.dart';

class _LocalIo extends HttpOverrides {}

class _FakeCloud implements LanWebTaskCloud {
  final session = const BrowseSession(
    platform: CloudPlatform.quark,
    mode: BrowseMode.share,
    title: '测试分享',
    rootId: 'root-share',
  );
  final shareCalls = <ParsedLink>[];
  final listCalls = <String>[];
  final collectCalls = <List<CloudFile>>[];
  final planCalls = <CloudFile>[];
  List<CloudFile> rootFiles = [];
  List<(CloudFile, String, String)> collected = [];
  Object? shareError;
  Completer<void>? shareGate;
  Completer<void>? shareStarted;

  @override
  Future<BrowseSession> share(ParsedLink link) async {
    shareCalls.add(link);
    final started = shareStarted;
    if (started != null && !started.isCompleted) started.complete();
    final gate = shareGate;
    if (gate != null) await gate.future;
    final error = shareError;
    if (error != null) throw error;
    return session;
  }

  @override
  Future<List<CloudFile>> list(BrowseSession session, String parent) async {
    listCalls.add(parent);
    return rootFiles;
  }

  @override
  Future<List<(CloudFile, String, String)>> collect(
    BrowseSession session,
    List<CloudFile> selected,
  ) async {
    collectCalls.add(List<CloudFile>.of(selected));
    return collected;
  }

  @override
  DownloadSpec planDownload(BrowseSession session, CloudFile file) {
    planCalls.add(file);
    return DownloadSpec(
      url: 'https://private.invalid/secret-download',
      fileName: file.displayName,
      expectedSize: file.size,
      headers: const {'Cookie': 'session=secret-cookie'},
      source: const <String, dynamic>{
        'account': 'secret-account',
        'session': 'secret-source-session',
      },
    );
  }
}

class _FakeDownloads implements LanWebTaskDownloads {
  final tasks = <String, DownloadTask>{};
  final calls = <({List<DownloadSpec> specs, int? connections})>[];
  DownloadTask Function(String id, DownloadSpec spec)? builder;
  int _nextId = 0;

  @override
  Future<List<String>> enqueueAll(
    List<DownloadSpec> specs, {
    int? connections,
  }) async {
    calls.add((
      specs: List<DownloadSpec>.unmodifiable(specs),
      connections: connections,
    ));
    final ids = <String>[];
    for (final spec in specs) {
      final id = 'download-${++_nextId}';
      ids.add(id);
      tasks[id] =
          builder?.call(id, spec) ??
          DownloadTask(
            id: id,
            spec: spec,
            createdAt: 0,
            total: spec.expectedSize,
          );
    }
    return ids;
  }

  @override
  DownloadTask? task(String id) => tasks[id];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late StateStore store;
  late LanService service;
  late HttpClient client;
  late DateTime now;
  late _FakeCloud cloud;
  late _FakeDownloads downloads;
  late List<CloudPlatform> cloudChecks;
  late bool cloudDisabled;

  Future<
    ({int status, Json json, List<int> bytes, Map<String, String> headers})
  >
  request(
    String path, {
    String method = 'GET',
    Json? body,
    String? cookie,
    Map<String, String> headers = const {},
    String source = '127.0.0.1',
  }) async {
    final uri = service.base().resolve(path);
    // A task belongs to its source address, so a second address is needed to
    // exercise per-device isolation and the global quota.
    final scoped = source == '127.0.0.1'
        ? client
        : (HttpClient()
            ..findProxy = (_) => 'DIRECT'
            ..connectionFactory = ((uri, _, _) =>
                Socket.startConnect(uri.host, uri.port, sourceAddress: source)));
    if (!identical(scoped, client)) addTearDown(scoped.close);
    final req = await scoped.openUrl(method, uri);
    req.followRedirects = false;
    if (cookie != null) req.headers.set(HttpHeaders.cookieHeader, cookie);
    headers.forEach(req.headers.set);
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(body)));
    }
    final res = await req.close().timeout(const Duration(seconds: 10));
    final bytes = <int>[];
    await for (final chunk in res) {
      bytes.addAll(chunk);
    }
    final fields = <String, String>{};
    res.headers.forEach((name, values) => fields[name] = values.join(','));
    final json = res.headers.contentType?.mimeType == 'application/json'
        ? asJson(jsonDecode(utf8.decode(bytes)))
        : <String, dynamic>{};
    return (
      status: res.statusCode,
      json: json,
      bytes: bytes,
      headers: fields,
    );
  }

  Future<String> pair() async {
    final result = await request(
      '/web/pair',
      method: 'POST',
      body: {
        'id': lanId(),
        'name': '任务测试浏览器',
        'code': service.connectionCode,
      },
    );
    expect(result.status, 200);
    return result.headers['set-cookie']!.split(';').first;
  }

  void mountTasks({Duration timeout = const Duration(seconds: 2)}) {
    service.webTasks = LanWebTasks(
      cloud: cloud,
      downloads: downloads,
      checkCloud: (platform) {
        cloudChecks.add(platform);
        if (cloudDisabled) throw const AppException('在线配置已停用');
      },
      clock: () => now,
      timeout: timeout,
    );
  }

  Future<Json> submit(
    String? cookie, {
    required String id,
    String text = 'https://example.com/files/demo.bin',
    String? code,
    String source = '127.0.0.1',
  }) async {
    final result = await request(
      '/web/tasks',
      method: 'POST',
      cookie: cookie,
      source: source,
      body: {'id': id, 'text': text, 'code': ?code},
    );
    expect(result.status, 202);
    return result.json;
  }

  Future<Json> waitTask(
    String? cookie,
    String id, {
    required String state,
    String source = '127.0.0.1',
  }) async {
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(seconds: 5)) {
      final result = await request('/web/tasks', cookie: cookie, source: source);
      expect(result.status, 200);
      final task = result.json
          .list('tasks')
          .where((value) => value.str('id') == id)
          .firstOrNull;
      if (task != null && task.str('state') == state) return task;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    throw StateError('任务没有进入 $state 状态');
  }

  setUp(() async {
    HttpOverrides.global = _LocalIo();
    root = await Directory.systemTemp.createTemp('wenxi-web-tasks-');
    now = DateTime(2026, 12, 30);
    store = StateStore.memory({});
    cloud = _FakeCloud();
    downloads = _FakeDownloads();
    cloudChecks = [];
    cloudDisabled = false;
    service = LanService(
      store: store,
      files: LanFiles(android: false),
      discoveryEnabled: false,
      requestedPort: 0,
      bindAddress: InternetAddress.loopbackIPv4,
      addresses: () async => ['127.0.0.1'],
      clock: () => now,
    );
    client = HttpClient()
      ..maxConnectionsPerHost = 16
      ..findProxy = (_) => 'DIRECT';
    await service.start();
  });

  tearDown(() async {
    client.close(force: true);
    await service.close();
    await root.delete(recursive: true);
    HttpOverrides.global = null;
  });

  test('任务入口无需连接码，上传和分享仍需配对', () async {
    mountTasks();
    final created = await request(
      '/web/tasks',
      method: 'POST',
      body: {
        'id': lanId(),
        'text': 'https://example.com/files/demo.bin',
      },
    );
    expect(created.status, 202);
    final listed = await request('/web/tasks');
    expect(listed.status, 200);
    expect(listed.json.list('tasks'), hasLength(1));

    // Pairing still guards everything that reads or writes device files.
    final result = await request(
      '/web/uploads',
      method: 'POST',
      body: {'id': lanId(), 'path': 'a.txt', 'size': 1, 'sha256': '0' * 64},
    );
    expect(result.status, 401);
    expect((await request('/web/session')).status, 401);
  });

  test('未挂载任务服务时禁用状态和新入口', () async {
    final cookie = await pair();
    final session = await request('/web/session', cookie: cookie);
    expect(session.status, 200);
    expect(session.json.boolean('taskEnabled'), isFalse);
    expect(session.json.list('tasks'), isEmpty);

    final created = await request(
      '/web/tasks',
      method: 'POST',
      cookie: cookie,
      body: {
        'id': lanId(),
        'text': 'https://example.com/files/demo.bin',
      },
    );
    expect(created.status, 503);
    expect(created.json.str('code'), 'disabled');
    final listed = await request('/web/tasks', cookie: cookie);
    expect(listed.status, 200);
    expect(listed.json.list('tasks'), isEmpty);
  });

  test('直链入队后只返回下载进度白名单字段', () async {
    downloads.builder = (downloadId, spec) => DownloadTask(
      id: downloadId,
      spec: spec,
      createdAt: 0,
      status: DownloadStatus.failed,
      downloaded: 250,
      total: 1000,
      speed: 321,
      destination: '/private/dest',
      savedPath: '/private/saved/demo.bin',
      error: 'https://private.invalid/path?cookie=secret',
    );
    mountTasks();
    final cookie = await pair();
    final id = lanId();
    final accepted = await submit(cookie, id: id);
    expect(accepted, {'id': id, 'state': 'queued'});

    final task = await waitTask(cookie, id, state: 'done');
    expect(task.keys.toSet(), {
      'id',
      'state',
      'stage',
      'error',
      'code',
      'createdAt',
      'files',
    });
    expect(task.integer('createdAt'), now.millisecondsSinceEpoch);
    final files = task.list('files');
    expect(files, hasLength(1));
    expect(files.single.keys.toSet(), {
      'name',
      'status',
      'progress',
      'downloaded',
      'total',
      'speed',
      'error',
    });
    expect(files.single.str('name'), 'demo.bin');
    expect(files.single.str('status'), DownloadStatus.failed.label);
    expect(files.single.number('progress'), 0.25);
    expect(files.single.integer('downloaded'), 250);
    expect(files.single.integer('total'), 1000);
    expect(files.single.integer('speed'), 321);
    expect(files.single.str('error'), isNot(contains('private.invalid')));
    final encoded = jsonEncode(task);
    expect(encoded, isNot(contains('private.invalid')));
    expect(encoded, isNot(contains('/private/')));

    final spec = downloads.calls.single.specs.single;
    expect(spec.url, 'https://example.com/files/demo.bin');
    expect(spec.fileName, 'demo.bin');
    expect(spec.headers, isEmpty);
    expect(downloads.calls.single.connections, isNull);

    final session = await request('/web/session', cookie: cookie);
    final listed = await request('/web/tasks', cookie: cookie);
    expect(session.json.boolean('taskEnabled'), isTrue);
    expect(session.json['tasks'], listed.json['tasks']);
  });

  test('分享链接按账号路线解析并隐藏来源和下载配置', () async {
    final file = const CloudFile(
      id: 'file-1',
      name: 'private-name.pdf',
      displayName: '报告.pdf',
      size: 2048,
    );
    cloud.rootFiles = [file];
    cloud.collected = [(file, '资料', 'batch-7')];
    downloads.builder = (downloadId, spec) => DownloadTask(
      id: downloadId,
      spec: spec,
      createdAt: 0,
      status: DownloadStatus.running,
      downloaded: 512,
      total: 2048,
      speed: 64,
      destination: '/private/destination',
      savedPath: '/private/saved/报告.pdf',
      error: 'https://private.invalid/error',
    );
    mountTasks();
    final cookie = await pair();
    final id = lanId();
    await submit(
      cookie,
      id: id,
      // Share texts copied from a cloud page are usually multi-line.
      text: 'https://pan.quark.cn/s/demo123\n提取码：old1',
      code: 'new2',
    );
    final task = await waitTask(cookie, id, state: 'done');

    expect(cloud.shareCalls, hasLength(1));
    expect(cloud.shareCalls.single.kind, LinkKind.cloudShare);
    expect(cloud.shareCalls.single.platform, CloudPlatform.quark);
    expect(cloud.shareCalls.single.passcode, 'new2');
    expect(cloudChecks, [CloudPlatform.quark]);
    expect(cloud.listCalls, ['root-share']);
    expect(cloud.collectCalls.single, [file]);
    expect(cloud.planCalls, [file]);
    final spec = downloads.calls.single.specs.single;
    expect(spec.relativePath, '资料');
    expect(spec.folderBatchId, 'batch-7');
    expect(downloads.calls.single.connections, isNull);

    final files = task.list('files');
    expect(files.single.keys.toSet(), {
      'name',
      'status',
      'progress',
      'downloaded',
      'total',
      'speed',
      'error',
    });
    expect(files.single.str('name'), '报告.pdf');
    expect(files.single.number('progress'), 0.25);
    final encoded = jsonEncode(task);
    for (final forbidden in [
      'url',
      'destination',
      'savedPath',
      'source',
      'secret-download',
      'secret-account',
      'secret-cookie',
      'secret-source-session',
      '/private/',
    ]) {
      expect(encoded, isNot(contains(forbidden)));
    }

    // Tasks belong to the source address, so another cookie from the same
    // address still sees the same list.
    final otherCookie = await pair();
    final otherTasks = await request('/web/tasks', cookie: otherCookie);
    expect(otherTasks.json.list('tasks'), hasLength(1));
  });

  test('后台登录、提取码、验证码、解析密码和空间错误带机器码', () async {
    mountTasks();
    final cookie = await pair();
    final failures = <(Object, String)>[
      (const AccountLoginRequired('需要登录'), 'login_required'),
      (const AppException('访问码不正确'), 'passcode_invalid'),
      (
        CtfileShareVerificationRequired(CtfileCaptchaChallenge('altcha')),
        'captcha_required',
      ),
      (const ParserPasswordRequired('fixture-site'), 'parser_password_required'),
      (const DownloadSpaceException(), 'space_insufficient'),
    ];
    var index = 0;
    for (final (failure, expectedCode) in failures) {
      cloud.shareError = failure;
      final id = lanId();
      await submit(
        cookie,
        id: id,
        text: 'https://pan.quark.cn/s/failure${++index}',
      );
      final task = await waitTask(cookie, id, state: 'failed');
      expect(task.str('code'), expectedCode);
      expect(task.str('error'), isNotEmpty);
    }

    final callsBeforeMagnet = cloud.shareCalls.length;
    final magnet = await request(
      '/web/tasks',
      method: 'POST',
      cookie: cookie,
      body: {
        'id': lanId(),
        'text': 'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567',
      },
    );
    expect(magnet.status, 409);
    expect(magnet.json.str('code'), 'unsupported_link');
    expect(cloud.shareCalls, hasLength(callsBeforeMagnet));
  });

  test('网盘停用时在排队前返回 cloud_disabled', () async {
    cloudDisabled = true;
    mountTasks();
    final cookie = await pair();
    final result = await request(
      '/web/tasks',
      method: 'POST',
      cookie: cookie,
      body: {
        'id': lanId(),
        'text': 'https://pan.quark.cn/s/disabled123',
      },
    );
    expect(result.status, 409);
    expect(result.json.str('code'), 'cloud_disabled');
    expect(cloud.shareCalls, isEmpty);
  });

  test('相同 id 幂等，文本或提取码变化返回 conflict', () async {
    mountTasks();
    final cookie = await pair();
    final id = lanId();
    const text = 'https://example.com/files/demo.bin';
    await submit(cookie, id: id, text: text, code: 'a1');
    await waitTask(cookie, id, state: 'done');

    final repeated = await submit(cookie, id: id, text: text, code: 'a1');
    expect(repeated, {'id': id, 'state': 'done'});
    expect(downloads.calls, hasLength(1));

    final changedText = await request(
      '/web/tasks',
      method: 'POST',
      cookie: cookie,
      body: {
        'id': id,
        'text': 'https://example.com/files/other.bin',
        'code': 'a1',
      },
    );
    expect(changedText.status, 409);
    expect(changedText.json.str('code'), 'conflict');

    final changedCode = await request(
      '/web/tasks',
      method: 'POST',
      cookie: cookie,
      body: {'id': id, 'text': text, 'code': 'b2'},
    );
    expect(changedCode.status, 409);
    expect(changedCode.json.str('code'), 'conflict');
    expect(downloads.calls, hasLength(1));
  });

  test('DELETE 取消解析但保留已入队下载', () async {
    cloud.shareGate = Completer<void>();
    cloud.shareStarted = Completer<void>();
    cloud.rootFiles = const [
      CloudFile(id: 'file-1', name: '资料.pdf', size: 10),
    ];
    cloud.collected = [(cloud.rootFiles.single, '', '')];
    mountTasks();
    final cookie = await pair();
    final parsingId = lanId();
    await submit(
      cookie,
      id: parsingId,
      text: 'https://pan.quark.cn/s/delete123',
    );
    await cloud.shareStarted!.future;
    final cancelled = await request(
      '/web/tasks/$parsingId',
      method: 'DELETE',
      cookie: cookie,
    );
    expect(cancelled.status, 200);
    expect(cancelled.json, {'id': parsingId, 'state': 'cancelled'});
    cloud.shareGate!.complete();
    await until(() => service.webTasks!.activeOperations == 0);
    final parsing = await waitTask(cookie, parsingId, state: 'cancelled');
    expect(parsing.list('files'), isEmpty);
    expect(cloud.listCalls, isEmpty);
    expect(downloads.calls, isEmpty);

    final directId = lanId();
    await submit(cookie, id: directId, text: 'https://example.com/files/keep.bin');
    final direct = await waitTask(cookie, directId, state: 'done');
    final downloadId = downloads.tasks.keys.single;
    final removed = await request(
      '/web/tasks/$directId',
      method: 'DELETE',
      cookie: cookie,
    );
    expect(removed.status, 200);
    expect(removed.json.str('state'), 'cancelled');
    expect(downloads.task(downloadId), isNotNull);
    final retained = await waitTask(cookie, directId, state: 'cancelled');
    expect(retained.list('files'), hasLength(direct.list('files').length));
  });

  test('登出不取消解析，关闭互联才取消', () async {
    cloud.shareGate = Completer<void>();
    cloud.shareStarted = Completer<void>();
    mountTasks();
    final cookie = await pair();
    await submit(
      cookie,
      id: lanId(),
      text: 'https://pan.quark.cn/s/logout123',
    );
    await cloud.shareStarted!.future;
    final logout = await request(
      '/web/logout',
      method: 'POST',
      cookie: cookie,
    );
    expect(logout.status, 200);
    // Tasks belong to the source address, so a pairing logout leaves them alone.
    expect(service.webTasks!.activeOperations, 1);
    cloud.shareGate!.complete();
    await until(() => service.webTasks!.activeOperations == 0);
    expect(cloud.listCalls, hasLength(1));
    // The paired session is gone, but the open task route still answers.
    expect((await request('/web/session', cookie: cookie)).status, 401);
    expect((await request('/web/tasks')).status, 200);
  });

  test('每个来源地址最多 4 个未完成任务，全局最多 8 个', () async {
    cloud.shareGate = Completer<void>();
    mountTasks();
    for (var index = 0; index < 4; index++) {
      await submit(
        null,
        id: lanId(),
        text: 'https://pan.quark.cn/s/queue${index}first',
      );
    }
    final sessionFull = await request(
      '/web/tasks',
      method: 'POST',
      body: {
        'id': lanId(),
        'text': 'https://pan.quark.cn/s/queuefull',
      },
    );
    expect(sessionFull.status, 429);
    expect(sessionFull.json.str('code'), 'queue_full');

    for (var index = 0; index < 4; index++) {
      await submit(
        null,
        id: lanId(),
        text: 'https://pan.quark.cn/s/queue${index}second',
        source: '127.0.0.2',
      );
    }
    final globalFull = await request(
      '/web/tasks',
      method: 'POST',
      source: '127.0.0.3',
      body: {
        'id': lanId(),
        'text': 'https://pan.quark.cn/s/globalfull',
      },
    );
    expect(globalFull.status, 429);
    expect(globalFull.json.str('code'), 'queue_full');

    // Each address sees only its own tasks.
    final own = await request('/web/tasks');
    final other = await request('/web/tasks', source: '127.0.0.2');
    expect(own.json.list('tasks'), hasLength(4));
    expect(other.json.list('tasks'), hasLength(4));
    expect(
      own.json
          .list('tasks')
          .map((task) => task.str('id'))
          .toSet()
          .intersection(
            other.json.list('tasks').map((task) => task.str('id')).toSet(),
          ),
      isEmpty,
    );
    cloud.shareGate!.complete();
    await until(() => service.webTasks!.activeOperations == 0);
  });

  test('多个链接在创建任务前返回 multiple_links', () async {
    mountTasks();
    final cookie = await pair();
    final result = await request(
      '/web/tasks',
      method: 'POST',
      cookie: cookie,
      body: {
        'id': lanId(),
        'text':
            'https://example.com/files/first.bin https://example.com/files/second.bin',
      },
    );
    expect(result.status, 400);
    expect(result.json.str('code'), 'multiple_links');
    expect(downloads.calls, isEmpty);
  });

  test('换行和制表符可用，其他控制字符在创建任务前被拒绝', () async {
    mountTasks();
    final cookie = await pair();
    final rejected = await request(
      '/web/tasks',
      method: 'POST',
      cookie: cookie,
      body: {
        'id': lanId(),
        'text': 'https://example.com/files/demo.bin\u0007',
      },
    );
    expect(rejected.status, 400);
    expect(downloads.calls, isEmpty);

    final id = lanId();
    await submit(
      cookie,
      id: id,
      text: '\thttps://example.com/files/indented.bin\r\n',
    );
    final task = await waitTask(cookie, id, state: 'done');
    expect(task.list('files'), hasLength(1));
    expect(
      downloads.calls.single.specs.single.fileName,
      'indented.bin',
    );
  });

  test('超过整体超时会失败为 timeout', () async {
    cloud.shareGate = Completer<void>();
    mountTasks(timeout: const Duration(milliseconds: 40));
    final cookie = await pair();
    final id = lanId();
    await submit(
      cookie,
      id: id,
      text: 'https://pan.quark.cn/s/timeout123',
    );
    final task = await waitTask(cookie, id, state: 'failed');
    expect(task.str('code'), 'timeout');
    cloud.shareGate!.complete();
  });
}
