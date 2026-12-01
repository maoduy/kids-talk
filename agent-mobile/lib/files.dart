// Files and photos in the chat (both modes): pick (camera, gallery, any file), cache the decrypted copy, and
// the bubble that shows it. On the relay a file is a KV blob in the same "KT1" format as voice clips, its name
// encrypted like a message body; photos are shrunk to 1600 px JPEG before they go.
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:open_filex/open_filex.dart';

const fileMax = 10000000; // the relay's limit (plaintext bytes)

class Picked {
  Picked(this.bytes, this.name, this.kind);
  final Uint8List bytes;
  final String name;
  final String kind; // img | file
}

String fileSize(num? n) {
  if (n == null) return '';
  if (n < 1000) return '$n B';
  if (n < 1000000) return '${(n / 1000).round()} KB';
  return '${(n / 1000000).toStringAsFixed(1)} MB';
}

/// A name that is safe as one path segment.
String safeName(String? s) {
  var n = (s ?? '').replaceAll(RegExp(r'[/\\:\x00-\x1f]'), '_').trim();
  if (n.isEmpty || n == '.' || n == '..') n = 'tep';
  return n.length > 120 ? n.substring(n.length - 120) : n;
}

String _two(int x) => x.toString().padLeft(2, '0');

/// The 📎 menu: "Chụp ảnh", "Chọn ảnh", "Chọn tệp". Null when cancelled; throws with a message for the user
/// when the file is too big.
Future<Picked?> pickAttachment(BuildContext context) async {
  final how = await showModalBottomSheet<String>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(leading: const Icon(Icons.photo_camera), title: const Text('Chụp ảnh'), onTap: () => Navigator.pop(ctx, 'cam')),
          ListTile(leading: const Icon(Icons.photo_library), title: const Text('Chọn ảnh'), onTap: () => Navigator.pop(ctx, 'gal')),
          ListTile(leading: const Icon(Icons.attach_file), title: const Text('Chọn tệp'), onTap: () => Navigator.pop(ctx, 'file')),
        ],
      ),
    ),
  );
  if (how == null) return null;
  Picked p;
  if (how == 'file') {
    final f = await FilePicker.pickFile();
    if (f == null) return null;
    if (await f.xFile.length() > fileMax) throw Exception('Tệp quá lớn (tối đa ${fileSize(fileMax)})');
    p = Picked(await f.xFile.readAsBytes(), safeName(f.name), 'file');
  } else {
    final x = await ImagePicker().pickImage(
      source: how == 'cam' ? ImageSource.camera : ImageSource.gallery,
      maxWidth: 1600,
      maxHeight: 1600,
      imageQuality: 82,
      requestFullMetadata: false,
    );
    if (x == null) return null;
    final dot = x.name.lastIndexOf('.');
    var ext = dot > 0 ? x.name.substring(dot + 1).toLowerCase() : 'jpg';
    if (ext == 'jpeg' || ext.isEmpty || ext.length > 5) ext = 'jpg';
    final t = DateTime.now();
    final name = 'anh-${t.year}${_two(t.month)}${_two(t.day)}-${_two(t.hour)}${_two(t.minute)}.$ext';
    p = Picked(await x.readAsBytes(), name, 'img');
  }
  if (p.bytes.length > fileMax) throw Exception('Tệp quá lớn (tối đa ${fileSize(fileMax)})');
  if (p.bytes.isEmpty) throw Exception('Tệp trống');
  return p;
}

/// The decrypted file at `dir/files/key/name`, downloaded once. `get` returns the plain bytes or null
/// (unreadable: no key, other key, or a parent's file that is not encrypted while a key is set).
Future<String?> cachedFile(String dir, String key, String? name, Future<Uint8List?> Function() get) async {
  if (!RegExp(r'^[\w-]{4,64}$').hasMatch(key)) return null;
  final p = '$dir/files/$key/${safeName(name)}';
  if (await File(p).exists()) return p;
  final data = await get();
  if (data == null) return null;
  await File(p).parent.create(recursive: true);
  await File('$p.tmp').writeAsBytes(data, flush: true);
  await File('$p.tmp').rename(p);
  return p;
}

Future<void> openFile(BuildContext context, String path) async {
  final r = await OpenFilex.open(path);
  if (r.type != ResultType.done && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Không mở được tệp: ${r.message}')));
  }
}

/// A file or photo in a chat bubble. `load` gives the local path (downloading and decrypting it if needed).
class FileView extends StatefulWidget {
  const FileView({super.key, required this.kind, required this.name, this.size, required this.load, this.note});
  final String kind;
  final String name;
  final int? size;
  final Future<String?> Function() load;
  final String? note; // "đang gửi…", an error
  @override
  State<FileView> createState() => _FileViewState();
}

class _FileViewState extends State<FileView> {
  Future<String?>? _path;
  bool _opening = false;

  Future<String?> _get() {
    _path ??= widget.load().catchError((_) => null).then((p) {
      if (p == null) _path = null; // try again on the next tap
      return p;
    });
    return _path!;
  }

  @override
  void initState() {
    super.initState();
    if (widget.kind == 'img') _get();
  }

  Future<void> _tap() async {
    if (_opening) return;
    setState(() => _opening = true);
    final p = await _get();
    if (!mounted) return;
    setState(() => _opening = false);
    if (p == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Không tải được tệp (hết hạn hoặc khác khóa gia đình)')));
      return;
    }
    if (widget.kind == 'img') {
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => _PhotoPage(path: p, name: widget.name)));
    } else {
      await openFile(context, p);
    }
  }

  @override
  Widget build(BuildContext context) {
    final note = widget.note == null ? null : Text(widget.note!, style: const TextStyle(fontSize: 12, color: Colors.grey));
    if (widget.kind == 'img') {
      return GestureDetector(
        onTap: _tap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: FutureBuilder<String?>(
                future: _path,
                builder: (_, s) {
                  if (s.connectionState != ConnectionState.done) {
                    return const SizedBox(width: 200, height: 150, child: Center(child: CircularProgressIndicator()));
                  }
                  if (s.data == null) {
                    return SizedBox(
                      width: 200,
                      height: 80,
                      child: Center(child: Text('📷 ${widget.name}\nchạm để tải lại', textAlign: TextAlign.center)),
                    );
                  }
                  return Image.file(File(s.data!), width: 220, fit: BoxFit.cover, cacheWidth: 440);
                },
              ),
            ),
            ?note,
          ],
        ),
      );
    }
    return InkWell(
      onTap: _tap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _opening
                ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.insert_drive_file_outlined),
            const SizedBox(width: 8),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('📎 ${widget.name}', style: const TextStyle(fontSize: 15, decoration: TextDecoration.underline)),
                  Text(fileSize(widget.size), style: const TextStyle(fontSize: 12, color: Colors.grey)),
                  ?note,
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PhotoPage extends StatelessWidget {
  const _PhotoPage({required this.path, required this.name});
  final String path;
  final String name;
  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.black,
    appBar: AppBar(
      backgroundColor: Colors.black,
      foregroundColor: Colors.white,
      title: Text(name, style: const TextStyle(fontSize: 15)),
      actions: [
        IconButton(tooltip: 'Mở bằng ứng dụng khác / lưu', icon: const Icon(Icons.open_in_new), onPressed: () => openFile(context, path)),
      ],
    ),
    body: InteractiveViewer(maxScale: 6, child: Center(child: Image.file(File(path)))),
  );
}
