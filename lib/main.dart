 import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart' hide Row;
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:pdfx/pdfx.dart' as pdfx;
import 'dart:ui' as ui;
import 'package:flutter_image_compress/flutter_image_compress.dart';

Future<Uint8List> _compactFolderPage(Uint8List original) async {
  const maxInputBytes = 8 * 1024 * 1024;
  if (original.length < 3 ||
      original.length > maxInputBytes ||
      original[0] != 0xff ||
      original[1] != 0xd8 ||
      original[2] != 0xff) {
    return original;
  }

  try {
    const maxPixels = 12 * 1000 * 1000;
    final buffer = await ui.ImmutableBuffer.fromUint8List(original);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        if (descriptor.width * descriptor.height > maxPixels) {
          return original;
        }
      } finally {
        descriptor.dispose();
      }
   } finally {
      buffer.dispose();
    }
    final webp = await FlutterImageCompress.compressWithList(
      original,
      minWidth: 4096,
      minHeight: 4096,
      quality: 85,
      format: CompressFormat.webp,
    );
    return webp.isNotEmpty && webp.length < original.length
        ? webp
        : original;
  } on Exception {
    return original;
  }
}
Future<Directory> _ensureLocalCbzDirectory() async {
final appDirectory = await getApplicationSupportDirectory();
final cbzDirectory = Directory(p.join(appDirectory.path, 'cbz'));
await cbzDirectory.create(recursive: true);
return cbzDirectory;
}

Future<File> _writeLocalChapterCbz(
Stream<({Uint8List bytes, String extension})> pages,
) async {
final root = await _ensureLocalCbzDirectory();
final directory = await root.createTemp('chapter-');
final draft = File(p.join(directory.path, 'chapter.partial'));
final encoder = ZipFileEncoder();
final validExtension = RegExp(r'^\.[a-z0-9]{1,8}$');
var pageNumber = 0;

try {
encoder.create(draft.path);
try {
await for (final page in pages) {
final extension = page.extension.toLowerCase();
if (!validExtension.hasMatch(extension) || page.bytes.isEmpty) {
throw const FormatException('Некорректная страница главы');
}

final name = '${(++pageNumber).toString().padLeft(8, '0')}$extension';
encoder.addArchiveFile(
ArchiveFile(name, page.bytes.length, page.bytes)..compress = false,
);
}
} finally {
await encoder.close();
}

if (pageNumber == 0) {
throw const FormatException('В главе нет страниц');
}
final input = InputFileStream(draft.path);
try {
final archive = ZipDecoder().decodeBuffer(input);
if (archive.files.length != pageNumber ||
archive.files.any((entry) => !entry.isFile || entry.size <= 0)) {
throw const FormatException('Не удалось проверить архив главы');
}
} finally {
await input.close();
}
return await draft.rename(p.join(directory.path, 'chapter.cbz'));
} catch (_) {
await directory.delete(recursive: true);
rethrow;
}
}
Future<Uint8List> _readLocalCbzPage(
String archivePath,
String entryName,
) async {
final input = InputFileStream(archivePath);
try {
final archive = ZipDecoder().decodeBuffer(input);
for (final entry in archive.files) {
if (entry.isFile && entry.name == entryName) {
final content = entry.content;
if (content is! List<int> || content.isEmpty) {
throw FormatException('Пустая или нечитаемая страница: $entryName');
}
return content is Uint8List ? content : Uint8List.fromList(content);
}
}
throw FormatException('Страница не найдена в CBZ: $entryName');
} finally {
await input.close();
}
}
Database openDb(String path) {
final d = sqlite3.open(path);

d.execute('''
CREATE TABLE IF NOT EXISTS pages(
h TEXT PRIMARY KEY,
data BLOB NOT NULL,
packed INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS titles(
id TEXT PRIMARY KEY,
meta TEXT NOT NULL,
chapters TEXT NOT NULL,
pos INTEGER NOT NULL DEFAULT 0,
started INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS cbz_pages(
h TEXT NOT NULL,
archive_path TEXT NOT NULL,
entry_name TEXT NOT NULL,
PRIMARY KEY (archive_path, entry_name)
);
CREATE INDEX IF NOT EXISTS cbz_pages_by_hash
ON cbz_pages(h);
''');

d.execute('''
CREATE TABLE IF NOT EXISTS title_links (
source_id TEXT NOT NULL,
target_id TEXT NOT NULL,
kind TEXT NOT NULL CHECK (
kind IN ('prequel', 'sequel', 'spin_off', 'alternate', 'other')
),
PRIMARY KEY (source_id, target_id),
CHECK (source_id <> target_id)
);
''');

final columns = d.select('PRAGMA table_info(titles)');
if (!columns.any((column) => column['name'] == 'started')) {
d.execute('BEGIN');
try {
d.execute(
'ALTER TABLE titles ADD COLUMN started INTEGER NOT NULL DEFAULT 0',
);
d.execute('UPDATE titles SET started = 1 WHERE pos > 0');
d.execute('COMMIT');
} catch (_) {
d.execute('ROLLBACK');
rethrow;
}
}
return d;
}
void saveTitleLink(
Database d,
String sourceId,
String targetId,
String kind,
) {
if (sourceId == targetId) {
throw ArgumentError('Нельзя связать тайтл с самим собой');
}

tx(d, () {
// Если связь уже была записана в обратном направлении,
// заменяем её, а не создаём вторую.
d.execute(
'DELETE FROM title_links WHERE source_id = ? AND target_id = ?',
[targetId, sourceId],
);
d.execute(
'''
INSERT INTO title_links (source_id, target_id, kind)
VALUES (?, ?, ?)
ON CONFLICT(source_id, target_id) DO UPDATE SET kind = excluded.kind
''',
[sourceId, targetId, kind],
);
});
}

List<Map<String, String>> readTitleLinks(Database d, String titleId) {
final rows = d.select(
'''
SELECT target_id AS title_id, kind
FROM title_links
WHERE source_id = ?
UNION ALL
SELECT source_id AS title_id,
CASE kind
WHEN 'prequel' THEN 'sequel'
WHEN 'sequel' THEN 'prequel'
ELSE kind
END AS kind
FROM title_links
WHERE target_id = ?
ORDER BY title_id
''',
[titleId, titleId],
);

return rows.map((row) => <String, String>{
'titleId': row['title_id'] as String,
'kind': row['kind'] as String,
}).toList();
}

void deleteTitleLink(Database d, String firstId, String secondId) {
d.execute(
'''
DELETE FROM title_links
WHERE (source_id = ? AND target_id = ?)
OR (source_id = ? AND target_id = ?)
''',
[firstId, secondId, secondId, firstId],
);
}
String key(List<List<String>> groups)=>sha256.convert(utf8.encode(jsonEncode(groups))).toString();
String natural(String s)=>s.toLowerCase().replaceAllMapped(RegExp(r'\d+'),(m)=>m[0]!.padLeft(20,'0'));
void tx(Database d, void Function() action){d.execute('BEGIN');try{action();d.execute('COMMIT');}catch(_){d.execute('ROLLBACK');rethrow;}}
class _ImportName {
const _ImportName(this.title, {this.volume, this.chapter, this.candidate});

final String title;
final int? volume;
final num? chapter;
final num? candidate;
}

_ImportName _parseImportName(String fileName) {
  final stem = p.basenameWithoutExtension(fileName).trim();
  final markers = RegExp(
       r'(?:^|[\s._-]+)(том|vol(?:ume)?|глава|ch(?:apter)?)[\s._-]*(\d+(?:[.,]\d+)?)(?=$|[\s._-])',
       caseSensitive: false,
       );
       int? volume;
       num? chapter;

  final withoutMarkers = stem.replaceAllMapped(markers, (match) {
  final label = match.group(1)!.toLowerCase();
  final rawNumber = match.group(2)!;
  if (label == 'том' || label.startsWith('vol')) {
      volume = int.tryParse(rawNumber);
  } else {
      chapter = num.tryParse(rawNumber.replaceAll(',', '.'));
  }
  return ' ';
  });
  final explicitTitle = withoutMarkers
      .replaceAll(RegExp(r'^[\s._-]+|[\s._-]+$'), '')
      .replaceAll(RegExp(r'\s+'), ' ');
  if (volume != null || chapter != null) {
    return _ImportName(
      explicitTitle.isEmpty ? stem : explicitTitle,
      volume: volume,
      chapter: chapter,
    );
  }

final suffix = RegExp(r'\d+(?:[.,]\d+)?$').firstMatch(stem);
if (suffix != null) {
final title = stem
.substring(0, suffix.start)
.replaceFirst(RegExp(r'[\s._-]+$'), '')
.trim();
final candidate = num.tryParse(suffix.group(0)!.replaceAll(',', '.'));

if (title.isNotEmpty && candidate != null) {
return _ImportName(title, candidate: candidate);
}
}
  return _ImportName(stem);
}

