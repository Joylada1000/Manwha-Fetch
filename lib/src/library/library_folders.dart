import '../publication.dart';

/// The renamed folder as returned by the platform.
typedef RenamedFolder = ({String treeUri, String uri, String id, String name});

/// Optional platform capability: creates a child folder inside an existing tree.
abstract interface class LibraryFolderCreator {
  Future<RenamedFolder?> createFolder(String parentTreeUri, String name);
}

/// Optional platform capability: opens a tree folder in the system file UI.
abstract interface class LibraryFolderOpener {
  Future<bool> openFolder(String treeUri);
}

/// Folder primitives needed to rename real folders and replace `cover.jpg`.
///
/// Implementations keep document identity checks in the platform layer; the
/// controller only passes folders previously resolved for the story.
abstract interface class LibraryFolderAccess {
  /// Current root document of [treeUri].
  Future<SafDocument?> root(String treeUri);

  /// Renames the folder that is the root of [treeUri], returning a rebound tree.
  Future<RenamedFolder?> renameRoot(String treeUri, String name);

  /// Direct children of [folderId] under [treeUri].
  Future<List<SafDocument>> list(String treeUri, String folderId);

  /// Creates an empty file under [parentId].
  Future<SafDocument?> create(String treeUri, String parentId, String name, String mimeType);

  /// Replaces [documentUri] with the bytes from a private local [sourcePath].
  Future<void> write(String documentUri, String sourcePath);

  /// Renames a file/folder document and returns its new identity.
  Future<SafDocument?> rename(String documentUri, String name);

  /// Deletes a file document.
  Future<bool> delete(String documentUri);
}
