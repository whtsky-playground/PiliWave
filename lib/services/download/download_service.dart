import 'dart:async';
import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:io' show Directory, File;

import 'package:PiliPlus/grpc/dm.dart';
import 'package:PiliPlus/http/download.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/sponsor_block.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/models_new/download/bili_download_media_file_info.dart';
import 'package:PiliPlus/models_new/download/playback_meta.dart';
import 'package:PiliPlus/models_new/pgc/pgc_info_model/episode.dart' as pgc;
import 'package:PiliPlus/models_new/pgc/pgc_info_model/result.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/models_new/video/video_detail/data.dart';
import 'package:PiliPlus/models_new/video/video_detail/episode.dart' as ugc;
import 'package:PiliPlus/models_new/video/video_detail/page.dart';
import 'package:PiliPlus/models_new/video/video_play_info/subtitle.dart';
import 'package:PiliPlus/services/download/download_foreground_service.dart';
import 'package:PiliPlus/services/download/download_manager.dart';
import 'package:PiliPlus/services/download/download_policy.dart';
import 'package:PiliPlus/services/download/download_scheduler.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/cache_manager.dart';
import 'package:PiliPlus/utils/connectivity_utils.dart';
import 'package:PiliPlus/utils/danmaku_utils.dart';
import 'package:PiliPlus/utils/extension/file_ext.dart';
import 'package:PiliPlus/utils/extension/string_ext.dart';
import 'package:PiliPlus/utils/id_utils.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/subtitle_utils.dart';
import 'package:flutter/foundation.dart'
    show kDebugMode, debugPrint, VoidCallback, ValueChanged;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as path;
import 'package:synchronized/synchronized.dart';
import 'package:connectivity_plus/connectivity_plus.dart';

// ref https://github.com/10miaomiao/bilimiao2/blob/master/bilimiao-download/src/main/java/cn/a10miaomiao/bilimiao/download/DownloadService.kt

class DownloadService extends GetxService {
  static const _entryFile = 'entry.json';
  static const _indexFile = 'index.json';
  static const _maxDanmakuConcurrency = 4;

  /// 早期版本把 UGC 合集归属写进 `auto_folder_source_key` 时用的前缀。
  static const _ugcSeasonKeyPrefix = 'ugc-season:';

  final _downloadLock = Lock();
  final _entryWriteLock = Lock();
  final _networkLock = Lock();
  final _foregroundService = DownloadForegroundService.instance;

  /// 弹幕下载锁：批量更新时外层 Future.wait 会并发调用多次 downloadDanmaku，
  /// 此锁确保同一时间只有一个视频在下载弹幕，避免总并发超过 _maxDanmakuConcurrency。
  final _danmakuLock = Lock();

  final flagNotifier = SetNotifier();
  final waitDownloadQueue = RxList<BiliDownloadEntryInfo>();
  final downloadList = <BiliDownloadEntryInfo>[];
  late final DownloadTaskScheduler<int, _ActiveDownloadTask> _scheduler =
      DownloadTaskScheduler(limit: Pref.downloadTaskCount);

  int? _curCid;
  int? get curCid => _curCid;
  final curDownload = Rxn<BiliDownloadEntryInfo>();
  int get activeCount => _scheduler.activeCount;
  List<BiliDownloadEntryInfo> get activeDownloads =>
      _scheduler.activeTasks.map((task) => task.entry).toList(growable: false);
  bool isActiveCid(int cid) => _scheduler.taskFor(cid) != null;
  BiliDownloadEntryInfo? activeEntry(int cid) =>
      _scheduler.taskFor(cid)?.entry;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  DownloadNetwork _network = DownloadNetwork.unknown;

  late Future<void> waitForInitialization;

  var cachePlayInfo = Pref.cachePlayInfo;
  void toggleCachePlayInfo() {
    cachePlayInfo = !cachePlayInfo;
    GStorage.setting.put(SettingBoxKey.cachePlayInfo, cachePlayInfo);
  }

  @override
  void onInit() {
    super.onInit();
    initDownloadList();
    _connectivitySubscription = Connectivity().onConnectivityChanged.listen(
      (results) => _applyNetwork(ConnectivityUtils.fromResults(results)),
    );
    refreshNetworkPolicy();
  }

  @override
  void onClose() {
    _connectivitySubscription?.cancel();
    for (final task in _scheduler.activeTasks) {
      unawaited(_foregroundService.finishTask(task.foregroundId));
    }
    super.onClose();
  }

  Future<void> refreshNetworkPolicy() async {
    await _applyNetwork(await ConnectivityUtils.downloadNetwork);
  }

  bool get _networkAllowed => DownloadPolicy.networkAllowed(
    wifiEthernetOnly: Pref.wifiOnlyDownloads,
    network: _network,
  );

  Future<void> _applyNetwork(DownloadNetwork network) =>
      _networkLock.synchronized(() => _applyNetworkLocked(network));

