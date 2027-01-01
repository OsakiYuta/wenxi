import 'dart:async';

import '../core/json.dart';
import '../data/cloud_repository.dart';
import '../data/http.dart';
import '../data/parser_rules/hub.dart';
import '../diagnostics/app_log.dart';
import '../domain/auth.dart';
import '../domain/baidu_share_route.dart';
import '../domain/ctfile_captcha.dart';
import '../domain/downloads.dart';
import '../domain/ed2k.dart';
import '../domain/github.dart';
import '../domain/links.dart';
import '../domain/models.dart';
import '../download/download_manager.dart';
import '../download/space_budget.dart';
import '../platform/file_access.dart';

abstract interface class LanWebTaskCloud {
  Future<BrowseSession> share(ParsedLink link);
  Future<List<CloudFile>> list(BrowseSession session, String parent);
  Future<List<(CloudFile, String, String)>> collect(
    BrowseSession session,
    List<CloudFile> selected,
  );
  DownloadSpec planDownload(BrowseSession session, CloudFile file);
}

abstract interface class LanWebTaskDownloads {
  Future<List<String>> enqueueAll(
    List<DownloadSpec> specs, {
    int? connections,
  });
  DownloadTask? task(String id);
}

final class CloudRepositoryLanWebTaskCloud implements LanWebTaskCloud {
  CloudRepositoryLanWebTaskCloud(this.repository);

  final CloudRepository repository;

  @override
  Future<BrowseSession> share(ParsedLink link) =>
      repository.share(link, baiduRoute: BaiduShareRoute.account);

  @override
  Future<List<CloudFile>> list(BrowseSession session, String parent) =>
      repository.list(session, parent);

  @override
  Future<List<(CloudFile, String, String)>> collect(
    BrowseSession session,
    List<CloudFile> selected,
  ) => repository.collect(session, selected);

  @override
  DownloadSpec planDownload(BrowseSession session, CloudFile file) =>
      repository.planDownload(session, file);
}

final class DownloadManagerLanWebTaskDownloads
    implements LanWebTaskDownloads {
  DownloadManagerLanWebTaskDownloads(this.manager);

  final DownloadManager manager;

  @override
  Future<List<String>> enqueueAll(
    List<DownloadSpec> specs, {
    int? connections,
  }) => manager.enqueueAll(specs, connections: connections);

  @override
  DownloadTask? task(String id) => manager.task(id);
}

enum LanWebTaskState {
  queued,
  resolving,
  listing,
  collecting,
  enqueuing,
  done,
  failed,
  cancelled,
}

extension on LanWebTaskState {
  bool get finished =>
      this == LanWebTaskState.done ||
      this == LanWebTaskState.failed ||
      this == LanWebTaskState.cancelled;
}

class LanWebTaskException extends AppException {
  const LanWebTaskException(super.message, {required this.status, this.code});

  final int status;
  final String? code;
}

const _taskIdPattern = r'^[a-f0-9]{32}$';
const _taskCodePattern = r'^[A-Za-z0-9]{1,12}$';
// Share texts copied from a cloud page are multi-line and may be indented.
// Only the remaining control characters are rejected, matching the desktop
// parser, which assigns passcodes across line breaks.
const _controlCharacterPattern = r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]';
const _passcodeMarkers = {
  '提取码',
  '访问码',
  '口令',
  '分享密码',
  'passcode',
  'password',
  'pwd',
};

