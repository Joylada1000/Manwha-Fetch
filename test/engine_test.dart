import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/batch_cancellation.dart';
import 'package:panelist/src/batch_model.dart';
import 'package:panelist/src/batch_runner.dart';
import 'package:panelist/src/batch_store.dart';
import 'package:panelist/src/chapter.dart';
import 'package:panelist/src/chapter_fetcher.dart';
import 'package:panelist/src/chapter_packager.dart';
import 'package:panelist/src/compression.dart';
import 'package:panelist/src/failures.dart';
import 'package:panelist/src/page_transfer.dart';
import 'package:panelist/src/publication.dart';
import 'package:panelist/src/scheduling.dart';
import 'package:path/path.dart' as p;

import 'support/fakes.dart';

class FakeScheduler implements SchedulingBackend {
  FakeScheduler(this.sdkInt, {this.accepted = true, this.observation = const ExactUnfinished()});

  @override
  final int sdkInt;
  bool accepted;
  SchedulerObservation observation;
  var submissions = 0;
  var queryFails = false;
  (SchedulerBranch, String, String)? cancelled;

  @override
  String newIdentity(SchedulerBranch branch, String batchId) => '${branch.name}:$batchId';

  @override
  Future<bool> submit(SchedulerBranch branch, String identity, String batchId) async {
    submissions++;
    return accepted;
  }

  @override
  Future<SchedulerObservation> query(SchedulerBranch branch, String identity, String batchId) async {
    if (queryFails) throw StateError('query unavailable');
    return observation;
  }

  @override
  Future<void> cancel(SchedulerBranch branch, String identity, String batchId) async {
    cancelled = (branch, identity, batchId);
  }
}

class FunctionRunner extends BatchRunner {
  FunctionRunner(this.body);
  final Future<BatchRunResult> Function(BatchManifest, BatchCancellation, BatchProgress) body;

  @override
  Future<BatchRunResult> run(BatchManifest manifest, BatchCancellation cancellation, BatchProgress progress) =>
      body(manifest, cancellation, progress);
}

class ListProgress implements BatchProgress {
  ListProgress(this.records);
  final List<BatchChapterRecord> records;
  bool Function(int, BatchChapterRecord)? failWhen;

  @override
  Future<BatchChapterRecord?> chapter(int index) async => records[index];

  @override
  Future<BatchChapterRecord?> updateChapter(int index, ChapterUpdate update) async {
    final next = update(records[index]);
    if (failWhen?.call(index, next) ?? false) throw const IoFailure('simulated storage failure');
    return records[index] = next;
  }
}

const request = BatchRequest(
  storyUrl: 'https://up-manga.com/story',
  outputFormat: ChapterOutputFormat.cbz,
  destinationUri: 'content://destination/tree',
  chapters: [MangaChapter(title: 'Chapter 1', url: 'https://up-manga.com/chapter-1')],
  chapterConcurrency: 3,
);

BatchManifest manifest(
  String id, {
  BatchState state = BatchState.schedulePending,
  bool owns = true,
  List<BatchChapterRecord> chapters = const [],
}) => BatchManifest(
  batchId: id,
  storyUrl: 'https://up-manga.com/story',
  storyName: 'story',
  outputFormat: 'CBZ',
  destinationUri: 'content://destination/tree',
  chapters: chapters,
  state: state,
  ownsActiveSlot: owns,
  schedulerBranch: SchedulerBranch.workManager,
  schedulerIdentity: 'identity-$id',
  scheduleAttempts: 1,
);

class _FailingIo extends ManifestIo {
  var fail = false;
  @override
  void sync(RandomAccessFile file) => fail ? throw const IoFailure('injected') : super.sync(file);
}