  Future<void> _applyNetworkLocked(DownloadNetwork network) async {
    _network = network;
    if (!_networkAllowed) {
      final tasks = await _downloadLock.synchronized(() async {
        final removed = _scheduler.removeAll();
        _syncPrimary();
        return removed;
      });
      for (final task in tasks) {
        await task.cancel(isDelete: false);
        task.entry.status = DownloadStatus.waitingForNetwork;
        await _updateBiliDownloadEntryJson(task.entry);
        await _foregroundService.finishTask(task.foregroundId);
      }
      for (final entry in waitDownloadQueue) {
        if (entry.status == DownloadStatus.wait) {
          entry.status = DownloadStatus.waitingForNetwork;
          await _updateBiliDownloadEntryJson(entry);
        }
      }
      waitDownloadQueue.refresh();
      return;
    }
    await _downloadLock.synchronized(_fillSlotsLocked);
  }

  void initDownloadList() {
    waitForInitialization = _readDownloadList();
  }

  Future<void> _readDownloadList() async {
    downloadList.clear();
    final downloadDir = Directory(await _getDownloadPath());
    await for (final dir in downloadDir.list()) {
      if (dir is Directory) {
        downloadList.addAll(await _readDownloadDirectory(dir));
      }
    }
    downloadList.sort((a, b) => b.timeUpdateStamp.compareTo(a.timeUpdateStamp));
    if (_networkAllowed) nextDownload();
  }

  @pragma('vm:notify-debugger-on-exception')
  Future<List<BiliDownloadEntryInfo>> _readDownloadDirectory(
    Directory pageDir,
  ) async {
    final result = <BiliDownloadEntryInfo>[];

    if (!pageDir.existsSync()) {
      return result;
    }

    await for (final entryDir in pageDir.list()) {
      if (entryDir is Directory) {
        final entryDirPath = entryDir.path;
        final entryFile = File(path.join(entryDirPath, _entryFile));
        if (entryFile.existsSync()) {
          try {
            final entryJson = await entryFile.readAsString();
            final json = jsonDecode(entryJson) as Map<String, dynamic>;
            if (_migrateAutoFolder(json)) {
              await entryFile.writeAsString(jsonEncode(json));
            }
            final entry = BiliDownloadEntryInfo.fromJson(json, entryDirPath)
              ..pageDirPath = pageDir.path
              ..entryDirPath = entryDir.path;
            if (entry.isCompleted) {
              result.add(entry);
            } else {
              if (entry.status.isDownloading) entry.status = DownloadStatus.wait;
              waitDownloadQueue.add(entry);
            }
          } catch (_) {}
        }
      }
    }

    return result;
  }

  /// 一次性迁移：早期版本把 UGC 合集归属写成 `auto_folder_*`，这里换算成条目
  /// 自带的 `season_info`，换算后按 season_info 分组，并删掉旧字段。已有
  /// `season_info` 的条目直接跳过，因此重复执行无副作用。
  ///
  /// 换算不出封面与 UP 主时用条目自身的值兜底；PGC 与分P 的归属由 `pageId` /
  /// `sortKey` 两个 getter 提供，不经过这里。
  static bool _migrateAutoFolder(Map<String, dynamic> json) {
    if (json['season_info'] != null) {
      return false;
    }
    final sourceKey = json['auto_folder_source_key'];
    final title = json['auto_folder_title'];
    if (sourceKey is! String ||
        !sourceKey.startsWith(_ugcSeasonKeyPrefix) ||
        title is! String ||
        title.isEmpty) {
      return false;
    }
    final seasonId = int.tryParse(
      sourceKey.substring(_ugcSeasonKeyPrefix.length),
    );
    if (seasonId == null) {
      return false;
    }
    json['season_info'] = SeasonInfo(
      index: json['auto_folder_index'] as int? ?? 0,
      id: seasonId,
      title: title,
      cover: json['cover'] as String? ?? '',
      mid: json['owner_id'] as int? ?? 0,
      uname: json['owner_name'] as String? ?? '',
    ).toJson();
    json
      ..remove('auto_folder_title')
      ..remove('auto_folder_source_key')
      ..remove('auto_folder_index');
    return true;
  }

  void downloadVideo({
    required int index,
    required Part page,
    VideoDetailData? videoDetail,
    ugc.EpisodeItem? videoArc,
    required VideoQuality videoQuality,
    AudioQuality? audioQuality,
    SeasonInfo? seasonInfo,
  }) {
    final cid = page.cid!;
    if (downloadList.indexWhere((e) => e.cid == cid) != -1) {
      return;
    }
    if (waitDownloadQueue.indexWhere((e) => e.cid == cid) != -1) {
      return;
    }
    final pageData = PageInfo(
      cid: cid,
      page: page.page!,
      from: page.from,
      part: page.part,
      vid: page.vid,
      hasAlias: false,
      tid: 0,
      width: 0,
      height: 0,
      rotate: 0,
      downloadTitle: '视频已缓存完成',
      downloadSubtitle: videoDetail?.title ?? videoArc!.title,
    );
    final currentTime = DateTime.now().millisecondsSinceEpoch;
    final entry = BiliDownloadEntryInfo(
      mediaType: 2,
      hasDashAudio: false,
      isCompleted: false,
      totalBytes: 0,
      downloadedBytes: 0,
      title: videoDetail?.title ?? videoArc!.title!,
      typeTag: videoQuality.code.toString(),
      cover: (videoDetail?.pic ?? videoArc!.cover!).http2https,
      preferedVideoQuality: videoQuality.code,
      preferedAudioQuality: audioQuality?.code,
      qualityPithyDescription: videoQuality.desc,
      guessedTotalBytes: 0,
      totalTimeMilli: (page.duration ?? 0) * 1000,
      danmakuCount:
          videoDetail?.stat?.danmaku ?? videoArc?.arc?.stat?.danmaku ?? 0,
      timeUpdateStamp: currentTime,
      timeCreateStamp: currentTime,
      canPlayInAdvance: true,
      interruptTransformTempFile: false,
      avid: videoDetail?.aid ?? videoArc!.aid!,
      spid: 0,
      seasonId: null,
      ep: null,
      source: null,
      bvid: videoDetail?.bvid ?? videoArc!.bvid!,
      ownerId: videoDetail?.owner?.mid ?? videoArc?.arc?.author?.mid,
      ownerName: videoDetail?.owner?.name ?? videoArc?.arc?.author?.name,
      pageData: pageData,
      seasonInfo: seasonInfo,
    );
    _createDownload(entry);
  }

