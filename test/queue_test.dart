import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/adapters.dart';
import 'package:panelist/src/async_mutex.dart';
import 'package:panelist/src/batch_cancellation.dart';
import 'package:panelist/src/batch_model.dart';
import 'package:panelist/src/batch_runner.dart';
import 'package:panelist/src/chapter.dart';
import 'package:panelist/src/chapter_fetcher.dart';
import 'package:panelist/src/chapter_packager.dart';
import 'package:panelist/src/download_queue.dart';
import 'package:panelist/src/failures.dart';
import 'package:panelist/src/page_transfer.dart';
import 'package:panelist/src/scheduling.dart';

import 'support/fakes.dart';

class _Scheduler implements SchedulingBackend {
  _Scheduler(this.slot);
  final int slot;
  @override
  int get sdkInt => 34;
  @override
  String newIdentity(SchedulerBranch branch, String batchId) => 'job:$slot:$batchId';
  @override
  Future<bool> submit(SchedulerBranch branch, String identity, String batchId) async => true;
  @override
  Future<SchedulerObservation> query(SchedulerBranch branch, String identity, String batchId) async =>
      const ExactUnfinished();
  @override
  Future<void> cancel(SchedulerBranch branch, String identity, String batchId) async {}
}

void main() {
  late Directory temp;
  late HttpServer server;
  setUp(() async {
    temp = Directory.systemTemp.createTempSync('panelist');
    server = await serve((request) async {
      if (request.uri.path == '/image.png') return respond(request, 200, 'image/png', pngBytes);
      await respond(request, 200, 'text/html', utf8.encode('<html></html>'));
    });
  });
  tearDown(() async {
    await server.close(force: true);
    temp.deleteSync(recursive: true);
  });

  DownloadQueue queue(FakeTree tree, {Future<void> Function()? whilePackaging}) {
    final folderLock = AsyncMutex();
    return DownloadQueue(
      Directory('${temp.path}/batches'),
      (slot, store, root) => SchedulingCoordinator(
        store,
        _Scheduler(slot),
        (_) async => true,
        UpMangaBatchRunner(
          batchRoot: root,
          folderAccess: (_) async => true,
          openTree: (_) => tree,
          packager: ChapterPackager(FakeBackend()..beforeBounds = (_) async => whilePackaging?.call()),
          fetcher: const ChapterFetcher(validateUrl: localOnly),
          transfer: const PageTransfer(validateUrl: localOnly),
          parseImages: (_, _) => [urlOf(server, '/image.png')],
          folderLock: folderLock,
        ),
      ),
    );
  }

  BatchRequest request(String story) => BatchRequest(
    storyUrl: 'https://go-manga.com/$story',
    outputFormat: ChapterOutputFormat.cbz,
    destinationUri: 'content://d',
    chapters: [for (var i = 1; i <= 3; i++) MangaChapter(title: '$story $i', url: urlOf(server, '/$story/$i'))],
  );

  Future<bool> run(SchedulerAdapters adapters, BatchManifest it) {
    final slot = int.parse(it.schedulerIdentity.split(':')[1]);
    return adapters.runJob(slot, it.batchId, it.schedulerIdentity);
  }

  test('series get their own slots and publish side by side into one folder', () async {
    final tree = FakeTree();
    var running = 0, most = 0;
    final subject = queue(
      tree,
      whilePackaging: () async {
        if (++running > most) most = running;
        await Future<void>.delayed(const Duration(milliseconds: 40));
        running--;
      },
    );
    final added = await Future.wait([subject.add(request('a')), subject.add(request('b'))]);
    expect(added.map((it) => it.schedulerIdentity.split(':')[1]).toSet(), {'0', '1'});

    final adapters = SchedulerAdapters(subject, Gate(() => 2));
    await Future.wait([for (final it in added) run(adapters, it)]);

    expect(subject.readAll().map((it) => it.state), everyElement(BatchState.complete));
    expect(tree.documents, hasLength(6));
    expect(most, 2, reason: 'both series should be packaging at once');
  });

  test('a series beyond the limit waits its turn, and can be cancelled while waiting', () async {
    final release = Completer<void>();
    final subject = queue(FakeTree(), whilePackaging: () => release.future);
    final first = await subject.add(request('a'));
    final second = await subject.add(request('b'));
    final third = await subject.add(request('c'));
    final waiting = <int>[];
    final adapters = SchedulerAdapters(subject, Gate(() => 1), (slot, _) async => waiting.add(slot));
    // Jobs start as their series are added, one after another.
    final runs = <Future<bool>>[];
    for (final it in [first, second, third]) {
      runs.add(run(adapters, it));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(waiting, [1, 2]);
    expect((await subject.read(second.batchId))!.state, BatchState.scheduled);

    await adapters.cancel(second.batchId);
    release.complete();
    await Future.wait(runs).timeout(const Duration(seconds: 10));

    final states = {for (final it in subject.readAll()) it.batchId: it.state};
    expect(states[first.batchId], BatchState.complete);
    expect(states[second.batchId], BatchState.cancelled);
    expect(states[third.batchId], BatchState.complete);
  });

  test('the gate admits more when the limit is raised, and drops cancelled waiters', () async {
    var limit = 1;
    final gate = Gate(() => limit);
    await gate.enter(BatchCancellation());
    final cancelled = BatchCancellation();
    final dropped = expectLater(gate.enter(cancelled), throwsA(isA<BatchCancelledException>()));
    var entered = false;
    final next = gate.enter(BatchCancellation()).then((_) => entered = true);
    cancelled.cancel(explicit: true);
    await dropped;
    expect(entered, isFalse);
    limit = 2;
    gate.admit();
    await next;
  });
}
