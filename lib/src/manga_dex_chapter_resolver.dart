import 'dart:io';

import 'batch_cancellation.dart';
import 'failures.dart';
import 'manga_dex_at_home.dart';
import 'manga_dex_node_scope.dart';
import 'page_transfer.dart';

/// Owns the one manifest refresh and guarantees each transfer generation is complete and isolated.
class MangaDexChapterResolver {
  MangaDexChapterResolver({
    this._pageTransfer = const PageTransfer(),
    MangaDexAtHomeClient? atHome,
    this._reporter = const MangaDexImageReporter(),
  }) : _atHome = atHome ?? MangaDexAtHomeClient();

  final PageTransfer _pageTransfer;
  final MangaDexAtHomeClient _atHome;
  final MangaDexImageReporter _reporter;

  Future<List<File>> download(
    String chapterId,
    Directory parentDirectory,
    BatchCancellation cancellation,
    RetryAfterGate retryAfterGate,
    PageProgress onPageComplete,
  ) async {
    Future<List<File>> transfer(MangaDexImageManifest manifest, {required bool refreshAllowed}) {
      if (manifest.isExpired) {
        throw const MangaDexManifestRefreshRequired('MangaDex image manifest expired before transfer.');
      }
      return _pageTransfer.downloadChapter(
        manifest.imageUrls,
        parentDirectory,
        cancellation,
        retryAfterGate: retryAfterGate,
        onPageComplete: onPageComplete,
        sourceUrl: 'https://mangadex.org/chapter/${manifest.chapterId}',
        urlValidator: manifest.scope.validatePageUrl,
        onAttempt: (attempt) => _reporter.report(manifest.baseUrl, attempt, cancellation),
        refreshNodeOnFailure: refreshAllowed,
      );
    }

    final first = await _atHome.fetch(chapterId, cancellation);
    try {
      return await transfer(first, refreshAllowed: true);
    } on MangaDexManifestRefreshRequired {
      cancellation.throwIfCancelled('MangaDex chapter download cancelled');
    }
    final refreshed = await _atHome.fetch(chapterId, cancellation);
    await onPageComplete(0, refreshed.filenames.length);
    try {
      return await transfer(refreshed, refreshAllowed: false);
    } on MangaDexManifestRefreshRequired catch (failure) {
      cancellation.throwIfCancelled('MangaDex chapter download cancelled');
      throw PermanentBatchFailure('MangaDex node refused chapter after manifest refresh.', failure);
    }
  }
}