  void downloadBangumi({
    required int index,
    required PgcInfoModel pgcItem,
    required pgc.EpisodeItem episode,
    required VideoQuality quality,
    AudioQuality? audioQuality,
  }) {
    final cid = episode.cid!;
    if (downloadList.indexWhere((e) => e.cid == cid) != -1) {
      return;
    }
    if (waitDownloadQueue.indexWhere((e) => e.cid == cid) != -1) {
      return;
    }
    final currentTime = DateTime.now().millisecondsSinceEpoch;
    final source = SourceInfo(
      avId: episode.aid!,
      cid: cid,
    );
    final ep = EpInfo(
      avId: source.avId,
      page: index,
      danmaku: source.cid,
      cover: episode.cover!,
      episodeId: episode.id!,
      index: episode.title!,
      indexTitle: episode.longTitle ?? '',
      showTitle: episode.showTitle,
      from: episode.from ?? 'bangumi',
      seasonType: pgcItem.type ?? (episode.from == 'pugv' ? -1 : 0),
      width: 0,
      height: 0,
      rotate: 0,
      link: episode.link ?? '',
      bvid: episode.bvid ?? IdUtils.av2bv(source.avId),
      sortIndex: index,
    );
    final entry = BiliDownloadEntryInfo(
      mediaType: 2,
      hasDashAudio: false,
      isCompleted: false,
      totalBytes: 0,
      downloadedBytes: 0,
      title: pgcItem.seasonTitle ?? pgcItem.title ?? '',
      typeTag: quality.code.toString(),
      cover: episode.cover!,
      preferedVideoQuality: quality.code,
      preferedAudioQuality: audioQuality?.code,
      qualityPithyDescription: quality.desc,
      guessedTotalBytes: 0,
      totalTimeMilli:
          (episode.duration ?? 0) *
          (episode.from == 'pugv' ? 1000 : 1), // pgc millisec,, pugv sec
      danmakuCount: pgcItem.stat?.danmaku ?? 0,
      timeUpdateStamp: currentTime,
      timeCreateStamp: currentTime,
      canPlayInAdvance: true,
      interruptTransformTempFile: false,
      spid: 0,
      seasonId: pgcItem.seasonId!.toString(),
      bvid: episode.bvid ?? IdUtils.av2bv(source.avId),
      avid: source.avId,
      ep: ep,
      source: source,
      ownerId: pgcItem.upInfo?.mid,
      ownerName: pgcItem.upInfo?.uname,
      pageData: null,
    );
    _createDownload(entry);
  }

  Future<void> _createDownload(BiliDownloadEntryInfo entry) async {
    final entryDir = await _getDownloadEntryDir(entry);
    final entryDirPath = entryDir.path;
    final entryJsonFile = File(path.join(entryDirPath, _entryFile));
    await entryJsonFile.writeAsString(jsonEncode(entry.toJson()));
    entry
      ..pageDirPath = entryDir.parent.path
      ..entryDirPath = entryDirPath
      ..status = DownloadStatus.wait;
    waitDownloadQueue.add(entry);
    queueDownload(entry);
  }

  Future<Directory> _getDownloadEntryDir(BiliDownloadEntryInfo entry) async {
    late final String dirName;
    late final String pageDirName;
    if (entry.ep case final ep?) {
      dirName = 's_${entry.seasonId}';
      pageDirName = ep.episodeId.toString();
    } else if (entry.pageData case final page?) {
      dirName = entry.avid.toString();
      pageDirName = 'c_${page.cid}';
    }
    final pageDir = Directory(
      path.join(await _getDownloadPath(), dirName, pageDirName),
    );
    if (!pageDir.existsSync()) {
      await pageDir.create(recursive: true);
    }
    return pageDir;
  }

  static Future<String> _getDownloadPath() async {
    final dir = Directory(downloadPath);
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    return dir.path;
  }

  Future<void> queueDownload(BiliDownloadEntryInfo entry) {
    return _downloadLock.synchronized(() => _prepareDownload(entry));
  }

  Future<void> _prepareDownload(BiliDownloadEntryInfo entry) async {
    if (_scheduler.taskFor(entry.cid) != null) return;
    if (!waitDownloadQueue.any((item) => item.cid == entry.cid)) {
      waitDownloadQueue.add(entry);
    }
    if (!_networkAllowed) {
      entry.status = DownloadStatus.waitingForNetwork;
      await _updateBiliDownloadEntryJson(entry);
      waitDownloadQueue.refresh();
      return;
    }
    entry.status = DownloadStatus.wait;
    await _updateBiliDownloadEntryJson(entry);
    waitDownloadQueue.refresh();
    await _fillSlotsLocked();
  }

