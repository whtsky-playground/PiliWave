// PiliWave BTR range planning.
//
// The local-proxy architecture and multi-Range approach are derived from the
// GPL-3.0 PiliPlus BTR branch (nishuodedui1145-del/PiliPlus, e133cd90) and were
// inspired by the MIT-licensed Bilibili-thread-ripper project. This module is
// an independent, deliberately small implementation for PiliWave.

final class BtrByteRange {
  const BtrByteRange(this.start, this.end);

  final int start;
  final int end;

  int get length => end - start + 1;
}

abstract final class BtrRangePlanner {
  static const int defaultChunkSize = 512 * 1024;

  static BtrByteRange? parse(String? header, int totalLength) {
    if (totalLength <= 0) return null;
    if (header == null || header.isEmpty) {
      return BtrByteRange(0, totalLength - 1);
    }
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
    if (match == null) return null;
    final startText = match.group(1)!;
    final endText = match.group(2)!;
    if (startText.isEmpty) {
      final suffix = int.tryParse(endText);
      if (suffix == null || suffix <= 0) return null;
      final start = (totalLength - suffix).clamp(0, totalLength - 1).toInt();
      return BtrByteRange(start, totalLength - 1);
    }
    final start = int.tryParse(startText);
    final requestedEnd = endText.isEmpty ? totalLength - 1 : int.tryParse(endText);
    if (start == null || requestedEnd == null || start < 0 || start >= totalLength) {
      return null;
    }
    if (requestedEnd < start) return null;
    final end = requestedEnd.clamp(start, totalLength - 1).toInt();
    return BtrByteRange(start, end);
  }

  static List<BtrByteRange> split(
    BtrByteRange range, {
    int chunkSize = defaultChunkSize,
  }) {
    if (chunkSize <= 0) throw ArgumentError.value(chunkSize, 'chunkSize');
    final result = <BtrByteRange>[];
    for (var start = range.start; start <= range.end; start += chunkSize) {
      result.add(
        BtrByteRange(
          start,
          (start + chunkSize - 1).clamp(start, range.end).toInt(),
        ),
      );
    }
    return result;
  }
}