Future<int> countNestedCbz(String source) {
return Isolate.run(() {
final stream = InputFileStream(source);
try {
final archive = ZipDecoder().decodeBuffer(stream);
return archive.files.where((entry) {
if (!entry.isFile) return false;
final parts = entry.name.replaceAll('\\', '/').split('/');
if (parts.any((part) =>
part.isEmpty || part.startsWith('.') || part == '__MACOSX')) {
return false;
}
    final extension = p.extension(parts.last).toLowerCase();
    return extension == '.cbz' || extension == '.zip';
}).length;
} finally {
stream.close();
}
});
}
Future<String?> runZipImport(
String dbPath,
String source,
bool mode, [
bool? nestedAsSeparateTitles,
String? targetTitleId,
String? importTitle,
String? importChapter,
]) async {

final token = RootIsolateToken.instance!;
return Isolate.run(() {
BackgroundIsolateBinaryMessenger.ensureInitialized(token);
return importZip(
dbPath,
source,
targetTitleId == null && importTitle == null ? mode : false,
targetTitleId == null && importTitle == null
? nestedAsSeparateTitles
: false,
targetTitleId,
importTitle,
importChapter,
);
});
}
Future<String?> importZip(
  String db,
  String file,
  bool split, [
  bool? nestedAsSeparateTitles,
  String? targetTitleId,
  String? importTitle,
  String? importChapter,
]) async {
    final nestedTempDirs = <Directory>[];
    final nestedStreams = <InputFileStream>[];
  final stream=InputFileStream(file);
  final d=openDb(db);
  try{
    final archive=ZipDecoder().decodeBuffer(stream);
    final nestedCbz = archive.files.where((entry) {
if (!entry.isFile) return false;
final parts = entry.name.replaceAll('\\', '/').split('/');
if (parts.any((part) =>
part.isEmpty || part.startsWith('.') || part == '__MACOSX')) {
return false;
}
final extension = p.extension(parts.last).toLowerCase();
return extension == '.cbz' || extension == '.zip';
}).toList();
    final map=<String,Map<String,List<ArchiveFile>>>{};
    for(final e in archive.files){
      if(!e.isFile || !RegExp(r'\.(jpe?g|png|webp|gif|bmp)$',caseSensitive:false).hasMatch(e.name))continue;
      final parts=e.name.replaceAll('\\','/').split('/');
      if(parts.any((s)=>s.isEmpty||s.startsWith('.')||s=='__MACOSX'))continue;
      final title = importTitle ?? (split && parts.length > 1 ? parts.first : p.basenameWithoutExtension(file));
      final dirs = parts.sublist(split && parts.length > 1 ? 1 : 0, parts.length - 1);
      final chapter = importChapter ?? (dirs.isEmpty ? 'Глава 1' : dirs.join(' / '));
      (map.putIfAbsent(title,()=>{}).putIfAbsent(chapter,()=>[])).add(e);
    }
      for (final cbz in nestedCbz) {
    final cbzName = p.basenameWithoutExtension(cbz.name.replaceAll('\\', '/'));
    final separate = nestedAsSeparateTitles ?? (nestedCbz.length == 1);
    final title = importTitle ?? (separate ? cbzName : p.basenameWithoutExtension(file));
    final chapter = importChapter ?? (separate ? 'Глава 1' : cbzName);

    final dir = Directory.systemTemp.createTempSync('mangashelf_cbz_');
    nestedTempDirs.add(dir);
    final tempPath = p.join(dir.path, 'nested.cbz');
    final output = OutputFileStream(tempPath);
    try {
      cbz.writeContent(output);
    } finally {
      output.close();
    }

    final input = InputFileStream(tempPath);
    nestedStreams.add(input);
    final inner = ZipDecoder().decodeBuffer(input);
    for (final page in inner.files) {
      if (!page.isFile ||
          !RegExp(r'\.(jpe?g|png|webp|gif|bmp)$', caseSensitive: false)
              .hasMatch(page.name)) continue;
      final parts = page.name.replaceAll('\\', '/').split('/');
      if (parts.any((s) =>
          s.isEmpty || s.startsWith('.') || s == '__MACOSX')) continue;

      final chapters = map.putIfAbsent(title, () => {});
      final pageChapter = importChapter ??
           (parts.length > 1
           ? parts.sublist(0, parts.length - 1).join(' / ')
           : chapter);
           chapters.putIfAbsent(pageChapter, () => []).add(page);
      }
      }
    if(map.isEmpty)throw FormatException('В архиве нет поддерживаемых изображений');
    String? importedTitleId;
    for(final title in map.keys){
      final chapters=map[title]!;
      final names=chapters.keys.toList()..sort((a,b)=>natural(a).compareTo(natural(b)));
final groups = <List<String>>[];
final archives = <File>[];
final pageRows = <({String hash, String archivePath, String entryName})>[];
var committed = false;

try {
for (final name in names) {
final files = chapters[name]!
..sort((a, b) => natural(a.name).compareTo(natural(b.name)));
final hashes = <String>[];
final entryNames = <String>[];

Stream<({Uint8List bytes, String extension})> chapterPages() async* {
for (final entry in files) {
if (entry.size > 64 * 1024 * 1024) {
throw FormatException('Страница больше 64 МиБ: ${entry.name}');
}
final raw = entry.content as List<int>;
if (raw.length != entry.size) {
throw const FormatException('Неверный размер страницы');
}
final bytes = raw is Uint8List ? raw : Uint8List.fromList(raw);
final extension = p.extension(entry.name).toLowerCase();
hashes.add(sha256.convert(bytes).toString());
final number = hashes.length.toString().padLeft(8, '0');
entryNames.add('$number$extension');
yield (bytes: bytes, extension: extension);
}
}

final archive = await _writeLocalChapterCbz(chapterPages());
archives.add(archive);
groups.add(hashes);
for (var i = 0; i < hashes.length; i++) {
pageRows.add((
hash: hashes[i],
archivePath: archive.path,
entryName: entryNames[i],
));
}
}

tx(d, () {
for (final row in pageRows) {
d.execute(
'INSERT INTO cbz_pages (h, archive_path, entry_name) VALUES (?, ?, ?)',
[row.hash, row.archivePath, row.entryName],
);
}

final importedChapters = [
for (var i = 0; i < names.length; i++)
{'name': names[i], 'pages': groups[i]},
];

if (targetTitleId == null) {
final id = key(groups);
d.execute(
'INSERT OR IGNORE INTO titles (id, meta, chapters, pos) VALUES (?, ?, ?, 0)',
[id, jsonEncode({'Название': title}), jsonEncode(importedChapters)],
);
if (map.length == 1) importedTitleId = id;
} else {
final rows = d.select(
'SELECT meta, chapters FROM titles WHERE id = ?',
[targetTitleId],
);
if (rows.isEmpty) {
throw StateError('Тайтл не найден');
}
final meta = jsonDecode(rows.first['meta'] as String) as Map;
if (meta['pdfFile'] != null) {
throw StateError('К PDF-тайтлу нельзя добавить главы из архива');
}
final existing = jsonDecode(rows.first['chapters'] as String) as List;
final seen = <String>{
for (final chapter in existing) jsonEncode(chapter['pages']),
};
final newChapters = importedChapters
.where((chapter) => seen.add(jsonEncode(chapter['pages'])))
.toList();
if (newChapters.isEmpty) {
throw const FormatException('Эти главы уже есть в тайтле');
}
d.execute(
'UPDATE titles SET chapters = ? WHERE id = ?',
[jsonEncode([...existing, ...newChapters]), targetTitleId],
);
}
});
      committed = true;
      } finally {
        if (!committed) {
          for (final archive in archives) {
            try {
              await archive.parent.delete(recursive: true);
            } on FileSystemException {
              // Не подменяем исходную ошибку импорта ошибкой очистки.
            }
          }
        }
      }
    }
    return targetTitleId ?? importedTitleId;
    } finally {
    try {
      d.dispose();
    } finally {
      try {
        stream.close();
      } finally {
        for (final input in nestedStreams) {
          try {
            input.close();
          } on FileSystemException {
            // Продолжаем очистку остальных файлов.
          }
        }
        for (final dir in nestedTempDirs) {
          try {
            dir.deleteSync(recursive: true);
          } on FileSystemException {
            // Ошибка очистки не должна скрывать ошибку импорта.
          }
        }
      }
    }
  }
}
String merge(String db, String from, bool update) {
final d = openDb(db);
var addedTitles = 0;
var addedChapters = 0;
var skippedChapters = 0;
var skippedTitles = 0;

String titleKey(Map meta) => (meta['Название'] ?? '')
.toString()
.trim()
.replaceAll(RegExp(r'\s+'), ' ')
.toLowerCase();

List<dynamic> chaptersOf(Object? value) =>
jsonDecode(value as String) as List<dynamic>;

String chapterKey(dynamic chapter) => jsonEncode(chapter['pages']);

try {
d.execute('ATTACH DATABASE ? AS incoming', [from]);
tx(d, () {
d.execute(
'INSERT OR IGNORE INTO main.pages (h, data, packed) '
'SELECT h, data, packed FROM incoming.pages',
);

for (final row in d.select(
'SELECT id, meta, chapters, pos FROM incoming.titles ORDER BY id',
)) {
 
final id = row['id'] as String;
final meta = jsonDecode(row['meta'] as String) as Map;
final incomingChapters = chaptersOf(row['chapters']);

// PDF не хранится в таблице pages.
if (meta['pdfFile'] != null) {
skippedTitles++;
continue;
}

final exact = d.select(
'SELECT id, meta, chapters FROM main.titles WHERE id = ?',
[id],
);
final name = titleKey(meta);
final matches = exact.isNotEmpty || name.isEmpty
? exact.toList()
: d
.select('SELECT id, meta, chapters FROM main.titles')
.where((local) {
final localMeta =
jsonDecode(local['meta'] as String) as Map;
return localMeta['pdfFile'] == null &&
titleKey(localMeta) == name;
})
.toList();

if (matches.length > 1) {
skippedTitles++;
continue;
}

if (matches.isEmpty) {
d.execute(
'INSERT INTO main.titles (id, meta, chapters, pos, started) '
'VALUES (?, ?, ?, ?, ?)',
[
id,
row['meta'],
row['chapters'],
row['pos'],
(row['pos'] as int) > 0 ? 1 : 0,
],
);
addedTitles++;
addedChapters += incomingChapters.length;
continue;
}

final local = matches.single;
final localMeta = jsonDecode(local['meta'] as String) as Map;
if (localMeta['pdfFile'] != null) {
skippedTitles++;
continue;
}

final existing = chaptersOf(local['chapters']);
final seen = existing.map(chapterKey).toSet();
final fresh = incomingChapters
.where((chapter) => seen.add(chapterKey(chapter)))
.toList();

addedChapters += fresh.length;
skippedChapters += incomingChapters.length - fresh.length;

if (fresh.isNotEmpty) {
d.execute(
'UPDATE main.titles SET chapters = ? WHERE id = ?',
[jsonEncode([...existing, ...fresh]), local['id']],
);
}
if (update) {
d.execute(
'UPDATE main.titles SET meta = ? WHERE id = ?',
[row['meta'], local['id']],
);
}
}
});
} finally {
d.dispose();
}

return 'Добавлено тайтлов: $addedTitles, глав: $addedChapters. '
'Пропущено тайтлов: $skippedTitles, повторных глав: $skippedChapters.';
}
Future<void> recoverPendingPdfImports(String dbPath) async {
final dir = Directory(p.join(p.dirname(dbPath), 'pdf'));
if (!await dir.exists()) return;

final entries = await dir.list(followLinks: false).toList();
final markerName = RegExp(r'^(pdf-[0-9]+)\.pending$');
final db = openDb(dbPath);

try {
for (final entry in entries) {
if (entry is! File) continue;
final match = markerName.firstMatch(p.basename(entry.path));
if (match == null) continue;

final id = match.group(1)!;
final saved = db.select('SELECT 1 FROM titles WHERE id = ?', [id]);
try {
if (saved.isEmpty) {
final copyName = RegExp(
'^${RegExp.escape(id)}(?:-[1-9][0-9]*)?\\.pdf\$',
);
for (final copy in entries) {
if (copy is File && copyName.hasMatch(p.basename(copy.path))) {
await copy.delete();
}
}
}
await entry.delete();
} on FileSystemException {
// Не удаляем маркер, если очистка копий не завершилась.
}
}
} finally {
db.dispose();
}
}