  Future<void> updateTaskLimit(int value) =>
      _downloadLock.synchronized(() async {
        _scheduler.limit = DownloadTaskLimits.normalize(value);
        await _fillSlotsLocked();
      });

  Future<void> _fillSlotsLocked() async {
    if (!_networkAllowed) return;
    final started = _scheduler.fill(
      waitDownloadQueue,
      keyOf: (entry) => entry.cid,
      canStart: (entry) => entry.status == DownloadStatus.wait ||
          entry.status == DownloadStatus.waitingForNetwork,
      createTask: _ActiveDownloadTask.new,
    );
    _syncPrimary();
    for (final task in started) {
      unawaited(_activateTask(task));
    }
  }

  Future<void> _activateTask(_ActiveDownloadTask task) async {
    await _foregroundService.startTask(
      task.foregroundId,
      received: task.entry.downloadedBytes,
      total: task.entry.totalBytes,
    );
    if (_scheduler.isCurrent(task.entry.cid, task)) {
      await _startDownload(task);
    }
  }

  void _syncPrimary() {
    final tasks = _scheduler.activeTasks;
    final primary = tasks.isEmpty ? null : tasks.first.entry;
    _curCid = primary?.cid;
    curDownload.value = primary;
    waitDownloadQueue.refresh();
  }

  void _setTaskStatus(_ActiveDownloadTask task, DownloadStatus status) {
    if (!_scheduler.isCurrent(task.entry.cid, task)) return;
    task.entry.status = status;
    waitDownloadQueue.refresh();
    if (_curCid == task.entry.cid) curDownload.refresh();
  }

  Future<bool> downloadDanmaku({
    required BiliDownloadEntryInfo entry,
    bool isUpdate = false,
  }) => _downloadDanmaku(entry: entry, isUpdate: isUpdate);

  Future<bool> _downloadDanmaku({
    required BiliDownloadEntryInfo entry,
    bool isUpdate = false,
    _ActiveDownloadTask? task,
  }) async {
    final cid = entry.pageData?.cid ?? entry.source?.cid;
    if (cid == null) {
      return false;
    }
    return _danmakuLock.synchronized<bool>(() async {
    final danmakuFile = File(
      path.join(entry.entryDirPath, PathUtils.danmakuName),
    );
    if (isUpdate || !danmakuFile.existsSync()) {
      try {
        if (!isUpdate) {
          if (task != null) _setTaskStatus(task, DownloadStatus.getDanmaku);
        }
        final seg = (entry.totalTimeMilli / DmUtils.segLength).ceil();
        if (seg <= 0) {
          throw StateError('Invalid danmaku segment count: $seg');
        }

        final danmaku = (await DmGrpc.dmSegMobile(
          cid: cid,
          segmentIndex: 1,
        )).data;
        for (var start = 2; start <= seg; start += _maxDanmakuConcurrency) {
          final end = start + _maxDanmakuConcurrency - 1;
          final responses = await Future.wait([
            for (var index = start; index <= seg && index <= end; index++)
              DmGrpc.dmSegMobile(cid: cid, segmentIndex: index),
          ]);
          for (final response in responses) {
            danmaku.elems.addAll(response.data.elems);
          }
          responses.clear();
        }
        await danmakuFile.writeAsBytes(danmaku.writeToBuffer());

        return true;
      } catch (e) {
        if (!isUpdate) {
          if (task != null) _setTaskStatus(task, DownloadStatus.failDanmaku);
        }
        if (kDebugMode) SmartDialog.showToast(e.toString());
        return false;
      }
    }
    return true;
    });
  }

