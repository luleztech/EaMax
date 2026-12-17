import 'package:flutter/material.dart';

/// A live Tanzania FM / online radio station sourced from https://radio-tanzania.com/.
/// Always 100% free for every EaMax user.
class RadioStation {
  const RadioStation({
    required this.id,
    required this.name,
    required this.streamUrl,
    this.streamId = '',
    this.logoUrl = '',
    this.city = 'Tanzania',
    this.frequency = '',
    this.meta = '',
    this.pageUrl = '',
    this.category = 'muziki',
    this.genres = const ['muziki'],
    this.rank = 999,
    this.featured = false,
  });

  final String id;
  final String name;
  final String streamUrl;
  final String streamId;
  final String logoUrl;
  final String city;
  final String frequency;
  final String meta;
  final String pageUrl;
  final String category;
  final List<String> genres;
  final int rank;
  final bool featured;

  String get displaySubtitle {
    if (city.isNotEmpty && frequency.isNotEmpty) return '$city · $frequency';
    if (meta.isNotEmpty) return meta;
    if (city.isNotEmpty) return city;
    if (frequency.isNotEmpty) return frequency;
    return 'Tanzania · Live FM';
  }

  String get shortFreq => frequency.isNotEmpty ? frequency : 'LIVE';

  Color get accentColor {
    switch (category) {
      case 'habari':
        return const Color(0xFF38BDF8);
      case 'michezo':
        return const Color(0xFFA3E635);
      case 'dini':
        return const Color(0xFFF59E0B);
      case 'kiislamu':
        return const Color(0xFF10B981);
      default:
        return const Color(0xFFA855F7);
    }
  }

  String get categoryLabel {
    switch (category) {
      case 'habari':
        return 'Habari';
      case 'michezo':
        return 'Michezo';
      case 'dini':
        return 'Injili';
      case 'kiislamu':
        return 'Kiislamu';
      default:
        return 'Muziki';
    }
  }

  factory RadioStation.fromJson(Map<String, dynamic> j, {int fallbackRank = 999}) {
    final rawGenres = j['genres'];
    final genres = rawGenres is List
        ? rawGenres.map((e) => e.toString().trim().toLowerCase()).where((e) => e.isNotEmpty).toList()
        : <String>[];
    final category = (j['category'] ?? (genres.isNotEmpty ? genres.first : 'muziki'))
        .toString()
        .trim()
        .toLowerCase();
    final rankRaw = j['rank'];
    final rank = rankRaw is num ? rankRaw.toInt() : int.tryParse('$rankRaw') ?? fallbackRank;
    return RadioStation(
      id: (j['id'] ?? '').toString().trim(),
      name: (j['name'] ?? j['title'] ?? '').toString().trim(),
      streamUrl: (j['streamUrl'] ?? j['stream_url'] ?? '').toString().trim(),
      streamId: (j['streamId'] ?? j['stream_id'] ?? '').toString().trim(),
      logoUrl: (j['logoUrl'] ?? j['logo_url'] ?? j['logo'] ?? '').toString().trim(),
      city: (j['city'] ?? 'Tanzania').toString().trim(),
      frequency: (j['frequency'] ?? '').toString().trim(),
      meta: (j['meta'] ?? '').toString().trim(),
      pageUrl: (j['pageUrl'] ?? j['page_url'] ?? j['href'] ?? '').toString().trim(),
      category: category.isEmpty ? 'muziki' : category,
      genres: genres.isNotEmpty ? genres : [category.isEmpty ? 'muziki' : category],
      rank: rank,
      featured: j['featured'] == true || rank <= 16,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'streamUrl': streamUrl,
        'streamId': streamId,
        'logoUrl': logoUrl,
        'city': city,
        'frequency': frequency,
        'meta': meta,
        'pageUrl': pageUrl,
        'category': category,
        'genres': genres,
        'rank': rank,
        'featured': featured,
      };
}
