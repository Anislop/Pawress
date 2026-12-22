import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

import '../core/connection.dart';

/// Thumbnails, avatars, banners and site icons, kept apart from full files.
/// The default cache holds 200 images of any size, which a few minutes of
/// scrolling fills, so everything was downloaded again on the way back up.
/// These are small (about 40 KB), so many more can stay; full files keep the
/// default cache and its limit.
class ThumbnailCache extends CacheManager with ImageCacheManager {
  factory ThumbnailCache() => _instance;

  ThumbnailCache._()
    : super(
        Config(
          key,
          maxNrOfCacheObjects: 2000,
          fileService: HttpFileService(httpClient: keepAliveClient()),
        ),
      );

  static const key = 'pawressThumbnails';
  static final _instance = ThumbnailCache._();
}

/// The cache an image at [url] is kept in.
BaseCacheManager cacheFor(String url) => isThumbnail(url)
    ? ThumbnailCache()
    : CachedNetworkImageProvider.defaultCacheManager;

/// Whether [url] is one of the archives' small images rather than a file.
bool isThumbnail(String url) => switch (Uri.tryParse(url)?.pathSegments) {
  ['thumbnail' || 'icons' || 'banners' || 'static', _, ...] => true,
  _ => false,
};