const _noLinkFailure = LanWebTaskException(
  '未识别到可下载的链接',
  status: 400,
  code: 'no_link',
);
const _multipleLinksFailure = LanWebTaskException(
  '一次只能创建一个下载任务，请只保留一个链接',
  status: 400,
  code: 'multiple_links',
);
const _unsupportedLinkFailure = LanWebTaskException(
  '此链接暂不支持通过网页创建下载，请在桌面端处理',
  status: 409,
  code: 'unsupported_link',
);
const _passcodeFailure = LanWebTaskException(
  '提取码缺失或不正确，请在桌面端确认后重新提交',
  status: 409,
  code: 'passcode_invalid',
);
const _loginFailure = LanWebTaskException(
  '请先在桌面端登录该网盘，再重新提交链接',
  status: 409,
  code: 'login_required',
);
const _parserPasswordFailure = LanWebTaskException(
  '此分享需要在桌面端完成解析密码验证后处理',
  status: 409,
  code: 'parser_password_required',
);
const _captchaFailure = LanWebTaskException(
  '此分享需要在桌面端完成安全验证后处理',
  status: 409,
  code: 'captcha_required',
);
const _cloudDisabledFailure = LanWebTaskException(
  '该网盘当前已停用，请在桌面端检查在线配置',
  status: 409,
  code: 'cloud_disabled',
);
const _spaceFailure = LanWebTaskException(
  '下载目录所在磁盘空间不足，请在桌面端释放空间后重试',
  status: 507,
  code: 'space_insufficient',
);
const _timeoutFailure = LanWebTaskException(
  '处理下载任务超时，请稍后重试',
  status: 504,
  code: 'timeout',
);
const _emptyShareFailure = LanWebTaskException(
  '分享中没有可下载的文件',
  status: 409,
);
const _genericFailure = LanWebTaskException(
  '创建下载任务失败，请在桌面端查看详情或稍后重试',
  status: 500,
);
const _conflictFailure = LanWebTaskException(
  '任务标识已被其他内容使用，请重新生成后再提交',
  status: 409,
  code: 'conflict',
);

class _LanWebTaskRecord {
  _LanWebTaskRecord({
    required this.id,
    required this.owner,
    required this.text,
    required this.inputCode,
    required this.link,
    required this.createdAt,
  });

  final String id, owner, text, inputCode;
  final ParsedLink link;
  final int createdAt;
  final Stopwatch watch = Stopwatch()..start();
  LanWebTaskState state = LanWebTaskState.queued;
  String stage = '等待处理';
  String error = '', errorCode = '';
  List<String> downloadIds = const [];
  int bytes = 0;
  RequestScope? scope;

  bool get finished => state.finished;
}

class LanWebTasks {
  LanWebTasks({
    required this.cloud,
    required this.downloads,
    required void Function(CloudPlatform platform) checkCloud,
    DateTime Function()? clock,
    Duration timeout = const Duration(seconds: 90),
  }) : _checkCloudEnabled = checkCloud,
       _clock = clock ?? DateTime.now,
       _timeout = timeout;

  static const _perSessionLimit = 4;
  static const _globalLimit = 8;
  static const _historyLimit = 50;

  final LanWebTaskCloud cloud;
  final LanWebTaskDownloads downloads;
  final void Function(CloudPlatform platform) _checkCloudEnabled;
  final DateTime Function() _clock;
  final Duration _timeout;
  final _records = <_LanWebTaskRecord>[];

  int get activeOperations =>
      _records.where((record) => !record.finished).length;

  Json submit(String owner, Json body) {
    final id = _requiredString(body, 'id', '任务标识无效');
    final text = _requiredString(body, 'text', '请求文本无效');
    final inputCode = _optionalCode(body);
    if (!RegExp(_taskIdPattern).hasMatch(id)) {
      throw const LanWebTaskException('任务标识无效', status: 400);
    }
    if (text.trim().isEmpty) {
      throw const LanWebTaskException('请输入要下载的内容', status: 400);
    }
    if (text.length > 16384) {
      throw const LanWebTaskException('文本不能超过 16384 个字符', status: 400);
    }
    if (RegExp(_controlCharacterPattern).hasMatch(text)) {
      throw const LanWebTaskException('文本包含无效控制字符', status: 400);
    }
    final existing = _records
        .where((record) => record.owner == owner && record.id == id)
        .firstOrNull;
    if (existing != null) {
      if (existing.text != text || existing.inputCode != inputCode) {
        throw _conflictFailure;
      }
      return {'id': existing.id, 'state': existing.state.name};
    }

    final link = _validatedLink(text, inputCode);
    if (_records.where((record) => record.owner == owner && !record.finished).length >=
        _perSessionLimit) {
      throw const LanWebTaskException(
        '当前网页会话的任务已达上限，请等待完成或取消',
        status: 429,
        code: 'queue_full',
      );
    }
    if (_records.where((record) => !record.finished).length >= _globalLimit) {
      throw const LanWebTaskException(
        '网页下载队列已满，请稍后重试',
        status: 429,
        code: 'queue_full',
      );
    }

    final record = _LanWebTaskRecord(
      id: id,
      owner: owner,
      text: text,
      inputCode: inputCode,
      link: link,
      createdAt: _clock().millisecondsSinceEpoch,
    );
    _records.insert(0, record);
    _trimHistory();
    DiagnosticLog.event(
      'lan.web_task_created',
      fields: _auditMetadata(record),
    );
    final reply = <String, dynamic>{'id': id, 'state': 'queued'};
    unawaited(_run(record));
    return reply;
  }