class _RestoreZipOutput extends OutputFileStream {
_RestoreZipOutput(String path, this.maxBytes)
: super.withFileHandle(
FileHandle(path, openMode: AbstractFileOpenMode.write),
);

final int maxBytes;

void _check(int count) {
if (count < 0 || count > maxBytes - length) {
throw const FormatException('Файл распаковывается сверх размера, указанного в ZIP');
}
}

@override
void writeByte(int value) {
_check(1);
super.writeByte(value);
}

@override
void writeBytes(List<int> bytes, [int? len]) {
_check(len ?? bytes.length);
super.writeBytes(bytes, len);
}

@override
void writeInputStream(InputStreamBase stream) {
_check(stream.length);
super.writeInputStream(stream);
}
}
// При успехе вызывающий код получает временную папку и отвечает за её удаление.
Future<Directory> stageZipRestore(String zipPath) async {
final temp = await (await getTemporaryDirectory())
.createTemp('tdv-restore-');

try {
final input = InputFileStream(zipPath);
try {
final archive = ZipDecoder().decodeBuffer(input);
final seen = <String>{};
var hasDatabase = false;

const maxEntries = 10000;
if (archive.files.length > maxEntries) {
throw const FormatException('В ZIP-копии слишком много записей');
}
for (final entry in archive.files) {
final name = entry.name.endsWith('/')
? entry.name.substring(0, entry.name.length - 1)
: entry.name;
final parts = name.split('/');

if (entry.isSymbolicLink ||
name.contains('\\') ||
name.contains(':') ||
name.contains('\u0000') ||
parts.any((part) => part.isEmpty || part == '.' || part == '..')) {
throw const FormatException('Недопустимый путь в ZIP-копии');
}

final isDatabase = name == 'MangaShelf.library' && entry.isFile;
final isPdfTree = parts.first == 'pdf' &&
(!entry.isFile || parts.length > 1);
if ((!isDatabase && !isPdfTree) || !seen.add(name)) {
throw FormatException('Лишняя или повторная запись в ZIP: $name');
}

final target = p.joinAll([temp.path, ...parts]);
if (!entry.isFile) {
await Directory(target).create(recursive: true);
continue;
}

await File(target).parent.create(recursive: true);
final output = _RestoreZipOutput(target, entry.size);
try {
entry.writeContent(output);
if (output.length != entry.size) {
throw FormatException('Размер файла не совпадает с указанным в ZIP: $name');
}
} finally {
await output.close();
}
if (isDatabase) hasDatabase = true;
}

if (!hasDatabase) {
throw const FormatException('В ZIP нет файла MangaShelf.library');
}
} finally {
input.close();
}

final db = sqlite3.open(
p.join(temp.path, 'MangaShelf.library'),
mode: OpenMode.readOnly,
);
try {
final check = db.select('PRAGMA quick_check');
if (check.length != 1 || check.single['quick_check'] != 'ok') {
throw const FormatException('База из ZIP не прошла проверку SQLite');
}

final tables = db.select(
"SELECT name FROM sqlite_master WHERE type = 'table' "
"AND name IN ('pages', 'titles', 'title_links')",
);
if (tables.length != 3) {
throw const FormatException('В базе из ZIP нет таблиц библиотеки');
}
} finally {
db.dispose();
}

return temp;
} catch (_) {
await temp.delete(recursive: true);
rethrow;
}
}
void main() async {
 WidgetsFlutterBinding.ensureInitialized();
 final exe=File(Platform.resolvedExecutable).parent;
 final dir=Platform.isWindows&&File(p.join(exe.path,'portable.flag')).existsSync()?exe:await getApplicationSupportDirectory();
 await dir.create(recursive:true);
 final path=p.join(dir.path,'MangaShelf.library');
 try {
 await recoverPendingPdfImports(path);
 } catch (error) {
 debugPrint('Не удалось завершить очистку после импорта PDF: $error');
 }
 runApp(MaterialApp(debugShowCheckedModeBanner:false,theme:ThemeData.dark(useMaterial3:true).copyWith(colorScheme:ColorScheme.fromSeed(seedColor:Colors.deepOrange,brightness:Brightness.dark)),home:Shelf(path)));
}
Uint8List pixels(Database d,String hash){
 final row=d.select('SELECT data,packed FROM pages WHERE h=?',[hash]).first;
 final b=row['data'] as Uint8List;
 return row['packed']==0?b:Uint8List.fromList(zlib.decode(b));
}
Future<Uint8List> _loadPageBytes(Database d, String hash) async {
final rows = d.select(
'SELECT data, packed FROM pages WHERE h = ?',
[hash],
);
if (rows.isNotEmpty) {
final row = rows.first;
final bytes = row['data'] as Uint8List;
return row['packed'] == 0
? bytes
: Uint8List.fromList(zlib.decode(bytes));
}

final locations = d.select(
'SELECT archive_path, entry_name FROM cbz_pages '
'WHERE h = ? ORDER BY archive_path, entry_name',
[hash],
);
for (final location in locations) {
try {
final bytes = await _readLocalCbzPage(
location['archive_path'] as String,
location['entry_name'] as String,
);
if (sha256.convert(bytes).toString() == hash) return bytes;
} on FileSystemException {
// Архив недоступен — пробуем следующую копию.
} on FormatException {
// Запись не читается — пробуем следующую копию.
}
}

throw const FormatException('Страница не найдена или повреждена');
}
Future<void> _materializeBackupPages(String snapshot) async {
final backupDb = openDb(snapshot);
try {
final missing = backupDb.select(
'SELECT DISTINCT c.h FROM cbz_pages AS c '
'WHERE NOT EXISTS (SELECT 1 FROM pages AS p WHERE p.h = c.h) '
'ORDER BY c.h',
);

backupDb.execute('BEGIN');
try {
for (final row in missing) {
final hash = row['h'] as String;
final bytes = await _loadPageBytes(backupDb, hash);
backupDb.execute(
'INSERT INTO pages (h, data, packed) VALUES (?, ?, 0)',
[hash, bytes],
);
}

backupDb.execute('DELETE FROM cbz_pages');
backupDb.execute('COMMIT');
} catch (_) {
backupDb.execute('ROLLBACK');
rethrow;
}
} finally {
backupDb.dispose();
}
}
class _PageCover extends StatefulWidget {
const _PageCover({
required this.db,
required this.hash,
required this.cacheWidth,
});

final Database db;
final String hash;
final int cacheWidth;

@override
State<_PageCover> createState() => _PageCoverState();
}

class _PageCoverState extends State<_PageCover> {
late Future<Uint8List> _bytes;

@override
void initState() {
super.initState();
_bytes = _loadPageBytes(widget.db, widget.hash);
}

@override
void didUpdateWidget(covariant _PageCover oldWidget) {
super.didUpdateWidget(oldWidget);
if (oldWidget.db != widget.db || oldWidget.hash != widget.hash) {
_bytes = _loadPageBytes(widget.db, widget.hash);
}
}

@override
Widget build(BuildContext context) {
const fallback = Center(child: Icon(Icons.broken_image_outlined));
return FutureBuilder<Uint8List>(
future: _bytes,
builder: (_, snapshot) {
if (snapshot.connectionState != ConnectionState.done) {
return const Center(child: Icon(Icons.menu_book));
}
final bytes = snapshot.data;
if (bytes == null) return fallback;
return Image.memory(
bytes,
fit: BoxFit.cover,
cacheWidth: widget.cacheWidth,
errorBuilder: (_, __, ___) => fallback,
);
},
);
}
}

Widget _titleCover(Database db, List chapters, {required int cacheWidth}) {
for (final chapter in chapters) {
if (chapter is! Map) continue;
final pages = chapter['pages'];
if (pages is! List || pages.isEmpty) continue;
final hash = pages.first;
if (hash is! String || hash.isEmpty) continue;
return _PageCover(db: db, hash: hash, cacheWidth: cacheWidth);
}
return const Center(child: Icon(Icons.menu_book, size: 36));
}
class Shelf extends StatefulWidget {final String path; const Shelf(this.path,{super.key}); @override State<Shelf> createState()=>_Shelf();}
class _Shelf extends State<Shelf>{ 
// 0 — скрыт, 1 — свёрнут, 2 — развёрнут.
int _bannerMode = 2;
 late final Database d=openDb(widget.path);
 bool busy=false, split=false, update=false, tags=false;
 String? _archiveImportStatus;
 String q='';
  String selectedGenre = '';
  String selectedTag = '';

Set<String> tagsOf(Map meta) {
return (meta['Теги']?.toString() ?? '')
.split(RegExp(r'[,;\n]+'))
.map((value) => value.trim().toLowerCase())
.where((value) => value.isNotEmpty)
.toSet();
}

Set<String> genresOf(Map meta) {
return (meta['Жанры']?.toString() ?? '')
.split(RegExp(r'[,;\n]+'))
.map((value) => value.trim().toLowerCase())
.where((value) => value.isNotEmpty)
.toSet();
}
 @override void dispose(){d.dispose();super.dispose();}
 Future<void> job(Future<void> Function() action)async{
  setState(()=>busy=true);
  try{await action();}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('$e')));}
  finally {
  if (mounted) {
    setState(() {
    busy = false;
    _archiveImportStatus = null;
    });
   }
  }
 }
 Future<void> previewFolderImport() async {
final rootPath = await FilePicker.platform.getDirectoryPath(
dialogTitle: 'Выберите корневую папку библиотеки',
);
if (rootPath == null || !mounted) return;

setState(() {
_archiveImportStatus = 'Поиск папок с тайтлами…';
});

const pageExtensions = {
'.jpg', '.jpeg', '.png', '.webp', '.gif',
'.pdf', '.cbz', '.zip',
};
final candidates = <({String path, String title, String? tag})>[];

Future<bool> hasDirectPages(Directory directory) async {
await for (final entry in directory.list(followLinks: false)) {
if (entry is File &&
pageExtensions.contains(p.extension(entry.path).toLowerCase())) {
return true;
}
}
return false;
}

await for (final folder in Directory(rootPath).list(followLinks: false)) {
if (!mounted) return;
if (folder is! Directory) continue;

final name = p.basename(folder.path);
if (await hasDirectPages(folder)) {
candidates.add((path: folder.path, title: name, tag: null));
continue;
}

await for (final child in folder.list(followLinks: false)) {
if (!mounted) return;
if (child is Directory && await hasDirectPages(child)) {
candidates.add((
path: child.path,
title: p.basename(child.path),
tag: name,
));
}
}
}

if (!mounted) return;
candidates.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
const imageExtensions = {'.jpg', '.jpeg', '.png', '.webp', '.gif'};
final pdfsByFolder = <String, List<File>>{};
final imagesByFolder = <String, List<File>>{};

int compareFiles(File a, File b) =>
natural(p.basename(a.path)).compareTo(natural(p.basename(b.path)));

var scannedFolders = 0;
var foundFiles = 0;
setState(() {
_archiveImportStatus =
'Найдено папок: ${candidates.length}. Поиск изображений и PDF…';
});
for (final item in candidates) {
final pdfs = <File>[];
final images = <File>[];

await for (final entry in Directory(item.path).list(followLinks: false)) {
if (!mounted) return;
if (entry is! File) continue;

final extension = p.extension(entry.path).toLowerCase();
if (extension == '.pdf') {
pdfs.add(entry);
} else if (imageExtensions.contains(extension)) {
images.add(entry);
}
}

pdfs.sort(compareFiles);
images.sort(compareFiles);
pdfsByFolder[item.path] = pdfs;
imagesByFolder[item.path] = images;

scannedFolders++;
foundFiles += pdfs.length + images.length;
if (!mounted) return;
setState(() {
_archiveImportStatus =
'Сканирование: папок проверено $scannedFolders из ${candidates.length}'
' · файлов найдено $foundFiles';
});
}
if (!mounted) return;
    final shouldImport = await showDialog<String>(
context: context,
builder: (dialogContext) => AlertDialog(
title: Text('Найдено тайтлов: ${candidates.length}'),
content: SizedBox(
width: 420,
height: 320,
child: candidates.isEmpty
? const Text('Не найдены папки с файлами поддерживаемых форматов.')
: ListView.builder(
itemCount: candidates.length,
itemBuilder: (_, index) {
final item = candidates[index];
final pdfCount = pdfsByFolder[item.path]?.length ?? 0;
final imageCount = imagesByFolder[item.path]?.length ?? 0;

return ListTile(
title: Text(item.title),
subtitle: Text(
'${item.tag ?? 'Без тега'}'
'${imageCount > 0 ? ' · Страниц: $imageCount' : ''}'
'${pdfCount > 0 && imageCount == 0 ? ' · PDF-глав: $pdfCount' : ''}'
'${pdfCount > 0 && imageCount > 0 ? ' · PDF будут пропущены' : ''}'
'${pdfCount == 0 && imageCount == 0 ? ' · Нет PDF или изображений' : ''}',
),
);
},
),
),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Закрыть'),
          ),
          if (imagesByFolder.values.any((files) => files.isNotEmpty))
            OutlinedButton(
              onPressed: () => Navigator.of(dialogContext).pop('compact'),
              child: const Text('Компактный'),
            ),
          FilledButton(
            onPressed: pdfsByFolder.values.any((files) => files.isNotEmpty) ||
                    imagesByFolder.values.any((files) => files.isNotEmpty)
                ? () => Navigator.of(dialogContext).pop('original')
                : null,
            child: const Text('Импортировать'),
          ),
        ],
),
);

    if (!mounted || shouldImport == null) return;

