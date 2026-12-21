import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/batch_cancellation.dart';
import 'package:panelist/src/failures.dart';
import 'package:panelist/src/publication.dart';

import 'support/fakes.dart';

String sha(List<int> bytes) => sha256.convert(bytes).toString();

SafChapterPublisher publisher(FakeTree tree, MemoryJournal journal) =>
    SafChapterPublisher(tree, journal, BatchCancellation());

Future<PublishedChapter> publish(FakeTree tree, MemoryJournal journal, List<int> bytes, [String name = 'x.cbz']) =>
    publisher(tree, journal).publish(Stream.value(bytes), name, bytes.length, sha(bytes));

PublicationRecord pending({
  PublicationState state = PublicationState.createPending,
  List<SafDocument> snapshot = const [],
  SafDocument? created,
  List<int> bytes = const [],
  String name = 'x.cbz',
}) => PublicationRecord(
  token: 'token',
  state: state,
  snapshot: snapshot,
  partialName: '.token.partial',
  createdUri: created?.uri,
  createdId: created?.id,
  expectedName: name,
  expectedLength: bytes.length,
  expectedSha256: sha(bytes),
);

final failsClosed = throwsA(isA<StateError>());

void main() {
  test('publishes through a journaled partial and can recover the proof', () async {
    final tree = FakeTree()..renameChangesId = true;
    final journal = MemoryJournal();
    final result = await publish(tree, journal, utf8.encode('package'), 'chapter.cbz');
    expect(result.name, 'chapter.cbz');
    expect(journal.current!.state, PublicationState.complete);
    expect(await publisher(tree, journal).recover(), result);
    expect(tree.documents, hasLength(1));
    await expectLater(publish(tree, journal, [1]), failsClosed);
    expect(PublicationRecord.decode(journal.current!.encode()).encode(), journal.current!.encode());
  });

  test('never replaces an existing document', () async {
    final tree = FakeTree();
    final old = tree.seed('chapter.cbz', [9]);
    final result = await publish(tree, MemoryJournal(), [1, 2], 'chapter.cbz');
    expect(result.name, 'chapter (2).cbz');
    expect(tree.bytesOf(old), [9]);
    expect(tree.touchedPreexisting, isEmpty);
  });

  for (final mutation in ['replace', 'hide']) {
    test('fails closed when the provider would $mutation a prior document', () async {
      final tree = FakeTree()..mutateOnCreate = mutation;
      tree.seed('prior', [9]);
      await expectLater(publish(tree, MemoryJournal(), [1]), failsClosed);
      expect(tree.touchedPreexisting, isEmpty);
    });
  }

  test('keeps the journal when cleanup fails', () async {
    final tree = FakeTree()
      ..failWrite = true
      ..failDelete = true;
    final journal = MemoryJournal();
    await expectLater(publish(tree, journal, [1]), failsClosed);
    expect(journal.current, isNotNull);
  });

  test('corrupt readback is detected before rename and the partial removed', () async {
    final tree = FakeTree()..corruptOnClose = true;
    final journal = MemoryJournal();
    await expectLater(publish(tree, journal, [1, 2, 3]), failsClosed);
    expect(tree.renameCount, 0);
    expect(tree.documents, isEmpty);
    expect(journal.current, isNull);
  });

  test('an uncommitted URI deletes the new document before any write', () async {
    final tree = FakeTree();
    final journal = MemoryJournal()..failCreatedUriCommit = true;
    await expectLater(publish(tree, journal, [1]), failsClosed);
    expect(tree.writeCount, 0);
    expect(tree.documents, isEmpty);
    expect(journal.current, isNull);
  });

  for (final changesId in [false, true]) {
    test('recovers a rename committed before a crash (new identity: $changesId)', () async {
      final tree = FakeTree()
        ..renameChangesId = changesId
        ..failAfterRename = true;
      final journal = MemoryJournal();
      // The provider throwing is treated as a refusal, which the listing then disproves.
      await expectLater(publish(tree, journal, [4, 5]), failsClosed);
      expect(journal.current!.state, PublicationState.readyToRename);
      final recovered = await publisher(tree, journal).recover();
      expect(recovered!.name, 'x.cbz');
      expect(journal.current!.state, PublicationState.complete);
    });
  }

  test('rename returning an unexpected name is rejected', () async {
    final tree = FakeTree()..wrongRenameName = 'other.cbz';
    final journal = MemoryJournal();
    await expectLater(publish(tree, journal, [1]), failsClosed);
    expect(journal.current!.state, PublicationState.readyToRename);
  });

  test('recovery claims and removes one new empty pending partial', () async {
    final tree = FakeTree()..seed('.token.partial', []);
    final journal = MemoryJournal()..current = pending();
    await publisher(tree, journal).recover();
    expect(tree.documents, isEmpty);
    expect(journal.current, isNull);
  });

  test('recovery leaves ambiguous, pre-existing and non-empty matches alone', () async {
    final multiple = FakeTree()
      ..seed('.token.partial', [])
      ..seed('.token.partial', []);
    await expectLater(publisher(multiple, MemoryJournal()..current = pending()).recover(), failsClosed);
    expect(multiple.documents, hasLength(2));

    final prior = FakeTree()..seed('.token.partial', []);
    final snapshot = prior.documents;
    await expectLater(publisher(prior, MemoryJournal()..current = pending(snapshot: snapshot)).recover(), failsClosed);
    expect(prior.documents, snapshot);

    final filled = FakeTree()..seed('.token.partial', [4]);
    await expectLater(publisher(filled, MemoryJournal()..current = pending()).recover(), failsClosed);
    expect(filled.documents, hasLength(1));
  });

  test('recovery cleans the owned partial and ignores a same-name document', () async {
    final tree = FakeTree();
    final partial = tree.seed('.token.partial', [7]);
    final collision = tree.seed('x.cbz', [7]);
    final journal = MemoryJournal()
      ..current = pending(state: PublicationState.readyToRename, created: partial, bytes: [7]);
    expect(await publisher(tree, journal).recover(), isNull);
    expect(tree.documents, [collision]);
    expect(journal.current, isNull);
  });

  test('qualification leaves the folder as it was', () async {
    for (final configure in <void Function(FakeTree)>[
      (_) {},
      (tree) => tree.refuseCollisionRename = true,
      (tree) => tree.renameChangesId = true,
    ]) {
      final tree = FakeTree()..seed('prior', [8]);
      configure(tree);
      final before = tree.documents;
      await publisher(tree, MemoryJournal()).qualify();
      expect(tree.documents, before);
      expect(tree.touchedPreexisting, isEmpty);
    }
  });

  test('qualification never deletes a document that already existed', () async {
    final tree = FakeTree()..returnPreexistingOnCreate = true;
    final prior = tree.seed('prior', [8]);
    await expectLater(publisher(tree, MemoryJournal()).qualify(), failsClosed);
    expect(tree.documents, [prior]);
  });

  test('qualification reports failed probe cleanup', () async {
    final tree = FakeTree()..failDelete = true;
    await expectLater(publisher(tree, MemoryJournal()).qualify(), failsClosed);
    expect(tree.documents, hasLength(2));
  });

  test('cancellation stops the copy', () async {
    final tree = FakeTree()..seed('prior', [7]);
    final cancellation = BatchCancellation();
    final bytes = List<int>.filled(100, 1);
    final input = Stream.fromIterable([bytes]).map((chunk) {
      cancellation.cancel(explicit: false);
      return chunk;
    });
    await expectLater(
      SafChapterPublisher(tree, MemoryJournal(), cancellation).publish(input, 'x.cbz', 100, sha(bytes)),
      throwsA(isA<BatchCancelledException>()),
    );
    expect(tree.touchedPreexisting, isEmpty);
  });
}
