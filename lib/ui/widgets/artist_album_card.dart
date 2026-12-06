import 'package:flutter/material.dart';

import '../../models/music_models.dart';
import '../design_tokens.dart';
import 'artwork.dart';

/// 歌手专辑卡片（歌手详情页横向栏与「全部专辑」网格共用）。
class ArtistAlbumCard extends StatelessWidget {
  const ArtistAlbumCard({
    super.key,
    required this.album,
    required this.onTap,
    this.width = 120,
  });

  final ArtistAlbum album;
  final VoidCallback onTap;
  final double width;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: SizedBox(
        width: width,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(AppRadius.md),
              child: Artwork(url: album.coverUrl, size: width),
            ),
            const SizedBox(height: 6),
            Text(
              album.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
            ),
            if (album.publishDate case final date?)
              Text(
                date,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