final failures = <String>[];
var imported = 0;
final ready = candidates.where((item) {
return (imagesByFolder[item.path]?.isNotEmpty ?? false) ||
(pdfsByFolder[item.path]?.isNotEmpty ?? false);
}).toList();

setState(() {
_archiveImportStatus = 'Подсчёт файлов и объёма перед импортом…';
});
var filesTotal = 0;
var bytesTotal = 0;
var sizeIncomplete = false;

for (final item in ready) {
final images = imagesByFolder[item.path] ?? const <File>[];
final files = images.isNotEmpty
? images
: (pdfsByFolder[item.path] ?? const <File>[]);

filesTotal += files.length;
for (final file in files) {
try {
bytesTotal += await file.length();
} on FileSystemException {
sizeIncomplete = true;
}
if (!mounted) return;
}
}

if (!mounted) return;
setState(() {
_stopFolderImportRequested = false;
_folderImportTotal = ready.length;
_folderImportDone = 0;
_folderImportTitle = '';
_folderFilesTotal = filesTotal;
_folderFilesDone = 0;
_folderBytesTotal = bytesTotal;
_folderBytesDone = 0;
_folderSizeIncomplete = sizeIncomplete;
});

try {
for (final item in ready) {
if (!mounted) return;
if (_stopFolderImportRequested) break;
setState(() => _folderImportTitle = 'Тайтл: ${item.title}');

final images = imagesByFolder[item.path] ?? const <File>[];
final pdfs = pdfsByFolder[item.path] ?? const <File>[];

try {
if (images.isNotEmpty) {
            await importImageFolder(
              item.title,
              item.tag,
              images,
              compact: shouldImport == 'compact',
            );
} else {
await importPdfChapters(item.title, item.tag, pdfs);
}
imported++;
} catch (error) {
if (identical(error, _folderImportCancelled)) break;
failures.add('${item.title}: $error');
}

if (!mounted) return;
setState(() => _folderImportDone++);
}
} finally {
if (mounted) {
setState(() {
_folderImportTotal = 0;
_folderImportDone = 0;
_folderImportTitle = '';
});
}
}

if (!mounted) return;
if (failures.isNotEmpty) {
final prefix = _stopFolderImportRequested ? 'Импорт остановлен. ' : '';
throw StateError(
'${prefix}Импортировано тайтлов: $imported. Ошибок: ${failures.length}.\n'
'${failures.join('\n')}',
);
}

ScaffoldMessenger.of(context).showSnackBar(
SnackBar(
content: Text(
_stopFolderImportRequested
? 'Импорт остановлен. Импортировано тайтлов: $imported'
: 'Импортировано тайтлов: $imported',
),
),
);
}
int _folderImportTotal = 0;
int _folderImportDone = 0;
String _folderImportTitle = '';
bool _stopFolderImportRequested = false;
final Object _folderImportCancelled = Object();
int _folderFilesTotal = 0;
int _folderFilesDone = 0;
int _folderBytesTotal = 0;
int _folderBytesDone = 0;
bool _folderSizeIncomplete = false;
void _checkFolderImportCancelled() {
if (_stopFolderImportRequested) {
throw _folderImportCancelled;
}
}