void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('panelist'));
  tearDown(() => temp.deleteSync(recursive: true));

  BatchStore newStore([ManifestIo io = const ManifestIo()]) => BatchStore(Directory(p.join(temp.path, 'batches')), io);
  File manifestFile(String id) => File(p.join(temp.path, 'batches', id, 'manifest.json'));
  SchedulingCoordinator coordinator(
    BatchStore store,
    FakeScheduler scheduler, {
    BatchRunner? runner,
    bool access = true,
  }) => SchedulingCoordinator(
    store,
    scheduler,
    (_) async => access,
    runner ?? FunctionRunner((_, _, _) async => const BatchRunFailure('Test runner not configured.')),
  );

  group('store', () {
    test('failed commit keeps the previous manifest', () {
      final io = _FailingIo();
      final store = newStore(io);
      store.save(manifest('one'));
      final before = manifestFile('one').readAsStringSync();
      io.fail = true;
      expect(() => store.save(manifest('one', state: BatchState.scheduled)), throwsA(isA<IoFailure>()));
      expect(manifestFile('one').readAsStringSync(), before);
      expect(File('${manifestFile('one').path}.tmp').existsSync(), isFalse);
    });

    test('reads manifests written by the Kotlin app, including old schemas', () {
      final store = newStore();
      manifestFile('old').createSync(recursive: true);
      manifestFile('old').writeAsStringSync(
        jsonEncode({
          'schemaVersion': 5,
          'batchId': 'old',
          'storyUrl': 'https://up-manga.com/the-story',
          'outputFormat': 'PDF',
          'destinationUri': 'content://x',
          'chapters': [
            {'title': 'a', 'url': 'u', 'state': 'FAILED'},
            {'title': 'b', 'url': 'u2', 'state': 'CANCELLED'},
          ],
          'state': 'FAILED',
          'ownsActiveSlot': false,
          'schedulerBranch': 'UIDT',
          'schedulerIdentity': 'job:19782:old',
          'scheduleAttempts': 1,
        }),
      );
      final read = store.read('old')!;
      expect(read.schemaVersion, 8);
      expect(read.chapterConcurrency, 1);
      expect(read.storyName, 'the story');
      expect(read.chapters.map((it) => it.failureKind), [BatchFailureKind.retryable, BatchFailureKind.cancelled]);
    });

    test('rejects invalid concurrency and malformed files', () {
      final store = newStore();
      store.save(manifest('bad'));
      final json = manifestFile('bad').readAsStringSync();
      for (final value in ['null', '"2"', '2.5', '0', '5']) {
        manifestFile('bad').writeAsStringSync(json.replaceAll('"chapterConcurrency":2', '"chapterConcurrency":$value'));
        expect(() => store.read('bad'), throwsA(isA<IoFailure>()), reason: value);
      }
      manifestFile('bad').writeAsStringSync('not-json');
      expect(() => store.read('bad'), throwsA(isA<IoFailure>()));
    });
  });

  group('coordinator', () {
    test('selects the scheduler by SDK and keeps one owner', () async {
      for (final (sdk, branch) in [(33, SchedulerBranch.workManager), (34, SchedulerBranch.uidt)]) {
        final store = BatchStore(Directory(p.join(temp.path, 'sdk$sdk')));
        final scheduler = FakeScheduler(sdk);
        final subject = coordinator(store, scheduler);
        final started = await subject.startBatch(request);
        expect(started.schedulerBranch, branch);
        expect(started.state, BatchState.scheduled);
        expect(started.chapterConcurrency, 3);
        await expectLater(subject.startBatch(request), throwsStateError);
        expect(scheduler.submissions, 1);
      }
    });

    test('revoked folder access prevents scheduling', () async {
      final store = newStore();
      await expectLater(
        coordinator(store, FakeScheduler(33), access: false).startBatch(request),
        throwsA(isA<FolderAccessException>()),
      );
      expect(store.readAll(), isEmpty);
    });

    test('resubmits pending work once, then fails scheduling', () async {
      final store = newStore()..save(manifest('pending'));
      final scheduler = FakeScheduler(33, accepted: false, observation: const Absent());
      final recovered = await coordinator(store, scheduler).reconcile();
      expect(recovered!.state, BatchState.scheduleFailed);
      expect(recovered.scheduleAttempts, 2);
      expect(scheduler.submissions, 1);
    });

    test('lost work is interrupted', () async {
      final store = newStore();
      final scheduler = FakeScheduler(33);
      final subject = coordinator(store, scheduler);
      await subject.startBatch(request);
      scheduler.observation = const Absent();
      expect((await subject.reconcile())!.state, BatchState.interrupted);
    });

    test('progress is durable and completion needs verified publication', () async {
      final store = newStore();
      final subject = coordinator(
        store,
        FakeScheduler(34),
        runner: FunctionRunner((_, _, _) async => const BatchRunComplete()),
      );
      final scheduled = await subject.startBatch(request);
      final accepted = await subject.enterAdapter(
        scheduled.schedulerBranch,
        scheduled.batchId,
        scheduled.schedulerIdentity,
      );
      await expectLater(subject.runAcceptedBatch(accepted!, BatchCancellation()), throwsStateError);
      expect(store.read(scheduled.batchId)!.state, BatchState.running);
    });

    test('retryable failures prepare the next attempt and stay scheduled', () async {
      final store = newStore();
      final subject = coordinator(
        store,
        FakeScheduler(34),
        runner: FunctionRunner((_, _, progress) async {
          await progress.updateChapter(0, (it) => it.copyWith(state: ChapterRunState.downloading));
          return const BatchRunFailure('temporary');
        }),
      );
      final scheduled = await subject.startBatch(request);
      final accepted = await subject.enterAdapter(
        scheduled.schedulerBranch,
        scheduled.batchId,
        scheduled.schedulerIdentity,
      );
      await subject.runAcceptedBatch(accepted!, BatchCancellation());
      final after = store.read(scheduled.batchId)!;
      expect(after.state, BatchState.scheduled);
      expect(after.ownsActiveSlot, isTrue);
      expect(after.chapters.single.state, ChapterRunState.queued);
    });

    test('cancel is terminal and cancels the exact scheduled work', () async {
      final store = newStore();
      final scheduler = FakeScheduler(34);
      final subject = coordinator(store, scheduler);
      final scheduled = await subject.startBatch(request);
      final cancelled = await subject.cancelBatch(scheduled.batchId);
      expect(cancelled!.state, BatchState.cancelled);
      expect(cancelled.chapters.single.state, ChapterRunState.cancelled);
      expect(scheduler.cancelled, (SchedulerBranch.uidt, scheduled.schedulerIdentity, scheduled.batchId));
      expect(BatchExecutionRegistry.wasExplicitlyCancelled(scheduled.batchId), isFalse);
    });

    test('retry creates a fresh identity and keeps completed proof', () async {
      final proof = BatchChapterRecord(
        title: 'Chapter 1',
        url: 'u1',
        state: ChapterRunState.complete,
        publishedUri: 'content://d/1',
        publishedName: 'a.cbz',
        publishedLength: 1,
        publishedSha256: 'a' * 64,
      );
      final store = newStore()
        ..save(
          manifest(
            'old',
            state: BatchState.failed,
            owns: false,
            chapters: [
              proof,
              const BatchChapterRecord(title: 'c2', url: 'u2', state: ChapterRunState.failed),
            ],
          ),
        );
      final retry = await coordinator(store, FakeScheduler(33)).retryBatch('old');
      expect(retry.batchId, isNot('old'));
      expect(retry.state, BatchState.scheduled);
      expect(retry.sourceWorkBatchId, isNull);
      expect(retry.chapters.map((it) => it.state), [ChapterRunState.complete, ChapterRunState.queued]);
    });
  });

  group('runner', () {
    late HttpServer server;
    final requests = <String>[];
    setUp(() async {
      requests.clear();
      server = await serve((request) async {
        requests.add(request.uri.path);
        if (request.uri.path == '/image.png') return respond(request, 200, 'image/png', pngBytes);
        await respond(request, 200, 'text/html', utf8.encode('<html>${request.uri.path}</html>'));
      });
    });
    tearDown(() => server.close(force: true));

    UpMangaBatchRunner runner(
      FakeTree tree, {
      ImageParser? parse,
      FakeBackend? backend,
      FakeWebPEncoder? encoder,
      CompressionMode Function()? compressionMode,
    }) => UpMangaBatchRunner(
      batchRoot: Directory(p.join(temp.path, 'batches')),
      folderAccess: (_) async => true,
      openTree: (_) => tree,
      packager: ChapterPackager(backend ?? FakeBackend(), webpEncoder: encoder),
      compressionMode: compressionMode,
      fetcher: const ChapterFetcher(validateUrl: localOnly),
      transfer: const PageTransfer(validateUrl: localOnly),
      parseImages: parse ?? (_, _) => [urlOf(server, '/image.png')],
    );

    BatchChapterRecord record(int number, [String? path]) =>
        BatchChapterRecord(title: 'Chapter $number', url: urlOf(server, path ?? '/c$number'), number: '$number');

    BatchManifest running(List<BatchChapterRecord> chapters, {int concurrency = 2}) =>
        manifest('test-batch', state: BatchState.running, chapters: chapters).copyWith(chapterConcurrency: concurrency);

    test('fetches, packages, publishes and records the proof', () async {
      final tree = FakeTree();
      final progress = ListProgress([record(1)]);
      final result = await runner(tree).run(running(progress.records), BatchCancellation(), progress);
      expect(result, isA<BatchRunComplete>());
      final chapter = progress.records.single;
      expect(chapter.state, ChapterRunState.complete);
      expect(chapter.hasVerifiedPublication, isTrue);
      expect((chapter.pagesCompleted, chapter.totalPages), (1, 1));
      expect((chapter.publicationStateJson, chapter.workDirectory, chapter.packagePath), (null, null, null));
      expect(requests, ['/c1', '/image.png']);
      final published = tree.documents.single;
      expect(published.name, '1, story.cbz');
      expect(ZipDecoder().decodeBytes(tree.bytesOf(published)).files.single.name, '00001.png');
    });

    test('WebP mode compresses a finished download automatically before publishing', () async {
      final tree = FakeTree();
      final progress = ListProgress([record(1)]);
      final encoder = FakeWebPEncoder();
      final result = await runner(
        tree,
        encoder: encoder,
        compressionMode: () => CompressionMode.webp,
      ).run(running(progress.records), BatchCancellation(), progress);
      expect(result, isA<BatchRunComplete>());
      expect(progress.records.single.state, ChapterRunState.complete);
      expect(encoder.calls.map((it) => (it.input, it.quality)), [('page-00001.png', 80)]);
      final published = tree.documents.single;
      final archive = ZipDecoder().decodeBytes(tree.bytesOf(published), verify: true);
      expect(archive.files.map((it) => it.name), ['00001.webp']);
      expect(ascii.decode(archive.files.single.content.sublist(12)), 'page-00001.png');
    });

    test('WebP compression failure keeps the original chapter downloadable', () async {
      final tree = FakeTree();
      final progress = ListProgress([record(1)]);
      final encoder = FakeWebPEncoder(failOn: {'*'});
      final result = await runner(
        tree,
        encoder: encoder,
        compressionMode: () => CompressionMode.webp,
      ).run(running(progress.records), BatchCancellation(), progress);
      expect(result, isA<BatchRunComplete>());
      expect(progress.records.single.state, ChapterRunState.complete);
      expect(encoder.calls, hasLength(1));
      final published = tree.documents.single;
      final archive = ZipDecoder().decodeBytes(tree.bytesOf(published), verify: true);
      expect(archive.files.single.name, '00001.png');
      expect(archive.files.single.content, pngBytes);
    });

    test('one broken chapter does not stop its peers', () async {
      final tree = FakeTree();
      final progress = ListProgress([record(1, '/bad'), record(2), record(3)]);
      final result = await runner(
        tree,
        parse: (html, _) {
          if (html.contains('/bad')) throw const ParseException('No complete reader data');
          return [urlOf(server, '/image.png')];
        },
      ).run(running(progress.records, concurrency: 3), BatchCancellation(), progress);
      expect((result as BatchRunFailure).message, contains('Chapter 1: No complete reader data'));
      expect(result.kind, BatchFailureKind.permanent);
      expect(progress.records.map((it) => it.state), [
        ChapterRunState.failed,
        ChapterRunState.complete,
        ChapterRunState.complete,
      ]);
      expect(tree.documents, hasLength(2));
    });

    test('a fatal progress failure stops the batch before publication', () async {
      final tree = FakeTree();
      final progress = ListProgress([record(1), record(2), record(3), record(4)])
        ..failWhen = (index, next) => index == 1 && next.state == ChapterRunState.downloading;
      final result = await runner(tree)
          .run(running(progress.records), BatchCancellation(), progress)
          .timeout(const Duration(seconds: 5));
      expect((result as BatchRunFailure).message, contains('Batch progress could not be saved'));
      expect(progress.records.last.state, isNot(ChapterRunState.complete));
    });

    test('cancellation wakes lanes blocked on the handoff', () async {
      final blocked = Completer<void>();
      final release = Completer<void>();
      final backend = FakeBackend()
        ..beforeBounds = (_) async {
          if (!blocked.isCompleted) blocked.complete();
          await release.future;
        };
      final progress = ListProgress([record(1), record(2), record(3), record(4)]);
      final cancellation = BatchCancellation();
      final work = runner(FakeTree(), backend: backend).run(running(progress.records), cancellation, progress);
      await blocked.future;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      cancellation.cancel(explicit: true);
      release.complete();
      expect(
        await work.timeout(const Duration(seconds: 5)),
        const BatchRunFailure('Batch cancelled.', BatchFailureKind.cancelled),
      );
      expect(progress.records.where((it) => it.state == ChapterRunState.complete), isEmpty);
    });

    test('an unresolved partial after a publication failure stops the peers', () async {
      final tree = FakeTree()
        ..failFirstPartialWrite = true
        ..failPartialDelete = true;
      final progress = ListProgress([record(1), record(2)]);
      final result = await runner(tree).run(running(progress.records), BatchCancellation(), progress);
      expect((result as BatchRunFailure).message, contains('Could not resolve failed chapter publication'));
      expect(tree.documents.where((it) => it.name.endsWith('.cbz')), isEmpty);
    });

    test('retry keeps the published chapter and reruns the failed one', () async {
      final tree = FakeTree();
      final progress = ListProgress([record(1), record(2, '/bad')]);
      final encoder = FakeWebPEncoder();
      var broken = true;
      final subject = runner(
        tree,
        encoder: encoder,
        compressionMode: () => CompressionMode.webp,
        parse: (html, _) {
          if (broken && html.contains('/bad')) throw const IoFailure('Network failed');
          return [urlOf(server, '/image.png')];
        },
      );
      await subject.run(running(progress.records), BatchCancellation(), progress);
      broken = false;
      requests.clear();
      final reservation = running(progress.records).copyWith(state: BatchState.retryPreparing);
      final checkpoints = <int>[];
      final prepared = await subject.prepareRetry(
        reservation,
        BatchCancellation(),
        (index, _) async => checkpoints.add(index),
      );
      expect(prepared.map((it) => it.state), [ChapterRunState.complete, ChapterRunState.queued]);
      expect(checkpoints, isNotEmpty);
      final again = ListProgress([...prepared]);
      expect(await subject.run(running(prepared), BatchCancellation(), again), isA<BatchRunComplete>());
      expect(requests, ['/bad', '/image.png']);
      expect(tree.documents, hasLength(2));
      // The completed chapter was not compressed again on retry.
      expect(encoder.calls, hasLength(2));
    });

    test('resumes a completed journal without fetching or compressing again', () async {
      final tree = FakeTree();
      final encoder = FakeWebPEncoder();
      final published = tree.seed('1, story.cbz', [1, 2, 3]);
      final journal = PublicationRecord(
        token: 't',
        state: PublicationState.complete,
        snapshot: const [],
        partialName: '.partial',
        createdUri: published.uri,
        createdId: published.id,
        expectedName: published.name,
        expectedLength: 3,
        expectedSha256: '039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81',
        finalUri: published.uri,
      );
      final progress = ListProgress([
        record(1).copyWith(state: ChapterRunState.publishing, publicationStateJson: journal.encode()),
      ]);
      final result = await runner(
        tree,
        encoder: encoder,
        compressionMode: () => CompressionMode.webp,
      ).run(running(progress.records), BatchCancellation(), progress);
      expect(result, isA<BatchRunComplete>());
      expect(progress.records.single.publishedUri, published.uri);
      expect(requests, isEmpty);
      expect(encoder.calls, isEmpty);
    });
  });
}