  Future<bool> _downloadCover({
    required BiliDownloadEntryInfo entry,
  }) async {
    try {
      final filePath = path.join(entry.entryDirPath, PathUtils.coverName);
      if (File(filePath).existsSync()) {
        return true;
      }
      final file = (await CacheManager.manager.getFileFromCache(
        entry.cover,
      ))?.file;
      if (file != null) {
        await file.copy(filePath);
      } else {
        await Request.dio.download(entry.cover, filePath);
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<DownloadPlaybackSkipSegments?> _querySponsorBlockSegments({
    required BiliDownloadEntryInfo entry,
    required int fetchedAt,
  }) async {
    try {
      final res = await SponsorBlock.getSkipSegments(
        bvid: entry.bvid,
        cid: entry.cid,
      );
      switch (res) {
        case Success(:final response) when response.isNotEmpty:
          return DownloadPlaybackSkipSegments(
            fetchedAt: fetchedAt,
            items: response
                .map(DownloadPlaybackSkipSegment.fromSegmentItemModel)
                .toList(),
          );
        case Error(:final code) when code != 404:
          if (kDebugMode) {
            debugPrint('download sponsorblock failed: $res');
          }
        default:
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('download sponsorblock exception: $e');
      }
    }
    return null;
  }

  Future<void> _writePlaybackMeta({
    required BiliDownloadEntryInfo entry,
    List<SegmentItemModel>? clipInfoList,
  }) async {
    try {
      final playbackMetaFile = File(
        path.join(entry.entryDirPath, PathUtils.playbackMetaName),
      );
      DownloadPlaybackMeta? previous;
      if (playbackMetaFile.existsSync()) {
        try {
          previous = DownloadPlaybackMeta.fromJson(
            (jsonDecode(await playbackMetaFile.readAsString()) as Map)
                .cast<String, dynamic>(),
          );
        } catch (e) {
          if (kDebugMode) debugPrint('read playback meta failed: $e');
        }
      }
      final fetchedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final sponsorBlock = Pref.enableSponsorBlock
          ? await _querySponsorBlockSegments(entry: entry, fetchedAt: fetchedAt)
          : null;
      final meta = DownloadPlaybackMeta(
        chapters: previous?.chapters,
        sponsorBlock: sponsorBlock ?? previous?.sponsorBlock,
        clipInfo: clipInfoList?.isNotEmpty == true
            ? DownloadPlaybackSkipSegments(
                fetchedAt: fetchedAt,
                items: clipInfoList!
                    .map(DownloadPlaybackSkipSegment.fromSegmentItemModel)
                    .toList(),
              )
            : previous?.clipInfo,
      );
      if (meta.isEmpty) {
        if (playbackMetaFile.existsSync()) {
          await playbackMetaFile.tryDel();
        }
        return;
      }
      await playbackMetaFile.writeAsString(jsonEncode(meta.toJson()));
    } catch (e) {
      if (kDebugMode) {
        debugPrint('write playback meta failed: $e');
      }
    }
  }

  /// 更新离线缓存里的空降/跳过片段（供「更新片段」菜单使用）
  ///
  /// 上游把片段存在 entry.segments（entry.json），本 fork 另有一套
  /// playback_meta.json，两者各自保留：这里只负责刷新 entry.segments。
  Future<bool> updateSegments(BiliDownloadEntryInfo entry) {
    if (entry.pageData != null) {
      return _updateBlockSegments(entry);
    } else {
      return _updatePgcSegments(entry);
    }
  }

  Future<bool> _updateBlockSegments(BiliDownloadEntryInfo entry) async {
    final res = await SponsorBlock.getSkipSegments(
      bvid: entry.bvid,
      cid: entry.pageData!.cid,
    );
    if (res case Success(:final response)) {
      if (response.isNotEmpty) {
        entry.segments = response;
        await _updateBiliDownloadEntryJson(entry);
      }
      return true;
    }
    return false;
  }

  Future<bool> _updatePgcSegments(BiliDownloadEntryInfo entry) async {
    final ep = entry.ep;
    if (ep == null) return false;
    final res = await VideoHttp.videoUrl(
      avid: entry.avid,
      bvid: entry.bvid,
      cid: entry.cid,
      seasonId: entry.seasonId,
      epid: ep.episodeId,
      qn: entry.preferedVideoQuality,
      tryLook: false,
      videoType: switch (ep.from) {
        'pugv' => .pugv,
        _ => .pgc,
      },
    );
    if (res case Success(:final response)) {
      final clipInfoList = response.clipInfoList;
      if (clipInfoList != null && clipInfoList.isNotEmpty) {
        entry.segments = clipInfoList;
        await _updateBiliDownloadEntryJson(entry);
      }
      return true;
    }
    return false;
  }

  Future<bool> updatePlayInfo(BiliDownloadEntryInfo entry) async {
    try {
      final res = await VideoHttp.playInfo(
        bvid: entry.bvid,
        cid: entry.cid,
        seasonId: entry.seasonId,
        epId: entry.ep?.episodeId,
      );
      if (res case Success(:final response)) {
        bool needsUpdate = false;

        final viewPoints = response.viewPoints;
        if (viewPoints != null && viewPoints.isNotEmpty) {
          entry.viewPoints = viewPoints;
          needsUpdate = true;
        }

        final subtitles =
            response.subtitle?.subtitles ??
            (!Accounts.main.isLogin
                ? DmGrpc.dmViewToSubtitle(
                    (await DmGrpc.dmView(
                      entry.avid,
                      entry.cid,
                    )).dataOrNull,
                  )
                : null);

        if (subtitles != null && subtitles.isNotEmpty) {
          final results = await Future.wait(
            subtitles.map((sub) => _downloadSubtitle(entry, sub)),
          );
          final available = <Subtitle>[];
          for (var i = 0; i < subtitles.length; i++) {
            if (results[i]) {
              available.add(subtitles[i].toLocal(entry.entryDirPath));
            }
          }
          if (available.isNotEmpty) {
            final ids = available.map((e) => e.id).toSet();
            available.addAll(entry.subtitles?.where((e) => !ids.contains(e.id)) ?? []);
            entry.subtitles = available..sort();
            needsUpdate = true;
          }
          if (results.any((success) => !success)) {
            if (needsUpdate) await _updateBiliDownloadEntryJson(entry);
            return false;
          }
        }

        if (needsUpdate) {
          await _updateBiliDownloadEntryJson(entry);
        }

        return true;
      }
      return false;
    } catch (e, s) {
      if (kDebugMode) debugPrint('$e\n\n$s');
      return false;
    }
  }

  Future<bool> _downloadSubtitle(
    BiliDownloadEntryInfo entry,
    Subtitle sub,
  ) async {
    File? temporary;
    try {
      if (sub.id == null || sub.subtitleUrl?.isNotEmpty != true) return false;
      final bytes = await SubtitleUtils.getSubtitle(sub.subtitleUrl!);
      if (bytes == null) return false;
      final file = File(sub.toPath(entry.entryDirPath));
      await file.parent.create(recursive: true);
      temporary = File('${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
      await temporary.writeAsBytes(bytes, flush: true);
      await temporary.rename(file.path);
      return true;
    } catch (e, s) {
      if (kDebugMode) debugPrint('$e\n\n$s');
      return false;
    } finally {
      if (temporary != null) await temporary.tryDel();
    }
  }

  bool _canContinue(_ActiveDownloadTask task) =>
      _scheduler.isCurrent(task.entry.cid, task) && _networkAllowed;

  Future<void> _startDownload(_ActiveDownloadTask task) async {
    final entry = task.entry;
    try {
      if (!await _downloadDanmaku(entry: entry, task: task)) {
        if (_canContinue(task)) {
          await _failTaskAndContinue(task, DownloadStatus.failDanmaku);
        }
        return;
      }
      if (!_canContinue(task)) return;

      // ugc segments
      if (entry.pageData != null && Pref.enableSponsorBlock) {
        _updateBlockSegments(entry);
      }

      _setTaskStatus(task, DownloadStatus.getPlayUrl);

      // 上游的 DownloadHttp.getVideoUrl 会把 pgc 的 clipInfoList 写进 entry.segments，
      // 本 fork 改为经 DownloadVideoUrlResult 同时取回（供 playback_meta 使用），
      // 因此首次拿到片段时需要自己落盘一次 entry.json
      final noSegmentBefore = entry.segments == null;

      final downloadResult = await DownloadHttp.getVideoUrl(
        entry: entry,
        ep: entry.ep,
        source: entry.source,
        pageData: entry.pageData,
      );
      final mediaFileInfo = downloadResult.mediaFileInfo;
      if (!_canContinue(task)) return;

      // pgc segments
      if (noSegmentBefore && entry.segments != null) {
        await _updateBiliDownloadEntryJson(entry);
      }

      final videoDir = Directory(path.join(entry.entryDirPath, entry.typeTag));
      if (!videoDir.existsSync()) {
        await videoDir.create(recursive: true);
      }

      final mediaJsonFile = File(path.join(videoDir.path, _indexFile));
      await Future.wait([
        mediaJsonFile.writeAsString(jsonEncode(mediaFileInfo.toJson())),
        _downloadCover(entry: entry),
        _writePlaybackMeta(
          entry: entry,
          clipInfoList: downloadResult.clipInfoList,
        ),
        if (cachePlayInfo) updatePlayInfo(entry),
      ]);

      if (!_canContinue(task)) {
        return;
      }


      switch (mediaFileInfo) {
        case Type1 mediaFileInfo:
          final first = mediaFileInfo.segmentList.first;
          task.videoManager = DownloadManager(
            url: first.url,
            path: path.join(videoDir.path, PathUtils.videoNameType1),
            onReceiveProgress: (progress, total) =>
                _onReceive(task, progress, total),
            onDone: ([error]) => _onDone(task, error),
            refreshUrl: () => _refreshMediaUrl(entry, audio: false),
          );
          break;
        case Type2 mediaFileInfo:
          task.videoManager = DownloadManager(
            url: mediaFileInfo.video.first.baseUrl,
            path: path.join(videoDir.path, PathUtils.videoNameType2),
            onReceiveProgress: (progress, total) =>
                _onReceive(task, progress, total),
            onDone: ([error]) => _onDone(task, error),
            refreshUrl: () => _refreshMediaUrl(entry, audio: false),
          );
          final audio = mediaFileInfo.audio;
          if (audio != null && audio.isNotEmpty) {
            task.audioManager = DownloadManager(
              url: audio.first.baseUrl,
              path: path.join(videoDir.path, PathUtils.audioNameType2),
              onReceiveProgress: null,
              onDone: ([error]) => _onAudioDone(task, error),
              refreshUrl: () => _refreshMediaUrl(entry, audio: true),
            );
          }
          late final first = mediaFileInfo.video.first;
          entry.pageData
            ?..width = first.width
            ..height = first.height;
          entry.ep
            ?..width = first.width
            ..height = first.height;
          _updateBiliDownloadEntryJson(entry);
          break;
        default:
          break;
      }
    } catch (e) {
      if (_canContinue(task)) {
        await _failTaskAndContinue(task, DownloadStatus.failPlayUrl);
      }
      if (kDebugMode) {
        debugPrint('get download url error: $e');
      }
    }
  }

  Future<String?> _refreshMediaUrl(
    BiliDownloadEntryInfo entry, {
    required bool audio,
  }) async {
    try {
      final result = await DownloadHttp.getVideoUrl(
        entry: entry,
        ep: entry.ep,
        source: entry.source,
        pageData: entry.pageData,
      );
      return switch (result.mediaFileInfo) {
        Type1(:final segmentList) when !audio => segmentList.first.url,
        Type2(:final video) when !audio => video.first.baseUrl,
        Type2(audio: final audioList)
            when audio && audioList != null && audioList.isNotEmpty =>
          audioList.first.baseUrl,
        _ => null,
      };
    } catch (_) {
      return null;
    }
  }

  Future<void> _failTaskAndContinue(
    _ActiveDownloadTask task,
    DownloadStatus status,
  ) async {
    final entry = task.entry;
    final removed = await _downloadLock.synchronized(() async {
      if (!_scheduler.isCurrent(entry.cid, task)) return false;
      entry.status = status;
      _scheduler.remove(entry.cid, task: task);
      _syncPrimary();
      await _fillSlotsLocked();
      return true;
    });
    if (!removed) return;
    await _updateBiliDownloadEntryJson(entry);
    await _foregroundService.finishTask(task.foregroundId);
  }

  Future<void> _updateBiliDownloadEntryJson(BiliDownloadEntryInfo entry) {
    return _entryWriteLock.synchronized(() async {
      final entryJsonFile = File(path.join(entry.entryDirPath, _entryFile));
      await entryJsonFile.writeAsString(jsonEncode(entry.toJson()));
    });
  }

  void _onReceive(_ActiveDownloadTask task, int progress, int total) {
    if (!_scheduler.isCurrent(task.entry.cid, task)) return;
    final entry = task.entry;
    if (progress == 0 && total != 0) {
      unawaited(_updateBiliDownloadEntryJson(entry..totalBytes = total));
    }
    entry
      ..downloadedBytes = progress
      ..status = DownloadStatus.downloading;
    waitDownloadQueue.refresh();
    if (_curCid == entry.cid) curDownload.refresh();
    unawaited(
      _foregroundService.updateTask(
        task.foregroundId,
        received: progress,
        total: total,
      ),
    );
  }

  void _onDone(_ActiveDownloadTask task, [Object? error]) {
    if (!_scheduler.isCurrent(task.entry.cid, task)) return;
    if (error != null) {
      final status = task.videoManager?.status ?? DownloadStatus.pause;
      _setTaskStatus(task, status);
      if (status == DownloadStatus.failDownload) {
        final audioManager = task.audioManager;
        task.audioManager = null;
        if (audioManager != null) {
          unawaited(audioManager.cancel(isDelete: false));
        }
        unawaited(_failTaskAndContinue(task, status));
      }
      return;
    }

    final status = switch (task.audioManager?.status) {
      DownloadStatus.downloading => DownloadStatus.audioDownloading,
      DownloadStatus.failDownload => DownloadStatus.failDownloadAudio,
      _ => task.videoManager?.status ?? DownloadStatus.pause,
    };
    _setTaskStatus(task, status);

    if (status == DownloadStatus.failDownloadAudio) {
      unawaited(_failTaskAndContinue(task, status));
      return;
    }
    task.entry.downloadedBytes = task.entry.totalBytes;
    if (status == DownloadStatus.completed) {
      unawaited(_completeDownload(task));
    } else {
      unawaited(_updateBiliDownloadEntryJson(task.entry));
    }
  }

  void _onAudioDone(_ActiveDownloadTask task, [Object? error]) {
    if (!_scheduler.isCurrent(task.entry.cid, task)) return;
    if (task.videoManager?.status == DownloadStatus.completed) {
      if (error == null) {
        unawaited(_completeDownload(task));
      } else {
        final status = task.audioManager?.status ?? DownloadStatus.pause;
        _setTaskStatus(
          task,
          status == DownloadStatus.failDownload
              ? DownloadStatus.failDownloadAudio
              : status,
        );
        if (status == DownloadStatus.failDownload) {
          unawaited(
            _failTaskAndContinue(task, DownloadStatus.failDownloadAudio),
          );
        }
      }
    }
  }

  Future<void> _completeDownload(_ActiveDownloadTask task) async {
    final entry = task.entry;
    final removed = await _downloadLock.synchronized(() async {
      if (!_scheduler.isCurrent(entry.cid, task)) return false;
      entry
        ..downloadedBytes = entry.totalBytes
        ..isCompleted = true;
      waitDownloadQueue.remove(entry);
      downloadList.insert(0, entry);
      _scheduler.remove(entry.cid, task: task);
      _syncPrimary();
      await _fillSlotsLocked();
      return true;
    });
    if (!removed) return;
    await _updateBiliDownloadEntryJson(entry);
    await _foregroundService.finishTask(task.foregroundId);
    flagNotifier.refresh();
  }

  bool nextDownload({int? skipCid}) {
    if (!_networkAllowed) return false;
    final hasRunnable = waitDownloadQueue.any(
      (entry) => entry.cid != skipCid &&
          (entry.status == DownloadStatus.wait ||
              entry.status == DownloadStatus.waitingForNetwork),
    );
    if (hasRunnable) {
      unawaited(_downloadLock.synchronized(_fillSlotsLocked));
    }
    return hasRunnable;
  }

  Future<void> deleteDownload({
    required BiliDownloadEntryInfo entry,
    bool removeList = false,
    bool removeQueue = false,
    bool refresh = true,
    bool downloadNext = true,
  }) async {
    if (removeList) {
      downloadList.remove(entry);
    }
    if (removeQueue) {
      waitDownloadQueue.remove(entry);
    }
    if (isActiveCid(entry.cid)) {
      await cancelDownload(
        entry: entry,
        isDelete: true,
        downloadNext: downloadNext,
      );
    }
    final downloadDir = Directory(entry.pageDirPath);
    if (downloadDir.existsSync()) {
      if (!await downloadDir.lengthGte(2)) {
        await downloadDir.tryDel(recursive: true);
      } else {
        final entryDir = Directory(entry.entryDirPath);
        if (entryDir.existsSync()) {
          await entryDir.tryDel(recursive: true);
        }
      }
    }
    if (refresh) {
      flagNotifier.refresh();
    }
  }

  Future<void> deletePage({
    required String pageDirPath,
    bool refresh = true,
  }) async {
    final active = activeDownloads
        .where((entry) => entry.pageDirPath == pageDirPath)
        .toList(growable: false);
    for (final entry in active) {
      await cancelDownload(
        entry: entry,
        isDelete: true,
        downloadNext: false,
      );
    }
    waitDownloadQueue.removeWhere((entry) => entry.pageDirPath == pageDirPath);
    await Directory(pageDirPath).tryDel(recursive: true);
    downloadList.removeWhere((e) => e.pageDirPath == pageDirPath);
    nextDownload();
    if (refresh) {
      flagNotifier.refresh();
    }
  }

  Future<void> cancelDownload({
    BiliDownloadEntryInfo? entry,
    required bool isDelete,
    bool downloadNext = true,
  }) async {
    final target = entry ?? curDownload.value;
    if (target == null) return;
    final task = await _downloadLock.synchronized(() async {
      final current = _scheduler.taskFor(target.cid);
      if (current == null ||
          !_scheduler.remove(target.cid, task: current)) {
        return null;
      }
      _syncPrimary();
      return current;
    });
    if (task == null) return;
    await task.cancel(isDelete: isDelete);
    if (!isDelete) {
      target.status = DownloadStatus.pause;
      await _updateBiliDownloadEntryJson(target);
      waitDownloadQueue.refresh();
    }
    await _foregroundService.finishTask(task.foregroundId);
    if (downloadNext) {
      await _downloadLock.synchronized(_fillSlotsLocked);
    }
  }

  static String get _exportBasePath =>
      path.join('/storage/emulated/0/Download', 'PiliNara');

  static Future<String> exportEntry(
    BiliDownloadEntryInfo entry,
    ValueChanged<double>? onProgress,
  ) async {
    final srcDir = Directory(entry.entryDirPath);
    if (!srcDir.existsSync()) throw '缓存目录不存在';

    final baseDir = Directory(_exportBasePath);
    if (!baseDir.existsSync()) await baseDir.create(recursive: true);

    final nomedia = File(path.join(_exportBasePath, '.nomedia'));
    if (!nomedia.existsSync()) await nomedia.create();

    final dirName = _sanitizeDirName(entry.title, entry.avid);
    final subDirName = path.basename(entry.entryDirPath);
    final destDir = Directory(path.join(_exportBasePath, dirName, subDirName));
    final destPath = destDir.path;

    if (destDir.existsSync() && !await _dirHasDifference(srcDir, destDir)) {
      return destPath;
    }

    final totalSize = await _dirSize(srcDir);
    int copiedSize = 0;

    await _copyDir(srcDir, destDir, (fileCopied) {
      copiedSize += fileCopied;
      if (totalSize > 0) onProgress?.call(copiedSize / totalSize);
    });

    return destPath;
  }

  static Future<void> _copyDir(
    Directory src,
    Directory dest,
    void Function(int bytesCopied) onProgress,
  ) async {
    if (!dest.existsSync()) await dest.create(recursive: true);
    await for (final entity in src.list()) {
      if (entity is File) {
        final target = File(path.join(dest.path, path.basename(entity.path)));
        if (!target.existsSync() ||
            target.lengthSync() != entity.lengthSync()) {
          await entity.copy(target.path);
        }
        onProgress(entity.lengthSync());
      } else if (entity is Directory) {
        await _copyDir(
          entity,
          Directory(path.join(dest.path, path.basename(entity.path))),
          onProgress,
        );
      }
    }
  }

  static Future<int> _dirSize(Directory dir) async {
    int size = 0;
    await for (final entity in dir.list(recursive: true)) {
      if (entity is File) size += await entity.length();
    }
    return size;
  }

  static Future<bool> _dirHasDifference(
    Directory src,
    Directory dest,
  ) async {
    await for (final entity in src.list(recursive: true)) {
      if (entity is! File) continue;
      final relPath = path.relative(entity.path, from: src.path);
      final target = File(path.join(dest.path, relPath));
      if (!target.existsSync()) return true;
      final diff = (await entity.length()) - (await target.length());
      if (diff.abs() > 1024) return true;
      if (diff == 0) continue;
      if (target.lastModifiedSync().isBefore(entity.lastModifiedSync())) {
        return true;
      }
    }
    return false;
  }

  static String _sanitizeDirName(String title, int avid) {
    final clean = title
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
        .replaceAll(RegExp(r'_+'), '_')
        .trim();
    return '${clean.isEmpty ? 'video' : clean}_$avid';
  }
}

typedef SetNotifier = Set<VoidCallback>;

extension SetNotifierExt on SetNotifier {
  void refresh() {
    for (final i in this) {
      i();
    }
  }
}

final class _ActiveDownloadTask {
  _ActiveDownloadTask(this.entry);

  final BiliDownloadEntryInfo entry;
  DownloadManager? videoManager;
  DownloadManager? audioManager;

  String get foregroundId => 'cid:${entry.cid}';

  Future<void> cancel({required bool isDelete}) async {
    final video = videoManager;
    final audio = audioManager;
    videoManager = null;
    audioManager = null;
    await Future.wait([
      if (video != null) video.cancel(isDelete: isDelete),
      if (audio != null) audio.cancel(isDelete: isDelete),
    ]);
  }
}