void _recordFolderFile(int bytes) {
if (!mounted || _folderImportTotal == 0) return;
setState(() {
_folderFilesDone++;
_folderBytesDone += bytes;
});
}
Future<void> importImageFolder(
String title,
String? tag,
    List<File> files, {
    bool compact = false,
  }) async {
final hashes = <String>[];
final importDb = sqlite3.open(widget.path);
try {
importDb.execute('BEGIN');
for (final file in files) {
_checkFolderImportCancelled();
const maxPageBytes = 64 * 1024 * 1024;
final pageName = p.basename(file.path);
final input = await file.open();
late final Uint8List bytes;
try {
final size = await input.length();
if (size > maxPageBytes) {
throw FormatException('Страница больше 64 МиБ: $pageName');
}

bytes = Uint8List(size);
var offset = 0;
while (offset < size) {
_checkFolderImportCancelled();
final remaining = size - offset;
final end = offset + (remaining > 65536 ? 65536 : remaining);
final count = await input.readInto(bytes, offset, end);
if (count == 0) {
throw FormatException('Файл изменился при чтении: $pageName');
}
offset += count;
}

if (await input.readByte() != -1) {
throw FormatException('Файл изменился при чтении: $pageName');
}
_checkFolderImportCancelled();
} finally {
await input.close();
}
        final storedBytes = compact ? await _compactFolderPage(bytes) : bytes;
        _checkFolderImportCancelled();
        final hash = sha256.convert(storedBytes).toString();
        hashes.add(hash);

    if (importDb.select('SELECT 1 FROM pages WHERE h = ?', [hash]).isEmpty) {
          importDb.execute(
            'INSERT INTO pages (h, data, packed) VALUES (?, ?, 0)',
            [hash, storedBytes],
           );
        }
        _recordFolderFile(bytes.length);
}

_checkFolderImportCancelled();
final id = 'images-${DateTime.now().microsecondsSinceEpoch}';
importDb.execute(
'INSERT INTO titles (id, meta, chapters, pos) VALUES (?, ?, ?, 0)',
[
id,
jsonEncode({
'Название': title,
if (tag != null && tag.isNotEmpty) 'Теги': tag,
}),
jsonEncode([
{'name': title, 'pages': hashes},
]),
],
);
importDb.execute('COMMIT');
} finally {
importDb.dispose();
}
}
Future<void> importPdfChapters(
String title,
String? tag,
List<File> files,
) async {
if (files.isEmpty) return;

final dir = Directory(p.join(p.dirname(widget.path), 'pdf'));
await dir.create(recursive: true);

final id = 'pdf-${DateTime.now().microsecondsSinceEpoch}';
final pendingMarker = File(p.join(dir.path, '$id.pending'));
await pendingMarker.writeAsString(id, flush: true);

Future<void> clearPendingMarker() async {
try {
await pendingMarker.delete();
} on FileSystemException {
// Если удалить маркер не удалось, его обработаем при следующем запуске.
}
}

final names = <String>[];
final targets = <File>[];
final chapterNames = <String, String>{};

try {
for (var i = 0; i < files.length; i++) {
 _checkFolderImportCancelled();
final source = files[i];
final name = '$id-${i + 1}.pdf';
final target = File(p.join(dir.path, name));

targets.add(target);
await source.copy(target.path);
 _checkFolderImportCancelled();

final document = await pdfx.PdfDocument.openFile(target.path);
await document.close();
 _checkFolderImportCancelled();

names.add(name);
chapterNames[name] = p.basenameWithoutExtension(source.path);
_recordFolderFile(await target.length());
}

_checkFolderImportCancelled();
d.execute(
'INSERT INTO titles (id, meta, chapters, pos) VALUES (?, ?, ?, ?)',
[
id,
jsonEncode({
'Название': title,
if (tag != null && tag.isNotEmpty) 'Теги': tag,
'pdfFile': names.first,
'pdfFiles': names,
'pdfChapterNames': chapterNames,
}),
'[]',
0,
],
);
} catch (_) {
for (final target in targets) {
if (await target.exists()) await target.delete();
}
await clearPendingMarker();
rethrow;
}
await clearPendingMarker();
}
Future<void> importPdf(PlatformFile file) async {
if (p.extension(file.name).toLowerCase() != '.pdf') {
throw const FormatException('Выберите файл PDF');
}

final source = file.path;
if (source == null) {
throw StateError('Файл PDF недоступен');
}

final dir = Directory(p.join(p.dirname(widget.path), 'pdf'));
await dir.create(recursive: true);

final id = 'pdf-${DateTime.now().microsecondsSinceEpoch}';
final name = '$id.pdf';
final target = File(p.join(dir.path, name));
final pendingMarker = File(p.join(dir.path, '$id.pending'));
await pendingMarker.writeAsString(id, flush: true);

Future<void> clearPendingMarker() async {
try {
await pendingMarker.delete();
} on FileSystemException {
// Маркер обработается при следующем запуске.
}
}
try {
await File(source).copy(target.path);

final document = await pdfx.PdfDocument.openFile(target.path);
await document.close();

d.execute(
'INSERT INTO titles (id, meta, chapters, pos) VALUES (?, ?, ?, ?)',
[
id,
jsonEncode({
'Название': p.basenameWithoutExtension(file.name),
'pdfFile': name,
}),
'[]',
0,
],
);
} catch (_) {
if (await target.exists()) await target.delete();
await clearPendingMarker();
rethrow;
}
await clearPendingMarker();
}
  Future<void> deleteTitle(String id, String title) async {
if (busy) return;

final confirmed = await showDialog<bool>(
context: context,
builder: (ctx) => AlertDialog(
title: const Text('Удалить тайтл?'),
content: Text('«$title» и его прогресс чтения будут удалены.'),
actions: [
TextButton(
onPressed: () => Navigator.of(ctx).pop(false),
child: const Text('Отмена'),
),
FilledButton(
onPressed: () => Navigator.of(ctx).pop(true),
child: const Text('Удалить'),
),
],
),
);

if (!mounted || confirmed != true || busy) return;

await job(() async {
final pdfNames = <String>{};
final rows = d.select('SELECT meta FROM titles WHERE id = ?', [id]);
if (rows.isNotEmpty) {
final meta = jsonDecode(rows.first['meta'] as String);
final pdfFile = meta['pdfFile'];
final storedFiles = meta['pdfFiles'];
if (pdfFile is String) pdfNames.add(pdfFile);
if (storedFiles is List) {
pdfNames.addAll(storedFiles.whereType<String>());
}
}
  Set<String> pageHashes(String chaptersJson) => {
for (final chapter in jsonDecode(chaptersJson) as List)
for (final hash in chapter['pages'] as List) hash as String,
};

File? pendingMarker;
if (pdfNames.isNotEmpty && RegExp(r'^pdf-[0-9]+$').hasMatch(id)) {
final pdfDir = Directory(p.join(p.dirname(widget.path), 'pdf'));
if (await pdfDir.exists()) {
final marker = File(p.join(pdfDir.path, '$id.pending'));
await marker.writeAsString(id, flush: true);
pendingMarker = marker;
}
}
tx(d, () {
final selected = d.select(
'SELECT chapters FROM titles WHERE id=?',
[id],
);
if (selected.isEmpty) return;

final unused = pageHashes(selected.single['chapters'] as String);
d.execute('DELETE FROM titles WHERE id=?', [id]);

for (final row in d.select('SELECT chapters FROM titles')) {
unused.removeAll(pageHashes(row['chapters'] as String));
if (unused.isEmpty) break;
}

for (final hash in unused) {
d.execute('DELETE FROM pages WHERE h=?', [hash]);
}
});
final ownedName = RegExp(
'^${RegExp.escape(id)}(?:-[0-9]+)?\\.pdf\$',
);
if (id.startsWith('pdf-')) {
for (final name in pdfNames) {
if (!ownedName.hasMatch(name) || p.basename(name) != name) continue;
final copy = File(p.join(p.dirname(widget.path), 'pdf', name));
if (await copy.exists()) await copy.delete();
}
}
if (pendingMarker != null) {
try {
await pendingMarker.delete();
} on FileSystemException {
// Маркер будет обработан при следующем запуске.
}
}
});
}
Future<void> edit(String id, Map<String, dynamic> meta) async {
final controllers = <String, TextEditingController>{
for (final key in [
'Название',
'Альтернативные названия',
'Автор',
'Год',
'Статус',
'Жанры',
'Теги',
'Ссылка',
'Описание',
])
key: TextEditingController(text: meta[key]?.toString() ?? ''),
};

final route = DialogRoute<bool>(
context: context,
builder: (ctx) => AlertDialog(
title: const Text('Карточка тайтла'),
content: SizedBox(
width: 480,
child: SingleChildScrollView(
child: Column(
mainAxisSize: MainAxisSize.min,
children: [
for (final entry in controllers.entries)
TextField(
controller: entry.value,
decoration: InputDecoration(labelText: entry.key),
maxLines: entry.key == 'Описание' ? 4 : 1,
),
],
),
),
),
actions: [
TextButton(
onPressed: () => Navigator.of(ctx).pop(false),
child: const Text('Отмена'),
),
FilledButton(
onPressed: () => Navigator.of(ctx).pop(true),
child: const Text('Сохранить'),
),
],
),
);

try {
final saved = await Navigator.of(context, rootNavigator: true).push(route);
// Не освобождаем контроллеры, пока окно ещё закрывается.
await route.completed;

if (saved != true || !mounted) return;

final updated = <String, dynamic>{
...meta,
for (final entry in controllers.entries) entry.key: entry.value.text,
};

d.execute(
'UPDATE titles SET meta=? WHERE id=?',
[jsonEncode(updated), id],
);
setState(() {});
} finally {
for (final controller in controllers.values) {
controller.dispose();
}
}
} @override Widget build(BuildContext context){
final allRows = d.select('SELECT * FROM titles').map((r) {
return (r: r, m: jsonDecode(r['meta']) as Map<String, dynamic>);
}).toList();

final genres = allRows.expand((e) => genresOf(e.m)).toSet().toList()
..sort();
final activeGenre = genres.contains(selectedGenre) ? selectedGenre : '';

final availableTags = allRows.expand((e) => tagsOf(e.m)).toSet().toList()
..sort();
final activeTag = availableTags.contains(selectedTag) ? selectedTag : '';

final rows = allRows.where((e) {
final matchesQuery = e.m.values.join(' ').toLowerCase().contains(q);
return matchesQuery &&
(activeGenre.isEmpty || genresOf(e.m).contains(activeGenre)) &&
(activeTag.isEmpty || tagsOf(e.m).contains(activeTag));
}).toList();
  final sort=tags?'Теги':'Название'; rows.sort((a,b)=>(a.m[sort]??'').toString().toLowerCase().compareTo((b.m[sort]??'').toString().toLowerCase()));
  final path=widget.path;
return Scaffold(
appBar: AppBar(
title: const Text('TDV'),
actions: [
if (_bannerMode == 0)
PopupMenuButton<int>(
onSelected: (mode) => setState(() => _bannerMode = mode),
itemBuilder: (context) => const [
PopupMenuItem(
value: 2,
child: Text('Показать баннер'),
),
],
),
],
),
body: Column(children: [
if (_bannerMode != 0)
Card(
margin: const EdgeInsets.only(top: 8),
shape: const RoundedRectangleBorder(),
clipBehavior: Clip.antiAlias,
child: SizedBox(
width: double.infinity,
height: _bannerMode == 2 ? 200 : 56,
child: Stack(
fit: StackFit.expand,
children: [
Image.asset(
'assets/images/tdv_banner.png',
fit: BoxFit.cover,
alignment: Alignment.center,
),
const DecoratedBox(
decoration: BoxDecoration(
gradient: LinearGradient(
begin: Alignment.topCenter,
end: Alignment.bottomCenter,
colors: [Colors.black38, Colors.transparent, Colors.black87],
),
),
),
Positioned(
left: 16,
right: _bannerMode == 2 ? 16 : 104,
bottom: _bannerMode == 2 ? 14 : 0,
top: _bannerMode == 2 ? null : 0,
child: Column(
mainAxisSize: MainAxisSize.min,
mainAxisAlignment: MainAxisAlignment.center,
crossAxisAlignment: CrossAxisAlignment.start,
children: [
const Text(
'Twin Dragon Vault',
maxLines: 1,
overflow: TextOverflow.ellipsis,
style: TextStyle(
color: Colors.white,
fontSize: 18,
fontWeight: FontWeight.bold,
),
),
if (_bannerMode == 2)
const Text(
'Библиотека под охраной',
style: TextStyle(color: Colors.white),
),
],
),
),
if (_bannerMode == 1)
Positioned.fill(
child: Material(
color: Colors.transparent,
child: InkWell(
onTap: () => setState(() => _bannerMode = 2),
),
),
),
Positioned(
top: _bannerMode == 2 ? 4 : 0,
bottom: _bannerMode == 2 ? null : 0,
right: 4,
child: Row(
mainAxisSize: MainAxisSize.min,
children: [
IconButton(
color: Colors.white,
tooltip: _bannerMode == 2 ? 'Свернуть' : 'Развернуть',
icon: Icon(
_bannerMode == 2 ? Icons.expand_less : Icons.expand_more,
),
onPressed: () => setState(() {
_bannerMode = _bannerMode == 2 ? 1 : 2;
}),
),
IconButton(
color: Colors.white,
tooltip: 'Скрыть баннер',
icon: const Icon(Icons.close),
onPressed: () => setState(() => _bannerMode = 0),
),
],
),
),
],
),
),
),
   Padding(padding:const EdgeInsets.all(12),child:Wrap(spacing:8,runSpacing:6,children:[
    FilledButton.icon(
    icon: const Icon(Icons.folder_open),
    label: const Text('Папка'),
    onPressed: busy ? null : () => job(previewFolderImport),
    ),
    FilledButton.icon(icon:const Icon(Icons.add),label:const Text('ZIP / CBZ'),onPressed:busy?null:()=>job(()async{
final files = await FilePicker.platform.pickFiles(
allowMultiple: true,
type: Platform.isAndroid ? FileType.any : FileType.custom,
allowedExtensions: Platform.isAndroid ? null : ['zip', 'cbz'],
);
     final mode=split;
    final failed = <String>[];

final selectedFiles = files?.files ?? <PlatformFile>[];
if (selectedFiles.isEmpty) return;

final parsedNames = <PlatformFile, _ImportName>{};
final chapterNumbersByTitle = <String, Set<num>>{};
final importedIdsByTitle = <String, String>{};

for (final file in selectedFiles) {
final name = _parseImportName(file.name);
parsedNames[file] = name;

final chapter = name.chapter ?? name.candidate;
if (chapter == null || file.path == null) continue;

final titleKey = name.title.toLowerCase();
(chapterNumbersByTitle[titleKey] ??= <num>{}).add(chapter);
}
for (var fileIndex = 0; fileIndex < selectedFiles.length; fileIndex++) {
if (!mounted) return;
final f = selectedFiles[fileIndex];
setState(() {
_archiveImportStatus =
'Анализ архива ${fileIndex + 1} из ${selectedFiles.length}: ${f.name}';
});


try {
final extension = p.extension(f.name).toLowerCase();
if (extension != '.zip' && extension != '.cbz') {
throw FormatException('Выберите архив ZIP или CBZ');
}

final source = f.path;
if (source == null) {
throw StateError('Файл недоступен');
}
bool? nestedAsSeparateTitles;

if ((extension == '.zip' || extension == '.cbz') &&
await countNestedCbz(source) > 0) {
if (!mounted) return;

nestedAsSeparateTitles = await showDialog<bool>(
context: context,
builder: (dialogContext) => AlertDialog(
title: const Text('Как добавить вложенные ZIP / CBZ?'),
content: Text(f.name),
actions: [
TextButton(
onPressed: () => Navigator.of(dialogContext).pop(),
child: const Text('Пропустить архив'),
),
TextButton(
onPressed: () => Navigator.of(dialogContext).pop(false),
child: const Text('Главы одного тайтла'),
),
TextButton(
onPressed: () => Navigator.of(dialogContext).pop(true),
child: const Text('Отдельные тайтлы'),
),
],
),
);

if (!mounted) return;
if (nestedAsSeparateTitles == null) continue;
}

final name = parsedNames[f]!;
final titleKey = name.title.toLowerCase();
final hasMultipleChapters =
(chapterNumbersByTitle[titleKey]?.length ?? 0) > 1;

String normalizeTitle(String value) =>
value.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

String? targetId = importedIdsByTitle[titleKey];
var chapter = name.chapter ?? (hasMultipleChapters ? name.candidate : null);

if (targetId == null && (chapter != null || name.candidate != null)) {
final db = openDb(path);
try {
final matchingIds = <String>[];
final wanted = normalizeTitle(name.title);

for (final row in db.select('SELECT id, meta FROM titles')) {
final meta = jsonDecode(row['meta'] as String) as Map;
final localName = meta['Название'];
if (meta['pdfFile'] == null &&
localName is String &&
normalizeTitle(localName) == wanted) {
matchingIds.add(row['id'] as String);
}
}

if (matchingIds.length > 1) {
throw StateError(
'Найдено несколько тайтлов «${name.title}». '
'Открой нужную карточку и добавь главу вручную.',
);
}
if (matchingIds.length == 1) {
targetId = matchingIds.single;
chapter ??= name.candidate;
}
} finally {
db.dispose();
}
}

if (!mounted) return;
setState(() {
_archiveImportStatus =
'Импорт архива ${fileIndex + 1} из ${selectedFiles.length}: ${f.name}';
});
if (chapter == null) {
await runZipImport(path, source, mode, nestedAsSeparateTitles);
} else {
final id = await runZipImport(
path,
source,
mode,
nestedAsSeparateTitles,
targetId,
name.title,
name.volume == null
? 'Глава $chapter'
: 'Том ${name.volume} / Глава $chapter',
);
if (id != null) {
importedIdsByTitle[titleKey] = id;
}
}
} catch (error) {
failed.add('${f.name}: $error');
}
}

if (failed.isNotEmpty) {
throw StateError(
'Не удалось импортировать файлов: ${failed.length}.\n'
'${failed.join('\n')}',
);
}
    })),
    FilledButton.icon(
icon: const Icon(Icons.picture_as_pdf),
label: const Text('Добавить PDF'),
onPressed: busy
? null
: () async {
final result = await FilePicker.platform.pickFiles(
type: FileType.custom,
allowedExtensions: ['pdf'],
allowMultiple: true,
);
if (!mounted || result == null || result.files.isEmpty) return;

setState(() => busy = true);
var added = 0;
final failed = <String>[];

try {
for (final file in result.files) {
try {
await importPdf(file);
added++;
} catch (_) {
failed.add(file.name);
}
}
} finally {
if (mounted) setState(() => busy = false);
}

if (!mounted) return;
ScaffoldMessenger.of(context).showSnackBar(
SnackBar(
content: Text(
failed.isEmpty
? 'Добавлено PDF: $added'
: 'Добавлено PDF: $added. Не удалось добавить: ${failed.join(', ')}',
),
),
);
},
),
     FilterChip(label:const Text('Папки = тайтлы'),selected:split,onSelected:busy?null:(v)=>setState(()=>split=v)),
    FilterChip(label:const Text('Сортировать по тегам'),selected:tags,onSelected:(v)=>setState(()=>tags=v)),
    FilterChip(label:const Text('Обновлять карточки'),selected:update,onSelected:busy?null:(v)=>setState(()=>update=v)),

PopupMenuButton<String>(
enabled: !busy,
tooltip: 'Резервные копии',
child: const Padding(
padding: EdgeInsets.symmetric(horizontal: 16, vertical: 12),
child: Text('Резервные копии ▾'),
),
itemBuilder: (_) => [
PopupMenuItem(
value: 'backup',
child: Text('Создать резервную копию'),
),
if (Platform.isAndroid)
const PopupMenuItem(
value: 'backupZip',
child: Text('Создать полную копию (ZIP)'),
),
PopupMenuItem(
value: 'merge',
child: Text('Объединить из файла'),
),
],
onSelected: (action) {
job(() async {
if (action == 'backup') {
if (Platform.isAndroid) {
final temp = await (await getTemporaryDirectory())
.createTemp('tdv-backup-');
try {
final snapshot = p.join(temp.path, 'backup.library');
d.execute('VACUUM INTO ?', [snapshot]);
await Isolate.run(() => _materializeBackupPages(snapshot));
await const MethodChannel('tdv/backup').invokeMethod<bool>(
'saveBackup',
{'sourcePath': snapshot},
);
} finally {
await temp.delete(recursive: true);
}
} else {
final target = await FilePicker.platform.saveFile(
fileName: 'MangaShelf-backup.library',
);
if (target != null) {
if (p.equals(p.absolute(target), p.absolute(path))) {
throw StateError('Выберите другой файл');
}
final temp = await (await getTemporaryDirectory())
.createTemp('tdv-backup-');
try {
final snapshot = p.join(temp.path, 'backup.library');
d.execute('VACUUM INTO ?', [snapshot]);
await Isolate.run(() => _materializeBackupPages(snapshot));
await File(snapshot).copy(target);
} finally {
await temp.delete(recursive: true);
}
}
}
} else if (action == 'backupZip') {
final temp = await (await getTemporaryDirectory())
.createTemp('tdv-backup-zip-');
try {
final snapshot = p.join(temp.path, 'MangaShelf.library');
final zipPath = p.join(temp.path, 'MangaShelf-backup.zip');
final pdfDirPath = p.join(p.dirname(path), 'pdf');

d.execute('VACUUM INTO ?', [snapshot]);

await Isolate.run(() async {
await _materializeBackupPages(snapshot);
final encoder = ZipFileEncoder();
encoder.create(zipPath);
try {
await encoder.addFile(File(snapshot), 'MangaShelf.library');
final pdfDir = Directory(pdfDirPath);
if (await pdfDir.exists()) {
await encoder.addDirectory(
pdfDir,
includeDirName: true,
followLinks: false,
level: ZipFileEncoder.STORE,
);
}
} finally {
await encoder.close();
}
});

await const MethodChannel('tdv/backup').invokeMethod<bool>(
'saveBackup',
{
'sourcePath': zipPath,
'fileName': 'MangaShelf-backup.zip',
'mimeType': 'application/zip',
},
);
} finally {
await temp.delete(recursive: true);
}
} else if (action == 'merge') {
final f = await FilePicker.platform.pickFiles();
final selected = f?.files.single.path;
final refresh = update;
if (selected != null) {
final dbPath = path;
final report =
await Isolate.run(() => merge(dbPath, selected, refresh));
if (!mounted) return;
ScaffoldMessenger.of(context).showSnackBar(
SnackBar(content: Text(report)),
);
}
}
});
},
),
   ])),
   Padding(padding:const EdgeInsets.symmetric(horizontal:12),child:TextField(decoration:const InputDecoration(prefixIcon:Icon(Icons.search),hintText:'Название, автор, тег…'),onChanged:(v)=>setState(()=>q=v.toLowerCase().trim()))),
   if (genres.isNotEmpty)
Padding(
padding: const EdgeInsets.symmetric(horizontal: 12),
child: DropdownButton<String>(
isExpanded: true,
value: activeGenre,
items: [
const DropdownMenuItem(value: '', child: Text('Все жанры')),
for (final genre in genres)
DropdownMenuItem(value: genre, child: Text(genre)),
],
onChanged: (value) {
if (value != null) setState(() => selectedGenre = value);
},
),
),
    if (availableTags.isNotEmpty)
Padding(
padding: const EdgeInsets.symmetric(horizontal: 12),
child: DropdownButton<String>(
isExpanded: true,
value: activeTag,
items: [
const DropdownMenuItem(value: '', child: Text('Все теги')),
for (final tag in availableTags)
DropdownMenuItem(value: tag, child: Text(tag)),
],
onChanged: (value) {
if (value != null) setState(() => selectedTag = value);
},
),
),
    if (_folderImportTotal > 0)
Card(
margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
child: ExpansionTile(
key: const ValueKey('folder-import-progress'),
initiallyExpanded: true,
title: Text(
'Импорт папок: $_folderImportDone из $_folderImportTotal',
),
subtitle: Padding(
padding: const EdgeInsets.only(top: 6, bottom: 4),
child: LinearProgressIndicator(
value: _folderImportDone / _folderImportTotal,
),
),
children: [
Padding(
padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
child: Column(
crossAxisAlignment: CrossAxisAlignment.start,
children: [
Text(_folderImportTitle),
TextButton(
onPressed: _stopFolderImportRequested
? null
: () => setState(() => _stopFolderImportRequested = true),
child: Text(
_stopFolderImportRequested
? 'Отмена импорта…'
: 'Отменить импорт',
),
),
Text('Файлов обработано: $_folderFilesDone из $_folderFilesTotal'),
Text(
'Объём обработанных файлов: '
'${(_folderBytesDone / (1024 * 1024)).toStringAsFixed(1)} из '
'${(_folderBytesTotal / (1024 * 1024)).toStringAsFixed(1)} МиБ'
'${_folderSizeIncomplete ? ' (общий объём неполный)' : ''}',
),
],
),
),
],
),
)
else if (busy) ...[
const LinearProgressIndicator(),
if (_archiveImportStatus != null)
Padding(
padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
child: Text(_archiveImportStatus!),
),
],
   Expanded(child:GridView.builder(padding:const EdgeInsets.all(12),gridDelegate:const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent:230,mainAxisExtent:252,crossAxisSpacing:10,mainAxisSpacing:10),itemCount:rows.length,itemBuilder:(ctx,i){
    final r=rows[i].r;final m=rows[i].m;final id=r['id'] as String;final ch=jsonDecode(r['chapters']) as List;
     final pdfFile = m['pdfFile'] as String?;
final title = m['Название']?.toString() ?? '';
  return Card(
clipBehavior: Clip.antiAlias,
child: Column(
children: [
Expanded(
child: InkWell(
onTap: busy && _folderImportTotal == 0
? null
: () async {
await Navigator.push(
context,
MaterialPageRoute(
builder: (_) => _TitleDetailsPage(
d: d,
titleId: id,
libraryPath: widget.path,
),
),
);
if (mounted) setState(() {});
},
child: SizedBox.expand(
child: pdfFile != null
? const Center(child: Icon(Icons.picture_as_pdf, size: 56))
: _titleCover(d, ch, cacheWidth: 320),
),
),
),
ListTile(
dense: true,
title: Text(
m['Название']?.toString() ?? '',
maxLines: 1,
overflow: TextOverflow.ellipsis,
),
subtitle: Text(
m['Теги']?.toString() ?? '',
maxLines: 1,
overflow: TextOverflow.ellipsis,
),
trailing: PopupMenuButton<String>(
enabled: !busy,
tooltip: 'Действия с тайтлом',
onSelected: (action) async {
if (busy) return;
if (action == 'edit') {
await edit(id, m);
} else if (action == 'delete') {
await deleteTitle(
id,
m['Название']?.toString() ?? 'Без названия',
);
}
},
itemBuilder: (_) => const [
PopupMenuItem(value: 'edit', child: Text('Редактировать')),
PopupMenuItem(value: 'delete', child: Text('Удалить тайтл')),
],
),
),
],
),
);
   }))
  ]));
 }
}
class _TitleDetailsPage extends StatefulWidget {
const _TitleDetailsPage({
required this.d,
required this.titleId,
required this.libraryPath,
});

final Database d;
final String titleId;
final String libraryPath;

@override
State<_TitleDetailsPage> createState() => _TitleDetailsPageState();
}

