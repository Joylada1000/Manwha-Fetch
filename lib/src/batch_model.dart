import 'dart:convert';

import 'chapter.dart';
import 'failures.dart';

enum SchedulerBranch {
  uidt('UIDT'),
  workManager('WORK_MANAGER');

  const SchedulerBranch(this.wireName);
  final String wireName;
}

enum BatchState {
  schedulePending('SCHEDULE_PENDING'),
  retryPreparing('RETRY_PREPARING'),
  scheduled('SCHEDULED'),
  scheduleFailed('SCHEDULE_FAILED'),
  interrupted('INTERRUPTED'),
  running('RUNNING'),
  complete('COMPLETE'),
  failed('FAILED'),
  cancelled('CANCELLED');

  const BatchState(this.wireName);
  final String wireName;

  bool get isTerminal => const {scheduleFailed, interrupted, complete, failed, cancelled}.contains(this);
  bool get canRetry => const {failed, cancelled, interrupted, scheduleFailed}.contains(this);
}

enum ChapterRunState {
  queued,
  downloading,
  packaging,
  publishing,
  complete,
  failed,
  cancelled;

  String get wireName => name.toUpperCase();

  bool get isTerminal => this == complete || this == failed || this == cancelled;

  bool isAllowedAfter(ChapterRunState previous) => switch (previous) {
    queued => const {queued, downloading, failed, cancelled}.contains(this),
    downloading => const {downloading, queued, packaging, failed, cancelled}.contains(this),
    packaging => const {packaging, queued, publishing, failed, cancelled}.contains(this),
    publishing => const {publishing, queued, complete, failed, cancelled}.contains(this),
    complete => this == complete,
    failed => this == failed || this == queued,
    cancelled => this == cancelled || this == queued,
  };
}

enum BatchFailureKind {
  retryable,
  permanent,
  cancelled;

  String get wireName => name.toUpperCase();
}

BatchFailureKind batchFailureKind(Object failure) {
  if (failure is BatchCancelledException) return BatchFailureKind.cancelled;
  if (failure is PermanentBatchFailure ||
      failure is FatalFetchException ||
      failure is FolderAccessException ||
      failure is ParseException) {
    return BatchFailureKind.permanent;
  }
  final cause = failure is IoFailure ? failure.cause : null;
  if (cause != null && !identical(cause, failure) && batchFailureKind(cause) == BatchFailureKind.permanent) {
    return BatchFailureKind.permanent;
  }
  return BatchFailureKind.retryable;
}

/// Marks a `copyWith` argument as "leave unchanged", so null can clear a field.
const Object _keep = Object();

T _pick<T>(Object? value, T current) => identical(value, _keep) ? current : value as T;

class BatchChapterRecord {
  const BatchChapterRecord({
    required this.title,
    required this.url,
    this.number,
    this.state = ChapterRunState.queued,
    this.workDirectory,
    this.packagePath,
    this.publicationStateJson,
    this.error,
    this.publishedUri,
    this.publishedName,
    this.publishedLength,
    this.publishedSha256,
    this.pagesCompleted = 0,
    this.totalPages,
    this.retryCleanupPending = false,
    this.failureKind,
    this.mangaDexChapterId,
    this.scanlationGroupCredits = const [],
  });

  final String title;
  final String url;
  final String? number;
  final ChapterRunState state;
  final String? workDirectory;
  final String? packagePath;
  final String? publicationStateJson;
  final String? error;
  final String? publishedUri;
  final String? publishedName;
  final int? publishedLength;
  final String? publishedSha256;
  final int pagesCompleted;
  final int? totalPages;
  final bool retryCleanupPending;
  final BatchFailureKind? failureKind;
  final String? mangaDexChapterId;
  final List<String> scanlationGroupCredits;

  static final _sha256 = RegExp(r'^[0-9a-fA-F]{64}$');

  bool get hasVerifiedPublication =>
      (publishedUri?.trim().isNotEmpty ?? false) &&
      (publishedName?.trim().isNotEmpty ?? false) &&
      publishedLength != null &&
      publishedLength! >= 0 &&
      _sha256.hasMatch(publishedSha256 ?? '');

  bool sameIdentity(BatchChapterRecord other) => title == other.title && url == other.url && number == other.number;

  BatchChapterRecord copyWith({
    ChapterRunState? state,
    Object? workDirectory = _keep,
    Object? packagePath = _keep,
    Object? publicationStateJson = _keep,
    Object? error = _keep,
    Object? publishedUri = _keep,
    Object? publishedName = _keep,
    Object? publishedLength = _keep,
    Object? publishedSha256 = _keep,
    int? pagesCompleted,
    Object? totalPages = _keep,
    bool? retryCleanupPending,
    Object? failureKind = _keep,
  }) => BatchChapterRecord(
    title: title,
    url: url,
    number: number,
    state: state ?? this.state,
    workDirectory: _pick(workDirectory, this.workDirectory),
    packagePath: _pick(packagePath, this.packagePath),
    publicationStateJson: _pick(publicationStateJson, this.publicationStateJson),
    error: _pick(error, this.error),
    publishedUri: _pick(publishedUri, this.publishedUri),
    publishedName: _pick(publishedName, this.publishedName),
    publishedLength: _pick(publishedLength, this.publishedLength),
    publishedSha256: _pick(publishedSha256, this.publishedSha256),
    pagesCompleted: pagesCompleted ?? this.pagesCompleted,
    totalPages: _pick(totalPages, this.totalPages),
    retryCleanupPending: retryCleanupPending ?? this.retryCleanupPending,
    failureKind: _pick(failureKind, this.failureKind),
    mangaDexChapterId: mangaDexChapterId,
    scanlationGroupCredits: scanlationGroupCredits,
  );