  List<Json> tasksFor(String owner) {
    final owned = _records
        .where((record) => record.owner == owner)
        .toList(growable: false);
    final active = owned.where((record) => !record.finished).length;
    final terminalLimit = _historyLimit - active;
    var terminals = 0;
    final visible = <_LanWebTaskRecord>[];
    for (final record in owned) {
      if (!record.finished) {
        visible.add(record);
      } else if (terminals < terminalLimit) {
        visible.add(record);
        terminals++;
      }
    }
    return visible.map(_taskJson).toList(growable: false);
  }

  bool cancel(String owner, String id) {
    final record = _records
        .where((record) => record.owner == owner && record.id == id)
        .firstOrNull;
    if (record == null) return false;
    _cancel(record);
    return true;
  }

  Future<void> cancelOwner(String owner) {
    for (final record
        in _records
            .where((record) => record.owner == owner && !record.finished)
            .toList()) {
      _cancel(record);
    }
    return Future<void>.value();
  }

  Future<void> cancelAll() {
    for (final record
        in _records.where((record) => !record.finished).toList()) {
      _cancel(record);
    }
    return Future<void>.value();
  }

  String _requiredString(Json body, String key, String error) {
    final value = body[key];
    if (value is! String) {
      throw LanWebTaskException(error, status: 400);
    }
    return value;
  }

  String _optionalCode(Json body) {
    if (!body.containsKey('code')) return '';
    final value = body['code'];
    if (value is! String || !RegExp(_taskCodePattern).hasMatch(value)) {
      throw const LanWebTaskException('提取码格式无效', status: 400);
    }
    return value;
  }

  ParsedLink _validatedLink(String text, String inputCode) {
    List<ParsedLink> links;
    try {
      links = LinkParser.parse(text);
    } on AppException {
      throw _noLinkFailure;
    }
    if (links.isEmpty) throw _noLinkFailure;
    if (links.length > 1) throw _multipleLinksFailure;
    var link = links.single;
    if (inputCode.isNotEmpty) link = link.withPasscode(inputCode);
    if (_isRawGithub(link)) return link;
    switch (link.kind) {
      case LinkKind.direct:
      case LinkKind.ed2k:
        return link;
      case LinkKind.magnet:
      case LinkKind.torrent:
      case LinkKind.unsupportedCloud:
        throw _unsupportedLinkFailure;
      case LinkKind.cloudShare:
        final platform = link.platform;
        if (platform == null || !platform.supportsShareParsing) {
          throw _unsupportedLinkFailure;
        }
        _ensureCloudEnabled(platform);
        return link;
    }
    throw _unsupportedLinkFailure;
  }

  void _ensureCloudEnabled(CloudPlatform platform) {
    try {
      _checkCloudEnabled(platform);
    } catch (_) {
      throw _cloudDisabledFailure;
    }
  }