class _TitleDetailsPageState extends State<_TitleDetailsPage> {
Database get d => widget.d;
String get titleId => widget.titleId;
String get libraryPath => widget.libraryPath;
static const _labels = {
'prequel': 'Предыстория',
'sequel': 'Продолжение',
'spin_off': 'Спин-офф',
'adaptation': 'Адаптация',
'alternate': 'Альтернативная история',
'other': 'Другое',
};

String _text(Object? value) => value?.toString().trim() ?? '';

String _name(Map meta) {
final name = _text(meta['Название']);
return name.isEmpty ? 'Без названия' : name;
}

Widget _cover(List chapters, {bool pdf = false}) {
if (pdf) {
return const Center(child: Icon(Icons.picture_as_pdf, size: 36));
}
return _titleCover(d, chapters, cacheWidth: 720);
}

@override
Widget build(BuildContext context) {
final rows = d.select(
'SELECT meta, chapters, pos, started FROM titles WHERE id = ?',
[titleId],
);

if (rows.isEmpty) {
return Scaffold(
appBar: AppBar(),
body: const Center(child: Text('Тайтл не найден')),
);
}

final row = rows.first;
final meta = jsonDecode(row['meta'] as String) as Map;
final chapters = jsonDecode(row['chapters'] as String) as List;
final name = _name(meta);
final pdfFile = meta['pdfFile'] as String?;
final genres = _text(meta['Жанры'] ?? meta['Жанр']);
final tags = _text(meta['Теги']);
final theme = Theme.of(context);
final colors = theme.colorScheme;

Future<void> openReader({int? start}) async {
if (pdfFile != null) {
final storedFiles = meta['pdfFiles'];
final chapterNames = meta['pdfChapterNames'];

String chapterLabel(String file) {
final label = chapterNames is Map ? chapterNames[file] : null;
return label is String && label.isNotEmpty
? label
: p.basenameWithoutExtension(file);
}
final files = storedFiles is List
? storedFiles.whereType<String>().where((file) => file.isNotEmpty).toList()
: <String>[];

if (files.isEmpty) files.add(pdfFile);

String? selectedFile = files.first;
if (files.length > 1) {
selectedFile = await showDialog<String>(
context: context,
builder: (dialogContext) => SimpleDialog(
title: const Text('Выбери PDF-главу'),
children: [
for (final file in files)
SimpleDialogOption(
onPressed: () => Navigator.of(dialogContext).pop(file),
child: Text(chapterLabel(file)),
),
],
),
);
}

if (!context.mounted || selectedFile == null) return;
final fileToOpen = selectedFile;

await Navigator.of(context).push(
MaterialPageRoute(
builder: (_) => _PdfReader(
path: p.join(p.dirname(libraryPath), 'pdf', fileToOpen),
title: name,
),
),
);
return;
}

final current = d.select(
'SELECT pos FROM titles WHERE id = ?',
[titleId],
);
if (current.isEmpty) return;

await Navigator.of(context).push(
MaterialPageRoute(
builder: (_) => Reader(
d,
titleId,
name,
chapters,
start ?? (current.first['pos'] as int),
),
),
);
d.execute('UPDATE titles SET started = 1 WHERE id = ?', [titleId]);
if (mounted) setState(() {});
}
final savedPos = row['pos'] as int;
final started = row['started'] == 1;
final chapterLabel = RegExp(
r'^(?:Том\s+(\d+)\s*/\s*)?Глава\s+(\d+(?:[.,]\d+)?)$',
caseSensitive: false,
);
final chapterTiles =
<({int index, int volume, num? chapter, Widget tile})>[];
var offset = 0;

for (var i = 0; i < chapters.length; i++) {
final chapter = chapters[i];
if (chapter is! Map) continue;

final pages = chapter['pages'];
final count = pages is List ? pages.length : 0;
final start = offset;
offset += count;
final chapterName = _text(chapter['name'] ?? chapter['title']);
final canContinue =
started && count > 0 && savedPos >= start && savedPos < start + count;
final label = chapterLabel.firstMatch(chapterName.trim());
final volume = int.tryParse(label?.group(1) ?? '') ?? 0;
final chapterNumber = num.tryParse(
(label?.group(2) ?? '').replaceAll(',', '.'),
);

chapterTiles.add((
index: i,
volume: volume,
chapter: chapterNumber,
tile: ListTile(
title: Text(chapterName.isEmpty ? 'Глава ${i + 1}' : chapterName),
subtitle: canContinue
? Text('Страница ${savedPos - start + 1} из $count')
: (count > 0 ? Text('$count стр.') : null),
selected: canContinue,
leading: IconButton(
          icon: const Icon(Icons.delete_outline),
          tooltip: 'Удалить главу',
          onPressed: () async {
            final confirmed = await showDialog<bool>(
              context: context,
              builder: (dialogContext) => AlertDialog(
                title: const Text('Удалить главу?'),
                content: Text(
                  'Удалить «${chapterName.isEmpty ? 'Глава ${i + 1}' : chapterName}»?',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext, false),
                    child: const Text('Отмена'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext, true),
                    child: const Text('Удалить'),
                  ),
                ],
              ),
            );
            if (!mounted || confirmed != true) return;

            final remaining = [...chapters]..removeAt(i);
            var remainingPages = 0;
            for (final item in remaining) {
              if (item is! Map) continue;
              final itemPages = item['pages'];
              if (itemPages is List) remainingPages += itemPages.length;
            }
            var nextPos = savedPos;
            if (savedPos >= start + count) {
              nextPos = savedPos - count;
            } else if (savedPos >= start) {
              nextPos = start;
            }
            nextPos = remainingPages == 0
                ? 0
                : nextPos.clamp(0, remainingPages - 1).toInt();

             d.execute(
              'UPDATE titles SET chapters = ?, pos = ?, started = ? WHERE id = ?',
              [jsonEncode(remaining), nextPos, remainingPages == 0 ? 0 : (started ? 1 : 0), titleId],
            );
            setState(() {});
           },
        ),
trailing: canContinue
? TextButton(
onPressed: () => openReader(),
child: const Text('Продолжить'),
)
: const Icon(Icons.chevron_right),
onTap: count == 0 ? null : () => openReader(start: start),
),
));
}