  Map<String, Object?> toJson() => {
    'title': title,
    'url': url,
    'number': ?number,
    'state': state.wireName,
    'workDirectory': ?workDirectory,
    'packagePath': ?packagePath,
    'publicationStateJson': ?publicationStateJson,
    'error': ?error,
    'publishedUri': ?publishedUri,
    'publishedName': ?publishedName,
    'publishedLength': ?publishedLength,
    'publishedSha256': ?publishedSha256,
    'pagesCompleted': pagesCompleted,
    'totalPages': ?totalPages,
    'retryCleanupPending': retryCleanupPending,
    'failureKind': ?failureKind?.wireName,
    'mangaDexChapterId': ?mangaDexChapterId,
    'scanlationGroupCredits': scanlationGroupCredits,
  };

  @override
  bool operator ==(Object other) => other is BatchChapterRecord && jsonEncode(toJson()) == jsonEncode(other.toJson());

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;

  @override
  String toString() => jsonEncode(toJson());
}

const batchManifestSchemaVersion = 8;

class BatchManifest {
  const BatchManifest({
    required this.batchId,
    required this.storyUrl,
    required this.outputFormat,
    required this.destinationUri,
    required this.chapters,
    required this.state,
    required this.ownsActiveSlot,
    required this.schedulerBranch,
    required this.schedulerIdentity,
    required this.scheduleAttempts,
    this.error,
    this.schemaVersion = batchManifestSchemaVersion,
    this.sourceWorkBatchId,
    this.chapterConcurrency = 2,
    this.storyName,
  });

  final String batchId;
  final String storyUrl;
  final String outputFormat;
  final String destinationUri;
  final List<BatchChapterRecord> chapters;
  final BatchState state;
  final bool ownsActiveSlot;
  final SchedulerBranch schedulerBranch;
  final String schedulerIdentity;
  final int scheduleAttempts;
  final String? error;
  final int schemaVersion;
  final String? sourceWorkBatchId;
  final int chapterConcurrency;
  final String? storyName;

  BatchManifest copyWith({
    String? batchId,
    List<BatchChapterRecord>? chapters,
    BatchState? state,
    bool? ownsActiveSlot,
    SchedulerBranch? schedulerBranch,
    String? schedulerIdentity,
    int? scheduleAttempts,
    Object? error = _keep,
    Object? sourceWorkBatchId = _keep,
    int? chapterConcurrency,
    String? storyName,
  }) => BatchManifest(
    batchId: batchId ?? this.batchId,
    storyUrl: storyUrl,
    outputFormat: outputFormat,
    destinationUri: destinationUri,
    chapters: chapters ?? this.chapters,
    state: state ?? this.state,
    ownsActiveSlot: ownsActiveSlot ?? this.ownsActiveSlot,
    schedulerBranch: schedulerBranch ?? this.schedulerBranch,
    schedulerIdentity: schedulerIdentity ?? this.schedulerIdentity,
    scheduleAttempts: scheduleAttempts ?? this.scheduleAttempts,
    error: _pick(error, this.error),
    schemaVersion: schemaVersion,
    sourceWorkBatchId: _pick(sourceWorkBatchId, this.sourceWorkBatchId),
    chapterConcurrency: chapterConcurrency ?? this.chapterConcurrency,
    storyName: storyName ?? this.storyName,
  );

  Map<String, Object?> toJson() => {
    'schemaVersion': schemaVersion,
    'batchId': batchId,
    'storyUrl': storyUrl,
    'storyName': ?storyName,
    'outputFormat': outputFormat,
    'destinationUri': destinationUri,
    'chapters': [for (final chapter in chapters) chapter.toJson()],
    'state': state.wireName,
    'ownsActiveSlot': ownsActiveSlot,
    'schedulerBranch': schedulerBranch.wireName,
    'schedulerIdentity': schedulerIdentity,
    'scheduleAttempts': scheduleAttempts,
    'error': ?error,
    'sourceWorkBatchId': ?sourceWorkBatchId,
    'chapterConcurrency': chapterConcurrency,
  };

  @override
  bool operator ==(Object other) => other is BatchManifest && jsonEncode(toJson()) == jsonEncode(other.toJson());

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;

  @override
  String toString() => jsonEncode(toJson());
}

class BatchRequest {
  const BatchRequest({
    required this.storyUrl,
    required this.outputFormat,
    required this.destinationUri,
    required this.chapters,
    this.chapterConcurrency = 2,
  });

  final String storyUrl;
  final ChapterOutputFormat outputFormat;
  final String destinationUri;
  final List<MangaChapter> chapters;
  final int chapterConcurrency;
}