  Future<void> _run(_LanWebTaskRecord record) async {
    final scope = RequestScope();
    record.scope = scope;
    try {
      await scope
          .run(() => _execute(record))
          .timeout(
            _timeout,
            onTimeout: () {
              scope.cancel();
              throw _timeoutFailure;
            },
          );
      _ensureActive(record);
      record
        ..state = LanWebTaskState.done
        ..stage = ''
        ..error = ''
        ..errorCode = '';
      DiagnosticLog.event(
        'lan.web_task_completed',
        fields: {
          ..._auditMetadata(record),
          'status': record.state.name,
          'bytes': record.bytes,
          'files': record.downloadIds.length,
          'elapsedMs': record.watch.elapsedMilliseconds,
        },
      );
    } catch (error) {
      if (!record.finished) {
        _fail(record, _mapFailure(error));
      }
    } finally {
      if (identical(record.scope, scope)) record.scope = null;
      record.watch.stop();
      _trimHistory();
    }
  }

  Future<void> _execute(_LanWebTaskRecord record) async {
    _ensureActive(record);
    if (_isRawGithub(record.link)) {
      await _enqueueDirect(record);
      return;
    }
    switch (record.link.kind) {
      case LinkKind.direct:
        await _enqueueDirect(record);
        return;
      case LinkKind.ed2k:
        await _enqueueEd2k(record);
        return;
      case LinkKind.cloudShare:
        await _enqueueCloud(record);
        return;
      case LinkKind.magnet:
      case LinkKind.torrent:
      case LinkKind.unsupportedCloud:
        throw _unsupportedLinkFailure;
    }
  }

  Future<void> _enqueueDirect(_LanWebTaskRecord record) async {
    final uri = Uri.tryParse(record.link.url);
    final name = uri?.pathSegments.lastOrNull ?? 'download.bin';
    final headers = uri != null && GitHubLink.isRawFile(uri)
        ? const {'User-Agent': 'AsterLink-GitHub/1.0'}
        : const <String, String>{};
    final spec = DownloadSpec(
      url: LinkParser.normalize(record.link.url),
      fileName: safeFileName(name),
      headers: headers,
    );
    record.bytes = spec.expectedSize;
    await _enqueue(record, [spec]);
  }

  bool _isRawGithub(ParsedLink link) {
    final uri = Uri.tryParse(link.url);
    return uri != null && GitHubLink.isRawFile(uri);
  }

  Future<void> _enqueueEd2k(_LanWebTaskRecord record) async {
    final file = Ed2kLink.parse(record.link.url);
    final spec = DownloadSpec(
      url: file.url,
      fileName: safeFileName(file.name),
      expectedSize: file.size,
    );
    record.bytes = spec.expectedSize;
    await _enqueue(record, [spec], connections: 1);
  }

  Future<void> _enqueueCloud(_LanWebTaskRecord record) async {
    final link = record.link;
    _advance(record, LanWebTaskState.resolving, '正在验证分享链接');
    final session = await cloud.share(link);
    _ensureActive(record);

    _advance(record, LanWebTaskState.listing, '正在读取文件列表');
    final files = await cloud.list(session, session.rootId);
    _ensureActive(record);

    _advance(record, LanWebTaskState.collecting, '正在收集文件');
    final collected = await cloud.collect(session, files);
    _ensureActive(record);

    _advance(record, LanWebTaskState.enqueuing, '正在添加下载任务');
    if (collected.isEmpty) {
      throw _emptyShareFailure;
    }
    final specs = <DownloadSpec>[];
    for (final (file, relativePath, folderBatchId) in collected) {
      _ensureActive(record);
      if (specs.isNotEmpty && specs.length % 128 == 0) {
        await RequestScope.wait(Duration.zero);
      }
      specs.add(
        cloud
            .planDownload(session, file)
            .copyWith(
              relativePath: relativePath,
              folderBatchId: folderBatchId,
            ),
      );
    }
    record.bytes = specs.fold(0, (total, spec) => total + spec.expectedSize);
    final ids = await downloads.enqueueAll(specs);
    record.downloadIds = List<String>.unmodifiable(ids);
    _ensureActive(record);
  }

  Future<void> _enqueue(
    _LanWebTaskRecord record,
    List<DownloadSpec> specs, {
    int? connections,
  }) async {
    _advance(record, LanWebTaskState.enqueuing, '正在添加下载任务');
    final ids = await downloads.enqueueAll(specs, connections: connections);
    record.downloadIds = List<String>.unmodifiable(ids);
    _ensureActive(record);
  }