chapterTiles.sort((a, b) {
final aChapter = a.chapter;
final bChapter = b.chapter;

if (aChapter == null || bChapter == null) {
if (aChapter != null) return -1;
if (bChapter != null) return 1;
return a.index.compareTo(b.index);
}

final byVolume = a.volume.compareTo(b.volume);
if (byVolume != 0) return byVolume;

final byChapter = aChapter.compareTo(bChapter);
return byChapter != 0 ? byChapter : a.index.compareTo(b.index);
});
final currentPage = offset > 0
? (savedPos + 1).clamp(1, offset).toInt()
: 0;
final related = <Widget>[];
for (final link in readTitleLinks(d, titleId)) {
final targetId = link['titleId'];
if (targetId is! String || targetId == titleId) continue;

final targets = d.select(
'SELECT meta, chapters FROM titles WHERE id = ?',
[targetId],
);
if (targets.isEmpty) continue;

final target = targets.first;
final targetMeta = jsonDecode(target['meta'] as String) as Map;
final targetChapters = jsonDecode(target['chapters'] as String) as List;

related.add(
SizedBox(
width: 248,
child: Card(
clipBehavior: Clip.antiAlias,
child: InkWell(
onTap: () => Navigator.of(context).push(
MaterialPageRoute(
builder: (_) => _TitleDetailsPage(
d: d,
titleId: targetId,
libraryPath: libraryPath,
),
),
),
child: Row(
children: [
SizedBox(
width: 72,
height: double.infinity,
child: _cover(
targetChapters,
pdf: targetMeta['pdfFile'] != null,
),
),
Expanded(
child: Padding(
padding: const EdgeInsets.all(10),
child: Column(
mainAxisAlignment: MainAxisAlignment.center,
crossAxisAlignment: CrossAxisAlignment.start,
children: [
Text(
_labels[link['kind']] ?? 'Другое',
maxLines: 1,
overflow: TextOverflow.ellipsis,
style: TextStyle(color: colors.primary),
),
const SizedBox(height: 4),
Text(
_name(targetMeta),
maxLines: 2,
overflow: TextOverflow.ellipsis,
),
],
),
),
),
IconButton(
tooltip: 'Удалить связь',
icon: const Icon(Icons.link_off),
onPressed: () async {
final confirmed = await showDialog<bool>(
context: context,
builder: (dialogContext) => AlertDialog(
title: const Text('Удалить связь?'),
content: const Text('Сам тайтл останется в библиотеке.'),
actions: [
TextButton(
onPressed: () => Navigator.of(dialogContext).pop(false),
child: const Text('Отмена'),
),
TextButton(
onPressed: () => Navigator.of(dialogContext).pop(true),
child: const Text('Удалить'),
),
],
),
);

if (!mounted || confirmed != true) return;

deleteTitleLink(d, titleId, targetId);
setState(() {});
},
),
],
),
),
),
),
);
}

return DefaultTabController(
length: 2,
child: Scaffold(
appBar: AppBar(title: Text(name)),
body: Column(
children: [

if (pdfFile == null && offset > 0)
Padding(
padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
child: Column(
crossAxisAlignment: CrossAxisAlignment.start,
children: [
Text('Страница $currentPage из $offset'),
const SizedBox(height: 6),
LinearProgressIndicator(value: currentPage / offset),
],
),
),
const TabBar(
tabs: [
Tab(text: 'О тайтле'),
Tab(text: 'Главы'),
],
),
Expanded(
child: TabBarView(
children: [
ListView(
padding: const EdgeInsets.all(16),
children: [
if (genres.isNotEmpty) Text('Жанры: $genres'),
if (tags.isNotEmpty) Text('Теги: $tags'),
const SizedBox(height: 20),
Text('Связанное', style: theme.textTheme.titleLarge),
const SizedBox(height: 8),
Align(
alignment: Alignment.centerLeft,
child: TextButton.icon(
onPressed: () async {
final candidates = d.select(
'SELECT id, meta FROM titles WHERE id <> ?',
[titleId],
).map((row) {
final meta = jsonDecode(row['meta'] as String) as Map;
return MapEntry(row['id'] as String, _name(meta));
}).toList()
..sort((a, b) => a.value.toLowerCase().compareTo(b.value.toLowerCase()));

if (candidates.isEmpty) {
ScaffoldMessenger.of(context).showSnackBar(
const SnackBar(content: Text('В библиотеке нет других тайтлов')),
);
return;
}

final targetId = await showDialog<String>(
context: context,
builder: (dialogContext) => SimpleDialog(
title: const Text('Выбери связанный тайтл'),
children: [
for (final candidate in candidates)
SimpleDialogOption(
onPressed: () => Navigator.of(dialogContext).pop(candidate.key),
child: Text(candidate.value),
),
],
),
);

if (!mounted || targetId == null) return;

final kind = await showDialog<String>(
context: context,
builder: (dialogContext) => SimpleDialog(
title: const Text('Тип связи с текущим тайтлом'),
children: [
for (final entry in _labels.entries)
SimpleDialogOption(
onPressed: () => Navigator.of(dialogContext).pop(entry.key),
child: Text(entry.value),
),
],
),
);

if (!mounted || kind == null) return;

saveTitleLink(d, titleId, targetId, kind);
setState(() {});
},
icon: const Icon(Icons.add),
label: const Text('Добавить связь'),
),
),
if (related.isEmpty)
const Text('Пока нет связанных тайтлов')
else
SizedBox(
height: 108,
child: ListView(
scrollDirection: Axis.horizontal,
children: related,
),
),
],
),
if (pdfFile != null)
ListView(
children: [
ListTile(
leading: const Icon(Icons.picture_as_pdf),
title: const Text('Открыть PDF'),
onTap: () => openReader(),
),
],
)
                else
                  ListView(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.add),
                        title: const Text('Добавить главы'),
                        onTap: () async {
                          try {
                            final result = await FilePicker.platform.pickFiles(
                              type: FileType.custom,
                              allowedExtensions: ['zip'],
                            );
                            if (!mounted || result == null) return;
                            final source = result.files.single.path;
                            if (source == null) {
                              throw StateError('Не удалось открыть ZIP-файл');
                            }
                            await runZipImport(
                              libraryPath,
                              source,
                              false,
                              false,
                              titleId,
                            );
                            if (!mounted) return;
                            setState(() {});
                          } catch (error) {
                            if (!mounted) return;
                            ScaffoldMessenger.of(this.context).showSnackBar(
                              SnackBar(content: Text('Не удалось добавить главы: $error')),
                            );
                          }
                        },
                      ),
                      if (chapterTiles.isEmpty)
                        const Center(child: Text('Глав пока нет'))
                      else
                      ...chapterTiles.map((entry) => entry.tile),
                    ],
                  ),
],
),
),
],
),
),
);
}
}
class Reader extends StatefulWidget {
final Database d;
final String id, title;
final List chapters;
final int start;

const Reader(
this.d, this.id, this.title, this.chapters, this.start, {super.key}
);

@override
State<Reader> createState() => _Reader();
}