  void _advance(
    _LanWebTaskRecord record,
    LanWebTaskState state,
    String stage,
  ) {
    _ensureActive(record);
    record
      ..state = state
      ..stage = stage;
  }

  void _ensureActive(_LanWebTaskRecord record) {
    RequestScope.checkpoint();
    if (record.finished) {
      throw const AppException('任务已结束');
    }
  }

  void _fail(_LanWebTaskRecord record, LanWebTaskException failure) {
    record
      ..state = LanWebTaskState.failed
      ..stage = ''
      ..error = failure.message
      ..errorCode = failure.code ?? '';
    DiagnosticLog.event(
      'lan.web_task_failed',
      fields: {
        ..._auditMetadata(record),
        'status': record.state.name,
        'code': record.errorCode,
        'bytes': record.bytes,
        'elapsedMs': record.watch.elapsedMilliseconds,
      },
    );
  }

  void _cancel(_LanWebTaskRecord record) {
    if (record.state == LanWebTaskState.cancelled) return;
    record
      ..state = LanWebTaskState.cancelled
      ..stage = ''
      ..error = ''
      ..errorCode = '';
    record.scope?.cancel();
    record.watch.stop();
    DiagnosticLog.event(
      'lan.web_task_cancelled',
      fields: {
        ..._auditMetadata(record),
        'status': record.state.name,
        'bytes': record.bytes,
        'elapsedMs': record.watch.elapsedMilliseconds,
      },
    );
    _trimHistory();
  }

  LanWebTaskException _mapFailure(Object error) {
    if (error is LanWebTaskException) {
      if (identical(error, _emptyShareFailure)) return _emptyShareFailure;
      return switch (error.code) {
        'login_required' => _loginFailure,
        'passcode_invalid' => _passcodeFailure,
        'parser_password_required' => _parserPasswordFailure,
        'captcha_required' => _captchaFailure,
        'cloud_disabled' => _cloudDisabledFailure,
        'space_insufficient' => _spaceFailure,
        'timeout' => _timeoutFailure,
        'unsupported_link' => _unsupportedLinkFailure,
        _ => _genericFailure,
      };
    }
    if (error is AccountLoginRequired) return _loginFailure;
    if (error is ParserPasswordRequired) return _parserPasswordFailure;
    if (error is CtfileShareVerificationRequired) return _captchaFailure;
    if (error is DownloadSpaceException) return _spaceFailure;
    if (error is TimeoutException) return _timeoutFailure;
    final message = error is AppException ? error.message.toLowerCase() : '';
    if (_passcodeMarkers.any((marker) => message.contains(marker))) {
      return _passcodeFailure;
    }
    return _genericFailure;
  }

  Json _taskJson(_LanWebTaskRecord record) => {
    'id': record.id,
    'state': record.state.name,
    'stage': record.stage,
    'error': record.error,
    'code': record.errorCode,
    'createdAt': record.createdAt,
    'files': [
      for (final downloadId in record.downloadIds)
        if (downloads.task(downloadId) case final task?) _fileJson(task),
    ],
  };

  Json _fileJson(DownloadTask task) {
    final progress = task.total > 0
        ? (task.downloaded / task.total).clamp(0.0, 1.0).toDouble()
        : 0.0;
    return {
      'name': safeFileName(task.spec.fileName),
      'status': task.status.label,
      'progress': progress,
      'downloaded': task.downloaded,
      'total': task.total,
      'speed': task.speed,
      'error': task.status == DownloadStatus.failed
          ? '下载失败，请在桌面端查看详情'
          : '',
    };
  }

  Map<String, Object?> _auditMetadata(_LanWebTaskRecord record) {
    final platform = record.link.platform;
    return {
      'kind': _isRawGithub(record.link)
          ? LinkKind.direct.name
          : record.link.kind.name,
      if (platform != null) 'platform': platform.name,
    };
  }

  void _trimHistory() {
    while (_records.length > _historyLimit) {
      final index = _records.lastIndexWhere((record) => record.finished);
      if (index < 0) break;
      _records.removeAt(index);
    }
  }
}