class _Reader extends State<Reader> {
late final chapters = [
for (final c in widget.chapters) (c['pages'] as List).cast<String>(),
];
late final hashes = [
for (final chapter in chapters) ...chapter,
];
late final offsets = chapterOffsets();
late int pos = hashes.isEmpty
? 0
: widget.start.clamp(0, hashes.length - 1).toInt();

final listController = ItemScrollController();
final positions = ItemPositionsListener.create();
final images = <int, Future<MemoryImage>>{};
late final verticalPos = ValueNotifier<int>(pos);
  
int mode = 0;
bool rtl = true, contrast = false, fit = false;

List<int> chapterOffsets() {
final result = <int>[];
var total = 0;
for (final chapter in chapters) {
result.add(total);
total += chapter.length;
}
return result;
}

@override
void initState() {
super.initState();
positions.itemPositions.addListener(onScroll);
warmNeighbors();
}

@override
void dispose() {
positions.itemPositions.removeListener(onScroll);
 verticalPos.dispose();
  super.dispose();
}

Future<MemoryImage> imageFor(int n) {
final image = images.remove(n) ??
_loadPageBytes(widget.d, hashes[n]).then((bytes) => MemoryImage(bytes));
images[n] = image;
if (images.length > 8) images.remove(images.keys.first);
return image;
}

void warmNeighbors() {
WidgetsBinding.instance.addPostFrameCallback((_) async {
if (!mounted || mode == 2 || hashes.isEmpty) return;
final neighbors = mode == 1
? [pos - 2, pos - 1, pos + 2, pos + 3]
: [pos - 1, pos + 1];

for (final n in neighbors) {
if (!mounted || mode == 2) return;
if (n < 0 || n >= hashes.length) continue;
try {
final image = await imageFor(n);
if (!mounted || mode == 2) return;
await precacheImage(image, context, onError: (_, __) {});
} catch (_) {
// Ошибка чтения отобразится при открытии страницы.
}
}
});
}


void save(int n) {
if (!mounted || n == pos) return;
setState(() => pos = n);
widget.d.execute(
'UPDATE titles SET pos=? WHERE id=?',
[n, widget.id],
);
}

void onScroll() {
if (!mounted || mode != 2) return;
int? first;
for (final item in positions.itemPositions.value) {
if (item.itemTrailingEdge <= 0 || item.itemLeadingEdge >= 1) {
continue;
}
if (first == null || item.index < first) first = item.index;
}
if (first == null || first == pos) return;

pos = first;
verticalPos.value = first;
widget.d.execute(
'UPDATE titles SET pos=? WHERE id=?',
[first, widget.id],
);
}

int _moveRequest = 0;

Future<void> move(int n) async {
final request = ++_moveRequest;
if (!mounted || hashes.isEmpty) return;

final target = n.clamp(0, hashes.length - 1).toInt();
final startMode = mode;
final startPos = pos;

if (startMode == 2) {
if (listController.isAttached) {
listController.jumpTo(index: target);
}
return;
}

if (target == startPos) return;

try {
final image = await imageFor(target);
if (!mounted || request != _moveRequest) return;
await precacheImage(
image,
context,
onError: (error, stackTrace) {
// Если картинка не загрузится, page() покажет ошибку.
},
);
} catch (_) {
// Ошибку чтения обработает page().
}

if (!mounted ||
request != _moveRequest ||
mode != startMode ||
pos != startPos) {
return;
}

save(target);
}
  final _pageRatios = <int, double>{};
final _ratioLoads = <int, Future<double>>{};

Future<double> _loadPageRatio(int n) async {
final image = await imageFor(n);
final buffer = await ui.ImmutableBuffer.fromUint8List(image.bytes);
try {
final descriptor = await ui.ImageDescriptor.encoded(buffer);
try {
final ratio = descriptor.width / descriptor.height;
_pageRatios[n] = ratio;
return ratio;
} finally {
descriptor.dispose();
}
} finally {
buffer.dispose();
}
}

Widget verticalPage(int n) {
final ratio = _pageRatios[n];
if (ratio != null) {
return AspectRatio(
aspectRatio: ratio,
child: page(n, fullWidth: true),
);
}

return FutureBuilder<double>(
future: _ratioLoads.putIfAbsent(n, () => _loadPageRatio(n)),
builder: (_, snapshot) {
final ratio = snapshot.data;
return AspectRatio(
aspectRatio: ratio ?? 0.7,
child: snapshot.hasError
? const Center(child: Text('Страница не открылась'))
: ratio == null
? const SizedBox.shrink()
: page(n, fullWidth: true),
);
},
);
}
Widget page(int n, {required bool fullWidth}) {
const error = Center(child: Text('Страница не открылась'));
return FutureBuilder<MemoryImage>(
key: ValueKey(n),
future: imageFor(n),
builder: (_, snapshot) {
if (snapshot.hasError) return error;
final provider = snapshot.data;
if (provider == null) {
return const Center(child: CircularProgressIndicator());
}

final img = Image(
image: provider,
width: fullWidth ? double.infinity : null,
fit: fullWidth ? BoxFit.fitWidth : BoxFit.contain,
gaplessPlayback: mode != 2,
filterQuality: FilterQuality.medium,
errorBuilder: (_, __, ___) => error,
);

if (!contrast) return img;
return ColorFiltered(
colorFilter: const ColorFilter.matrix([
1.18, 0, 0, 0, -18,
0, 1.18, 0, 0, -18,
0, 0, 1.18, 0, -18,
0, 0, 0, 1, 0,
]),
child: img,
);
},
);
}


Widget sheet() {
if (mode == 0) {
return fit
? Center(child: page(pos, fullWidth: false))
: page(pos, fullWidth: true);
}
return Row(
textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
children: [
Expanded(child: page(pos, fullWidth: !fit)),
Expanded(
child: pos + 1 < hashes.length
? page(pos + 1, fullWidth: !fit)
: const SizedBox.shrink(),
),
],
);
}

@override
Widget build(BuildContext context) {
if (hashes.isEmpty) {
return Scaffold(
appBar: AppBar(title: Text(widget.title)),
body: const Center(child: Text('Нет страниц')),
);
}
final step = mode == 1 ? 2 : 1;

return Scaffold(
appBar: AppBar(
title: Text(widget.title),
actions: [
IconButton(
tooltip: 'Направление чтения',
onPressed: () => setState(() => rtl = !rtl),
icon: Icon(rtl ? Icons.arrow_back : Icons.arrow_forward),
),
IconButton(
tooltip: 'Контрастный текст',
onPressed: () => setState(() => contrast = !contrast),
icon: Icon(contrast ? Icons.contrast : Icons.tonality),
),
IconButton(
tooltip: 'Целиком / по ширине',
onPressed: mode == 2 ? null : () => setState(() => fit = !fit),
icon: const Icon(Icons.fit_screen),
),
],
),
body: Column(
children: [
Wrap(
spacing: 8,
children: [
DropdownButton<int>(
value: mode,
items: const [
DropdownMenuItem(value: 0, child: Text('Страница')),
DropdownMenuItem(value: 1, child: Text('Разворот')),
DropdownMenuItem(value: 2, child: Text('Вертикально')),
],
onChanged: (v) {
if (v == null || v == mode) return;
if (v == 2) verticalPos.value = pos;
setState(() => mode = v);
warmNeighbors();
},
),
PopupMenuButton<int>(
tooltip: 'Главы',
onSelected: move,
itemBuilder: (_) => [
for (var i = 0; i < chapters.length; i++)
if (chapters[i].isNotEmpty)
PopupMenuItem<int>(
value: offsets[i],
child: Text(
(widget.chapters[i]['name'] ??
widget.chapters[i]['title'] ??
'Глава ${i + 1}')
.toString(),
),
),
],
),
],
),
Expanded(
child: mode == 2
? ScrollablePositionedList.builder(
padding: EdgeInsets.zero,
itemCount: hashes.length,
initialScrollIndex: pos,
itemScrollController: listController,
itemPositionsListener: positions,
itemBuilder: (_, i) => verticalPage(i),
)
: LayoutBuilder(
builder: (_, box) => GestureDetector(
behavior: HitTestBehavior.opaque,
onTapUp: (e) {
final right = e.localPosition.dx > box.maxWidth / 2;
move(pos + ((right != rtl) ? step : -step));
},
child: InteractiveViewer(
maxScale: 5,
child: fit
? sheet()
: SingleChildScrollView(child: sheet()),
),
),
),
),
Row(
mainAxisAlignment: MainAxisAlignment.center,
children: [
IconButton(
onPressed: mode != 2 && pos > 0 ? () => move(pos - step) : null,
icon: const Icon(Icons.chevron_left),
),
if (mode == 2)
ValueListenableBuilder<int>(
valueListenable: verticalPos,
builder: (_, index, __) => Text('${index + 1} / ${hashes.length}'),
)
else
Text('${pos + 1} / ${hashes.length}'),
IconButton(
onPressed: mode != 2 && pos + step < hashes.length
? () => move(pos + step)
: null,
icon: const Icon(Icons.chevron_right),
),
],
),
],
),
);
}
}
class _PdfReader extends StatefulWidget {
const _PdfReader({required this.path, required this.title});

final String path;
final String title;

@override
State<_PdfReader> createState() => _PdfReaderState();
}

class _PdfReaderState extends State<_PdfReader> {
late final pdfx.PdfControllerPinch _controller;

@override
void initState() {
super.initState();
_controller = pdfx.PdfControllerPinch(
document: pdfx.PdfDocument.openFile(widget.path),
);
}

@override
void dispose() {
_controller.dispose();
super.dispose();
}

@override
Widget build(BuildContext context) {
return Scaffold(
appBar: AppBar(title: Text(widget.title)),
body: pdfx.PdfViewPinch(
controller: _controller,
onDocumentError: (_) {
if (!mounted) return;
ScaffoldMessenger.of(context).showSnackBar(
const SnackBar(content: Text('Не удалось прочитать PDF')),
);
},
),
);
}
}
