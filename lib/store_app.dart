import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'dart:ui' show ImageFilter;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show debugPrint, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show TextInput;
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';
import 'package:lottie/lottie.dart' hide Marker;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import 'delivery_rate.dart';

const supabaseUrl = 'https://ccqmuxbblvodzlgrlzcx.supabase.co';
const supabaseAnonKey =
    'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImNjcW11eGJibHZvZHpsZ3JsemN4Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTAxNDYyNjMsImV4cCI6MjEwNTcyMjI2M30.C3QTA4vM2KN_QXqMw5SWK804hg2E6B8lk5ac-XlwKoI';

Future<void> initializeStoreApp() async {
  await _appearanceSettings.load();
  await Supabase.initialize(url: supabaseUrl, publishableKey: supabaseAnonKey);
}

Future<List<dynamic>> _searchBoholMap(String query) async {
  final response = await http
      .get(
        Uri.https('nominatim.openstreetmap.org', '/search', {
          'q': query,
          'format': 'jsonv2',
          'addressdetails': '1',
          'limit': '10',
          'countrycodes': 'ph',
          'viewbox': '123.55,10.39,124.74,9.35',
          'bounded': '1',
        }),
        headers: const {'User-Agent': 'appliancesuser/1.0'},
      )
      .timeout(const Duration(seconds: 12));
  if (response.statusCode != 200) {
    throw StateError('Map lookup failed with status ${response.statusCode}.');
  }

  final decoded = jsonDecode(response.body);
  if (decoded is! List) {
    throw const FormatException('Map lookup returned invalid data.');
  }
  return decoded;
}

Future<_BoholMapPoint?> _geocodeBoholBarangay({
  required String barangay,
  required String municipality,
}) async {
  String normalize(String value) =>
      value.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
  final normalizedBarangay = normalize(barangay);
  final normalizedMunicipality = normalize(municipality);
  final municipalityVariants = {
    normalizedMunicipality,
    if (normalizedMunicipality.startsWith('city of ')) ...[
      normalizedMunicipality.substring('city of '.length),
      '${normalizedMunicipality.substring('city of '.length)} city',
    ],
    if (normalizedMunicipality.endsWith(' city')) ...[
      normalizedMunicipality.substring(
        0,
        normalizedMunicipality.length - ' city'.length,
      ),
      'city of ${normalizedMunicipality.substring(0, normalizedMunicipality.length - ' city'.length)}',
    ],
    if (!normalizedMunicipality.startsWith('city of ') &&
        !normalizedMunicipality.endsWith(' city'))
      '$normalizedMunicipality city',
  };
  final barangayResults = await _searchBoholMap(
    '$barangay, $municipality, Bohol, Central Visayas, Philippines',
  );
  for (final result in barangayResults) {
    if (result is! Map) continue;
    final displayName = result['display_name'];
    if (displayName is! String) continue;
    final address = result['address'];
    final addressValues = address is Map
        ? address.values.whereType<String>().map(normalize)
        : const <String>[];
    final labels = {
      ...displayName.split(',').map(normalize),
      if (result['name'] is String) normalize(result['name'] as String),
      ...addressValues,
    };
    final matchesBarangay = labels.any(
      (label) =>
          label == normalizedBarangay ||
          label == 'barangay $normalizedBarangay' ||
          label.startsWith('$normalizedBarangay '),
    );
    final matchesMunicipality = {
      ...displayName.split(',').map(normalize),
      ...addressValues,
    }.any(municipalityVariants.contains);
    if (!matchesBarangay || !matchesMunicipality) continue;
    final point = _boholMapPointFrom(result['lat'], result['lon']);
    if (point != null) return point;
  }

  await Future<void>.delayed(const Duration(seconds: 1));
  final municipalityResults = await _searchBoholMap(
    '$municipality, Bohol, Central Visayas, Philippines',
  );
  for (final result in municipalityResults) {
    if (result is! Map ||
        result['name'] is! String ||
        !municipalityVariants.contains(normalize(result['name'] as String)) ||
        !{'town', 'city', 'municipality'}.contains(result['type'])) {
      continue;
    }
    final point = _boholMapPointFrom(result['lat'], result['lon']);
    if (point != null) return point;
  }
  return null;
}

bool isSessionExpired(int? expiresAtEpochSeconds) {
  if (expiresAtEpochSeconds == null) return true;
  final nowEpochSeconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  return expiresAtEpochSeconds <= nowEpochSeconds + 30;
}

Future<bool> ensureValidSupabaseSession() async {
  final session = supabase.auth.currentSession;
  if (session == null) return false;

  if (!isSessionExpired(session.expiresAt)) return true;

  try {
    final response = await supabase.auth.refreshSession();
    if (response.session == null) {
      await supabase.auth.signOut();
      return false;
    }
    return true;
  } on AuthException {
    await supabase.auth.signOut();
    return false;
  } catch (_) {
    await supabase.auth.signOut();
    return false;
  }
}

final supabase = Supabase.instance.client;

final _priceFormatter = NumberFormat('#,##0.00', 'en_PH');

String formatPrice(Object? value) {
  final amount = value is num
      ? value.toDouble()
      : double.tryParse('$value') ?? 0;
  return 'PHP ${_priceFormatter.format(amount)}';
}

IconData _categoryIcon(String category) {
  final value = category.toLowerCase();
  if (value.contains('refriger')) return Icons.kitchen_rounded;
  if (value.contains('small appliance')) return Icons.blender_rounded;
  if (value.contains('television') ||
      value.contains('entertainment') ||
      value.contains('computer') ||
      value.contains('electronics')) {
    return Icons.tv_rounded;
  }
  if (value.contains('laundry') || value.contains('wash')) {
    return Icons.local_laundry_service_rounded;
  }
  if (value.contains('air condition')) return Icons.ac_unit_rounded;
  if (value.contains('fan') || value.contains('cool')) {
    return Icons.mode_fan_off_rounded;
  }
  if (value.contains('kitchen') || value.contains('cook')) {
    return Icons.microwave_rounded;
  }
  if (value.contains('clean')) return Icons.cleaning_services_rounded;
  if (value.contains('water')) return Icons.water_drop_rounded;
  if (value.contains('light') || value.contains('electrical')) {
    return Icons.lightbulb_rounded;
  }
  return Icons.category_rounded;
}

String _philippineMobileNationalDigits(String value) {
  var digits = value.replaceAll(RegExp(r'[^0-9]'), '');
  if (digits.startsWith('63')) digits = digits.substring(2);
  if (digits.startsWith('0')) digits = digits.substring(1);
  return digits;
}

bool isValidPhilippineMobileNumber(String value) =>
    RegExp(r'^9\d{9}$').hasMatch(_philippineMobileNationalDigits(value));

String normalizePhilippineMobileNumber(String value) {
  final nationalDigits = _philippineMobileNationalDigits(value);
  return RegExp(r'^9\d{9}$').hasMatch(nationalDigits)
      ? '+63$nationalDigits'
      : value.trim();
}

class _PsgcLocation {
  const _PsgcLocation({
    required this.code,
    required this.name,
    this.secondaryName,
  });

  final String code;
  final String name;
  final String? secondaryName;

  String get label {
    const cityPrefix = 'City of ';
    final visibleName = name.startsWith(cityPrefix)
        ? '${name.substring(cityPrefix.length)} City'
        : name;
    return secondaryName == null || secondaryName!.isEmpty
        ? visibleName
        : '$visibleName ($secondaryName)';
  }

  List<String> get searchableNames {
    final names = <String>[label, name];
    if (name.startsWith('City of ')) {
      final cityName = name.substring('City of '.length);
      names.add(cityName);
      names.add('$cityName City');
    } else if (name.endsWith(' City')) {
      final cityName = name.substring(0, name.length - ' City'.length);
      names.add(cityName);
      names.add('City of $cityName');
    }
    return names;
  }

  bool matches(String value) {
    String normalize(String input) =>
        input.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
    final target = normalize(value);
    return searchableNames.any((candidate) => normalize(candidate) == target);
  }
}

const _boholRegionCode = '070000000';
const _boholRegionName = 'Central Visayas';
const _boholProvinceName = 'Bohol';

// Postal-code data from open-admin-data/philippines-administrative-divisions
// (CC BY 4.0).
const _boholPostalCodes = <String, String>{
  'Alburquerque': '6302',
  'Alicia': '6314',
  'Anda': '6311',
  'Antequera': '6335',
  'Baclayon': '6301',
  'Balilihan': '6342',
  'Batuan': '6318',
  'Bien Unido': '6326',
  'Bilar': '6317',
  'Buenavista': '6333',
  'Calape': '6328',
  'Candijay': '6312',
  'Carmen': '6319',
  'Catigbian': '6343',
  'Clarin': '6330',
  'Corella': '6337',
  'Cortes': '6341',
  'Dagohoy': '6322',
  'Danao': '6344',
  'Dauis': '6339',
  'Dimiao': '6305',
  'Duero': '6309',
  'Garcia Hernandez': '6307',
  'Getafe': '6334',
  'Guindulman': '6310',
  'Inabanga': '6332',
  'Jagna': '6308',
  'Lila': '6304',
  'Loay': '6303',
  'Loboc': '6316',
  'Loon': '6327',
  'Mabini': '6313',
  'Maribojoc': '6336',
  'Panglao': '6340',
  'Pilar': '6321',
  'Pres. Carlos P. Garcia (Pitogo)': '6346',
  'Sagbayan (Borja)': '6331',
  'San Isidro': '6345',
  'San Miguel': '6323',
  'Sevilla': '6347',
  'Sierra Bullones': '6320',
  'Sikatuna': '6338',
  'Tagbilaran City': '6300',
  'Talibon': '6325',
  'Trinidad': '6324',
  'Tubigon': '6329',
  'Ubay': '6315',
  'Valencia': '6306',
};

String? _boholPostalCodeFor(_PsgcLocation municipality) {
  return _boholPostalCodeForName(municipality.name);
}

String? _boholPostalCodeForName(String name) {
  String normalize(String value) =>
      value.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
  var normalizedName = normalize(name);
  if (normalizedName.startsWith('city of ')) {
    normalizedName = '${normalizedName.substring('city of '.length)} city';
  }

  for (final entry in _boholPostalCodes.entries) {
    final normalizedEntry = normalize(entry.key);
    if (normalizedName == normalizedEntry ||
        (normalizedEntry.endsWith(' city') &&
            normalizedName ==
                normalizedEntry.substring(
                  0,
                  normalizedEntry.length - ' city'.length,
                ))) {
      return entry.value;
    }
  }
  return null;
}

class _PsgcLocations {
  static final Map<String, Future<List<_PsgcLocation>>> _cache = {};

  Future<List<_PsgcLocation>> regions() => _load('regions/');

  Future<List<_PsgcLocation>> provinces(String regionCode) =>
      _load('regions/$regionCode/provinces/');

  Future<List<_PsgcLocation>> citiesForProvince(String provinceCode) =>
      _load('provinces/$provinceCode/cities-municipalities/');

  Future<List<_PsgcLocation>> citiesForRegion(String regionCode) =>
      _load('regions/$regionCode/cities-municipalities/');

  Future<List<_PsgcLocation>> barangays(String cityCode) =>
      _load('cities-municipalities/$cityCode/barangays/');

  Future<List<_PsgcLocation>> _load(String path) async {
    final cached = _cache[path];
    if (cached != null) return cached;

    final request = _fetch(path);
    _cache[path] = request;
    try {
      return await request;
    } catch (_) {
      _cache.remove(path);
      rethrow;
    }
  }

  Future<List<_PsgcLocation>> _fetch(String path) async {
    final response = await http
        .get(Uri.parse('https://psgc.gitlab.io/api/$path'))
        .timeout(const Duration(seconds: 12));
    if (response.statusCode != 200) {
      throw Exception('PSGC returned HTTP ${response.statusCode}.');
    }

    final decoded = jsonDecode(response.body);
    if (decoded is! List) throw const FormatException('Invalid PSGC response.');

    return decoded
        .whereType<Map>()
        .where((entry) => entry['code'] is String && entry['name'] is String)
        .map((entry) {
          final regionName = entry['regionName'];
          return _PsgcLocation(
            code: entry['code'] as String,
            name: entry['name'] as String,
            secondaryName:
                regionName is String &&
                    regionName.trim().isNotEmpty &&
                    regionName != entry['name']
                ? regionName
                : null,
          );
        })
        .toList();
  }
}

const blue = Color(0xFF0F5DA6);
const skyBlue = Color(0xFFEAF3FF);
const softWarm = Color(0xFFFFF1D8);
const textDark = Color(0xFF18324A);
const textMuted = Color(0xFF58708A);

class _AppPalette {
  const _AppPalette({
    required this.id,
    required this.name,
    required this.primary,
    required this.accent,
    required this.background,
  });

  final String id;
  final String name;
  final Color primary;
  final Color accent;
  final Color background;
}

const _appPalettes = [
  _AppPalette(
    id: 'ocean',
    name: 'Ocean',
    primary: Color(0xFF0F5DA6),
    accent: Color(0xFFF9B15E),
    background: Color(0xFFEAF3FF),
  ),
  _AppPalette(
    id: 'forest',
    name: 'Forest',
    primary: Color(0xFF28734A),
    accent: Color(0xFFE3A83B),
    background: Color(0xFFEAF4ED),
  ),
  _AppPalette(
    id: 'coral',
    name: 'Coral',
    primary: Color(0xFFB94C45),
    accent: Color(0xFFF0AD61),
    background: Color(0xFFFFF0EA),
  ),
  _AppPalette(
    id: 'plum',
    name: 'Plum',
    primary: Color(0xFF704786),
    accent: Color(0xFFE4A45C),
    background: Color(0xFFF3EDF7),
  ),
  _AppPalette(
    id: 'teal',
    name: 'Teal',
    primary: Color(0xFF007C78),
    accent: Color(0xFFF3B35B),
    background: Color(0xFFE8F5F2),
  ),
  _AppPalette(
    id: 'berry',
    name: 'Berry',
    primary: Color(0xFF9C3F68),
    accent: Color(0xFFF0AB70),
    background: Color(0xFFF9EDF2),
  ),
  _AppPalette(
    id: 'slate',
    name: 'Slate',
    primary: Color(0xFF435B6B),
    accent: Color(0xFFE0A84E),
    background: Color(0xFFEEF2F4),
  ),
  _AppPalette(
    id: 'amber',
    name: 'Amber',
    primary: Color(0xFFA76519),
    accent: Color(0xFF206B83),
    background: Color(0xFFFBF1DF),
  ),
  _AppPalette(
    id: 'indigo',
    name: 'Indigo',
    primary: Color(0xFF4256A6),
    accent: Color(0xFFDB9858),
    background: Color(0xFFEEF0FA),
  ),
];

enum _AppearanceMode { light, neutral, dark }

class _AppearanceSettings extends ChangeNotifier {
  _AppearanceMode mode = _AppearanceMode.light;
  String paletteId = 'ocean';

  _AppPalette get palette => _appPalettes.firstWhere(
    (option) => option.id == paletteId,
    orElse: () => _appPalettes.first,
  );

  Future<void> load() async {
    final preferences = await SharedPreferences.getInstance();
    final savedMode = preferences.getString('appearance_theme_mode');
    mode = switch (savedMode) {
      'neutral' => _AppearanceMode.neutral,
      'dark' => _AppearanceMode.dark,
      _ => _AppearanceMode.light,
    };
    final savedPalette = preferences.getString('appearance_palette');
    if (_appPalettes.any((option) => option.id == savedPalette)) {
      paletteId = savedPalette!;
    }
    notifyListeners();
  }

  Future<void> setMode(_AppearanceMode value) async {
    mode = value;
    notifyListeners();
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString('appearance_theme_mode', value.name);
  }

  Future<void> setPalette(String value) async {
    paletteId = value;
    notifyListeners();
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString('appearance_palette', value);
  }
}

class _AppearanceModeTile extends StatelessWidget {
  const _AppearanceModeTile({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final foreground = selected
        ? colorScheme.onPrimary
        : colorScheme.onSurfaceVariant;

    return Expanded(
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(14),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
            constraints: const BoxConstraints(minHeight: 72),
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 9),
            decoration: BoxDecoration(
              gradient: selected
                  ? LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        colorScheme.primary,
                        Color.lerp(colorScheme.primary, Colors.black, 0.16)!,
                      ],
                    )
                  : null,
              color: selected ? null : colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: selected
                    ? colorScheme.primary
                    : colorScheme.outlineVariant.withValues(alpha: 0.7),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 20, color: foreground),
                const SizedBox(height: 5),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: foreground,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

final _appearanceSettings = _AppearanceSettings();

ThemeData _buildAppTheme(
  _AppPalette palette,
  Brightness brightness, {
  bool neutral = false,
}) {
  final isDark = brightness == Brightness.dark;
  final surface = isDark
      ? const Color(0xFF1B242B)
      : neutral
      ? Color.alphaBlend(
          palette.primary.withValues(alpha: 0.035),
          const Color(0xFFC9CED2),
        )
      : Color.alphaBlend(palette.primary.withValues(alpha: 0.06), Colors.white);
  final background = isDark
      ? const Color(0xFF11191F)
      : neutral
      ? Color.alphaBlend(
          palette.primary.withValues(alpha: 0.035),
          const Color(0xFFADB5BB),
        )
      : palette.background;
  final foreground = isDark ? Colors.white : textDark;
  final mutedForeground = isDark ? const Color(0xFFB5C2CC) : textMuted;
  final inputMutedForeground = Color.alphaBlend(
    palette.primary.withValues(alpha: 0.22),
    mutedForeground,
  );
  final colorScheme = ColorScheme.fromSeed(
    seedColor: palette.primary,
    primary: palette.primary,
    secondary: palette.accent,
    tertiary: palette.accent,
    surface: surface,
    brightness: brightness,
  );

  return ThemeData(
    useMaterial3: true,
    fontFamily: 'DM Sans',
    colorScheme: colorScheme,
    brightness: brightness,
    scaffoldBackgroundColor: background,
    appBarTheme: AppBarTheme(
      backgroundColor: isDark ? const Color(0xFF17232C) : palette.primary,
      foregroundColor: Colors.white,
      elevation: 0,
      scrolledUnderElevation: 0,
    ),
    cardTheme: CardThemeData(
      margin: EdgeInsets.zero,
      color: surface,
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: surface,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(
          color: inputMutedForeground.withValues(alpha: 0.32),
        ),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(
          color: inputMutedForeground.withValues(alpha: 0.32),
        ),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: palette.primary, width: 1.5),
      ),
      hintStyle: TextStyle(color: inputMutedForeground),
      labelStyle: TextStyle(color: inputMutedForeground),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: palette.accent,
      foregroundColor: Colors.white,
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: palette.primary,
        foregroundColor: Colors.white,
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: surface,
      indicatorColor: palette.primary.withValues(alpha: isDark ? 0.24 : 0.10),
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return TextStyle(
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
          color: selected ? palette.primary : mutedForeground,
        );
      }),
      iconTheme: WidgetStateProperty.resolveWith((states) {
        return IconThemeData(
          color: states.contains(WidgetState.selected)
              ? palette.primary
              : mutedForeground,
        );
      }),
    ),
    textTheme: (isDark ? ThemeData.dark() : ThemeData.light()).textTheme.apply(
      fontFamily: 'DM Sans',
      bodyColor: foreground,
      displayColor: foreground,
    ),
  );
}

class AppliancesApp extends StatelessWidget {
  const AppliancesApp({super.key});

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _appearanceSettings,
      builder: (context, _) {
        final palette = _appearanceSettings.palette;
        final mode = _appearanceSettings.mode;
        return MaterialApp(
          title: 'BinSmart Home',
          debugShowCheckedModeBanner: false,
          theme: _buildAppTheme(
            palette,
            Brightness.light,
            neutral: mode == _AppearanceMode.neutral,
          ),
          darkTheme: _buildAppTheme(palette, Brightness.dark),
          themeMode: mode == _AppearanceMode.dark
              ? ThemeMode.dark
              : ThemeMode.light,
          home: const WelcomeScreen(),
        );
      },
    );
  }
}

class _MetallicLogoTile extends StatelessWidget {
  const _MetallicLogoTile({required this.size, this.logoSize});

  final double size;
  final double? logoSize;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(size * 0.22);

    return AnimatedContainer(
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
      width: size,
      height: size,
      padding: EdgeInsets.all(size * 0.025),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color(0xFFF7FAFC),
            Color(0xFF8F9CA5),
            Color(0xFFE3E8EB),
            Color(0xFF66737C),
          ],
          stops: [0, 0.32, 0.58, 1],
        ),
        borderRadius: radius,
        boxShadow: [
          BoxShadow(
            color: colorScheme.primary.withValues(alpha: 0.28),
            blurRadius: size * 0.28,
            spreadRadius: size * 0.015,
            offset: Offset(0, size * 0.08),
          ),
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.20),
            blurRadius: size * 0.20,
            offset: Offset(0, size * 0.09),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(size * 0.195),
        child: Stack(
          fit: StackFit.expand,
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 280),
              curve: Curves.easeOutCubic,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    Color.lerp(colorScheme.primary, Colors.white, 0.24)!,
                    colorScheme.primary,
                    Color.lerp(colorScheme.primary, Colors.black, 0.32)!,
                  ],
                  stops: const [0, 0.48, 1],
                ),
              ),
              child: const SizedBox.expand(),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: const Alignment(-0.75, -0.95),
                  radius: 1.2,
                  colors: [
                    Colors.white.withValues(alpha: 0.42),
                    Colors.white.withValues(alpha: 0.12),
                    Colors.transparent,
                  ],
                  stops: const [0, 0.42, 1],
                ),
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: const [0, 0.28, 0.56, 1],
                  colors: [
                    Colors.white.withValues(alpha: 0.24),
                    Colors.white.withValues(alpha: 0.035),
                    Colors.transparent,
                    Colors.black.withValues(alpha: 0.14),
                  ],
                ),
              ),
            ),
            Center(
              child: SizedBox.square(
                dimension: logoSize ?? size * 0.76,
                child: ColorFiltered(
                  colorFilter: const ColorFilter.mode(
                    Color(0xFFE8EDF0),
                    BlendMode.srcIn,
                  ),
                  child: Image.asset(
                    'assets/images/binsmart_symbol.png',
                    fit: BoxFit.contain,
                    filterQuality: FilterQuality.high,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class WelcomeScreen extends StatefulWidget {
  const WelcomeScreen({super.key});

  @override
  State<WelcomeScreen> createState() => _WelcomeScreenState();
}

class _WelcomeScreenState extends State<WelcomeScreen>
    with TickerProviderStateMixin {
  late final AnimationController _introController;
  late final AnimationController _ambientController;
  late final AnimationController _loadingController;
  late final Animation<double> _logoScale;
  late final Animation<double> _logoFade;
  late final Animation<double> _titleFade;
  late final Animation<Offset> _titleSlide;
  late final Animation<double> _taglineFade;
  late final Animation<Offset> _taglineSlide;
  late final Animation<double> _developerFade;
  late final Animation<double> _logoFloat;
  late final Animation<double> _circleDrift;
  Timer? _splashTimer;
  bool _showAuth = false;
  bool _reduceMotion = false;
  bool _initializationComplete = false;
  bool _initializing = false;
  Object? _initializationError;

  @override
  void initState() {
    super.initState();
    unawaited(_initializeStore());
    _introController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    );
    _logoScale = Tween<double>(begin: 0.8, end: 1).animate(
      CurvedAnimation(
        parent: _introController,
        curve: const Interval(0, 0.52, curve: Curves.easeOutCubic),
      ),
    );
    _logoFade = CurvedAnimation(
      parent: _introController,
      curve: const Interval(0, 0.48, curve: Curves.easeOutCubic),
    );
    _titleFade = CurvedAnimation(
      parent: _introController,
      curve: const Interval(0.25, 0.66, curve: Curves.easeOutCubic),
    );
    _titleSlide = Tween<Offset>(begin: const Offset(0, 0.16), end: Offset.zero)
        .animate(
          CurvedAnimation(
            parent: _introController,
            curve: const Interval(0.25, 0.66, curve: Curves.easeOutCubic),
          ),
        );
    _taglineFade = CurvedAnimation(
      parent: _introController,
      curve: const Interval(0.45, 0.78, curve: Curves.easeOutCubic),
    );
    _taglineSlide =
        Tween<Offset>(begin: const Offset(0, 0.10), end: Offset.zero).animate(
          CurvedAnimation(
            parent: _introController,
            curve: const Interval(0.45, 0.78, curve: Curves.easeOutCubic),
          ),
        );
    _developerFade = CurvedAnimation(
      parent: _introController,
      curve: const Interval(0.68, 1, curve: Curves.easeOutCubic),
    );
    _ambientController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 10),
    )..repeat(reverse: true);
    _loadingController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1350),
    )..repeat();
    _logoFloat = Tween<double>(begin: -2.5, end: 2.5).animate(
      CurvedAnimation(parent: _ambientController, curve: Curves.easeInOut),
    );
    _circleDrift = CurvedAnimation(
      parent: _ambientController,
      curve: Curves.easeInOut,
    );
    _introController.forward();
    _splashTimer = Timer(const Duration(seconds: 8), () {
      if (mounted) setState(() => _showAuth = true);
    });
  }

  Future<void> _initializeStore() async {
    if (_initializing || _initializationComplete) return;
    setState(() {
      _initializing = true;
      _initializationError = null;
    });
    try {
      await initializeStoreApp();
      if (mounted) {
        setState(() => _initializationComplete = true);
      }
    } catch (error) {
      debugPrint('Store app initialization failed: $error');
      if (mounted) {
        setState(() => _initializationError = error);
      }
    } finally {
      if (mounted) setState(() => _initializing = false);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduceMotion = MediaQuery.of(context).disableAnimations;
    if (_reduceMotion == reduceMotion) return;
    _reduceMotion = reduceMotion;
    if (reduceMotion) {
      _introController
        ..stop()
        ..value = 1;
      _ambientController.stop();
      _loadingController.stop();
    } else {
      if (_introController.value < 1) _introController.forward();
      _ambientController.repeat(reverse: true);
      _loadingController.repeat();
    }
  }

  @override
  void dispose() {
    _splashTimer?.cancel();
    _introController.dispose();
    _ambientController.dispose();
    _loadingController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = _appearanceSettings.palette;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final gradientColors = isDark
        ? [
            const Color(0xFF171D24),
            Color.lerp(palette.primary, const Color(0xFF64717D), 0.48)!,
            const Color(0xFF303943),
          ]
        : [
            Color.lerp(palette.primary, const Color(0xFF52616D), 0.5)!,
            Color.lerp(palette.primary, const Color(0xFFBFC9D0), 0.38)!,
            Color.lerp(palette.primary, const Color(0xFF667782), 0.42)!,
          ];
    final truckBodyColor = Color.lerp(
      palette.primary,
      const Color(0xFFAAB9C4),
      0.46,
    )!;
    final truckHighlightColor = Color.lerp(
      palette.primary,
      const Color(0xFFDCE5E9),
      0.68,
    )!;
    final truckCargoColor = Color.lerp(
      palette.primary,
      const Color(0xFFBAC8D0),
      0.56,
    )!;
    final truckWindowColor = Color.lerp(
      palette.primary,
      const Color(0xFF172C3A),
      0.78,
    )!;

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 700),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, animation) {
        final isAuth = child.key == const ValueKey('auth');
        return SlideTransition(
          position: Tween<Offset>(
            begin: Offset(isAuth ? 1 : -1, 0),
            end: Offset.zero,
          ).animate(animation),
          child: FadeTransition(opacity: animation, child: child),
        );
      },
      child: _showAuth && _initializationComplete
          ? const AuthGate(key: ValueKey('auth'))
          : Scaffold(
              key: const ValueKey('welcome'),
              body: AnimatedBuilder(
                animation: _ambientController,
                builder: (context, child) {
                  final brightness = _reduceMotion
                      ? 0.02
                      : 0.015 + (_ambientController.value * 0.025);
                  return DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: gradientColors
                            .map(
                              (color) =>
                                  Color.lerp(color, Colors.white, brightness)!,
                            )
                            .toList(),
                      ),
                    ),
                    child: child,
                  );
                },
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Positioned.fill(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.white.withValues(
                                alpha: isDark ? 0.15 : 0.32,
                              ),
                              Colors.white.withValues(alpha: 0.015),
                              Colors.black.withValues(
                                alpha: isDark ? 0.28 : 0.10,
                              ),
                            ],
                            stops: const [0, 0.42, 1],
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      top: -120,
                      left: -60,
                      child: ImageFiltered(
                        imageFilter: ImageFilter.blur(sigmaX: 48, sigmaY: 48),
                        child: Container(
                          width: 300,
                          height: 300,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: Colors.white.withValues(
                              alpha: isDark ? 0.14 : 0.28,
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      right: -90,
                      bottom: 40,
                      child: ImageFiltered(
                        imageFilter: ImageFilter.blur(sigmaX: 56, sigmaY: 56),
                        child: Container(
                          width: 320,
                          height: 260,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: palette.accent.withValues(
                              alpha: isDark ? 0.18 : 0.20,
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      top: 0,
                      left: -120,
                      right: -120,
                      child: Transform.rotate(
                        angle: -0.32,
                        child: Container(
                          height: 150,
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                Colors.white.withValues(alpha: 0),
                                Colors.white.withValues(
                                  alpha: isDark ? 0.10 : 0.20,
                                ),
                                Colors.white.withValues(alpha: 0),
                              ],
                              stops: const [0.15, 0.5, 0.85],
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      top: -100,
                      right: -90,
                      child: AnimatedBuilder(
                        animation: _ambientController,
                        builder: (context, child) => Transform.translate(
                          offset: Offset(
                            5 * _circleDrift.value,
                            -7 * _circleDrift.value,
                          ),
                          child: child,
                        ),
                        child: Container(
                          width: 300,
                          height: 300,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.08),
                              width: 1.5,
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      bottom: -170,
                      left: -100,
                      child: AnimatedBuilder(
                        animation: _ambientController,
                        builder: (context, child) => Transform.translate(
                          offset: Offset(
                            -7 * _circleDrift.value,
                            6 * _circleDrift.value,
                          ),
                          child: child,
                        ),
                        child: Container(
                          width: 360,
                          height: 360,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.07),
                              width: 1.5,
                            ),
                          ),
                        ),
                      ),
                    ),
                    SafeArea(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 32,
                          vertical: 28,
                        ),
                        child: Column(
                          children: [
                            const Spacer(),
                            AnimatedBuilder(
                              animation: _ambientController,
                              builder: (context, child) => Transform.translate(
                                offset: Offset(
                                  0,
                                  _reduceMotion ? 0 : _logoFloat.value,
                                ),
                                child: child,
                              ),
                              child: FadeTransition(
                                opacity: _logoFade,
                                child: ScaleTransition(
                                  scale: _logoScale,
                                  child: Stack(
                                    alignment: Alignment.center,
                                    children: [
                                      Lottie.asset(
                                        'assets/animations/shipping_truck.json',
                                        delegates: LottieDelegates(
                                          values: [
                                            ValueDelegate.color(const [
                                              'truck fill 1',
                                              'Group 1',
                                              'Fill 1',
                                            ], value: truckBodyColor),
                                            ValueDelegate.color(const [
                                              'truck fill 2',
                                              'Group 1',
                                              'Fill 1',
                                            ], value: truckHighlightColor),
                                            ValueDelegate.color(const [
                                              'back load',
                                              'Group 1',
                                              'Fill 1',
                                            ], value: truckCargoColor),
                                            ValueDelegate.color(const [
                                              'window',
                                              'Group 1',
                                              'Fill 1',
                                            ], value: truckWindowColor),
                                            ValueDelegate.color(const [
                                              'back top line',
                                              'Group 1',
                                              'Fill 1',
                                            ], value: Color(0xFFF4F7F8)),
                                            ValueDelegate.color(const [
                                              'back btm line',
                                              'Group 1',
                                              'Fill 1',
                                            ], value: Color(0xFF80919B)),
                                            ValueDelegate.color(const [
                                              'front wheel fill',
                                              'Group 1',
                                              'Fill 1',
                                            ], value: Color(0xFF40515D)),
                                            ValueDelegate.color(const [
                                              'back wheel fill',
                                              'Group 1',
                                              'Fill 1',
                                            ], value: Color(0xFF40515D)),
                                            ValueDelegate.dropShadow(
                                              const ['truck fill 1', '**'],
                                              value: DropShadow(
                                                color: Colors.black.withValues(
                                                  alpha: 0.20,
                                                ),
                                                direction: 90,
                                                distance: 1.5,
                                                radius: 2.5,
                                              ),
                                            ),
                                            ValueDelegate.dropShadow(
                                              const ['truck fill 2', '**'],
                                              value: DropShadow(
                                                color: Colors.black.withValues(
                                                  alpha: 0.16,
                                                ),
                                                direction: 90,
                                                distance: 1.5,
                                                radius: 2.5,
                                              ),
                                            ),
                                          ],
                                        ),
                                        width: 176,
                                        height: 176,
                                        fit: BoxFit.contain,
                                        animate: !_reduceMotion,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 28),
                            FadeTransition(
                              opacity: _titleFade,
                              child: SlideTransition(
                                position: _titleSlide,
                                child: const Text(
                                  'BinSmart Home',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 30,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 10),
                            FadeTransition(
                              opacity: _taglineFade,
                              child: SlideTransition(
                                position: _taglineSlide,
                                child: Text(
                                  'A smarter way to shop for home',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: 0.82),
                                    fontSize: 15,
                                  ),
                                ),
                              ),
                            ),
                            const Spacer(),
                            AnimatedBuilder(
                              animation: _loadingController,
                              builder: (context, _) {
                                return SizedBox(
                                  width: 76,
                                  height: 4,
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(99),
                                    child: Stack(
                                      children: [
                                        Positioned.fill(
                                          child: ColoredBox(
                                            color: Colors.white.withValues(
                                              alpha: 0.20,
                                            ),
                                          ),
                                        ),
                                        Align(
                                          alignment: Alignment(
                                            -1 + (2 * _loadingController.value),
                                            0,
                                          ),
                                          child: Container(
                                            width: 30,
                                            decoration: BoxDecoration(
                                              borderRadius:
                                                  BorderRadius.circular(99),
                                              gradient: LinearGradient(
                                                colors: [
                                                  Colors.white.withValues(
                                                    alpha: 0.35,
                                                  ),
                                                  Colors.white,
                                                  Colors.white.withValues(
                                                    alpha: 0.35,
                                                  ),
                                                ],
                                              ),
                                              boxShadow: [
                                                BoxShadow(
                                                  color: Colors.white
                                                      .withValues(alpha: 0.35),
                                                  blurRadius: 8,
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                            if (_initializationError != null) ...[
                              const SizedBox(height: 20),
                              Text(
                                'The app could not finish starting. Check your connection and try again.',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: Colors.white.withValues(alpha: 0.92),
                                  fontSize: 13,
                                  height: 1.4,
                                ),
                              ),
                              const SizedBox(height: 8),
                              TextButton.icon(
                                onPressed: _initializing
                                    ? null
                                    : _initializeStore,
                                style: TextButton.styleFrom(
                                  foregroundColor: Colors.white,
                                ),
                                icon: _initializing
                                    ? const SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: Colors.white,
                                        ),
                                      )
                                    : const Icon(Icons.refresh_rounded),
                                label: Text(
                                  _initializing ? 'Retrying...' : 'Try again',
                                ),
                              ),
                            ],
                            const SizedBox(height: 16),
                            FadeTransition(
                              opacity: _developerFade,
                              child: Text(
                                'Developer: John Vince Samijon',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: Colors.white.withValues(alpha: 0.82),
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
    );
  }
}

class AuthGate extends StatelessWidget {
  const AuthGate({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<AuthState>(
      stream: supabase.auth.onAuthStateChange,
      builder: (context, snapshot) => supabase.auth.currentSession == null
          ? const AuthPage()
          : const StorePage(),
    );
  }
}

class AuthPage extends StatefulWidget {
  const AuthPage({super.key});

  @override
  State<AuthPage> createState() => _AuthPageState();
}

class _AuthPageState extends State<AuthPage> {
  final formKey = GlobalKey<FormState>();
  final email = TextEditingController();
  final password = TextEditingController();
  final firstName = TextEditingController();
  final middleName = TextEditingController();
  final lastName = TextEditingController();
  final phone = TextEditingController();
  bool signup = false;
  bool busy = false;
  bool passwordVisible = false;
  bool rememberMe = false;
  String? error;

  @override
  void dispose() {
    for (final controller in [
      email,
      password,
      firstName,
      middleName,
      lastName,
      phone,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> submit() async {
    if (!formKey.currentState!.validate()) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (signup) {
        final result = await supabase.auth.signUp(
          email: email.text.trim(),
          password: password.text,
          data: {
            'first_name': firstName.text.trim(),
            'middle_name': middleName.text.trim(),
            'last_name': lastName.text.trim(),
            'contact_number': phone.text.trim(),
          },
        );
        if (mounted && result.session == null) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Account created. Check your email to verify it.'),
            ),
          );
        }
        TextInput.finishAutofillContext(shouldSave: true);
      } else {
        await supabase.auth.signInWithPassword(
          email: email.text.trim(),
          password: password.text,
        );
        TextInput.finishAutofillContext(shouldSave: true);
      }
    } on AuthException catch (exception) {
      setState(() => error = exception.message);
    } catch (_) {
      setState(() => error = 'Something went wrong. Please try again.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> signInWithGoogle() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final launched = await supabase.auth.signInWithOAuth(
        OAuthProvider.google,
        redirectTo: kIsWeb ? Uri.base.origin : 'binsmarthome://login-callback',
      );
      if (!launched && mounted) {
        setState(() => error = 'Could not open Google sign-in.');
      }
    } on AuthException catch (exception) {
      if (mounted) setState(() => error = exception.message);
    } catch (_) {
      if (mounted) {
        setState(() => error = 'Something went wrong. Please try again.');
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> sendPasswordReset() async {
    final emailAddress = email.text.trim();
    if (emailAddress.isEmpty || !emailAddress.contains('@')) {
      setState(
        () => error = 'Enter your email address to reset your password.',
      );
      return;
    }

    setState(() {
      busy = true;
      error = null;
    });
    try {
      await supabase.auth.resetPasswordForEmail(emailAddress);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Password reset instructions have been sent.'),
          ),
        );
      }
    } on AuthException catch (exception) {
      if (mounted) setState(() => error = exception.message);
    } catch (_) {
      if (mounted) {
        setState(
          () => error = 'Could not send the reset email. Please try again.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          Image.asset(
            'assets/images/login_kitchen_background.jpg',
            fit: BoxFit.cover,
            errorBuilder: (context, error, stackTrace) =>
                ColoredBox(color: colorScheme.surface),
          ),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
                colors: [
                  Color(0x77081932),
                  Color(0x33112646),
                  Color(0x17112646),
                ],
                stops: [0, 0.52, 1],
              ),
            ),
          ),
          SafeArea(
            child: LayoutBuilder(
              builder: (context, viewport) {
                return SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 28,
                    vertical: 18,
                  ),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: math.max(0.0, viewport.maxHeight - 36),
                    ),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 1480),
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            final isWide = constraints.maxWidth >= 960;
                            final authCard = _AuthCard(
                              key: const ValueKey('auth-card'),
                              signup: signup,
                              busy: busy,
                              error: error,
                              passwordVisible: passwordVisible,
                              rememberMe: rememberMe,
                              onRememberMeChanged: (value) =>
                                  setState(() => rememberMe = value ?? false),
                              onTogglePasswordVisibility: () => setState(
                                () => passwordVisible = !passwordVisible,
                              ),
                              onForgotPassword: sendPasswordReset,
                              onToggle: () => setState(() {
                                signup = !signup;
                                error = null;
                              }),
                              onSubmit: submit,
                              onGoogleSignIn: signInWithGoogle,
                              formKey: formKey,
                              email: email,
                              password: password,
                              firstName: firstName,
                              middleName: middleName,
                              lastName: lastName,
                              phone: phone,
                            );

                            if (isWide) {
                              return SizedBox(
                                height: math
                                    .max(viewport.maxHeight - 36, 850.0)
                                    .toDouble(),
                                child: Row(
                                  children: [
                                    const Expanded(
                                      flex: 11,
                                      child: Padding(
                                        padding: EdgeInsets.only(right: 48),
                                        child: _BrandPanel(),
                                      ),
                                    ),
                                    Expanded(
                                      flex: 8,
                                      child: Center(
                                        child: ConstrainedBox(
                                          constraints: const BoxConstraints(
                                            maxWidth: 480,
                                          ),
                                          child: authCard,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            }

                            return ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 480),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const _MobileAuthHeader(),
                                  const SizedBox(height: 14),
                                  authCard,
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget field(
    TextEditingController controller,
    String label, {
    bool required = true,
    bool emailField = false,
    bool passwordField = false,
  }) {
    final primaryColor = Theme.of(context).colorScheme.primary;
    return TextFormField(
      controller: controller,
      obscureText: passwordField,
      keyboardType: emailField ? TextInputType.emailAddress : null,
      decoration: InputDecoration(
        labelText: label,
        prefixIcon: Icon(
          passwordField
              ? Icons.lock_outline
              : emailField
              ? Icons.email_outlined
              : Icons.person_outline,
          color: primaryColor,
        ),
      ),
      validator: (value) => required && (value == null || value.trim().isEmpty)
          ? '$label is required'
          : null,
    );
  }
}

class _MobileAuthHeader extends StatelessWidget {
  const _MobileAuthHeader();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Align(
      alignment: Alignment.center,
      child: _WaterBounce(
        intensity: 0.28,
        child: Container(
          key: const ValueKey('mobile-auth-brand-bubble'),
          width: double.infinity,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(28),
            border: Border.all(color: Colors.white.withValues(alpha: 0.38)),
            boxShadow: [
              BoxShadow(
                color: colorScheme.primary.withValues(alpha: 0.2),
                blurRadius: 20,
                offset: const Offset(0, 7),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(28),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  color: colorScheme.primary.withValues(alpha: 0.38),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Colors.white.withValues(alpha: 0.2),
                      colorScheme.primary.withValues(alpha: 0.3),
                    ],
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    const _MetallicLogoTile(size: 60, logoSize: 48),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            'BinSmart Home',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 23,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Bringing Smart Living Home.',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.86),
                              fontSize: 12.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _BrandPanel extends StatelessWidget {
  const _BrandPanel();

  @override
  Widget build(BuildContext context) {
    Widget feature(IconData icon, String firstLine, String secondLine) =>
        Expanded(
          child: _WaterBounce(
            intensity: 0.2,
            child: Column(
              children: [
                Container(
                  width: 54,
                  height: 54,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.16),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.3),
                    ),
                  ),
                  child: Icon(icon, color: Colors.white, size: 25),
                ),
                const SizedBox(height: 9),
                Text(
                  '$firstLine\n$secondLine',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.92),
                    fontSize: 13,
                    height: 1.3,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        );

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          _WaterBounce(
            intensity: 0.28,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.13),
                borderRadius: BorderRadius.circular(28),
                border: Border.all(color: Colors.white.withValues(alpha: 0.34)),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.1),
                    blurRadius: 22,
                    offset: const Offset(0, 8),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  const _MetallicLogoTile(size: 76, logoSize: 60),
                  const SizedBox(width: 16),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        'BinSmart Home',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 27,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        'Bringing Smart Living Home.',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.82),
                          fontSize: 14,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 8, right: 28),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Welcome Back,',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 42,
                    height: 1.12,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -1.1,
                    shadows: [
                      Shadow(
                        color: Colors.black.withValues(alpha: 0.28),
                        blurRadius: 14,
                      ),
                    ],
                  ),
                ),
                Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: 'Smart Home',
                        style: TextStyle(
                          color: const Color(0xFF8CCBFF),
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const TextSpan(text: ' Awaits ✦'),
                    ],
                  ),
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 42,
                    height: 1.12,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -1.1,
                    shadows: [
                      Shadow(
                        color: Colors.black.withValues(alpha: 0.28),
                        blurRadius: 14,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'Log in to continue your journey of smarter, easier, and more comfortable living.',
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.94),
                    fontSize: 16,
                    height: 1.55,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
          Row(
            children: [
              feature(Icons.verified_user_outlined, 'Trusted', 'Service'),
              Container(
                height: 78,
                width: 1,
                color: Colors.white.withValues(alpha: 0.2),
              ),
              feature(
                Icons.local_shipping_outlined,
                'Fast & Reliable',
                'Delivery',
              ),
              Container(
                height: 78,
                width: 1,
                color: Colors.white.withValues(alpha: 0.2),
              ),
              feature(Icons.headset_mic_outlined, 'Dedicated', 'Support'),
            ],
          ),
        ],
      ),
    );
  }
}

class _AuthCard extends StatelessWidget {
  const _AuthCard({
    super.key,
    required this.signup,
    required this.busy,
    required this.error,
    required this.passwordVisible,
    required this.rememberMe,
    required this.onRememberMeChanged,
    required this.onTogglePasswordVisibility,
    required this.onForgotPassword,
    required this.onToggle,
    required this.onSubmit,
    required this.onGoogleSignIn,
    required this.formKey,
    required this.email,
    required this.password,
    required this.firstName,
    required this.middleName,
    required this.lastName,
    required this.phone,
  });

  final bool signup;
  final bool busy;
  final String? error;
  final bool passwordVisible;
  final bool rememberMe;
  final ValueChanged<bool?> onRememberMeChanged;
  final VoidCallback onTogglePasswordVisibility;
  final VoidCallback onForgotPassword;
  final VoidCallback onToggle;
  final VoidCallback onSubmit;
  final VoidCallback onGoogleSignIn;
  final GlobalKey<FormState> formKey;
  final TextEditingController email;
  final TextEditingController password;
  final TextEditingController firstName;
  final TextEditingController middleName;
  final TextEditingController lastName;
  final TextEditingController phone;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final horizontalPadding = MediaQuery.sizeOf(context).width < 380
        ? 18.0
        : 24.0;
    Widget transitionText(String text, TextStyle? style) => AnimatedSwitcher(
      duration: const Duration(milliseconds: 260),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(0, 0.12),
            end: Offset.zero,
          ).animate(animation),
          child: child,
        ),
      ),
      child: Text(text, key: ValueKey(text), style: style),
    );

    return _WaterBounce(
      key: const ValueKey('login-card-water-bounce'),
      intensity: 0.28,
      child: Card(
        color: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        clipBehavior: Clip.antiAlias,
        child: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                colorScheme.surface.withValues(alpha: 0.88),
                colorScheme.surfaceContainerHigh.withValues(alpha: 0.78),
                colorScheme.surface.withValues(alpha: 0.88),
              ],
            ),
            borderRadius: BorderRadius.circular(28),
            border: Border.all(
              color: colorScheme.onSurface.withValues(alpha: 0.12),
            ),
            boxShadow: [
              BoxShadow(
                color: colorScheme.shadow.withValues(alpha: 0.12),
                blurRadius: 24,
                offset: const Offset(0, 10),
              ),
              BoxShadow(
                color: colorScheme.surface.withValues(alpha: 0.75),
                blurRadius: 12,
                offset: const Offset(-3, -3),
              ),
            ],
          ),
          child: Stack(
            children: [
              Positioned.fill(
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                  child: const SizedBox.expand(),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  child: Container(
                    height: 92,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Colors.white.withValues(
                            alpha:
                                Theme.of(context).brightness == Brightness.dark
                                ? 0.10
                                : 0.44,
                          ),
                          Colors.white.withValues(alpha: 0),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: EdgeInsets.all(horizontalPadding),
                child: AutofillGroup(
                  child: Form(
                    key: formKey,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        transitionText(
                          signup ? 'Create account' : 'Sign In',
                          Theme.of(context).textTheme.headlineSmall?.copyWith(
                            fontWeight: FontWeight.w800,
                            color: colorScheme.onSurface,
                          ),
                        ),
                        const SizedBox(height: 5),
                        transitionText(
                          signup
                              ? 'Set up your home essentials account.'
                              : 'Enter your credentials to access your account.',
                          TextStyle(
                            color: colorScheme.onSurfaceVariant,
                            fontSize: 13,
                            height: 1.3,
                          ),
                        ),
                        const SizedBox(height: 15),
                        ClipRect(
                          child: AnimatedSize(
                            duration: const Duration(milliseconds: 460),
                            curve: Curves.easeOutBack,
                            alignment: Alignment.topCenter,
                            child: signup
                                ? Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      _FieldWrap(
                                        controller: firstName,
                                        child: TextFormField(
                                          controller: firstName,
                                          decoration: InputDecoration(
                                            labelText: 'First name',
                                            prefixIcon: Icon(
                                              Icons.badge_outlined,
                                              color: colorScheme.primary,
                                            ),
                                          ),
                                          validator: (value) =>
                                              value == null ||
                                                  value.trim().isEmpty
                                              ? 'First name is required'
                                              : null,
                                        ),
                                      ),
                                      const SizedBox(height: 9),
                                      _FieldWrap(
                                        controller: middleName,
                                        child: TextFormField(
                                          controller: middleName,
                                          decoration: InputDecoration(
                                            labelText: 'Middle name (optional)',
                                            prefixIcon: Icon(
                                              Icons.badge_outlined,
                                              color: colorScheme.primary,
                                            ),
                                          ),
                                        ),
                                      ),
                                      const SizedBox(height: 9),
                                      _FieldWrap(
                                        controller: lastName,
                                        child: TextFormField(
                                          controller: lastName,
                                          decoration: InputDecoration(
                                            labelText: 'Last name',
                                            prefixIcon: Icon(
                                              Icons.badge_outlined,
                                              color: colorScheme.primary,
                                            ),
                                          ),
                                          validator: (value) =>
                                              value == null ||
                                                  value.trim().isEmpty
                                              ? 'Last name is required'
                                              : null,
                                        ),
                                      ),
                                      const SizedBox(height: 9),
                                      _FieldWrap(
                                        controller: phone,
                                        child: TextFormField(
                                          controller: phone,
                                          keyboardType: TextInputType.phone,
                                          decoration: InputDecoration(
                                            labelText: 'Contact number',
                                            prefixIcon: Icon(
                                              Icons.phone_outlined,
                                              color: colorScheme.primary,
                                            ),
                                          ),
                                          validator: (value) =>
                                              value == null ||
                                                  value.trim().isEmpty
                                              ? 'Contact number is required'
                                              : null,
                                        ),
                                      ),
                                      const SizedBox(height: 9),
                                    ],
                                  )
                                : const SizedBox.shrink(),
                          ),
                        ),
                        _FieldWrap(
                          controller: email,
                          child: TextFormField(
                            controller: email,
                            keyboardType: TextInputType.emailAddress,
                            autofillHints: signup
                                ? const [
                                    AutofillHints.newUsername,
                                    AutofillHints.email,
                                  ]
                                : const [
                                    AutofillHints.username,
                                    AutofillHints.email,
                                  ],
                            textInputAction: TextInputAction.next,
                            decoration: InputDecoration(
                              labelText: signup ? 'Email' : 'Email address',
                              prefixIcon: Icon(
                                Icons.email_outlined,
                                color: colorScheme.primary,
                              ),
                              filled: true,
                              fillColor: colorScheme.surface.withValues(
                                alpha: 0.9,
                              ),
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 13,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(24),
                                borderSide: BorderSide(
                                  color: colorScheme.outlineVariant,
                                ),
                              ),
                            ),
                            validator: (value) =>
                                value == null || value.trim().isEmpty
                                ? 'Email is required'
                                : null,
                          ),
                        ),
                        const SizedBox(height: 8),
                        _FieldWrap(
                          controller: password,
                          child: TextFormField(
                            controller: password,
                            obscureText: !passwordVisible,
                            autofillHints: [
                              signup
                                  ? AutofillHints.newPassword
                                  : AutofillHints.password,
                            ],
                            textInputAction: TextInputAction.done,
                            onFieldSubmitted: (_) {
                              if (!busy) onSubmit();
                            },
                            decoration: InputDecoration(
                              labelText: 'Password',
                              prefixIcon: Icon(
                                Icons.lock_outline,
                                color: colorScheme.primary,
                              ),
                              suffixIcon: _WaterBounce(
                                intensity: 0.2,
                                child: IconButton(
                                  tooltip: passwordVisible
                                      ? 'Hide password'
                                      : 'Show password',
                                  onPressed: onTogglePasswordVisibility,
                                  icon: Icon(
                                    passwordVisible
                                        ? Icons.visibility_off_outlined
                                        : Icons.visibility_outlined,
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                              filled: true,
                              fillColor: colorScheme.surface.withValues(
                                alpha: 0.9,
                              ),
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 13,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(24),
                                borderSide: BorderSide(
                                  color: colorScheme.outlineVariant,
                                ),
                              ),
                            ),
                            validator: (value) =>
                                value == null || value.trim().isEmpty
                                ? 'Password is required'
                                : null,
                          ),
                        ),
                        if (!signup) ...[
                          const SizedBox(height: 4),
                          Row(
                            children: [
                              Expanded(
                                child: _WaterBounce(
                                  intensity: 0.2,
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(8),
                                    onTap: busy
                                        ? null
                                        : () =>
                                              onRememberMeChanged(!rememberMe),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        SizedBox(
                                          width: 34,
                                          height: 32,
                                          child: Checkbox(
                                            value: rememberMe,
                                            onChanged: busy
                                                ? null
                                                : onRememberMeChanged,
                                            visualDensity:
                                                VisualDensity.compact,
                                          ),
                                        ),
                                        Flexible(
                                          child: Text(
                                            'Remember me',
                                            style: Theme.of(
                                              context,
                                            ).textTheme.labelMedium,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              _WaterBounce(
                                intensity: 0.2,
                                child: TextButton(
                                  onPressed: busy ? null : onForgotPassword,
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 4,
                                    ),
                                  ),
                                  child: const Text('Forgot password?'),
                                ),
                              ),
                            ],
                          ),
                        ],
                        const SizedBox(height: 5),
                        _MetallicActionButton(
                          onPressed: busy ? null : onSubmit,
                          icon: busy
                              ? Icons.hourglass_top_rounded
                              : signup
                              ? Icons.person_add_alt_1_rounded
                              : Icons.login_rounded,
                          label: busy
                              ? 'Please wait...'
                              : signup
                              ? 'Create account'
                              : 'Log In',
                          height: 50,
                          tapBounce: true,
                        ),
                        ClipRect(
                          child: AnimatedSize(
                            duration: const Duration(milliseconds: 320),
                            curve: Curves.easeInOutCubicEmphasized,
                            alignment: Alignment.topCenter,
                            child: signup
                                ? const SizedBox.shrink()
                                : Column(
                                    children: [
                                      const SizedBox(height: 12),
                                      Row(
                                        children: [
                                          const Expanded(child: Divider()),
                                          Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 12,
                                            ),
                                            child: Text(
                                              'or continue with',
                                              style: TextStyle(
                                                color: colorScheme
                                                    .onSurfaceVariant,
                                                fontSize: 12,
                                              ),
                                            ),
                                          ),
                                          const Expanded(child: Divider()),
                                        ],
                                      ),
                                      const SizedBox(height: 10),
                                      _WaterBounce(
                                        intensity: 0.2,
                                        child: OutlinedButton.icon(
                                          onPressed: busy
                                              ? null
                                              : onGoogleSignIn,
                                          icon: const _GoogleMark(),
                                          label: const Text(
                                            'Continue with Google',
                                          ),
                                          style: OutlinedButton.styleFrom(
                                            minimumSize: const Size.fromHeight(
                                              46,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                          ),
                        ),
                        if (error != null) ...[
                          const SizedBox(height: 10),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 12,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFFF0F0),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: const Color(0xFFFFD5D5),
                              ),
                            ),
                            child: Text(
                              error!,
                              style: const TextStyle(color: Color(0xFFC0392B)),
                            ),
                          ),
                        ],
                        const SizedBox(height: 2),
                        _WaterBounce(
                          intensity: 0.2,
                          child: TextButton(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(vertical: 8),
                            ),
                            onPressed: busy ? null : onToggle,
                            child: transitionText(
                              signup
                                  ? 'Already have an account? Log in'
                                  : 'New here? Create an account',
                              const TextStyle(fontWeight: FontWeight.w600),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GoogleMark extends StatelessWidget {
  const _GoogleMark();

  @override
  Widget build(BuildContext context) {
    return const SizedBox(
      width: 20,
      height: 20,
      child: CustomPaint(painter: _GoogleMarkPainter()),
    );
  }
}

class _GoogleMarkPainter extends CustomPainter {
  const _GoogleMarkPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width * 0.38;
    final circle = Rect.fromCircle(center: center, radius: radius);
    const strokeWidth = 3.5;
    final colors = [
      const Color(0xFFEA4335),
      const Color(0xFFFBBC05),
      const Color(0xFF34A853),
      const Color(0xFF4285F4),
    ];
    final starts = [
      -140 * math.pi / 180,
      -48 * math.pi / 180,
      44 * math.pi / 180,
      136 * math.pi / 180,
    ];

    for (var i = 0; i < colors.length; i++) {
      canvas.drawArc(
        circle,
        starts[i],
        84 * math.pi / 180,
        false,
        Paint()
          ..color = colors[i]
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeWidth
          ..strokeCap = StrokeCap.butt,
      );
    }

    canvas.drawLine(
      center,
      Offset(center.dx + radius + 1, center.dy),
      Paint()
        ..color = const Color(0xFF4285F4)
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.butt,
    );
  }

  @override
  bool shouldRepaint(covariant _GoogleMarkPainter oldDelegate) => false;
}

class _FieldWrap extends StatefulWidget {
  const _FieldWrap({required this.controller, required this.child});

  final TextEditingController controller;
  final Widget child;

  @override
  State<_FieldWrap> createState() => _FieldWrapState();
}

class _FieldWrapState extends State<_FieldWrap>
    with SingleTickerProviderStateMixin {
  late final AnimationController _typingController;
  late final Animation<double> _typingScale;
  late String _previousText;

  @override
  void initState() {
    super.initState();
    _previousText = widget.controller.text;
    _typingController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 190),
    );
    _typingScale = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1,
          end: 1.035,
        ).chain(CurveTween(curve: Curves.easeOutBack)),
        weight: 42,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1.035,
          end: 1,
        ).chain(CurveTween(curve: Curves.easeInOut)),
        weight: 58,
      ),
    ]).animate(_typingController);
    widget.controller.addListener(_handleTextChanged);
  }

  @override
  void didUpdateWidget(covariant _FieldWrap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_handleTextChanged);
      _previousText = widget.controller.text;
      widget.controller.addListener(_handleTextChanged);
    }
  }

  void _handleTextChanged() {
    final text = widget.controller.text;
    if (text == _previousText) return;
    _previousText = text;
    if (!MediaQuery.disableAnimationsOf(context)) {
      _typingController.forward(from: 0);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleTextChanged);
    _typingController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _WaterBounce(
      intensity: 0.16,
      child: ScaleTransition(scale: _typingScale, child: widget.child),
    );
  }
}

class Product {
  Product(this.data, {this.soldCount = 0});
  final Map<String, dynamic> data;
  final int soldCount;
  dynamic get id => data['id'];
  String get name => model;
  String get model => text(['model', 'model_name'], '');
  String get category => text(['category', 'category_name', 'type'], '');
  String get description => text(['description', 'details'], '');
  String get image =>
      text(['image_url', 'image', 'photo_url', 'product_image'], '');
  List<String> get images {
    final values = _decodeProductMetadata(
      data['gallery_images'] ?? data['image_urls'] ?? data['images'],
    );
    final gallery = switch (values) {
      List<dynamic> list =>
        list
            .whereType<String>()
            .map((url) => url.trim())
            .where((url) => url.isNotEmpty),
      String value =>
        value
            .split(RegExp(r'[\r\n,]+'))
            .map((url) => url.trim())
            .where((url) => url.isNotEmpty),
      _ => const <String>[],
    };
    return {if (image.isNotEmpty) image, ...gallery}.toList();
  }

  List<ProductDetailEntry> get keyFeatures =>
      _productDetailEntries(data['key_features'] ?? data['features']);
  List<ProductDetailEntry> get specifications {
    final explicit =
        data['specifications'] ?? data['specs'] ?? data['attributes'];
    final entries = _productDetailEntries(explicit);
    if (entries.isNotEmpty) return entries;

    const reservedKeys = {
      'id',
      'model',
      'model_name',
      'category',
      'category_name',
      'type',
      'description',
      'details',
      'image_url',
      'image',
      'photo_url',
      'product_image',
      'gallery_images',
      'image_urls',
      'images',
      'key_features',
      'features',
      'specifications',
      'specs',
      'attributes',
      'price',
      'unit_price',
      'stock',
      'quantity',
      'average_rating',
      'review_count',
      'created_at',
      'updated_at',
      'active_discount_sale_price',
      'active_discount_original_price',
    };
    return data.entries
        .where(
          (entry) =>
              !reservedKeys.contains(entry.key.toLowerCase()) &&
              (entry.value is String ||
                  entry.value is num ||
                  entry.value is bool) &&
              '${entry.value}'.trim().isNotEmpty,
        )
        .map(
          (entry) => ProductDetailEntry(
            _productFieldLabel(entry.key),
            '${entry.value}',
          ),
        )
        .toList();
  }

  double get averageRating =>
      double.tryParse('${data['average_rating'] ?? 0}') ?? 0;
  int get reviewCount => int.tryParse('${data['review_count'] ?? 0}') ?? 0;
  double get _basePrice =>
      double.tryParse('${data['price'] ?? data['unit_price'] ?? 0}') ?? 0;
  double get regularPrice {
    if (!hasDiscount) return _basePrice;
    return double.parse('${data['active_discount_original_price']}');
  }

  double? get discountSalePrice {
    final salePrice = double.tryParse('${data['active_discount_sale_price']}');
    final originalPrice = double.tryParse(
      '${data['active_discount_original_price']}',
    );
    if (salePrice == null ||
        originalPrice == null ||
        !salePrice.isFinite ||
        !originalPrice.isFinite ||
        salePrice < 0 ||
        salePrice >= originalPrice) {
      return null;
    }
    return salePrice;
  }

  double get price => discountSalePrice ?? regularPrice;
  bool get hasDiscount => discountSalePrice != null;
  int get discountPercentage {
    if (!hasDiscount || regularPrice <= 0) return 0;
    return ((regularPrice - price) / regularPrice * 100).round();
  }

  int get stock =>
      int.tryParse('${data['stock'] ?? data['quantity'] ?? 0}') ?? 0;
  String text(List<String> keys, String fallback) => keys
      .map((key) => data[key])
      .firstWhere(
        (value) => value != null && '$value'.trim().isNotEmpty,
        orElse: () => fallback,
      )
      .toString();
}

class ProductDetailEntry {
  const ProductDetailEntry(this.label, this.value);

  final String label;
  final String value;
}

dynamic _decodeProductMetadata(dynamic value) {
  if (value is! String) return value;
  try {
    return jsonDecode(value);
  } on FormatException {
    return value;
  }
}

List<ProductDetailEntry> _productDetailEntries(dynamic rawValue) {
  final value = _decodeProductMetadata(rawValue);
  if (value is Map) {
    final map = Map<String, dynamic>.from(value);
    final label = map['label'] ?? map['name'] ?? map['title'];
    if (label != null) {
      final detail = map['value'] ?? map['description'];
      return [
        ProductDetailEntry(
          '$label'.trim(),
          detail == null ? '' : '$detail'.trim(),
        ),
      ];
    }
    return map.entries
        .where((entry) => entry.value != null)
        .map(
          (entry) => ProductDetailEntry(
            _productFieldLabel(entry.key),
            '${entry.value}'.trim(),
          ),
        )
        .where((entry) => entry.label.isNotEmpty && entry.value.isNotEmpty)
        .toList();
  }
  if (value is List) {
    return value
        .map((item) {
          if (item is Map) {
            final map = Map<String, dynamic>.from(item);
            final label = map['label'] ?? map['name'] ?? map['title'];
            if (label == null) return null;
            final detail = map['value'] ?? map['description'];
            return ProductDetailEntry(
              '$label'.trim(),
              detail == null ? '' : '$detail'.trim(),
            );
          }
          final label = '$item'.trim();
          return label.isEmpty ? null : ProductDetailEntry(label, '');
        })
        .whereType<ProductDetailEntry>()
        .where((entry) => entry.label.isNotEmpty)
        .toList();
  }
  if (value is String) {
    return value
        .split(RegExp(r'[\r\n]+'))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .map((line) => ProductDetailEntry(line, ''))
        .toList();
  }
  return const [];
}

String _productFieldLabel(String key) {
  final words = key
      .replaceAllMapped(
        RegExp(r'([a-z0-9])([A-Z])'),
        (match) => '${match[1]} ${match[2]}',
      )
      .replaceAll(RegExp(r'[_-]+'), ' ')
      .trim()
      .split(RegExp(r'\s+'));
  return words
      .map(
        (word) => word.isEmpty
            ? word
            : '${word[0].toUpperCase()}${word.substring(1)}',
      )
      .join(' ');
}

String productInquiryMessage(Product product) {
  final details = <String>[
    'Product inquiry',
    'Model: ${product.name}',
    'Category: ${product.category.isEmpty ? 'Not specified' : product.category}',
    'Price: ${formatPrice(product.price)}',
    if (product.image.isNotEmpty) 'Image: ${product.image}',
  ];
  return details.join('\n');
}

String? productInquiryImageUrl(String body) {
  if (!body.startsWith('Product inquiry\n')) return null;
  for (final line in body.split('\n')) {
    if (!line.startsWith('Image: ')) continue;
    final uri = Uri.tryParse(line.substring('Image: '.length).trim());
    if (uri != null &&
        (uri.scheme == 'https' || uri.scheme == 'http') &&
        uri.host.isNotEmpty) {
      return uri.toString();
    }
  }
  return null;
}

String productInquiryDisplayText(String body) {
  if (productInquiryImageUrl(body) == null) return body;
  return body
      .split('\n')
      .where((line) => !line.startsWith('Image: '))
      .join('\n');
}

bool isSaleOrDiscountNotification(Map<String, dynamic> notification) {
  if (notification['notification_type'] != 'announcement') return false;
  final content =
      '${notification['title'] ?? ''} ${notification['body'] ?? ''}';
  return RegExp(
    r'\b(?:discount(?:s|ed)?|sales?)\b',
    caseSensitive: false,
  ).hasMatch(content);
}

enum NotificationCategory { all, announcements, orderUpdates }

List<Map<String, dynamic>> filterNotificationsByCategory(
  List<Map<String, dynamic>> notifications,
  NotificationCategory category,
) {
  if (category == NotificationCategory.all) return notifications;
  final notificationType = category == NotificationCategory.announcements
      ? 'announcement'
      : 'order';
  return notifications
      .where(
        (notification) => notification['notification_type'] == notificationType,
      )
      .toList();
}

Product? findSaleNotificationProduct(
  Map<String, dynamic> notification,
  Iterable<Product> products,
) {
  if (!isSaleOrDiscountNotification(notification)) return null;

  String normalize(String value) => value
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ');

  final content = normalize(
    '${notification['title'] ?? ''} ${notification['body'] ?? ''}',
  );
  final paddedContent = ' $content ';
  final matches = products.where((product) {
    final model = normalize(product.model);
    return model.isNotEmpty && paddedContent.contains(' $model ');
  }).toList();
  if (matches.isEmpty) return null;

  matches.sort(
    (first, second) =>
        normalize(second.model).length.compareTo(normalize(first.model).length),
  );
  final longestMatchLength = normalize(matches.first.model).length;
  final longestMatches = matches
      .where((product) => normalize(product.model).length == longestMatchLength)
      .toList();
  return longestMatches.length == 1 ? longestMatches.single : null;
}

class _ProductPrice extends StatelessWidget {
  const _ProductPrice({required this.product, this.compact = false});

  final Product product;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final saleStyle = TextStyle(
      color: product.hasDiscount
          ? const Color(0xFFE53955)
          : colorScheme.primary,
      fontWeight: FontWeight.w800,
      fontSize: compact ? 16 : 22,
    );
    if (!product.hasDiscount) {
      return Text(
        formatPrice(product.price),
        maxLines: compact ? 1 : null,
        overflow: compact ? TextOverflow.ellipsis : null,
        style: saleStyle,
      );
    }

    if (compact) {
      return Row(
        children: [
          Expanded(
            child: FittedBox(
              alignment: Alignment.centerLeft,
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(formatPrice(product.price), style: saleStyle),
                  const SizedBox(width: 6),
                  Text(
                    formatPrice(product.regularPrice),
                    style: TextStyle(
                      color: colorScheme.onSurfaceVariant,
                      fontSize: 11,
                      decoration: TextDecoration.lineThrough,
                    ),
                  ),
                  const SizedBox(width: 6),
                  _discountBadge(colorScheme),
                ],
              ),
            ),
          ),
        ],
      );
    }
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 6,
      runSpacing: 3,
      children: [
        Text(formatPrice(product.price), style: saleStyle),
        Text(
          formatPrice(product.regularPrice),
          style: TextStyle(
            color: colorScheme.onSurfaceVariant,
            fontSize: 13,
            decoration: TextDecoration.lineThrough,
          ),
        ),
        _discountBadge(colorScheme),
      ],
    );
  }

  Widget _discountBadge(ColorScheme colorScheme) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
    decoration: BoxDecoration(
      color: colorScheme.primaryContainer,
      borderRadius: BorderRadius.circular(8),
    ),
    child: Text(
      '-${product.discountPercentage}%',
      style: TextStyle(
        color: colorScheme.onPrimaryContainer,
        fontWeight: FontWeight.w700,
        fontSize: compact ? 10 : 11,
      ),
    ),
  );
}

class _MetallicActionButton extends StatefulWidget {
  const _MetallicActionButton({
    required this.label,
    required this.onPressed,
    this.icon,
    this.height = 48,
    this.tint,
    this.tapBounce = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final double height;
  final Color? tint;
  final bool tapBounce;

  @override
  State<_MetallicActionButton> createState() => _MetallicActionButtonState();
}

class _MetallicActionButtonState extends State<_MetallicActionButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _tapController;
  late final Animation<double> _tapScale;

  @override
  void initState() {
    super.initState();
    _tapController = AnimationController(
      duration: const Duration(milliseconds: 280),
      vsync: this,
    );
    _tapScale = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1,
          end: 0.98,
        ).chain(CurveTween(curve: Curves.easeOutCubic)),
        weight: 25,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 0.98,
          end: 1.015,
        ).chain(CurveTween(curve: Curves.easeOutCubic)),
        weight: 35,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1.015,
          end: 1,
        ).chain(CurveTween(curve: Curves.easeInOutCubic)),
        weight: 40,
      ),
    ]).animate(_tapController);
  }

  @override
  void dispose() {
    _tapController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final enabled = widget.onPressed != null;
    final radius = BorderRadius.circular(14);
    final primary = widget.tint ?? colorScheme.primary;
    const metallicForeground = Colors.white;

    return ScaleTransition(
      scale: _tapScale,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: widget.onPressed == null
              ? null
              : () {
                  if (widget.tapBounce &&
                      !MediaQuery.disableAnimationsOf(context)) {
                    _tapController.forward(from: 0);
                  }
                  widget.onPressed!();
                },
          borderRadius: radius,
          child: Ink(
            height: widget.height,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: enabled
                    ? [
                        Color.lerp(primary, const Color(0xFFD8E1DC), 0.38)!,
                        Color.lerp(primary, const Color(0xFF9EAEA5), 0.28)!,
                        Color.lerp(primary, Colors.black, 0.22)!,
                      ]
                    : [
                        colorScheme.surfaceContainerHighest,
                        colorScheme.surfaceContainer,
                      ],
              ),
              borderRadius: radius,
              border: Border.all(
                color: Colors.white.withValues(alpha: enabled ? 0.72 : 0.24),
              ),
            ),
            child: Stack(
              fit: StackFit.expand,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.center,
                      colors: [
                        Colors.white.withValues(alpha: enabled ? 0.24 : 0.12),
                        Colors.white.withValues(alpha: 0),
                      ],
                    ),
                    borderRadius: radius,
                  ),
                ),
                Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (widget.icon != null) ...[
                          Icon(
                            widget.icon,
                            size: 18,
                            color: enabled
                                ? metallicForeground
                                : colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 7),
                        ],
                        Flexible(
                          child: Text(
                            widget.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: enabled
                                  ? metallicForeground
                                  : colorScheme.onSurfaceVariant,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class CartEntry {
  CartEntry(this.product, {this.quantity = 1});

  final Product product;
  int quantity;
}

class _ProductRatingSummary extends StatelessWidget {
  const _ProductRatingSummary({
    required this.average,
    required this.count,
    this.compact = false,
  });

  final double average;
  final int count;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    if (count <= 0) return const SizedBox.shrink();

    final colorScheme = Theme.of(context).colorScheme;
    final starSize = compact ? 14.0 : 18.0;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var index = 1; index <= 5; index++)
          Icon(
            average >= index
                ? Icons.star_rounded
                : average >= index - 0.5
                ? Icons.star_half_rounded
                : Icons.star_outline_rounded,
            size: starSize,
            color: colorScheme.secondary,
          ),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            '${average.toStringAsFixed(1)} ($count)',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: colorScheme.onSurfaceVariant,
              fontSize: compact ? 11 : 13,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }
}

class _ProductReviewsSection extends StatefulWidget {
  const _ProductReviewsSection({required this.product});

  final Product product;

  @override
  State<_ProductReviewsSection> createState() => _ProductReviewsSectionState();
}

String maskReviewCustomerName(String name) {
  final visibleName = name.trim().replaceAll(RegExp(r'\s+'), '').toLowerCase();
  if (visibleName.isEmpty) return 'Customer';
  final characters = visibleName.runes.toList();
  final first = String.fromCharCode(characters.first);
  if (characters.length == 1) return '$first********';
  return '$first********${String.fromCharCode(characters.last)}';
}

class _ProductReviewsSectionState extends State<_ProductReviewsSection> {
  late Future<List<Map<String, dynamic>>> reviews;

  @override
  void initState() {
    super.initState();
    reviews = loadReviews();
  }

  Future<List<Map<String, dynamic>>> loadReviews() async {
    final rows =
        await supabase.rpc(
              'get_product_reviews',
              params: {'p_product_id': '${widget.product.id}'},
            )
            as List;
    return rows.map((row) => Map<String, dynamic>.from(row)).toList();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Customer feedback',
          style: Theme.of(
            context,
          ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 8),
        _ProductRatingSummary(
          average: widget.product.averageRating,
          count: widget.product.reviewCount,
        ),
        const SizedBox(height: 8),
        FutureBuilder<List<Map<String, dynamic>>>(
          future: reviews,
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting) {
              return const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Center(child: CircularProgressIndicator()),
              );
            }
            if (snapshot.hasError) {
              return Text(
                'Could not load product feedback: ${snapshot.error}',
                style: TextStyle(color: colorScheme.error),
              );
            }
            final entries = snapshot.data ?? const [];
            if (entries.isEmpty) {
              return Text(
                'No feedback yet. Ratings appear after a customer receives their order.',
                style: TextStyle(color: colorScheme.onSurfaceVariant),
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final review in entries) ...[
                  Builder(
                    builder: (context) {
                      final comment = '${review['comment'] ?? ''}'.trim();
                      final rawImageUrls = review['image_urls'];
                      final imageUrls = rawImageUrls is List
                          ? rawImageUrls.whereType<String>().take(3).toList()
                          : const <String>[];
                      return Container(
                        width: double.infinity,
                        margin: const EdgeInsets.only(top: 8),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: colorScheme.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                for (var index = 0; index < 5; index++)
                                  Icon(
                                    index < (review['rating'] as num).toInt()
                                        ? Icons.star_rounded
                                        : Icons.star_outline_rounded,
                                    size: 16,
                                    color: colorScheme.secondary,
                                  ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    maskReviewCustomerName(
                                      '${review['masked_name'] ?? 'Customer'}',
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelMedium
                                        ?.copyWith(fontWeight: FontWeight.w700),
                                  ),
                                ),
                                Text(
                                  _formatOrderDateTime(review['created_at']),
                                  style: Theme.of(context).textTheme.labelSmall
                                      ?.copyWith(
                                        color: colorScheme.onSurfaceVariant,
                                      ),
                                ),
                              ],
                            ),
                            if (comment.isNotEmpty) ...[
                              const SizedBox(height: 6),
                              Text(
                                comment,
                                style: TextStyle(
                                  color: colorScheme.onSurface,
                                  height: 1.4,
                                ),
                              ),
                            ],
                            if (imageUrls.isNotEmpty) ...[
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  for (final imageUrl in imageUrls)
                                    ClipRRect(
                                      borderRadius: BorderRadius.circular(10),
                                      child: Image.network(
                                        imageUrl,
                                        width: 84,
                                        height: 84,
                                        fit: BoxFit.cover,
                                        errorBuilder: (_, _, _) => Container(
                                          width: 84,
                                          height: 84,
                                          color: colorScheme.surfaceContainer,
                                          alignment: Alignment.center,
                                          child: Icon(
                                            Icons.image_not_supported_outlined,
                                            color: colorScheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      );
                    },
                  ),
                ],
              ],
            );
          },
        ),
      ],
    );
  }
}

Future<void> openSaleNotificationProduct(
  BuildContext context,
  Product product, {
  VoidCallback? onAdd,
  VoidCallback? onBuyNow,
  VoidCallback? onMessage,
}) async {
  if (!product.hasDiscount) {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Discount ended'),
        content: const Text(
          'Sorry, this discount has already ended. Stay updated for more sales!',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Got it'),
          ),
        ],
      ),
    );
    return;
  }

  await openProductDetails(
    context,
    product,
    onAdd: onAdd,
    onBuyNow: onBuyNow,
    onMessage: onMessage,
  );
}

Future<void> openProductDetails(
  BuildContext context,
  Product product, {
  VoidCallback? onAdd,
  VoidCallback? onBuyNow,
  VoidCallback? onMessage,
}) {
  return Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => ProductDetailsPage(
        product: product,
        onAdd: onAdd,
        onBuyNow: onBuyNow,
        onMessage: onMessage,
      ),
    ),
  );
}

class _ProductImageGallery extends StatefulWidget {
  const _ProductImageGallery({required this.product});

  final Product product;

  @override
  State<_ProductImageGallery> createState() => _ProductImageGalleryState();
}

class _ProductImageFrameClipper extends CustomClipper<ui.Path> {
  @override
  ui.Path getClip(Size size) {
    final width = size.width;
    final height = size.height;
    return ui.Path()
      ..moveTo(width * 0.035, height * 0.205)
      ..lineTo(width * 0.405, height * 0.205)
      ..cubicTo(
        width * 0.535,
        height * 0.205,
        width * 0.515,
        height * 0.075,
        width * 0.635,
        height * 0.075,
      )
      ..lineTo(width * 0.945, height * 0.075)
      ..cubicTo(
        width * 0.975,
        height * 0.075,
        width * 0.98,
        height * 0.105,
        width * 0.98,
        height * 0.145,
      )
      ..lineTo(width * 0.98, height * 0.91)
      ..cubicTo(
        width * 0.98,
        height * 0.95,
        width * 0.955,
        height * 0.975,
        width * 0.92,
        height * 0.975,
      )
      ..lineTo(width * 0.08, height * 0.975)
      ..cubicTo(
        width * 0.045,
        height * 0.975,
        width * 0.02,
        height * 0.95,
        width * 0.02,
        height * 0.91,
      )
      ..lineTo(width * 0.02, height * 0.24)
      ..cubicTo(
        width * 0.02,
        height * 0.22,
        width * 0.025,
        height * 0.205,
        width * 0.035,
        height * 0.205,
      )
      ..close();
  }

  @override
  bool shouldReclip(covariant _ProductImageFrameClipper oldClipper) => false;
}

class _ProductImageBrandPanelClipper extends CustomClipper<ui.Path> {
  @override
  ui.Path getClip(Size size) {
    final width = size.width;
    final height = size.height;
    return ui.Path()
      ..moveTo(width * 0.035, height * 0.015)
      ..lineTo(width * 0.95, height * 0.015)
      ..cubicTo(
        width * 0.98,
        height * 0.015,
        width * 0.98,
        height * 0.045,
        width * 0.98,
        height * 0.075,
      )
      ..lineTo(width * 0.635, height * 0.075)
      ..cubicTo(
        width * 0.515,
        height * 0.075,
        width * 0.535,
        height * 0.205,
        width * 0.405,
        height * 0.205,
      )
      ..lineTo(width * 0.035, height * 0.205)
      ..cubicTo(
        width * 0.02,
        height * 0.205,
        width * 0.02,
        height * 0.19,
        width * 0.02,
        height * 0.17,
      )
      ..lineTo(width * 0.02, height * 0.05)
      ..cubicTo(
        width * 0.02,
        height * 0.025,
        width * 0.025,
        height * 0.015,
        width * 0.035,
        height * 0.015,
      )
      ..close();
  }

  @override
  bool shouldReclip(covariant _ProductImageBrandPanelClipper oldClipper) =>
      false;
}

class _ProductImageFrameBorderPainter extends CustomPainter {
  const _ProductImageFrameBorderPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = _ProductImageFrameClipper().getClip(size);
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4
        ..color = Color.lerp(color, Colors.white, 0.72)!,
    );
  }

  @override
  bool shouldRepaint(covariant _ProductImageFrameBorderPainter oldDelegate) =>
      color != oldDelegate.color;
}

class _ProductImageGalleryState extends State<_ProductImageGallery> {
  int selectedIndex = 0;

  void _showImage(BuildContext context, String image) {
    showDialog<void>(
      context: context,
      builder: (context) => Dialog(
        child: InteractiveViewer(
          child: Image.network(
            image,
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => Icon(
              Icons.image_not_supported_outlined,
              size: 60,
              color: Theme.of(context).colorScheme.primary,
            ),
          ),
        ),
      ),
    );
  }

  Widget _image(String? url, {BoxFit fit = BoxFit.cover}) {
    final colorScheme = Theme.of(context).colorScheme;
    if (url == null || url.isEmpty) {
      return ColoredBox(
        color: colorScheme.surfaceContainerHighest,
        child: Icon(
          Icons.kitchen_outlined,
          size: 48,
          color: colorScheme.primary,
        ),
      );
    }
    return Image.network(
      url,
      fit: fit,
      errorBuilder: (_, _, _) => ColoredBox(
        color: colorScheme.surfaceContainerHighest,
        child: Icon(
          Icons.image_not_supported_outlined,
          size: 40,
          color: colorScheme.primary,
        ),
      ),
    );
  }

  Widget _brandHeader({
    required double availableWidth,
    required double availableHeight,
  }) {
    const silver = Color(0xFFD9E0E6);
    final logoSize = math.min(42.0, availableHeight * 0.82);
    final gap = math.min(8.0, availableWidth * 0.025);
    final titleSize = math.min(18.0, availableHeight * 0.38);

    return Row(
      key: const ValueKey('product-image-brand-header'),
      mainAxisSize: MainAxisSize.max,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        SizedBox(
          key: const ValueKey('product-image-brand-logo'),
          width: logoSize,
          height: logoSize,
          child: ColorFiltered(
            colorFilter: const ColorFilter.mode(silver, BlendMode.srcIn),
            child: Image.asset(
              'assets/images/binsmart_symbol.png',
              fit: BoxFit.contain,
            ),
          ),
        ),
        SizedBox(width: gap),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.max,
            children: [
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  'BinSmart Home',
                  maxLines: 1,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: titleSize,
                    fontWeight: FontWeight.w800,
                    height: 1.1,
                  ),
                ),
              ),
              SizedBox(height: math.min(3.0, availableHeight * 0.06)),
              Row(
                children: [
                  Expanded(
                    child: Container(
                      height: 1,
                      color: silver.withValues(alpha: 0.9),
                    ),
                  ),
                  Flexible(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 5),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          'APPLIANCE STORE',
                          maxLines: 1,
                          style: TextStyle(
                            color: silver,
                            fontSize: 8,
                            letterSpacing: 1.35,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Expanded(
                    child: Container(
                      height: 1,
                      color: silver.withValues(alpha: 0.9),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final images = widget.product.images;
    final selectedImage = images.isEmpty
        ? null
        : images[selectedIndex.clamp(0, images.length - 1)];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AspectRatio(
          aspectRatio: 1.12,
          child: Container(
            key: const ValueKey('product-image-frame'),
            margin: const EdgeInsets.all(3),
            padding: const EdgeInsets.all(5),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color.lerp(colorScheme.primary, Colors.white, 0.48)!,
                  colorScheme.primary,
                  Color.lerp(colorScheme.primary, Colors.black, 0.32)!,
                  Color.lerp(colorScheme.primary, Colors.white, 0.18)!,
                ],
                stops: const [0, 0.28, 0.76, 1],
              ),
              borderRadius: BorderRadius.circular(23),
              border: Border.all(
                color: Color.lerp(colorScheme.primary, Colors.white, 0.56)!,
                width: 1.4,
              ),
              boxShadow: [
                BoxShadow(
                  color: colorScheme.primary.withValues(alpha: 0.30),
                  blurRadius: 16,
                  spreadRadius: 1,
                  offset: const Offset(0, 5),
                ),
              ],
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    ClipPath(
                      clipper: _ProductImageFrameClipper(),
                      child: Material(
                        color: colorScheme.surfaceContainerHighest,
                        child: InkWell(
                          onTap: selectedImage == null
                              ? null
                              : () => _showImage(context, selectedImage),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              _image(selectedImage),
                              if (images.length > 1)
                                Positioned(
                                  right: 10,
                                  bottom: 10,
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: Colors.black.withValues(
                                        alpha: 0.58,
                                      ),
                                      borderRadius: BorderRadius.circular(20),
                                    ),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 9,
                                        vertical: 4,
                                      ),
                                      child: Text(
                                        '${selectedIndex + 1}/${images.length}',
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 11,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    ClipPath(
                      key: const ValueKey('product-image-brand-panel'),
                      clipper: _ProductImageBrandPanelClipper(),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [
                              Color.lerp(
                                colorScheme.primary,
                                Colors.white,
                                0.38,
                              )!,
                              colorScheme.primary,
                              Color.lerp(
                                colorScheme.primary,
                                Colors.black,
                                0.18,
                              )!,
                            ],
                          ),
                        ),
                        child: const SizedBox.expand(),
                      ),
                    ),
                    IgnorePointer(
                      child: CustomPaint(
                        painter: _ProductImageFrameBorderPainter(
                          colorScheme.primary,
                        ),
                      ),
                    ),
                    Positioned(
                      left: constraints.maxWidth * 0.07,
                      top: constraints.maxHeight * 0.035,
                      width: constraints.maxWidth * 0.52,
                      height: constraints.maxHeight * 0.155,
                      child: _brandHeader(
                        availableWidth: constraints.maxWidth * 0.52,
                        availableHeight: constraints.maxHeight * 0.155,
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
        if (images.length > 1) ...[
          const SizedBox(height: 8),
          SizedBox(
            height: 46,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              itemCount: images.length,
              separatorBuilder: (_, _) => const SizedBox(width: 7),
              itemBuilder: (context, index) {
                final selected = index == selectedIndex;
                return GestureDetector(
                  onTap: () => setState(() => selectedIndex = index),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    width: 46,
                    decoration: BoxDecoration(
                      border: Border.all(
                        color: selected
                            ? colorScheme.primary
                            : colorScheme.outlineVariant,
                        width: selected ? 2 : 1,
                      ),
                      borderRadius: BorderRadius.circular(9),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: _image(images[index]),
                  ),
                );
              },
            ),
          ),
        ],
      ],
    );
  }
}

class _ProductFeaturesSection extends StatelessWidget {
  const _ProductFeaturesSection({required this.features});

  final List<ProductDetailEntry> features;

  IconData _iconFor(String label) {
    final value = label.toLowerCase();
    if (value.contains('energy') || value.contains('efficient')) {
      return Icons.bolt_rounded;
    }
    if (value.contains('warranty') || value.contains('coverage')) {
      return Icons.verified_user_outlined;
    }
    if (value.contains('delivery') || value.contains('shipping')) {
      return Icons.local_shipping_outlined;
    }
    if (value.contains('stock') || value.contains('available')) {
      return Icons.inventory_2_outlined;
    }
    return Icons.check_circle_outline_rounded;
  }

  @override
  Widget build(BuildContext context) {
    if (features.isEmpty) return const SizedBox.shrink();
    final colorScheme = Theme.of(context).colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Key features',
              style: Theme.of(
                context,
              ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 10),
            SizedBox(
              height: 70,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: features.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (context, index) {
                  final feature = features[index];
                  return Container(
                    width: 104,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: colorScheme.primaryContainer.withValues(
                        alpha: 0.42,
                      ),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          _iconFor(feature.label),
                          size: 18,
                          color: colorScheme.primary,
                        ),
                        const SizedBox(height: 3),
                        Text(
                          feature.label,
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        if (feature.value.isNotEmpty)
                          Text(
                            feature.value,
                            textAlign: TextAlign.center,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(
                                  color: colorScheme.onSurfaceVariant,
                                  fontSize: 9,
                                ),
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ProductAboutSection extends StatelessWidget {
  const _ProductAboutSection({required this.product});

  final Product product;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final specifications = product.specifications;
    if (product.description.isEmpty && specifications.isEmpty) {
      return const SizedBox.shrink();
    }
    return Card(
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              product.description.isNotEmpty
                  ? 'Product description'
                  : 'Product specifications',
              style: Theme.of(
                context,
              ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w800),
            ),
            if (product.description.isNotEmpty) ...[
              const SizedBox(height: 7),
              Text(
                product.description,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
            ],
            if (specifications.isNotEmpty) ...[
              if (product.description.isNotEmpty) const SizedBox(height: 8),
              for (final item in specifications) ...[
                Divider(height: 1, color: colorScheme.outlineVariant),
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        flex: 4,
                        child: Text(
                          item.label,
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(color: colorScheme.onSurfaceVariant),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        flex: 6,
                        child: Text(
                          item.value,
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class ProductDetailsPage extends StatelessWidget {
  const ProductDetailsPage({
    super.key,
    required this.product,
    this.onAdd,
    this.onBuyNow,
    this.onMessage,
  });

  final Product product;
  final VoidCallback? onAdd;
  final VoidCallback? onBuyNow;
  final VoidCallback? onMessage;

  Widget _productSummary(BuildContext context, {required bool compact}) {
    final colorScheme = Theme.of(context).colorScheme;
    final inStock = product.stock > 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (product.category.isNotEmpty)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: colorScheme.primaryContainer,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              product.category,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: colorScheme.onPrimaryContainer,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        SizedBox(height: compact ? 6 : 10),
        Text(
          product.name,
          maxLines: compact ? 3 : null,
          overflow: compact ? TextOverflow.ellipsis : null,
          style:
              (compact
                      ? Theme.of(context).textTheme.titleSmall
                      : Theme.of(context).textTheme.headlineSmall)
                  ?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: colorScheme.onSurface,
                  ),
        ),
        if (product.reviewCount > 0 || product.soldCount > 0) ...[
          const SizedBox(height: 5),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (product.reviewCount > 0)
                _ProductRatingSummary(
                  average: product.averageRating,
                  count: product.reviewCount,
                  compact: true,
                ),
              if (product.soldCount > 0)
                Text(
                  '${NumberFormat('#,##0').format(product.soldCount)} sold',
                  style: TextStyle(
                    color: colorScheme.onSurfaceVariant,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
            ],
          ),
        ],
        const SizedBox(height: 7),
        _ProductPrice(product: product, compact: compact),
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(
            color: inStock
                ? const Color(0xFF1F7A48).withValues(alpha: 0.10)
                : colorScheme.errorContainer,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                inStock
                    ? Icons.check_circle_outline_rounded
                    : Icons.remove_circle_outline_rounded,
                size: 15,
                color: inStock ? const Color(0xFF1F7A48) : colorScheme.error,
              ),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  inStock ? '${product.stock} in stock' : 'Out of stock',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: compact ? 10 : 12,
                    color: inStock
                        ? const Color(0xFF1F7A48)
                        : colorScheme.error,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Product details'),
        backgroundColor: colorScheme.primary,
        foregroundColor: colorScheme.onPrimary,
        scrolledUnderElevation: 0,
        actions: [
          if (product.hasDiscount)
            Padding(
              padding: const EdgeInsets.only(right: 14),
              child: Center(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: colorScheme.errorContainer,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 5,
                    ),
                    child: Text(
                      '-${product.discountPercentage}%',
                      style: TextStyle(
                        color: colorScheme.onErrorContainer,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
      bottomNavigationBar:
          onAdd == null && onBuyNow == null && onMessage == null
          ? null
          : SafeArea(
              top: false,
              child: Center(
                heightFactor: 1,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1120),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
                    child: Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: colorScheme.surface,
                        borderRadius: BorderRadius.circular(24),
                        border: Border.all(
                          color: colorScheme.outlineVariant.withValues(
                            alpha: 0.55,
                          ),
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: colorScheme.shadow.withValues(alpha: 0.14),
                            blurRadius: 22,
                            offset: const Offset(0, 7),
                          ),
                        ],
                      ),
                      child: Row(
                        children: [
                          if (onMessage != null)
                            Tooltip(
                              message: 'Message about product',
                              child: SizedBox(
                                width: 50,
                                height: 50,
                                child: OutlinedButton(
                                  onPressed: () {
                                    Navigator.of(context).pop();
                                    onMessage!();
                                  },
                                  style: OutlinedButton.styleFrom(
                                    padding: EdgeInsets.zero,
                                    foregroundColor: colorScheme.primary,
                                    side: BorderSide(
                                      color: colorScheme.outlineVariant,
                                    ),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(17),
                                    ),
                                  ),
                                  child: const Icon(
                                    Icons.chat_bubble_outline_rounded,
                                    size: 21,
                                  ),
                                ),
                              ),
                            ),
                          if (onMessage != null &&
                              (onAdd != null || onBuyNow != null))
                            const SizedBox(width: 8),
                          if (onAdd != null)
                            Tooltip(
                              message: 'Add to cart',
                              child: SizedBox(
                                width: 50,
                                height: 50,
                                child: OutlinedButton(
                                  onPressed: product.stock > 0 ? onAdd : null,
                                  style: OutlinedButton.styleFrom(
                                    padding: EdgeInsets.zero,
                                    foregroundColor: colorScheme.primary,
                                    side: BorderSide(
                                      color: colorScheme.outlineVariant,
                                    ),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(17),
                                    ),
                                  ),
                                  child: const Icon(
                                    Icons.add_shopping_cart_rounded,
                                    size: 22,
                                  ),
                                ),
                              ),
                            ),
                          if (onAdd != null && onBuyNow != null)
                            const SizedBox(width: 9),
                          if (onBuyNow != null)
                            Expanded(
                              child: SizedBox(
                                height: 50,
                                child: _MetallicActionButton(
                                  tapBounce: true,
                                  label: product.stock > 0
                                      ? 'Buy Now'
                                      : 'Sold out',
                                  icon: product.stock > 0
                                      ? Icons.shopping_bag_rounded
                                      : null,
                                  height: 50,
                                  onPressed: product.stock > 0
                                      ? onBuyNow
                                      : null,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          return ColoredBox(
            color: Theme.of(context).scaffoldBackgroundColor,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1120),
                child: ListView(
                  padding: EdgeInsets.all(
                    constraints.maxWidth >= 800 ? 24 : 12,
                  ),
                  children: [
                    Card(
                      margin: EdgeInsets.zero,
                      clipBehavior: Clip.antiAlias,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _ProductImageGallery(product: product),
                          Padding(
                            padding: const EdgeInsets.all(14),
                            child: _productSummary(context, compact: false),
                          ),
                        ],
                      ),
                    ),
                    if (product.keyFeatures.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      _ProductFeaturesSection(features: product.keyFeatures),
                    ],
                    if (product.description.isNotEmpty ||
                        product.specifications.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      _ProductAboutSection(product: product),
                    ],
                    const SizedBox(height: 10),
                    Card(
                      margin: EdgeInsets.zero,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: _ProductReviewsSection(product: product),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class StorePage extends StatefulWidget {
  const StorePage({super.key});

  @override
  State<StorePage> createState() => _StorePageState();
}

class _StorePageState extends State<StorePage> with WidgetsBindingObserver {
  int tab = 0;
  int tabBeforeNotifications = 0;
  Product? _productMessageRequest;
  int _productMessageRequestId = 0;
  final cart = <CartEntry>[];
  List<CartEntry> checkoutCart = [];
  int checkoutSession = 0;
  late Future<List<Product>> products;
  late Future<void> cartLoad;
  late Stream<List<Map<String, dynamic>>> notificationStream;
  bool cartLoading = true;
  String? cartLoadError;
  bool discountLoadErrorReported = false;

  int get cartCount => cart.fold<int>(0, (sum, item) => sum + item.quantity);

  void _openProductMessage(Product product) {
    setState(() {
      _productMessageRequest = product;
      _productMessageRequestId++;
      tab = 3;
    });
  }

  Future<void> addProductToCart(Product product) async {
    await cartLoad;
    if (!mounted) return;
    final user = supabase.auth.currentUser;
    if (user == null || cartLoadError != null || product.id == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Could not load or save your cart. Please try again.',
            ),
          ),
        );
      }
      return;
    }

    final index = cart.indexWhere(
      (entry) => '${entry.product.id}' == '${product.id}',
    );
    final quantity = index >= 0 ? cart[index].quantity + 1 : 1;
    if (quantity > product.stock) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Only ${product.stock} ${product.stock == 1 ? 'unit' : 'units'} available.',
          ),
        ),
      );
      return;
    }
    try {
      await supabase.from('cart_items').upsert({
        'user_id': user.id,
        'product_id': product.id,
        'quantity': quantity,
      }, onConflict: 'user_id,product_id');

      if (!mounted) return;
      setState(() {
        if (index >= 0) {
          cart[index].quantity = quantity;
        } else {
          cart.add(CartEntry(product));
        }
      });
      final colorScheme = Theme.of(context).colorScheme;
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            backgroundColor: colorScheme.primaryContainer,
            content: Row(
              children: [
                Icon(
                  Icons.check_circle_outline_rounded,
                  color: colorScheme.onPrimaryContainer,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Added ${product.name} to your cart.',
                    style: TextStyle(color: colorScheme.onPrimaryContainer),
                  ),
                ),
              ],
            ),
          ),
        );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not save cart item: $error')),
        );
      }
    }
  }

  Future<void> confirmBuyNow(Product product) async {
    if (product.stock <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('This product is currently out of stock.'),
        ),
      );
      return;
    }

    final shouldBuy = await showGeneralDialog<bool>(
      context: context,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: Colors.black54,
      transitionDuration: const Duration(milliseconds: 280),
      pageBuilder: (dialogContext, _, _) {
        final colorScheme = Theme.of(dialogContext).colorScheme;
        return Dialog(
          backgroundColor: colorScheme.surfaceContainer,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(28),
            side: BorderSide(color: colorScheme.outlineVariant),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 380),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 26, 24, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Lottie.asset(
                    'assets/animations/order now.json',
                    width: 220,
                    height: 124,
                    fit: BoxFit.contain,
                    delegates: LottieDelegates(
                      values: [
                        ValueDelegate.color(const [
                          'Order Outlines',
                          '**',
                          'Fill 1',
                        ], value: colorScheme.onPrimary),
                        ValueDelegate.color(const [
                          'Order Outlines',
                          '**',
                          'Stroke 1',
                        ], value: colorScheme.onSurface),
                        ValueDelegate.color(const [
                          'NOW Outlines',
                          '**',
                          'Fill 1',
                        ], value: colorScheme.primary),
                        ValueDelegate.color(const [
                          'NOW Outlines',
                          '**',
                          'Stroke 1',
                        ], value: colorScheme.onPrimary),
                        ValueDelegate.color(
                          const ['red/order now Outlines', '**', 'Fill 1'],
                          value: Color.lerp(
                            colorScheme.primary,
                            colorScheme.onSurface,
                            0.2,
                          )!,
                        ),
                        ValueDelegate.color(const [
                          'banner/order now Outlines',
                          'Group 1',
                          'Stroke 1',
                        ], value: colorScheme.onPrimary),
                        ValueDelegate.color(const [
                          'banner/order now Outlines',
                          'Group 2',
                          'Fill 1',
                        ], value: colorScheme.onSurface),
                        ValueDelegate.color(const [
                          'banner/order now Outlines',
                          'Group 3',
                          'Fill 1',
                        ], value: colorScheme.secondary),
                        for (final group in [
                          ...List.generate(14, (index) => 'Group ${index + 1}'),
                          'Group 16',
                          'Group 18',
                        ])
                          ValueDelegate.color([
                            'back/order now Outlines',
                            group,
                            'Fill 1',
                          ], value: colorScheme.primary),
                        for (final group in const [
                          'Group 15',
                          'Group 19',
                          'Group 20',
                        ])
                          ValueDelegate.color([
                            'back/order now Outlines',
                            group,
                            'Fill 1',
                          ], value: colorScheme.onPrimary),
                        for (final group in const ['Group 17', 'Group 21'])
                          ValueDelegate.color([
                            'back/order now Outlines',
                            group,
                            'Fill 1',
                          ], value: colorScheme.onSurface),
                        ValueDelegate.color(const [
                          'back/order now Outlines',
                          'Group 22',
                          'Fill 1',
                        ], value: colorScheme.secondary),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Continue to checkout with one ${product.name.isEmpty ? 'item' : product.name}?',
                    style: Theme.of(dialogContext).textTheme.bodyMedium
                        ?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                          height: 1.4,
                        ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 24),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () =>
                              Navigator.of(dialogContext).pop(false),
                          child: const Text('Cancel'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: _MetallicActionButton(
                          height: 48,
                          label: 'Continue',
                          icon: Icons.arrow_forward_rounded,
                          onPressed: () =>
                              Navigator.of(dialogContext).pop(true),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
      transitionBuilder: (context, animation, secondaryAnimation, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        );
        return FadeTransition(
          opacity: animation,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.88, end: 1).animate(curved),
            child: child,
          ),
        );
      },
    );
    if (shouldBuy == true && mounted) {
      if (ModalRoute.of(context)?.isCurrent == false) {
        Navigator.of(context).pop();
      }
      setState(() {
        checkoutCart = [CartEntry(product)];
        checkoutSession++;
        tab = 4;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    products = loadProducts();
    cartLoad = loadCart();
    notificationStream = watchUserNotifications();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      setState(() => products = loadProducts());
      cartLoad = loadCart();
    }
  }

  Future<void> loadCart() async {
    final user = supabase.auth.currentUser;
    if (user == null) {
      cartLoading = false;
      return;
    }

    try {
      final rows = await supabase
          .from('cart_items')
          .select('quantity, products(*)')
          .eq('user_id', user.id);
      final discountsByProductId = await _loadActiveProductDiscounts();
      final entries = <CartEntry>[];
      for (final row in rows as List) {
        final productData = row['products'];
        if (productData is Map) {
          final product = Map<String, dynamic>.from(productData);
          product.addAll(
            discountsByProductId['${product['id']}'] ??
                const <String, dynamic>{},
          );
          entries.add(
            CartEntry(
              Product(product),
              quantity: int.tryParse('${row['quantity']}') ?? 1,
            ),
          );
        }
      }
      if (mounted) {
        setState(() {
          cart
            ..clear()
            ..addAll(entries);
          cartLoadError = null;
        });
      }
    } catch (error) {
      cartLoadError = '$error';
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not load your saved cart: $error')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => cartLoading = false);
      } else {
        cartLoading = false;
      }
    }
  }

  Future<void> setCartQuantity(CartEntry entry, int quantity) async {
    await cartLoad;
    if (!mounted) return;
    final user = supabase.auth.currentUser;
    if (user == null || cartLoadError != null) return;
    if (quantity > entry.product.stock) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Only ${entry.product.stock} ${entry.product.stock == 1 ? 'unit' : 'units'} available.',
          ),
        ),
      );
      return;
    }

    try {
      if (quantity <= 0) {
        await supabase
            .from('cart_items')
            .delete()
            .eq('user_id', user.id)
            .eq('product_id', entry.product.id);
      } else {
        await supabase
            .from('cart_items')
            .update({'quantity': quantity})
            .eq('user_id', user.id)
            .eq('product_id', entry.product.id);
      }

      if (!mounted) return;
      setState(() {
        if (quantity <= 0) {
          cart.remove(entry);
        } else {
          entry.quantity = quantity;
        }
      });
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not update your cart: $error')),
        );
      }
    }
  }

  Future<void> completePayment() async {
    if (!mounted) return;
    setState(() {
      checkoutCart = [];
      checkoutSession++;
      tab = 2;
    });
    cartLoad = loadCart();
    await cartLoad;
    if (cartLoadError != null) {
      throw StateError('Could not refresh the saved cart.');
    }
  }

  Future<void> removeOrderedProductsFromCart(List<CartEntry> entries) async {
    final user = supabase.auth.currentUser;
    final productIds = entries
        .map((entry) => entry.product.id)
        .where((id) => id != null)
        .toSet()
        .toList();
    if (user == null || productIds.isEmpty) return;

    await supabase
        .from('cart_items')
        .delete()
        .eq('user_id', user.id)
        .inFilter('product_id', productIds);

    if (!mounted) return;
    setState(() {
      cart.removeWhere((entry) => productIds.contains(entry.product.id));
    });
  }

  Future<void> manageShippingAddresses() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(builder: (_) => const _ShippingAddressesScreen()),
    );
  }

  Future<Map<String, Map<String, dynamic>>>
  _loadActiveProductDiscounts() async {
    try {
      final rows = await supabase
          .from('active_product_discounts')
          .select('product_id, sale_price, original_price');
      final discountsByProductId = <String, Map<String, dynamic>>{};
      for (final row in rows as List) {
        final productId = row['product_id'];
        final salePrice = double.tryParse('${row['sale_price']}');
        final originalPrice = double.tryParse('${row['original_price']}');
        if (productId == null ||
            salePrice == null ||
            originalPrice == null ||
            !salePrice.isFinite ||
            !originalPrice.isFinite ||
            salePrice < 0 ||
            salePrice >= originalPrice) {
          continue;
        }

        final key = '$productId';
        final existing = discountsByProductId[key];
        final existingSalePrice = existing == null
            ? null
            : double.tryParse('${existing['active_discount_sale_price']}');
        if (existingSalePrice != null && existingSalePrice <= salePrice) {
          continue;
        }
        discountsByProductId[key] = {
          'active_discount_sale_price': salePrice,
          'active_discount_original_price': originalPrice,
        };
      }
      return discountsByProductId;
    } catch (error, stackTrace) {
      debugPrint(
        'Could not load active product discounts: $error\n$stackTrace',
      );
      if (mounted && !discountLoadErrorReported) {
        discountLoadErrorReported = true;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Could not load discounts. Regular prices are shown.',
            ),
          ),
        );
      }
      return {};
    }
  }

  Future<List<Product>> loadProducts() async {
    final rows = await supabase.from('products').select();
    final soldRows = await supabase.rpc('get_product_sold_counts') as List;
    final ratingRows =
        await supabase.rpc('get_product_review_summaries') as List;
    final discountsByProductId = await _loadActiveProductDiscounts();
    final soldCounts = <String, int>{
      for (final row in soldRows)
        '${row['product_id']}': int.tryParse('${row['sold_count']}') ?? 0,
    };
    final ratingsByProductId = <String, Map<String, dynamic>>{
      for (final row in ratingRows)
        '${row['product_id']}': {
          'average_rating': row['average_rating'],
          'review_count': row['review_count'],
        },
    };
    return (rows as List).map((row) {
      final productData = Map<String, dynamic>.from(row);
      productData.addAll(
        ratingsByProductId['${productData['id']}'] ??
            const {'average_rating': 0, 'review_count': 0},
      );
      productData.addAll(
        discountsByProductId['${productData['id']}'] ??
            const <String, dynamic>{},
      );
      return Product(
        productData,
        soldCount: soldCounts['${productData['id']}'] ?? 0,
      );
    }).toList();
  }

  Stream<List<Map<String, dynamic>>> watchUserNotifications() async* {
    final userId = supabase.auth.currentUser?.id;
    if (userId == null || !await ensureValidSupabaseSession()) {
      yield [];
      return;
    }

    yield* supabase
        .from('user_notifications')
        .stream(primaryKey: ['id'])
        .eq('user_id', userId)
        .order('created_at', ascending: false);
  }

  Future<void> refreshProducts() async {
    final refreshedProducts = loadProducts();
    setState(() {
      products = refreshedProducts;
    });
    await refreshedProducts;
  }

  @override
  Widget build(BuildContext context) {
    final currentUser = supabase.auth.currentUser;
    final userMetadata = currentUser?.userMetadata ?? const <String, dynamic>{};
    String? metadataString(String key) {
      final value = userMetadata[key];
      return value is String && value.trim().isNotEmpty ? value.trim() : null;
    }

    final firstName = metadataString('first_name');
    final lastName = metadataString('last_name');
    final displayName = [
      firstName,
      lastName,
    ].where((part) => part != null && part.isNotEmpty).join(' ').trim();
    final userName = displayName.isNotEmpty
        ? displayName
        : metadataString('full_name') ??
              metadataString('name') ??
              (currentUser?.email ?? 'Customer');
    final avatarUrl = metadataString('avatar_url') ?? metadataString('picture');
    final userEmail = currentUser?.email ?? 'No email available';
    final colorScheme = Theme.of(context).colorScheme;

    Future<void> requestSignOut() async {
      final shouldSignOut = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => Dialog(
          backgroundColor: colorScheme.surfaceContainer,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(28),
            side: BorderSide(color: colorScheme.outlineVariant),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 28, 24, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox.square(
                    dimension: 144,
                    child: Lottie.asset(
                      'assets/animations/byebye.json',
                      fit: BoxFit.contain,
                      repeat: true,
                      delegates: LottieDelegates(
                        values: [
                          for (final layer in const [
                            'Left Arm 2',
                            'Head',
                            'Belly',
                            'Left Arm',
                            'Right Arm',
                            'Left Leg',
                            'Right Leg',
                          ]) ...[
                            ValueDelegate.color([
                              'Wumpus_00_Neutral',
                              layer,
                              'Group 2',
                              'Fill 1',
                            ], value: colorScheme.primary),
                            ValueDelegate.color(
                              ['Wumpus_00_Neutral', layer, 'Group 3', 'Fill 1'],
                              value: Color.lerp(
                                colorScheme.primary,
                                Colors.white,
                                0.20,
                              )!,
                            ),
                          ],
                          ValueDelegate.color(
                            const [
                              'Wumpus_00_Neutral',
                              'Head',
                              'Group 4',
                              'Fill 1',
                            ],
                            value: Color.lerp(
                              colorScheme.primary,
                              Colors.white,
                              0.36,
                            )!,
                          ),
                          ValueDelegate.color(
                            const [
                              'Wumpus_00_Neutral',
                              'Head',
                              'Group 5',
                              'Fill 1',
                            ],
                            value: Color.lerp(
                              colorScheme.primary,
                              Colors.white,
                              0.20,
                            )!,
                          ),
                          ValueDelegate.color(
                            const [
                              'Wumpus_00_Neutral',
                              'Belly',
                              'Group 4',
                              'Fill 1',
                            ],
                            value: Color.lerp(
                              colorScheme.primary,
                              Colors.white,
                              0.12,
                            )!,
                          ),
                          ValueDelegate.color(
                            const [
                              'Wumpus_00_Neutral',
                              'Left Ear',
                              'Group 3',
                              'Fill 1',
                            ],
                            value: Color.lerp(
                              colorScheme.primary,
                              Colors.black,
                              0.08,
                            )!,
                          ),
                          ValueDelegate.color(
                            const [
                              'Wumpus_00_Neutral',
                              'Left Ear',
                              'Group 4',
                              'Fill 1',
                            ],
                            value: Color.lerp(
                              colorScheme.primary,
                              Colors.white,
                              0.36,
                            )!,
                          ),
                          ValueDelegate.color(
                            const [
                              'Wumpus_00_Neutral',
                              'Left Ear',
                              'Group 5',
                              'Fill 1',
                            ],
                            value: Color.lerp(
                              colorScheme.primary,
                              Colors.white,
                              0.20,
                            )!,
                          ),
                          for (final group in const ['Group 3', 'Group 7'])
                            ValueDelegate.color(
                              [
                                'Wumpus_00_Neutral',
                                'Right Ear',
                                group,
                                'Fill 1',
                              ],
                              value: Color.lerp(
                                colorScheme.primary,
                                Colors.black,
                                0.08,
                              )!,
                            ),
                          for (final group in const ['Group 4', 'Group 5'])
                            ValueDelegate.color(
                              [
                                'Wumpus_00_Neutral',
                                'Right Ear',
                                group,
                                'Fill 1',
                              ],
                              value: Color.lerp(
                                colorScheme.primary,
                                Colors.white,
                                0.36,
                              )!,
                            ),
                          ValueDelegate.color(
                            const [
                              'Wumpus_00_Neutral',
                              'Right Ear',
                              'Group 6',
                              'Fill 1',
                            ],
                            value: Color.lerp(
                              colorScheme.primary,
                              Colors.white,
                              0.20,
                            )!,
                          ),
                          ValueDelegate.color(
                            const [
                              'Wumpus_00_Neutral',
                              'Right Ear',
                              'Group 8',
                              'Fill 1',
                            ],
                            value: Color.lerp(
                              colorScheme.primary,
                              Colors.white,
                              0.42,
                            )!,
                          ),
                          for (final layer in const [
                            '01',
                            '02',
                            '03',
                            '04',
                            '05',
                            '06',
                            '07',
                            '08',
                            '09',
                            '10',
                            '11',
                            '12',
                            '13',
                            '14',
                            '15',
                          ])
                            ValueDelegate.color([
                              'Wumpus_00_Neutral',
                              layer,
                              '**',
                              'Fill 1',
                            ], value: Colors.white),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),
                  Text(
                    'Leaving so soon?',
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                      color: colorScheme.onSurface,
                      fontWeight: FontWeight.w700,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'You’re signing out as $userName. You can sign back in anytime.',
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      height: 1.45,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 24),
                  Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      TextButton(
                        style: TextButton.styleFrom(
                          foregroundColor: colorScheme.primary,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 12,
                          ),
                        ),
                        onPressed: () => Navigator.of(dialogContext).pop(false),
                        child: const Text('Stay signed in'),
                      ),
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: colorScheme.primary,
                          foregroundColor: colorScheme.onPrimary,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 12,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                        ),
                        onPressed: () => Navigator.of(dialogContext).pop(true),
                        icon: const Icon(Icons.logout_rounded, size: 18),
                        label: const Text('Sign out'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      if (shouldSignOut == true) {
        await supabase.auth.signOut();
      }
    }

    Future<void> showAppearanceSettings() async {
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            scrollable: true,
            title: const Row(
              children: [
                Icon(Icons.palette_outlined),
                SizedBox(width: 10),
                Text('Appearance'),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Color palette',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: math.min(280.0, MediaQuery.sizeOf(context).width - 96),
                  height: 252,
                  child: GridView.builder(
                    physics: const NeverScrollableScrollPhysics(),
                    itemCount: _appPalettes.length,
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 3,
                          crossAxisSpacing: 4,
                          mainAxisSpacing: 6,
                          childAspectRatio: 1.15,
                        ),
                    itemBuilder: (context, index) {
                      final palette = _appPalettes[index];
                      final isSelected =
                          _appearanceSettings.paletteId == palette.id;
                      final colorScheme = Theme.of(context).colorScheme;
                      return Tooltip(
                        message: palette.name,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () {
                            setDialogState(() {});
                            _appearanceSettings.setPalette(palette.id);
                          },
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Container(
                                width: 38,
                                height: 38,
                                decoration: BoxDecoration(
                                  color: palette.primary,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: isSelected
                                        ? colorScheme.primary
                                        : colorScheme.outlineVariant,
                                    width: isSelected ? 3 : 1,
                                  ),
                                ),
                                child: isSelected
                                    ? Icon(
                                        Icons.check_rounded,
                                        size: 20,
                                        color:
                                            ThemeData.estimateBrightnessForColor(
                                                  palette.primary,
                                                ) ==
                                                Brightness.dark
                                            ? Colors.white
                                            : Colors.black,
                                      )
                                    : null,
                              ),
                              const SizedBox(height: 4),
                              Text(
                                palette.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.labelSmall,
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 20),
                Text(
                  'Theme mode',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 10),
                Container(
                  width: math.min(280.0, MediaQuery.sizeOf(context).width - 96),
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: Theme.of(
                        context,
                      ).colorScheme.outlineVariant.withValues(alpha: 0.55),
                    ),
                  ),
                  child: Row(
                    children: [
                      _AppearanceModeTile(
                        label: 'Light',
                        icon: Icons.light_mode_rounded,
                        selected:
                            _appearanceSettings.mode == _AppearanceMode.light,
                        onTap: () =>
                            _appearanceSettings.setMode(_AppearanceMode.light),
                      ),
                      const SizedBox(width: 4),
                      _AppearanceModeTile(
                        label: 'Neutral',
                        icon: Icons.tonality_rounded,
                        selected:
                            _appearanceSettings.mode == _AppearanceMode.neutral,
                        onTap: () => _appearanceSettings.setMode(
                          _AppearanceMode.neutral,
                        ),
                      ),
                      const SizedBox(width: 4),
                      _AppearanceModeTile(
                        label: 'Dark',
                        icon: Icons.dark_mode_rounded,
                        selected:
                            _appearanceSettings.mode == _AppearanceMode.dark,
                        onTap: () =>
                            _appearanceSettings.setMode(_AppearanceMode.dark),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final pages = <Widget>[
      ProductsView(
        products: products,
        onAdd: addProductToCart,
        onBuyNow: confirmBuyNow,
        onMessage: _openProductMessage,
        onRefresh: refreshProducts,
      ),
      CartView(
        cart: cart,
        loading: cartLoading,
        onBrowse: () => setState(() => tab = 0),
        onMessage: _openProductMessage,
        onManageAddresses: manageShippingAddresses,
        onCheckout: (selectedCart) => setState(() {
          checkoutCart = List<CartEntry>.of(selectedCart);
          checkoutSession++;
          tab = 4;
        }),
        onRemove: (entry) => setCartQuantity(entry, 0),
        onIncrease: (entry) => setCartQuantity(entry, entry.quantity + 1),
        onDecrease: (entry) => setCartQuantity(entry, entry.quantity - 1),
      ),
      OrdersView(onReviewSubmitted: refreshProducts),
      MessagesView(
        productMessageRequestId: _productMessageRequestId,
        productToMessage: _productMessageRequest,
      ),
      CheckoutView(
        key: ValueKey<int>(checkoutSession),
        cart: checkoutCart,
        onPaymentConfirmed: completePayment,
        onOrderPlaced: removeOrderedProductsFromCart,
        onCancelCheckout: () => setState(() {
          checkoutCart = [];
          checkoutSession++;
          tab = 1;
        }),
      ),
      _NotificationsPage(
        userId: supabase.auth.currentUser?.id ?? '',
        isAdmin: supabase.auth.currentUser?.appMetadata['role'] == 'admin',
        products: products,
        onAdd: addProductToCart,
        onBuyNow: confirmBuyNow,
        onMessage: _openProductMessage,
      ),
    ];

    return Scaffold(
      appBar: AppBar(
        flexibleSpace: Stack(
          fit: StackFit.expand,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    Color.lerp(
                      colorScheme.primary,
                      const Color(0xFFD4DCE1),
                      0.30,
                    )!,
                    Color.lerp(
                      colorScheme.primary,
                      const Color(0xFF9EABB3),
                      0.16,
                    )!,
                    Color.lerp(
                      colorScheme.primary,
                      const Color(0xFF394750),
                      0.22,
                    )!,
                  ],
                ),
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: const Alignment(-0.25, -1.3),
                  radius: 1.35,
                  colors: [
                    Colors.white.withValues(alpha: 0.34),
                    Colors.white.withValues(alpha: 0.10),
                    Colors.transparent,
                  ],
                  stops: const [0, 0.44, 1],
                ),
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: const [0, 0.22, 1],
                  colors: [
                    Colors.white.withValues(alpha: 0.17),
                    Colors.white.withValues(alpha: 0.025),
                    Colors.black.withValues(alpha: 0.08),
                  ],
                ),
              ),
            ),
          ],
        ),
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const _MetallicLogoTile(size: 30, logoSize: 23),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                'BinSmart Home',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontWeight: FontWeight.w800),
              ),
            ),
          ],
        ),
        actions: [
          StreamBuilder<List<Map<String, dynamic>>>(
            stream: notificationStream,
            builder: (context, snapshot) {
              final unreadCount = (snapshot.data ?? const [])
                  .where((notification) => notification['is_read'] != true)
                  .length;
              return _WaterBounce(
                child: IconButton(
                  tooltip: tab == 5 ? 'Close notifications' : 'Notifications',
                  onPressed: () {
                    setState(() {
                      if (tab == 5) {
                        tab = tabBeforeNotifications;
                      } else {
                        tabBeforeNotifications = tab;
                        tab = 5;
                      }
                    });
                  },
                  icon: Badge(
                    isLabelVisible: unreadCount > 0,
                    label: Text(unreadCount > 99 ? '99+' : '$unreadCount'),
                    child: Icon(
                      tab == 5
                          ? Icons.notifications_active_rounded
                          : Icons.notifications_none_rounded,
                      size: 23,
                    ),
                  ),
                ),
              );
            },
          ),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: _WaterBounce(
              child: PopupMenuButton<String>(
                tooltip: 'Profile menu',
                offset: const Offset(0, 54),
                popUpAnimationStyle: const AnimationStyle(
                  duration: Duration(milliseconds: 460),
                  reverseDuration: Duration(milliseconds: 260),
                  curve: Curves.easeOutCubic,
                  reverseCurve: Curves.easeInCubic,
                ),
                constraints: const BoxConstraints(minWidth: 210, maxWidth: 232),
                menuPadding: const EdgeInsets.symmetric(vertical: 4),
                color: colorScheme.surfaceContainer,
                elevation: 6,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: BorderSide(color: colorScheme.outlineVariant),
                ),
                icon: const Icon(Icons.person_outline_rounded, size: 23),
                onSelected: (value) {
                  if (value == 'appearance') {
                    showAppearanceSettings();
                  } else if (value == 'logout') {
                    requestSignOut();
                  }
                },
                itemBuilder: (menuContext) {
                  final menuColors = Theme.of(menuContext).colorScheme;
                  return [
                    PopupMenuItem<String>(
                      enabled: false,
                      padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
                      child: Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: menuColors.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          children: [
                            CircleAvatar(
                              radius: 16,
                              backgroundColor: menuColors.primaryContainer,
                              foregroundImage: avatarUrl == null
                                  ? null
                                  : NetworkImage(avatarUrl),
                              child: avatarUrl == null
                                  ? Icon(
                                      Icons.person,
                                      size: 19,
                                      color: menuColors.onPrimaryContainer,
                                    )
                                  : null,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    userName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w700,
                                      color: menuColors.onSurface,
                                    ),
                                  ),
                                  Text(
                                    userEmail,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: menuColors.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const PopupMenuDivider(),
                    PopupMenuItem<String>(
                      value: 'appearance',
                      height: 42,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Row(
                        children: [
                          Icon(
                            Icons.palette_rounded,
                            size: 21,
                            color: menuColors.primary,
                          ),
                          const SizedBox(width: 10),
                          const Text(
                            'Appearance',
                            style: TextStyle(fontSize: 13),
                          ),
                        ],
                      ),
                    ),
                    const PopupMenuDivider(),
                    PopupMenuItem<String>(
                      value: 'logout',
                      height: 42,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Row(
                        children: [
                          Icon(
                            Icons.logout_rounded,
                            size: 21,
                            color: menuColors.primary,
                          ),
                          const SizedBox(width: 10),
                          Text(
                            'Sign out',
                            style: TextStyle(
                              color: menuColors.primary,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ];
                },
              ),
            ),
          ),
        ],
      ),
      body: Container(
        color: Theme.of(context).scaffoldBackgroundColor,
        child: Stack(
          fit: StackFit.expand,
          children: [
            for (var index = 0; index < pages.length; index++)
              Positioned.fill(
                child: AnimatedSlide(
                  offset: tab == index
                      ? Offset.zero
                      : Offset(index < tab ? -0.035 : 0.035, 0),
                  duration: const Duration(milliseconds: 280),
                  curve: Curves.easeOutCubic,
                  child: AnimatedOpacity(
                    opacity: tab == index ? 1 : 0,
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOut,
                    child: IgnorePointer(
                      ignoring: tab != index,
                      child: ExcludeSemantics(
                        excluding: tab != index,
                        child: pages[index],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
      bottomNavigationBar: _StoreBottomNavigationBar(
        selectedIndex: tab == 5
            ? (tabBeforeNotifications > 3 ? 1 : tabBeforeNotifications)
            : tab > 3
            ? 1
            : tab,
        cartCount: cartCount,
        onDestinationSelected: (index) => setState(() => tab = index),
      ),
    );
  }
}

class _StoreBottomNavigationBar extends StatelessWidget {
  const _StoreBottomNavigationBar({
    required this.selectedIndex,
    required this.cartCount,
    required this.onDestinationSelected,
  });

  final int selectedIndex;
  final int cartCount;
  final ValueChanged<int> onDestinationSelected;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final destinations = [
      (
        icon: Icons.storefront_outlined,
        selectedIcon: Icons.storefront_rounded,
        label: 'Shop',
      ),
      (
        icon: Icons.shopping_cart_outlined,
        selectedIcon: Icons.shopping_cart_rounded,
        label: 'Cart',
      ),
      (
        icon: Icons.local_shipping_outlined,
        selectedIcon: Icons.local_shipping_rounded,
        label: 'Orders',
      ),
      (
        icon: Icons.chat_bubble_outline_rounded,
        selectedIcon: Icons.chat_bubble_rounded,
        label: 'Messages',
      ),
    ];
    final inactiveColor = colorScheme.onSurfaceVariant.withValues(alpha: 0.82);
    final indicatorColor = colorScheme.primary.withValues(
      alpha: Theme.of(context).brightness == Brightness.dark ? 0.22 : 0.10,
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surface,
        border: Border(
          top: BorderSide(
            color: colorScheme.outlineVariant.withValues(alpha: 0.5),
          ),
        ),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 68,
          child: Row(
            children: [
              for (var index = 0; index < destinations.length; index++)
                Expanded(
                  child: _StoreNavigationItem(
                    icon: destinations[index].icon,
                    selectedIcon: destinations[index].selectedIcon,
                    label: destinations[index].label,
                    selected: selectedIndex == index,
                    badgeCount: index == 1 ? cartCount : 0,
                    activeColor: colorScheme.primary,
                    inactiveColor: inactiveColor,
                    indicatorColor: indicatorColor,
                    onTap: () => onDestinationSelected(index),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StoreNavigationItem extends StatefulWidget {
  const _StoreNavigationItem({
    required this.icon,
    required this.selectedIcon,
    required this.label,
    required this.selected,
    required this.badgeCount,
    required this.activeColor,
    required this.inactiveColor,
    required this.indicatorColor,
    required this.onTap,
  });

  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final bool selected;
  final int badgeCount;
  final Color activeColor;
  final Color inactiveColor;
  final Color indicatorColor;
  final VoidCallback onTap;

  @override
  State<_StoreNavigationItem> createState() => _StoreNavigationItemState();
}

class _StoreNavigationItemState extends State<_StoreNavigationItem>
    with SingleTickerProviderStateMixin {
  late final AnimationController _bounceController;
  late final Animation<double> _bounceScale;

  @override
  void initState() {
    super.initState();
    _bounceController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 420),
    );
    _bounceScale = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1,
          end: 1.24,
        ).chain(CurveTween(curve: Curves.easeOut)),
        weight: 28,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1.24,
          end: 0.92,
        ).chain(CurveTween(curve: Curves.easeInOut)),
        weight: 34,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 0.92,
          end: 1.07,
        ).chain(CurveTween(curve: Curves.easeOut)),
        weight: 18,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1.07,
          end: 1,
        ).chain(CurveTween(curve: Curves.easeInOut)),
        weight: 20,
      ),
    ]).animate(_bounceController);
  }

  @override
  void dispose() {
    _bounceController.dispose();
    super.dispose();
  }

  void _handleTap() {
    if (!MediaQuery.disableAnimationsOf(context)) {
      _bounceController.forward(from: 0);
    }
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    final foreground = widget.selected
        ? widget.activeColor
        : widget.inactiveColor;
    return Semantics(
      button: true,
      selected: widget.selected,
      label: widget.label,
      child: Tooltip(
        message: widget.label,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: _handleTap,
            borderRadius: BorderRadius.circular(18),
            splashFactory: NoSplash.splashFactory,
            overlayColor: const WidgetStatePropertyAll(Colors.transparent),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 280),
                    curve: Curves.easeInOutCubic,
                    width: 58,
                    height: 34,
                    decoration: BoxDecoration(
                      color: widget.selected
                          ? widget.indicatorColor
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(24),
                    ),
                    child: Center(
                      child: ScaleTransition(
                        scale: _bounceScale,
                        child: Badge(
                          label: Text(
                            widget.badgeCount > 99
                                ? '99+'
                                : '${widget.badgeCount}',
                          ),
                          isLabelVisible: widget.badgeCount > 0,
                          child: AnimatedSwitcher(
                            duration: const Duration(milliseconds: 240),
                            switchInCurve: Curves.easeOutCubic,
                            switchOutCurve: Curves.easeInCubic,
                            transitionBuilder: (child, animation) =>
                                ScaleTransition(
                                  scale: animation,
                                  child: FadeTransition(
                                    opacity: animation,
                                    child: child,
                                  ),
                                ),
                            child: Icon(
                              widget.selected
                                  ? widget.selectedIcon
                                  : widget.icon,
                              key: ValueKey(widget.selected),
                              size: 22,
                              color: foreground,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 3),
                  AnimatedDefaultTextStyle(
                    duration: const Duration(milliseconds: 280),
                    curve: Curves.easeInOut,
                    style: TextStyle(
                      color: foreground,
                      fontSize: 11.5,
                      height: 1.1,
                      fontWeight: widget.selected
                          ? FontWeight.w700
                          : FontWeight.w500,
                    ),
                    child: Text(
                      widget.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PromotionalBanner {
  const _PromotionalBanner({
    required this.id,
    required this.title,
    required this.imageUrl,
  });

  final String id;
  final String title;
  final String imageUrl;
}

class _WaterBounce extends StatefulWidget {
  const _WaterBounce({super.key, required this.child, this.intensity = 1});

  final Widget child;
  final double intensity;

  @override
  State<_WaterBounce> createState() => _WaterBounceState();
}

class _WaterBounceState extends State<_WaterBounce>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _scale;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      duration: const Duration(milliseconds: 280),
      vsync: this,
    );
    _scale = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1,
          end: 1 - 0.1 * widget.intensity,
        ).chain(CurveTween(curve: Curves.easeOutCubic)),
        weight: 25,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1 - 0.1 * widget.intensity,
          end: 1 + 0.06 * widget.intensity,
        ).chain(CurveTween(curve: Curves.easeOutCubic)),
        weight: 35,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1 + 0.06 * widget.intensity,
          end: 1,
        ).chain(CurveTween(curve: Curves.easeInOutCubic)),
        weight: 40,
      ),
    ]).animate(_controller);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (!MediaQuery.disableAnimationsOf(context)) {
      _controller.forward(from: 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _handlePointerDown,
      child: ScaleTransition(scale: _scale, child: widget.child),
    );
  }
}

class _PromotionalBannerImage extends StatefulWidget {
  const _PromotionalBannerImage({
    super.key,
    required this.banner,
    required this.colorScheme,
  });

  final _PromotionalBanner banner;
  final ColorScheme colorScheme;

  @override
  State<_PromotionalBannerImage> createState() =>
      _PromotionalBannerImageState();
}

class _PromotionalBannerImageState extends State<_PromotionalBannerImage>
    with SingleTickerProviderStateMixin {
  late final AnimationController _tapController;
  late final Animation<double> _tapScale;

  @override
  void initState() {
    super.initState();
    _tapController = AnimationController(
      duration: const Duration(milliseconds: 280),
      vsync: this,
    );
    _tapScale = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1,
          end: 0.985,
        ).chain(CurveTween(curve: Curves.easeOutCubic)),
        weight: 25,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 0.985,
          end: 1.012,
        ).chain(CurveTween(curve: Curves.easeOutCubic)),
        weight: 35,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1.012,
          end: 1,
        ).chain(CurveTween(curve: Curves.easeInOutCubic)),
        weight: 40,
      ),
    ]).animate(_tapController);
  }

  @override
  void dispose() {
    _tapController.dispose();
    super.dispose();
  }

  void _handleTap() {
    if (!MediaQuery.disableAnimationsOf(context)) {
      _tapController.forward(from: 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: widget.banner.title,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _handleTap,
        child: ScaleTransition(
          scale: _tapScale,
          child: Image.network(
            widget.banner.imageUrl,
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
            loadingBuilder: (context, child, progress) {
              if (progress == null) return child;
              return ColoredBox(
                color: widget.colorScheme.surfaceContainerHighest,
                child: Center(
                  child: SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: widget.colorScheme.primary,
                    ),
                  ),
                ),
              );
            },
            errorBuilder: (context, error, stackTrace) {
              debugPrint('Could not load promotional banner image: $error');
              return ColoredBox(
                color: widget.colorScheme.surfaceContainerHighest,
                child: Center(
                  child: Icon(
                    Icons.image_not_supported_outlined,
                    color: widget.colorScheme.onSurfaceVariant,
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class ProductsView extends StatefulWidget {
  const ProductsView({
    super.key,
    required this.products,
    required this.onAdd,
    required this.onBuyNow,
    required this.onRefresh,
    this.onMessage,
  });
  final Future<List<Product>> products;
  final ValueChanged<Product> onAdd;
  final ValueChanged<Product> onBuyNow;
  final Future<void> Function() onRefresh;
  final ValueChanged<Product>? onMessage;

  @override
  State<ProductsView> createState() => _ProductsViewState();
}

class _CategoryChip extends StatefulWidget {
  const _CategoryChip({
    super.key,
    required this.label,
    required this.selected,
    required this.colorScheme,
    required this.icon,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final ColorScheme colorScheme;
  final IconData icon;
  final VoidCallback onTap;

  @override
  State<_CategoryChip> createState() => _CategoryChipState();
}

class _CategoryChipState extends State<_CategoryChip> {
  void _handleTap() {
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = widget.colorScheme;
    final selected = widget.selected;

    return _WaterBounce(
      key: ValueKey('category-bounce-${widget.label}'),
      intensity: 0.3,
      child: SizedBox(
        width: 78,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Material(
                color: Colors.transparent,
                child: InkWell(
                  key: ValueKey('category-icon-hit-target-${widget.label}'),
                  borderRadius: BorderRadius.circular(16),
                  onTap: _handleTap,
                  child: AnimatedScale(
                    scale: selected ? 1.06 : 1,
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOutCubic,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 250),
                      curve: Curves.easeInOutCubic,
                      width: 56,
                      height: 48,
                      decoration: BoxDecoration(
                        color: selected
                            ? colorScheme.primaryContainer
                            : colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: selected
                              ? colorScheme.primary.withValues(alpha: 0.3)
                              : colorScheme.outlineVariant.withValues(
                                  alpha: 0.2,
                                ),
                        ),
                        boxShadow: selected
                            ? [
                                BoxShadow(
                                  color: colorScheme.primary.withValues(
                                    alpha: 0.1,
                                  ),
                                  blurRadius: 6,
                                  offset: const Offset(0, 2),
                                ),
                              ]
                            : null,
                      ),
                      child: Icon(
                        widget.icon,
                        size: 22,
                        color: colorScheme.primary,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                widget.label,
                maxLines: 2,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: colorScheme.onSurface,
                  fontSize: 10.5,
                  height: 1.1,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ShopSearchField extends StatefulWidget {
  const _ShopSearchField({required this.onChanged});

  final ValueChanged<String> onChanged;

  @override
  State<_ShopSearchField> createState() => _ShopSearchFieldState();
}

class _ShopSearchFieldState extends State<_ShopSearchField>
    with SingleTickerProviderStateMixin {
  final FocusNode _focusNode = FocusNode();
  late final AnimationController _tapController;
  late final Animation<double> _tapScale;

  @override
  void initState() {
    super.initState();
    _focusNode.addListener(_handleFocusChange);
    _tapController = AnimationController(
      duration: const Duration(milliseconds: 280),
      vsync: this,
    );
    _tapScale = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1,
          end: 0.99,
        ).chain(CurveTween(curve: Curves.easeOutCubic)),
        weight: 25,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 0.99,
          end: 1.012,
        ).chain(CurveTween(curve: Curves.easeOutCubic)),
        weight: 35,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1.012,
          end: 1,
        ).chain(CurveTween(curve: Curves.easeInOutCubic)),
        weight: 40,
      ),
    ]).animate(_tapController);
  }

  @override
  void dispose() {
    _focusNode
      ..removeListener(_handleFocusChange)
      ..dispose();
    _tapController.dispose();
    super.dispose();
  }

  void _handleFocusChange() {
    if (mounted) setState(() {});
  }

  void _handleTap() {
    if (!MediaQuery.disableAnimationsOf(context)) {
      _tapController.forward(from: 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final focused = _focusNode.hasFocus;
    final borderRadius = BorderRadius.circular(16);

    return ScaleTransition(
      scale: _tapScale,
      child: ClipRRect(
        borderRadius: borderRadius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeInOutCubic,
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHighest.withValues(
                alpha: Theme.of(context).brightness == Brightness.dark
                    ? 0.52
                    : 0.68,
              ),
              borderRadius: borderRadius,
              border: Border.all(
                color: focused
                    ? colorScheme.primary.withValues(alpha: 0.68)
                    : colorScheme.outlineVariant.withValues(alpha: 0.48),
                width: focused ? 1.35 : 1,
              ),
              boxShadow: focused
                  ? [
                      BoxShadow(
                        color: colorScheme.primary.withValues(alpha: 0.10),
                        blurRadius: 10,
                        spreadRadius: 0.3,
                      ),
                    ]
                  : null,
            ),
            child: TextField(
              focusNode: _focusNode,
              onTap: _handleTap,
              onChanged: widget.onChanged,
              decoration: InputDecoration(
                filled: false,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                prefixIcon: Icon(Icons.search, color: colorScheme.primary),
                hintText: 'Search appliances',
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ProductsViewState extends State<ProductsView> {
  String category = 'All';
  String query = '';
  final PageController _bannerPageController = PageController();
  final List<_PromotionalBanner> _banners = [];
  Timer? _bannerTimer;
  int _activeBannerIndex = 0;

  @override
  void initState() {
    super.initState();
    _loadPromotionalBanners();
  }

  @override
  void dispose() {
    _bannerTimer?.cancel();
    _bannerPageController.dispose();
    super.dispose();
  }

  Future<void> _loadPromotionalBanners() async {
    try {
      final rows = await supabase
          .from('promotional_banners')
          .select('id, title, image_path, created_at')
          .order('created_at', ascending: false);
      final banners = <_PromotionalBanner>[];
      for (final row in rows as List) {
        final data = Map<String, dynamic>.from(row as Map);
        final imagePath = data['image_path'];
        if (imagePath is! String || imagePath.isEmpty) continue;
        banners.add(
          _PromotionalBanner(
            id: '${data['id']}',
            title: '${data['title'] ?? ''}',
            imageUrl: supabase.storage
                .from('promotional-banners')
                .getPublicUrl(imagePath),
          ),
        );
      }
      if (!mounted) return;
      setState(() {
        _banners
          ..clear()
          ..addAll(banners);
      });
      if (banners.length > 1) {
        _bannerTimer = Timer.periodic(const Duration(seconds: 8), (_) {
          if (!mounted || !_bannerPageController.hasClients) return;
          final nextIndex = (_activeBannerIndex + 1) % _banners.length;
          _bannerPageController.animateToPage(
            nextIndex,
            duration: const Duration(milliseconds: 450),
            curve: Curves.easeInOutCubic,
          );
        });
      }
    } catch (error) {
      debugPrint('Could not load promotional banners: $error');
    }
  }

  Widget _buildPromotionalBannerCarousel() {
    final colorScheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        AspectRatio(
          aspectRatio: 45 / 11,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: PageView.builder(
              controller: _bannerPageController,
              itemCount: _banners.length,
              onPageChanged: (index) {
                if (_activeBannerIndex != index) {
                  setState(() => _activeBannerIndex = index);
                }
              },
              itemBuilder: (context, index) {
                final banner = _banners[index];
                return _PromotionalBannerImage(
                  key: ValueKey(banner.id),
                  banner: banner,
                  colorScheme: colorScheme,
                );
              },
            ),
          ),
        ),
        if (_banners.length > 1) ...[
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: List.generate(_banners.length, (index) {
              final selected = index == _activeBannerIndex;
              return AnimatedContainer(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                width: selected ? 16 : 6,
                height: 6,
                margin: const EdgeInsets.symmetric(horizontal: 3),
                decoration: BoxDecoration(
                  color: selected
                      ? colorScheme.primary
                      : colorScheme.onSurfaceVariant.withValues(alpha: 0.32),
                  borderRadius: BorderRadius.circular(4),
                ),
              );
            }),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<Product>>(
      future: widget.products,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                'Could not load product data. Check that the product tables and rating functions from supabase_delivery.sql are installed.\n\n${snapshot.error}',
                textAlign: TextAlign.center,
              ),
            ),
          );
        }

        final all = snapshot.data ?? <Product>[];
        final categories = [
          'All',
          ...all
              .map((product) => product.category)
              .where((value) => value.isNotEmpty)
              .toSet(),
        ];
        final shown = all
            .where(
              (product) =>
                  (category == 'All' || product.category == category) &&
                  product.name.toLowerCase().contains(query.toLowerCase()),
            )
            .toList();
        final colorScheme = Theme.of(context).colorScheme;

        return RefreshIndicator(
          onRefresh: widget.onRefresh,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 16),
            children: [
              _ShopSearchField(
                onChanged: (value) => setState(() => query = value),
              ),
              if (_banners.isNotEmpty) ...[
                const SizedBox(height: 12),
                _buildPromotionalBannerCarousel(),
                const SizedBox(height: 12),
              ] else
                const SizedBox(height: 12),
              SizedBox(
                height: 84,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: categories.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 4),
                  itemBuilder: (context, index) {
                    final item = categories[index];
                    final selected = category == item;
                    return _CategoryChip(
                      key: ValueKey(item),
                      label: item,
                      selected: selected,
                      colorScheme: colorScheme,
                      icon: item == 'All' && selected
                          ? Icons.check_circle_rounded
                          : item == 'All'
                          ? Icons.grid_view_rounded
                          : _categoryIcon(item),
                      onTap: () => setState(() => category = item),
                    );
                  },
                ),
              ),
              const SizedBox(height: 12),
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 320),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                transitionBuilder: (child, animation) {
                  final slide =
                      Tween<Offset>(
                        begin: const Offset(0, 0.035),
                        end: Offset.zero,
                      ).animate(
                        CurvedAnimation(
                          parent: animation,
                          curve: Curves.easeOutCubic,
                        ),
                      );
                  return FadeTransition(
                    opacity: animation,
                    child: SlideTransition(position: slide, child: child),
                  );
                },
                child: shown.isEmpty
                    ? const Padding(
                        key: ValueKey('empty-products'),
                        padding: EdgeInsets.symmetric(vertical: 32),
                        child: Center(child: Text('No appliances found.')),
                      )
                    : LayoutBuilder(
                        key: ValueKey(category),
                        builder: (context, constraints) {
                          final textScale = math
                              .max(
                                1.0,
                                MediaQuery.textScalerOf(context).scale(14) / 14,
                              )
                              .toDouble();
                          final minColumns =
                              constraints.maxWidth < 270 || textScale > 1.2
                              ? 1
                              : 2;
                          final columns =
                              (constraints.maxWidth / (190 * textScale))
                                  .floor()
                                  .clamp(minColumns, 5)
                                  .toInt();
                          final tileWidth =
                              (constraints.maxWidth - (columns - 1) * 12) /
                              columns;
                          final imageExtent = math.max(
                            0.0,
                            math.min(tileWidth - 16, 240.0),
                          );
                          final hasReviews = shown.any(
                            (product) => product.reviewCount > 0,
                          );
                          final compactMobileLayout =
                              constraints.maxWidth < 600;
                          final detailsExtent = compactMobileLayout
                              ? (hasReviews ? 178.0 : 162.0)
                              : (hasReviews ? 214.0 : 198.0);

                          return GridView.builder(
                            shrinkWrap: true,
                            physics: const NeverScrollableScrollPhysics(),
                            itemCount: shown.length,
                            gridDelegate:
                                SliverGridDelegateWithFixedCrossAxisCount(
                                  crossAxisCount: columns,
                                  mainAxisSpacing: 10,
                                  crossAxisSpacing: 10,
                                  mainAxisExtent:
                                      imageExtent +
                                      math.max(detailsExtent, 180 * textScale),
                                ),
                            itemBuilder: (context, index) {
                              final product = shown[index];
                              return ProductTile(
                                product: product,
                                onAdd: () => widget.onAdd(product),
                                onBuyNow: () => widget.onBuyNow(product),
                                onMessage: widget.onMessage == null
                                    ? null
                                    : () => widget.onMessage!(product),
                                imageHeight: imageExtent,
                              );
                            },
                          );
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class ProductTile extends StatefulWidget {
  const ProductTile({
    super.key,
    required this.product,
    required this.onAdd,
    required this.onBuyNow,
    required this.imageHeight,
    this.onMessage,
  });
  final Product product;
  final VoidCallback onAdd;
  final VoidCallback onBuyNow;
  final double imageHeight;
  final VoidCallback? onMessage;

  @override
  State<ProductTile> createState() => _ProductTileState();
}

class _ProductTileState extends State<ProductTile>
    with SingleTickerProviderStateMixin {
  late final AnimationController _cartAnimationController;
  late final Animation<double> _cartExpansion;
  late final Animation<double> _cartButtonHeight;
  late final Animation<double> _buyNowOpacity;
  late final Animation<double> _buyNowOffset;
  late final Animation<double> _cartLottieProgress;
  bool _cartAnimating = false;

  @override
  void initState() {
    super.initState();
    _cartAnimationController =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 2300),
        )..addStatusListener((status) {
          if (status == AnimationStatus.completed && mounted) {
            setState(() => _cartAnimating = false);
          }
        });
    _cartLottieProgress = Tween<double>(
      begin: 0,
      end: 1,
    ).animate(_cartAnimationController);
    _cartExpansion = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 0,
          end: 1,
        ).chain(CurveTween(curve: Curves.easeOutCubic)),
        weight: 18,
      ),
      TweenSequenceItem(tween: ConstantTween<double>(1), weight: 64),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1,
          end: 0,
        ).chain(CurveTween(curve: Curves.easeInOutCubic)),
        weight: 18,
      ),
    ]).animate(_cartAnimationController);
    _cartButtonHeight = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 48,
          end: 52,
        ).chain(CurveTween(curve: Curves.easeOutCubic)),
        weight: 18,
      ),
      TweenSequenceItem(tween: ConstantTween<double>(52), weight: 64),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 52,
          end: 48,
        ).chain(CurveTween(curve: Curves.easeInOutCubic)),
        weight: 18,
      ),
    ]).animate(_cartAnimationController);
    _buyNowOpacity = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1,
          end: 0,
        ).chain(CurveTween(curve: Curves.easeIn)),
        weight: 14,
      ),
      TweenSequenceItem(tween: ConstantTween<double>(0), weight: 72),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 0,
          end: 1,
        ).chain(CurveTween(curve: Curves.easeOut)),
        weight: 14,
      ),
    ]).animate(_cartAnimationController);
    _buyNowOffset = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 0,
          end: 64,
        ).chain(CurveTween(curve: Curves.easeInCubic)),
        weight: 14,
      ),
      TweenSequenceItem(tween: ConstantTween<double>(64), weight: 72),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 64,
          end: 0,
        ).chain(CurveTween(curve: Curves.easeOutCubic)),
        weight: 14,
      ),
    ]).animate(_cartAnimationController);
  }

  @override
  void dispose() {
    _cartAnimationController.dispose();
    super.dispose();
  }

  void _addToCart() {
    if (_cartAnimating) return;
    setState(() => _cartAnimating = true);
    _cartAnimationController.forward(from: 0);
    widget.onAdd();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final inStock = widget.product.stock > 0;
    const cartButtonLayerNames = ['Button', 'Button 2', 'Button 3'];
    final cartButtonHighlights = [
      Color.lerp(colorScheme.primary, Colors.white, 0.16)!,
      colorScheme.primary,
      Color.lerp(colorScheme.primary, Colors.black, 0.2)!,
    ];
    final productLabel = [
      widget.product.name,
      widget.product.description,
    ].where((value) => value.isNotEmpty).join(' ');

    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => openProductDetails(
        context,
        widget.product,
        onAdd: _addToCart,
        onBuyNow: widget.onBuyNow,
        onMessage: widget.onMessage,
      ),
      child: Card(
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: SizedBox(
                  height: widget.imageHeight,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      widget.product.image.isEmpty
                          ? ColoredBox(
                              color: colorScheme.surfaceContainerHighest,
                              child: Icon(
                                Icons.kitchen_outlined,
                                size: 38,
                                color: colorScheme.primary,
                              ),
                            )
                          : Image.network(
                              widget.product.image,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) => ColoredBox(
                                color: colorScheme.surfaceContainerHighest,
                                child: Icon(
                                  Icons.image_not_supported_outlined,
                                  size: 38,
                                  color: colorScheme.primary,
                                ),
                              ),
                            ),
                      Positioned(
                        top: 8,
                        left: 8,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: colorScheme.surface.withValues(alpha: 0.92),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: colorScheme.outlineVariant.withValues(
                                alpha: 0.65,
                              ),
                            ),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 5,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Image.asset(
                                  'assets/images/binsmart_symbol.png',
                                  width: 16,
                                  height: 16,
                                  fit: BoxFit.contain,
                                  filterQuality: FilterQuality.high,
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  'BinSmart Home',
                                  style: TextStyle(
                                    color: colorScheme.onSurface,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    height: 1,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (productLabel.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  productLabel,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: colorScheme.onSurface,
                  ),
                ),
              ],
              const SizedBox(height: 3),
              _ProductPrice(product: widget.product, compact: true),
              if (widget.product.reviewCount > 0) ...[
                const SizedBox(height: 2),
                _ProductRatingSummary(
                  average: widget.product.averageRating,
                  count: widget.product.reviewCount,
                  compact: true,
                ),
              ],
              const SizedBox(height: 4),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: inStock
                          ? colorScheme.tertiaryContainer
                          : colorScheme.errorContainer,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          inStock
                              ? Icons.inventory_2_outlined
                              : Icons.remove_shopping_cart_outlined,
                          size: 13,
                          color: inStock
                              ? colorScheme.onTertiaryContainer
                              : colorScheme.onErrorContainer,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            inStock
                                ? '${NumberFormat('#,##0').format(widget.product.stock)} left'
                                : 'Out of stock',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: inStock
                                  ? colorScheme.onTertiaryContainer
                                  : colorScheme.onErrorContainer,
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (widget.product.soldCount > 0)
                    Text(
                      '${NumberFormat('#,##0').format(widget.product.soldCount)} sold',
                      style: TextStyle(
                        color: colorScheme.onSurfaceVariant,
                        fontSize: 11,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              LayoutBuilder(
                builder: (context, constraints) => AnimatedBuilder(
                  animation: _cartAnimationController,
                  builder: (context, _) {
                    final progress = _cartExpansion.value;
                    final availableWidth = constraints.maxWidth;
                    final cartButtonWidth =
                        44 + (availableWidth - 44) * progress;
                    final gap = 4 * (1 - progress);
                    final buyNowWidth = math.max(
                      0.0,
                      availableWidth - cartButtonWidth - gap,
                    );
                    final animationCanvasSize =
                        cartButtonWidth * 1080 / 849.143;

                    return Row(
                      children: [
                        SizedBox(
                          width: cartButtonWidth,
                          height: _cartButtonHeight.value,
                          child: _cartAnimating
                              ? ClipRect(
                                  child: OverflowBox(
                                    alignment: Alignment.center,
                                    minWidth: animationCanvasSize,
                                    maxWidth: animationCanvasSize,
                                    minHeight: animationCanvasSize,
                                    maxHeight: animationCanvasSize,
                                    child: Lottie.asset(
                                      'assets/animations/add_to_cart.json',
                                      width: animationCanvasSize,
                                      height: animationCanvasSize,
                                      controller: _cartLottieProgress,
                                      repeat: false,
                                      fit: BoxFit.contain,
                                      delegates: LottieDelegates(
                                        values: [
                                          ValueDelegate.transformOpacity(const [
                                            'Shape Layer 2',
                                          ], value: 0),
                                          ValueDelegate.color(const [
                                            'Add to Cart',
                                          ], value: colorScheme.onPrimary),
                                          for (
                                            var index = 0;
                                            index < cartButtonHighlights.length;
                                            index++
                                          ) ...[
                                            ValueDelegate.color(
                                              [
                                                cartButtonLayerNames[index],
                                                'Rectangle 1',
                                                'Fill 1',
                                              ],
                                              value:
                                                  cartButtonHighlights[index],
                                            ),
                                            ValueDelegate.color(
                                              [
                                                cartButtonLayerNames[index],
                                                'Rectangle 1',
                                                'Stroke 1',
                                              ],
                                              value: Color.lerp(
                                                cartButtonHighlights[index],
                                                colorScheme.primary,
                                                0.12,
                                              )!,
                                            ),
                                          ],
                                          ValueDelegate.color(const [
                                            'Shopping cart icon Outlines',
                                            '**',
                                            'Fill 1',
                                          ], value: colorScheme.onPrimary),
                                          ValueDelegate.color(const [
                                            'Tick Mark',
                                            '**',
                                            'Stroke 1',
                                          ], value: colorScheme.onPrimary),
                                          ValueDelegate.color(const [
                                            'Button tocuch Animation',
                                            '**',
                                            'Stroke 1',
                                          ], value: colorScheme.onPrimary),
                                          ValueDelegate.color(const [
                                            'Road line',
                                            '**',
                                            'Stroke 1',
                                          ], value: colorScheme.onPrimary),
                                        ],
                                      ),
                                    ),
                                  ),
                                )
                              : IconButton(
                                  tooltip: 'Add to cart',
                                  onPressed: inStock ? _addToCart : null,
                                  padding: EdgeInsets.zero,
                                  constraints: BoxConstraints.tightFor(
                                    width: cartButtonWidth,
                                    height: _cartButtonHeight.value,
                                  ),
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(
                                    Icons.add_shopping_cart_rounded,
                                  ),
                                ),
                        ),
                        if (buyNowWidth > 0) ...[
                          SizedBox(width: gap),
                          SizedBox(
                            width: buyNowWidth,
                            child: IgnorePointer(
                              ignoring: _cartAnimating,
                              child: Transform.translate(
                                offset: Offset(_buyNowOffset.value, 0),
                                child: Opacity(
                                  opacity: _buyNowOpacity.value,
                                  child: SizedBox(
                                    height: 48,
                                    child: _MetallicActionButton(
                                      tapBounce: true,
                                      onPressed: inStock
                                          ? widget.onBuyNow
                                          : null,
                                      label: inStock ? 'Buy now' : 'Sold out',
                                      height: 48,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyCartBenefit extends StatelessWidget {
  const _EmptyCartBenefit({
    required this.icon,
    required this.label,
    required this.colorScheme,
  });

  final IconData icon;
  final String label;
  final ColorScheme colorScheme;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(
        children: [
          Container(
            width: 40,
            height: 36,
            decoration: BoxDecoration(
              color: colorScheme.primaryContainer.withValues(alpha: 0.58),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(icon, size: 20, color: colorScheme.primary),
          ),
          const SizedBox(height: 6),
          Text(
            label,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: colorScheme.onSurfaceVariant,
              fontSize: 11,
              height: 1.25,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

List<double> _robotThemeColorFilter(Color themeColor) {
  var hueShift = HSVColor.fromColor(themeColor).hue - 215;
  if (hueShift > 180) hueShift -= 360;
  if (hueShift < -180) hueShift += 360;
  final angle = hueShift * math.pi / 180;
  final cosine = math.cos(angle);
  final sine = math.sin(angle);
  const redLuminance = 0.213;
  const greenLuminance = 0.715;
  const blueLuminance = 0.072;

  return [
    redLuminance + cosine * (1 - redLuminance) - sine * redLuminance,
    greenLuminance - cosine * greenLuminance - sine * greenLuminance,
    blueLuminance - cosine * blueLuminance + sine * (1 - blueLuminance),
    0,
    0,
    redLuminance - cosine * redLuminance + sine * 0.143,
    greenLuminance + cosine * (1 - greenLuminance) + sine * 0.140,
    blueLuminance - cosine * blueLuminance - sine * 0.283,
    0,
    0,
    redLuminance - cosine * redLuminance - sine * (1 - redLuminance),
    greenLuminance - cosine * greenLuminance + sine * greenLuminance,
    blueLuminance + cosine * (1 - blueLuminance) + sine * blueLuminance,
    0,
    0,
    0,
    0,
    0,
    1,
    0,
  ];
}

class CartView extends StatefulWidget {
  const CartView({
    super.key,
    required this.cart,
    required this.loading,
    required this.onBrowse,
    this.onMessage,
    this.onManageAddresses,
    required this.onCheckout,
    required this.onRemove,
    required this.onIncrease,
    required this.onDecrease,
  });

  final List<CartEntry> cart;
  final bool loading;
  final VoidCallback onBrowse;
  final ValueChanged<Product>? onMessage;
  final VoidCallback? onManageAddresses;
  final ValueChanged<List<CartEntry>> onCheckout;
  final ValueChanged<CartEntry> onRemove;
  final ValueChanged<CartEntry> onIncrease;
  final ValueChanged<CartEntry> onDecrease;

  @override
  State<CartView> createState() => _CartViewState();
}

class _CartViewState extends State<CartView> {
  final Set<String> selectedProductIds = {};
  final Set<String> knownCartProductIds = {};

  String productKey(CartEntry entry) => '${entry.product.id}';

  @override
  void initState() {
    super.initState();
    knownCartProductIds.addAll(widget.cart.map(productKey));
    selectedProductIds.addAll(knownCartProductIds);
  }

  @override
  void didUpdateWidget(covariant CartView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final currentProductIds = widget.cart.map(productKey).toSet();
    selectedProductIds
      ..removeWhere((id) => !currentProductIds.contains(id))
      ..addAll(currentProductIds.difference(knownCartProductIds));
    knownCartProductIds
      ..clear()
      ..addAll(currentProductIds);
  }

  void toggleProductSelection(String productId, bool selected) {
    setState(() {
      if (selected) {
        selectedProductIds.add(productId);
      } else {
        selectedProductIds.remove(productId);
      }
    });
  }

  void toggleAllProducts(bool selected) {
    setState(() {
      if (selected) {
        selectedProductIds.addAll(widget.cart.map(productKey));
      } else {
        selectedProductIds.clear();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final cart = widget.cart;
    final selectedEntries = cart
        .where((entry) => selectedProductIds.contains(productKey(entry)))
        .toList(growable: false);
    final total = selectedEntries.fold<double>(
      0,
      (sum, item) => sum + (item.product.price * item.quantity),
    );
    final allProductsSelected =
        cart.isNotEmpty && selectedEntries.length == cart.length;

    if (widget.loading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (cart.isEmpty) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 20),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 232,
                  height: 216,
                  child: ColorFiltered(
                    colorFilter: ColorFilter.matrix(
                      _robotThemeColorFilter(colorScheme.primary),
                    ),
                    child: Image.asset(
                      key: const ValueKey('empty-cart-robot'),
                      'assets/images/robotcart.png',
                      fit: BoxFit.contain,
                      semanticLabel: 'A friendly robot pushing a shopping cart',
                    ),
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Your cart is waiting',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                    color: colorScheme.onSurface,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.6,
                  ),
                ),
                const SizedBox(height: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 320),
                  child: Text(
                    'Find something that makes home feel even better. Your picks will be saved here.',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      height: 1.45,
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                SizedBox(
                  width: 280,
                  height: 54,
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: widget.onBrowse,
                      borderRadius: BorderRadius.circular(28),
                      child: Ink(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [
                              Color.lerp(
                                colorScheme.primary,
                                const Color(0xFFDCE4E8),
                                0.26,
                              )!,
                              colorScheme.primary,
                              Color.lerp(
                                colorScheme.primary,
                                Colors.black,
                                0.20,
                              )!,
                            ],
                          ),
                          borderRadius: BorderRadius.circular(28),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.55),
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: colorScheme.primary.withValues(
                                alpha: 0.24,
                              ),
                              blurRadius: 18,
                              offset: const Offset(0, 8),
                            ),
                          ],
                        ),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            IgnorePointer(
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.center,
                                    colors: [
                                      Colors.white.withValues(alpha: 0.30),
                                      Colors.white.withValues(alpha: 0),
                                    ],
                                  ),
                                  borderRadius: BorderRadius.circular(28),
                                ),
                              ),
                            ),
                            Center(
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.shopping_cart_rounded,
                                    size: 19,
                                    color: colorScheme.onPrimary,
                                  ),
                                  const SizedBox(width: 9),
                                  Text(
                                    'Explore appliances',
                                    style: TextStyle(
                                      color: colorScheme.onPrimary,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Icon(
                                    Icons.arrow_forward_rounded,
                                    size: 18,
                                    color: colorScheme.onPrimary,
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 24),
                Material(
                  color: colorScheme.primaryContainer.withValues(alpha: 0.48),
                  borderRadius: BorderRadius.circular(18),
                  child: InkWell(
                    onTap: widget.onManageAddresses,
                    borderRadius: BorderRadius.circular(18),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 13,
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 44,
                            height: 44,
                            decoration: BoxDecoration(
                              color: colorScheme.surface.withValues(
                                alpha: 0.78,
                              ),
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Icon(
                              Icons.local_shipping_rounded,
                              color: colorScheme.primary,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Delivery made easy',
                                  style: TextStyle(
                                    color: colorScheme.onSurface,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  widget.onManageAddresses == null
                                      ? 'Your delivery fee is shown before checkout.'
                                      : 'Add or manage your delivery address.',
                                  style: TextStyle(
                                    color: colorScheme.onSurfaceVariant,
                                    fontSize: 12,
                                    height: 1.3,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (widget.onManageAddresses != null)
                            Icon(
                              Icons.chevron_right_rounded,
                              color: colorScheme.onSurfaceVariant,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 22),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    'Why shop with BinSmart Home?',
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      color: colorScheme.onSurface,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _EmptyCartBenefit(
                      icon: Icons.verified_outlined,
                      label: 'Trusted\nbrands',
                      colorScheme: colorScheme,
                    ),
                    _EmptyCartBenefit(
                      icon: Icons.workspace_premium_outlined,
                      label: 'Quality\nproducts',
                      colorScheme: colorScheme,
                    ),
                    _EmptyCartBenefit(
                      icon: Icons.local_shipping_outlined,
                      label: 'Fast & safe\ndelivery',
                      colorScheme: colorScheme,
                    ),
                    _EmptyCartBenefit(
                      icon: Icons.support_agent_rounded,
                      label: 'Reliable\nsupport',
                      colorScheme: colorScheme,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Your cart',
                      style: Theme.of(context).textTheme.headlineSmall
                          ?.copyWith(
                            fontWeight: FontWeight.w800,
                            color: textDark,
                          ),
                    ),
                  ),
                  if (widget.onManageAddresses != null)
                    TextButton.icon(
                      onPressed: widget.onManageAddresses,
                      icon: const Icon(Icons.location_on_outlined),
                      label: const Text('Addresses'),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: colorScheme.primaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      allProductsSelected
                          ? Icons.check_circle_outline_rounded
                          : Icons.shopping_bag_outlined,
                      color: colorScheme.onPrimaryContainer,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Select the appliances you want to check out together.',
                        style: TextStyle(color: colorScheme.onPrimaryContainer),
                      ),
                    ),
                    TextButton(
                      onPressed: () => toggleAllProducts(!allProductsSelected),
                      child: Text(
                        allProductsSelected ? 'Deselect all' : 'Select all',
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              ...cart.map((entry) {
                final productId = productKey(entry);
                final isSelected = selectedProductIds.contains(productId);
                return Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: colorScheme.surface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: isSelected
                          ? colorScheme.primary
                          : colorScheme.outlineVariant,
                      width: isSelected ? 1.5 : 1,
                    ),
                  ),
                  child: Column(
                    children: [
                      Row(
                        children: [
                          Checkbox(
                            key: ValueKey('cart-item-selection-$productId'),
                            value: isSelected,
                            onChanged: (selected) {
                              if (selected != null) {
                                toggleProductSelection(productId, selected);
                              }
                            },
                          ),
                          GestureDetector(
                            onTap: () => openProductDetails(
                              context,
                              entry.product,
                              onMessage: widget.onMessage == null
                                  ? null
                                  : () => widget.onMessage!(entry.product),
                            ),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(12),
                              child: SizedBox(
                                width: 72,
                                height: 72,
                                child: entry.product.image.isEmpty
                                    ? ColoredBox(
                                        color:
                                            colorScheme.surfaceContainerHighest,
                                        child: Center(
                                          child: Icon(
                                            Icons.kitchen_outlined,
                                            color: colorScheme.primary,
                                          ),
                                        ),
                                      )
                                    : Image.network(
                                        entry.product.image,
                                        fit: BoxFit.cover,
                                        errorBuilder: (_, _, _) => ColoredBox(
                                          color: colorScheme
                                              .surfaceContainerHighest,
                                          child: Center(
                                            child: Icon(
                                              Icons
                                                  .image_not_supported_outlined,
                                              color: colorScheme.primary,
                                            ),
                                          ),
                                        ),
                                      ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  entry.product.name,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: colorScheme.onSurface,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  '${formatPrice(entry.product.price)} each',
                                  style: TextStyle(
                                    color: colorScheme.onSurfaceVariant,
                                    fontSize: 11,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Divider(height: 1, color: colorScheme.outlineVariant),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Semantics(
                            label: 'Quantity ${entry.quantity}',
                            child: Container(
                              height: 36,
                              decoration: BoxDecoration(
                                color: colorScheme.primaryContainer,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    onPressed: () => widget.onDecrease(entry),
                                    icon: const Icon(Icons.remove_rounded),
                                    tooltip: 'Decrease quantity',
                                    visualDensity: VisualDensity.compact,
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints.tightFor(
                                      width: 34,
                                      height: 34,
                                    ),
                                  ),
                                  SizedBox(
                                    width: 24,
                                    child: Text(
                                      '${entry.quantity}',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        color: colorScheme.onPrimaryContainer,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                  IconButton(
                                    onPressed: () => widget.onIncrease(entry),
                                    icon: const Icon(Icons.add_rounded),
                                    tooltip: 'Increase quantity',
                                    visualDensity: VisualDensity.compact,
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints.tightFor(
                                      width: 34,
                                      height: 34,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const Spacer(),
                          Flexible(
                            child: Text(
                              formatPrice(entry.product.price * entry.quantity),
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.end,
                              style: TextStyle(
                                color: colorScheme.primary,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                          IconButton(
                            onPressed: () => widget.onRemove(entry),
                            icon: const Icon(
                              Icons.delete_outline_rounded,
                              color: Color(0xFFB42318),
                            ),
                            tooltip: 'Remove item',
                            visualDensity: VisualDensity.compact,
                          ),
                        ],
                      ),
                    ],
                  ),
                );
              }),
            ],
          ),
        ),
        Container(
          margin: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: colorScheme.surface,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: colorScheme.outlineVariant),
          ),
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'Selected subtotal (${selectedEntries.length})',
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 16,
                    ),
                  ),
                  Text(
                    formatPrice(total),
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 20,
                      color: colorScheme.primary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: _MetallicActionButton(
                  onPressed: selectedEntries.isEmpty
                      ? null
                      : () => widget.onCheckout(
                          List<CartEntry>.of(selectedEntries),
                        ),
                  icon: Icons.arrow_forward_rounded,
                  label: selectedEntries.isEmpty
                      ? 'Select items to checkout'
                      : 'Proceed to checkout (${selectedEntries.length})',
                  height: 52,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

String _formatShippingAddress(Map<String, dynamic> address) => [
  if ('${address['house_number'] ?? ''}'.trim().isNotEmpty)
    '${address['house_number']}',
  [
    '${address['street'] ?? ''}'.trim(),
    if ('${address['purok_sitio'] ?? ''}'.trim().isNotEmpty)
      'Purok/Sitio ${address['purok_sitio']}'.trim(),
  ].where((value) => value.isNotEmpty).join(' / '),
  if ('${address['subdivision'] ?? ''}'.trim().isNotEmpty)
    address['subdivision'],
  if ('${address['landmark'] ?? ''}'.trim().isNotEmpty)
    'Landmark: ${address['landmark']}',
  if ('${address['barangay'] ?? ''}'.trim().isNotEmpty)
    'Barangay ${address['barangay']}',
  address['municipality'],
  address['province'],
  if ('${address['region'] ?? ''}'.trim().isNotEmpty) address['region'],
  if ('${address['postal_code'] ?? ''}'.trim().isNotEmpty)
    'ZIP ${address['postal_code']}',
].where((part) => '$part'.trim().isNotEmpty).join(', ');

class _ShippingAddressesScreen extends StatefulWidget {
  const _ShippingAddressesScreen();

  @override
  State<_ShippingAddressesScreen> createState() =>
      _ShippingAddressesScreenState();
}

class _ShippingAddressesScreenState extends State<_ShippingAddressesScreen> {
  List<Map<String, dynamic>> addresses = [];
  bool loading = true;
  String? loadError;

  @override
  void initState() {
    super.initState();
    loadAddresses();
  }

  Future<void> loadAddresses() async {
    final userId = supabase.auth.currentUser?.id;
    if (userId == null) {
      if (mounted) setState(() => loading = false);
      return;
    }

    try {
      final rows = await supabase
          .from('customer_addresses')
          .select()
          .eq('user_id', userId)
          .order('created_at', ascending: false);
      if (!mounted) return;
      setState(() {
        addresses = rows.map((row) => Map<String, dynamic>.from(row)).toList();
        loadError = null;
      });
    } catch (error) {
      if (mounted) setState(() => loadError = '$error');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> editAddress([Map<String, dynamic>? address]) async {
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => _ShippingAddressEditor(address: address),
      ),
    );
    if (saved == true) await loadAddresses();
  }

  Future<void> deleteAddress(Map<String, dynamic> address) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete address?'),
        content: Text(
          'Remove the address for ${address['recipient_name']} in ${address['municipality']}?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Keep'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    try {
      await supabase
          .from('customer_addresses')
          .delete()
          .eq('id', address['id'])
          .eq('user_id', supabase.auth.currentUser!.id);
      if (mounted) {
        setState(() {
          addresses.removeWhere((saved) => saved['id'] == address['id']);
        });
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not delete address: $error')),
        );
      }
    }
  }

  String addressText(Map<String, dynamic> address) =>
      _formatShippingAddress(address);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Saved addresses'),
        actions: addresses.isEmpty
            ? null
            : [
                IconButton(
                  tooltip: 'Add address',
                  onPressed: () => editAddress(),
                  icon: const Icon(Icons.add_location_alt_outlined),
                ),
              ],
      ),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : loadError != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  'Could not load saved addresses. Apply the address-book SQL setup and try again.\n$loadError',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : addresses.isEmpty
          ? const Center(
              child: Text(
                'No saved addresses yet. Add one to use at checkout.',
              ),
            )
          : ListView.separated(
              padding: const EdgeInsets.all(16),
              itemCount: addresses.length,
              separatorBuilder: (_, _) => const SizedBox(height: 10),
              itemBuilder: (context, index) {
                final address = addresses[index];
                final colorScheme = Theme.of(context).colorScheme;
                return Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: colorScheme.surface,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.location_on_outlined,
                        color: colorScheme.primary,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${address['recipient_name']}',
                              style: TextStyle(
                                color: colorScheme.onSurface,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '${address['recipient_name']} · ${address['contact_number']}',
                            ),
                            const SizedBox(height: 4),
                            Text(
                              addressText(address),
                              style: TextStyle(
                                color: colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      PopupMenuButton<String>(
                        tooltip: 'Address actions',
                        onSelected: (action) {
                          if (action == 'edit') editAddress(address);
                          if (action == 'delete') deleteAddress(address);
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: 'edit', child: Text('Edit')),
                          PopupMenuItem(value: 'delete', child: Text('Delete')),
                        ],
                      ),
                    ],
                  ),
                );
              },
            ),
      floatingActionButton: addresses.isEmpty && !loading && loadError == null
          ? FloatingActionButton.extended(
              onPressed: () => editAddress(),
              backgroundColor: Theme.of(context).colorScheme.primary,
              foregroundColor: Theme.of(context).colorScheme.onPrimary,
              icon: const Icon(Icons.add),
              label: const Text('Add address'),
            )
          : null,
    );
  }
}

class _ShippingAddressEditor extends StatefulWidget {
  const _ShippingAddressEditor({this.address});

  final Map<String, dynamic>? address;

  @override
  State<_ShippingAddressEditor> createState() => _ShippingAddressEditorState();
}

class _ShippingAddressEditorState extends State<_ShippingAddressEditor> {
  final formKey = GlobalKey<FormState>();
  final locationCatalog = _PsgcLocations();
  late final TextEditingController recipientName;
  late final TextEditingController contactNumber;
  late final TextEditingController region;
  late final TextEditingController province;
  late final TextEditingController municipality;
  late final TextEditingController barangay;
  late final TextEditingController postalCode;
  late final TextEditingController houseNumber;
  late final TextEditingController street;
  late final TextEditingController subdivision;
  late final TextEditingController landmark;
  late final TextEditingController purokSitio;
  List<_PsgcLocation> municipalityOptions = [];
  List<_PsgcLocation> barangayOptions = [];
  String? selectedMunicipalityCode;
  bool loadingLocationSuggestions = false;
  bool saving = false;

  @override
  void initState() {
    super.initState();
    final address = widget.address ?? const <String, dynamic>{};
    TextEditingController controller(String key) =>
        TextEditingController(text: '${address[key] ?? ''}');
    recipientName = controller('recipient_name');
    contactNumber = controller('contact_number');
    region = controller('region');
    province = controller('province');
    region.text = _boholRegionName;
    province.text = _boholProvinceName;
    municipality = controller('municipality');
    barangay = controller('barangay');
    postalCode = controller('postal_code');
    postalCode.text =
        _boholPostalCodeForName(municipality.text) ?? postalCode.text;
    houseNumber = controller('house_number');
    street = controller('street');
    subdivision = controller('subdivision');
    landmark = controller('landmark');
    purokSitio = controller('purok_sitio');
    if (purokSitio.text.trim().isNotEmpty) {
      street.text = [
        if (street.text.trim().isNotEmpty) street.text.trim(),
        'Purok/Sitio ${purokSitio.text.trim()}',
      ].join(' / ');
      purokSitio.clear();
    }
    loadBoholMunicipalityOptions();
  }

  _PsgcLocation? findLocation(List<_PsgcLocation> options, String value) {
    for (final option in options) {
      if (option.matches(value)) return option;
    }
    return null;
  }

  Future<void> loadBoholMunicipalityOptions() async {
    if (mounted) setState(() => loadingLocationSuggestions = true);
    try {
      final provinces = await locationCatalog.provinces(_boholRegionCode);
      final bohol = findLocation(provinces, _boholProvinceName);
      if (bohol == null) throw StateError('Bohol was not found in PSGC data.');
      final options = await locationCatalog.citiesForProvince(bohol.code);
      if (!mounted) return;
      province.text = bohol.name;
      final currentMunicipality = findLocation(options, municipality.text);
      if (currentMunicipality == null) {
        setState(() {
          municipalityOptions = options;
          municipality.clear();
          barangay.clear();
          postalCode.clear();
          selectedMunicipalityCode = null;
          barangayOptions = [];
        });
      } else {
        setState(() => municipalityOptions = options);
        await selectMunicipality(
          currentMunicipality,
          preserveExisting: true,
          previousBarangay: barangay.text,
        );
      }
    } catch (_) {
      // Keep the fields editable if the public location dataset is unavailable.
    } finally {
      if (mounted) setState(() => loadingLocationSuggestions = false);
    }
  }

  Future<void> selectMunicipality(
    _PsgcLocation option, {
    bool preserveExisting = false,
    String? previousBarangay,
  }) async {
    final barangayBeforeChange = previousBarangay ?? barangay.text;
    setState(() {
      municipality.text = option.name;
      selectedMunicipalityCode = option.code;
      postalCode.text = _boholPostalCodeFor(option) ?? '';
      barangayOptions = [];
      if (!preserveExisting) barangay.clear();
      loadingLocationSuggestions = true;
    });

    try {
      final options = await locationCatalog.barangays(option.code);
      if (!mounted || selectedMunicipalityCode != option.code) return;
      setState(() => barangayOptions = options);
      if (preserveExisting) {
        final currentBarangay = findLocation(options, barangayBeforeChange);
        if (currentBarangay != null) barangay.text = currentBarangay.name;
      }
    } catch (_) {
      // Manual barangay entry remains available when a PSGC lookup fails.
    } finally {
      if (mounted) setState(() => loadingLocationSuggestions = false);
    }
  }

  void municipalityEdited(String value) {
    if (findLocation(municipalityOptions, value)?.code ==
        selectedMunicipalityCode) {
      return;
    }
    setState(() {
      selectedMunicipalityCode = null;
      postalCode.clear();
      barangayOptions = [];
    });
  }

  Widget locationField({
    required TextEditingController controller,
    required String label,
    required IconData icon,
    required List<_PsgcLocation> options,
    required ValueChanged<_PsgcLocation> onSelected,
    required ValueChanged<String> onChanged,
    required String? Function(String?) validator,
  }) {
    return Autocomplete<_PsgcLocation>(
      key: ValueKey<String>(label),
      initialValue: TextEditingValue(text: controller.text),
      displayStringForOption: (option) => option.label,
      optionsBuilder: (text) {
        final query = text.text.trim().toLowerCase();
        return options
            .where(
              (option) =>
                  query.isEmpty ||
                  option.searchableNames.any(
                    (candidate) => candidate.toLowerCase().contains(query),
                  ),
            )
            .take(15);
      },
      onSelected: onSelected,
      fieldViewBuilder: (context, textController, focusNode, onSubmitted) {
        if (textController.text != controller.text) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || textController.text == controller.text) return;
            textController.value = TextEditingValue(
              text: controller.text,
              selection: TextSelection.collapsed(
                offset: controller.text.length,
              ),
            );
          });
        }
        return TextFormField(
          controller: textController,
          focusNode: focusNode,
          onChanged: (value) {
            controller.text = value;
            onChanged(value);
          },
          onFieldSubmitted: (_) => onSubmitted(),
          decoration: InputDecoration(
            labelText: label,
            prefixIcon: Icon(
              icon,
              color: Theme.of(context).colorScheme.primary,
            ),
            suffixIcon: loadingLocationSuggestions
                ? const Padding(
                    padding: EdgeInsets.all(12),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                : const Icon(Icons.expand_more_rounded),
          ),
          validator: validator,
        );
      },
    );
  }

  String fingerprint(Map<String, dynamic> address) => [
    '${address['recipient_name']}'.trim().toLowerCase(),
    normalizePhilippineMobileNumber('${address['contact_number']}'),
    '${address['region'] ?? ''}'.trim().toLowerCase(),
    '${address['province']}'.trim().toLowerCase(),
    '${address['municipality']}'.trim().toLowerCase(),
    '${address['barangay']}'.trim().toLowerCase(),
    '${address['postal_code'] ?? ''}'.trim().toLowerCase(),
    '${address['house_number'] ?? ''}'.trim().toLowerCase(),
    [
      '${address['street'] ?? ''}'.trim(),
      if ('${address['purok_sitio'] ?? ''}'.trim().isNotEmpty)
        'Purok/Sitio ${address['purok_sitio']}'.trim(),
    ].where((value) => value.isNotEmpty).join(' / ').toLowerCase(),
    '${address['subdivision'] ?? ''}'.trim().toLowerCase(),
    '${address['landmark'] ?? ''}'.trim().toLowerCase(),
    '',
  ].join('|');

  Map<String, dynamic> get payload => {
    'recipient_name': recipientName.text.trim(),
    'contact_number': normalizePhilippineMobileNumber(contactNumber.text),
    'region': _boholRegionName,
    'province': _boholProvinceName,
    'municipality': municipality.text.trim(),
    'barangay': barangay.text.trim(),
    'postal_code': postalCode.text.trim(),
    'house_number': houseNumber.text.trim(),
    'street': street.text.trim(),
    'subdivision': subdivision.text.trim(),
    'landmark': landmark.text.trim(),
    'purok_sitio': '',
  };

  Future<void> saveAddress() async {
    if (!(formKey.currentState?.validate() ?? false) || saving) return;
    final user = supabase.auth.currentUser;
    if (user == null) return;
    setState(() => saving = true);

    try {
      final existingRows = await supabase
          .from('customer_addresses')
          .select()
          .eq('user_id', user.id);
      final newFingerprint = fingerprint(payload);
      final duplicate = existingRows.any((row) {
        final saved = Map<String, dynamic>.from(row);
        return saved['id'] != widget.address?['id'] &&
            fingerprint(saved) == newFingerprint;
      });
      if (duplicate) {
        throw const _DuplicateShippingAddressException();
      }

      final addressPayload = {
        ...payload,
        'user_id': user.id,
        'updated_at': DateTime.now().toIso8601String(),
      };
      if (widget.address == null) {
        await supabase.from('customer_addresses').insert(addressPayload);
      } else {
        await supabase
            .from('customer_addresses')
            .update(addressPayload)
            .eq('id', widget.address!['id'])
            .eq('user_id', user.id);
      }
      if (mounted) Navigator.of(context).pop(true);
    } on _DuplicateShippingAddressException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('This shipping address is already saved.'),
          ),
        );
      }
    } on PostgrestException catch (error) {
      if (mounted) {
        final message = error.code == '23505'
            ? 'This shipping address is already saved.'
            : 'Could not save address: ${error.message}';
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not save address: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Widget field(
    TextEditingController controller,
    String labelText,
    IconData icon, {
    bool required = true,
    bool readOnly = false,
    TextInputType? keyboardType,
    String? hint,
    String? Function(String?)? validator,
  }) => TextFormField(
    controller: controller,
    keyboardType: keyboardType,
    readOnly: readOnly,
    maxLength: labelText == 'ZIP code' ? 4 : null,
    decoration: InputDecoration(
      labelText: labelText,
      hintText: hint,
      prefixIcon: Icon(icon, color: Theme.of(context).colorScheme.primary),
    ),
    validator:
        validator ??
        (value) => required && (value == null || value.trim().isEmpty)
            ? '$labelText is required'
            : null,
  );

  @override
  void dispose() {
    for (final controller in [
      recipientName,
      contactNumber,
      region,
      province,
      municipality,
      barangay,
      postalCode,
      houseNumber,
      street,
      subdivision,
      landmark,
      purokSitio,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.address == null ? 'Add address' : 'Edit address'),
      ),
      body: SafeArea(
        child: Form(
          key: formKey,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              field(recipientName, 'Recipient name', Icons.person_outline),
              const SizedBox(height: 12),
              field(
                contactNumber,
                'Contact number',
                Icons.phone_outlined,
                keyboardType: TextInputType.phone,
                hint: 'e.g. 0917 123 4567',
                validator: (value) =>
                    value == null || !isValidPhilippineMobileNumber(value)
                    ? 'Enter a valid Philippine mobile number'
                    : null,
              ),
              const SizedBox(height: 12),
              field(region, 'Region', Icons.public_outlined, readOnly: true),
              const SizedBox(height: 12),
              field(province, 'Province', Icons.place_outlined, readOnly: true),
              const SizedBox(height: 12),
              locationField(
                controller: municipality,
                label: 'City / Municipality',
                icon: Icons.location_city_outlined,
                options: municipalityOptions,
                onSelected: (option) => selectMunicipality(option),
                onChanged: municipalityEdited,
                validator: (value) =>
                    value == null ||
                        findLocation(municipalityOptions, value) == null
                    ? 'Choose a city or municipality in Bohol'
                    : null,
              ),
              const SizedBox(height: 12),
              locationField(
                controller: barangay,
                label: 'Barangay',
                icon: Icons.map_outlined,
                options: barangayOptions,
                onSelected: (option) =>
                    setState(() => barangay.text = option.name),
                onChanged: (_) {},
                validator: (value) =>
                    value == null ||
                        findLocation(barangayOptions, value) == null
                    ? 'Choose a barangay in Bohol'
                    : null,
              ),
              const SizedBox(height: 12),
              field(
                postalCode,
                'ZIP code',
                Icons.pin_drop_outlined,
                keyboardType: TextInputType.number,
                hint: 'e.g. 6000',
                validator: (value) =>
                    value == null || !RegExp(r'^\d{4}$').hasMatch(value.trim())
                    ? 'Enter a valid 4-digit ZIP code'
                    : null,
              ),
              const SizedBox(height: 20),
              const Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'Detailed address',
                  style: TextStyle(
                    color: textDark,
                    fontWeight: FontWeight.w800,
                    fontSize: 16,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              field(
                houseNumber,
                'House No. (optional)',
                Icons.home_outlined,
                required: false,
                hint: 'e.g. 12-A',
              ),
              const SizedBox(height: 12),
              field(
                street,
                'Street name / Purok / Sitio',
                Icons.route_outlined,
                hint: 'e.g. Osmeña Boulevard / Purok 3',
              ),
              const SizedBox(height: 12),
              field(
                subdivision,
                'Subdivision (optional)',
                Icons.apartment_outlined,
                required: false,
                hint: 'e.g. Sunrise Village',
              ),
              const SizedBox(height: 12),
              field(
                landmark,
                'Landmark (optional)',
                Icons.near_me_outlined,
                required: false,
                hint: 'e.g. Near the barangay hall',
              ),
              const SizedBox(height: 20),
              FilledButton.icon(
                onPressed: saving ? null : saveAddress,
                icon: saving
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save_outlined),
                label: Text(saving ? 'Saving...' : 'Save address'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DuplicateShippingAddressException implements Exception {
  const _DuplicateShippingAddressException();
}

class CheckoutView extends StatefulWidget {
  const CheckoutView({
    super.key,
    required this.cart,
    required this.onPaymentConfirmed,
    required this.onOrderPlaced,
    required this.onCancelCheckout,
  });
  final List<CartEntry> cart;
  final Future<void> Function() onPaymentConfirmed;
  final Future<void> Function(List<CartEntry>) onOrderPlaced;
  final VoidCallback onCancelCheckout;

  @override
  State<CheckoutView> createState() => _CheckoutViewState();
}

class _CheckoutViewState extends State<CheckoutView>
    with WidgetsBindingObserver {
  final addressKey = GlobalKey<FormState>();

  final fullName = TextEditingController();
  final contactNumber = TextEditingController();
  final region = TextEditingController();
  final province = TextEditingController();
  final municipality = TextEditingController();
  final barangay = TextEditingController();
  final postalCode = TextEditingController();
  final houseNumber = TextEditingController();
  final street = TextEditingController();
  final subdivision = TextEditingController();
  final landmark = TextEditingController();

  int currentStage = 0;
  bool busy = false;
  late final Future<SharedPreferences> preferences;
  String? checkoutOrderId;
  bool checkoutItemsSaved = false;
  bool checkoutCartRemoved = false;
  bool cartClearedForPayment = false;
  String? qrCodeImage;
  DateTime? qrExpiresAt;
  bool paymentQrExpired = false;
  String? paymentStatus;
  List<Map<String, dynamic>> savedAddresses = [];
  bool loadingSavedAddresses = true;
  String? selectedSavedAddressId;
  _BoholMapPoint? deliveryDestination;
  bool locatingDeliveryDestination = false;
  int destinationLookupGeneration = 0;
  double? deliveryFee;
  EffectiveDeliveryRate? deliveryRate;
  bool loadingDeliveryRate = false;
  String? deliveryRateError;
  int deliveryRateLookupGeneration = 0;
  double? paymentAmount;

  double get productSubtotal => widget.cart.fold<double>(
    0,
    (sum, item) => sum + item.product.price * item.quantity,
  );

  Future<EffectiveDeliveryRate> fetchDeliveryRate(
    String selectedMunicipality,
  ) async {
    final rates = await supabase
        .from('effective_delivery_rates')
        .select(
          'municipality, original_delivery_fee, delivery_fee, '
          'has_active_promotion, promotion_fee, promotion_starts_at, '
          'promotion_ends_at, promotion_type, promotion_percentage',
        );
    return EffectiveDeliveryRate.forMunicipality(
      rates.map((row) => Map<String, dynamic>.from(row)),
      selectedMunicipality,
    );
  }

  Future<bool> refreshDeliveryRate() async {
    final lookupGeneration = ++deliveryRateLookupGeneration;
    final selectedMunicipality = municipality.text.trim();
    if (selectedMunicipality.isEmpty) {
      setState(() {
        deliveryFee = null;
        deliveryRate = null;
        deliveryRateError = 'Select a municipality to see its delivery fee.';
        loadingDeliveryRate = false;
      });
      return false;
    }

    setState(() {
      deliveryFee = null;
      deliveryRate = null;
      deliveryRateError = null;
      paymentAmount = null;
      loadingDeliveryRate = true;
    });
    try {
      final rate = await fetchDeliveryRate(selectedMunicipality);
      if (!mounted || lookupGeneration != deliveryRateLookupGeneration) {
        return false;
      }
      setState(() {
        deliveryRate = rate;
        deliveryFee = rate.deliveryFee;
      });
      return true;
    } catch (error) {
      if (mounted && lookupGeneration == deliveryRateLookupGeneration) {
        setState(() {
          deliveryFee = null;
          deliveryRate = null;
          deliveryRateError = 'Could not load delivery fee: $error';
        });
      }
      return false;
    } finally {
      if (mounted && lookupGeneration == deliveryRateLookupGeneration) {
        setState(() => loadingDeliveryRate = false);
      }
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    preferences = SharedPreferences.getInstance();
    restoreCheckoutDetails();
    loadSavedAddresses();
  }

  String get checkoutDetailsKey {
    final userId = supabase.auth.currentUser?.id ?? 'guest';
    return 'checkout_details_$userId';
  }

  String get checkoutOrderKey {
    final userId = supabase.auth.currentUser?.id ?? 'guest';
    final cartLines =
        widget.cart
            .map((entry) => '${entry.product.id}:${entry.quantity}')
            .toList()
          ..sort();
    return 'checkout_order_${userId}_${cartLines.join('|')}';
  }

  bool checkoutItemsMatchCart(List<Map<String, dynamic>> savedItems) {
    final savedQuantities = <String, int>{};
    for (final item in savedItems) {
      final productId = '${item['product_id']}';
      final quantity = int.tryParse('${item['quantity']}');
      if (productId.isEmpty || quantity == null || quantity <= 0) return false;
      savedQuantities[productId] = (savedQuantities[productId] ?? 0) + quantity;
    }
    final cartQuantities = <String, int>{};
    for (final entry in widget.cart) {
      final productId = '${entry.product.id}';
      cartQuantities[productId] =
          (cartQuantities[productId] ?? 0) + entry.quantity;
    }
    return savedQuantities.length == cartQuantities.length &&
        savedQuantities.entries.every(
          (entry) => cartQuantities[entry.key] == entry.value,
        );
  }

  Future<void> restoreCheckoutOrder(String userId) async {
    final prefs = await preferences;
    final savedOrderId = prefs.getString(checkoutOrderKey);
    if (savedOrderId == null) return;

    final order = await supabase
        .from('orders')
        .select('payment_status, status')
        .eq('order_id', savedOrderId)
        .eq('user_id', userId)
        .maybeSingle();
    if (order == null ||
        [
          'paid',
          'cancelled',
        ].contains('${order['payment_status']}'.toLowerCase()) ||
        '${order['status']}'.toLowerCase() == 'cancelled') {
      await prefs.remove(checkoutOrderKey);
      return;
    }

    final savedItems = await supabase
        .from('orders_item')
        .select('product_id, quantity')
        .eq('order_id', savedOrderId);
    checkoutOrderId = savedOrderId;
    if (savedItems.isEmpty) return;
    if (!checkoutItemsMatchCart(savedItems)) {
      throw StateError('Saved order items do not match the current cart.');
    }

    checkoutItemsSaved = true;
  }

  Future<void> restoreCheckoutDetails() async {
    try {
      final saved = (await preferences).getString(checkoutDetailsKey);
      if (!mounted || saved == null) return;
      final decoded = jsonDecode(saved);
      if (decoded is! Map) return;

      String value(String key) =>
          decoded[key] is String ? decoded[key] as String : '';

      fullName.text = value('fullName');
      contactNumber.text = value('contactNumber');
      region.text = value('region');
      province.text = value('province');
      municipality.text = value('municipality');
      barangay.text = value('barangay');
      postalCode.text = value('postalCode');
      houseNumber.text = value('houseNumber');
      street.text = [
        value('street').trim(),
        if (value('purokSitio').trim().isNotEmpty)
          'Purok/Sitio ${value('purokSitio').trim()}',
      ].where((part) => part.isNotEmpty).join(' / ');
      subdivision.text = value('subdivision');
      landmark.text = value('landmark');
      final latitude = decoded['destinationLatitude'];
      final longitude = decoded['destinationLongitude'];
      final savedDestination = _boholMapPointFrom(latitude, longitude);
      if (savedDestination != null && mounted) {
        setState(() {
          deliveryDestination = savedDestination;
        });
      } else if (barangay.text.trim().isNotEmpty &&
          municipality.text.trim().isNotEmpty) {
        await autoPinDeliveryDestination();
      }
    } catch (_) {}
  }

  Future<void> saveCheckoutDetails() async {
    try {
      final prefs = await preferences;
      await prefs.setString(
        checkoutDetailsKey,
        jsonEncode({
          'fullName': fullName.text,
          'contactNumber': contactNumber.text,
          'region': region.text,
          'province': province.text,
          'municipality': municipality.text,
          'barangay': barangay.text,
          'postalCode': postalCode.text,
          'houseNumber': houseNumber.text,
          'street': street.text,
          'subdivision': subdivision.text,
          'landmark': landmark.text,
          'destinationLatitude': deliveryDestination?.latitude,
          'destinationLongitude': deliveryDestination?.longitude,
        }),
      );
    } catch (_) {}
  }

  Future<void> loadSavedAddresses() async {
    final userId = supabase.auth.currentUser?.id;
    if (userId == null) {
      if (mounted) setState(() => loadingSavedAddresses = false);
      return;
    }

    if (mounted) setState(() => loadingSavedAddresses = true);
    try {
      final rows = await supabase
          .from('customer_addresses')
          .select()
          .eq('user_id', userId)
          .eq('region', _boholRegionName)
          .eq('province', _boholProvinceName)
          .order('created_at', ascending: false);
      if (!mounted) return;
      setState(() {
        savedAddresses = rows
            .map((row) => Map<String, dynamic>.from(row))
            .toList();
      });
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not load saved addresses: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => loadingSavedAddresses = false);
    }
  }

  Future<void> applySavedAddress(String addressId) async {
    Map<String, dynamic>? selected;
    for (final address in savedAddresses) {
      if ('${address['id']}' == addressId) {
        selected = address;
        break;
      }
    }
    if (selected == null) return;

    String value(String key) => '${selected![key] ?? ''}';
    destinationLookupGeneration++;
    setState(() {
      deliveryDestination = null;
      locatingDeliveryDestination = false;
      deliveryRateError = null;
      paymentAmount = null;
      fullName.text = value('recipient_name');
      contactNumber.text = value('contact_number');
      region.text = value('region');
      province.text = value('province');
      municipality.text = value('municipality');
      barangay.text = value('barangay');
      postalCode.text = value('postal_code');
      houseNumber.text = value('house_number');
      street.text = [
        value('street').trim(),
        if (value('purok_sitio').trim().isNotEmpty)
          'Purok/Sitio ${value('purok_sitio').trim()}',
      ].where((part) => part.isNotEmpty).join(' / ');
      subdivision.text = value('subdivision');
      landmark.text = value('landmark');
    });
    final rateLoad = refreshDeliveryRate();
    await autoPinDeliveryDestination();
    await rateLoad;
  }

  Future<void> autoPinDeliveryDestination() async {
    final lookupGeneration = ++destinationLookupGeneration;
    final selectedBarangay = barangay.text.trim();
    final selectedMunicipality = municipality.text.trim();
    if (selectedBarangay.isEmpty || selectedMunicipality.isEmpty) return;

    setState(() {
      deliveryDestination = null;
      locatingDeliveryDestination = true;
    });
    await saveCheckoutDetails();
    try {
      final point = await _geocodeBoholBarangay(
        barangay: selectedBarangay,
        municipality: selectedMunicipality,
      );
      if (!mounted || lookupGeneration != destinationLookupGeneration) return;
      if (point == null) {
        throw StateError('No matching barangay location was found.');
      }
      setState(() => deliveryDestination = point);
      await saveCheckoutDetails();
    } catch (_) {
      if (mounted && lookupGeneration == destinationLookupGeneration) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Could not locate this barangay automatically. Pin the destination on the map to continue.',
            ),
          ),
        );
      }
    } finally {
      if (mounted && lookupGeneration == destinationLookupGeneration) {
        setState(() => locatingDeliveryDestination = false);
      }
    }
  }

  Future<void> openSavedAddresses() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(builder: (_) => const _ShippingAddressesScreen()),
    );
    if (mounted) await loadSavedAddresses();
  }

  Future<void> chooseDeliveryDestination() async {
    destinationLookupGeneration++;
    if (mounted) {
      setState(() => locatingDeliveryDestination = false);
    }
    final point = await showDialog<_BoholMapPoint>(
      context: context,
      builder: (_) => const _BoholMapPickerDialog(),
    );
    if (point == null || !mounted) return;
    setState(() {
      deliveryDestination = point;
      locatingDeliveryDestination = false;
    });
    await saveCheckoutDetails();
  }

  Map<String, dynamic>? get selectedShippingAddress {
    for (final address in savedAddresses) {
      if ('${address['id']}' == selectedSavedAddressId) return address;
    }
    return null;
  }

  Future<void> cancelCheckout() async {
    await saveCheckoutDetails();
    if (mounted) widget.onCancelCheckout();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    for (final controller in [
      fullName,
      contactNumber,
      region,
      province,
      municipality,
      barangay,
      postalCode,
      houseNumber,
      street,
      subdivision,
      landmark,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && checkoutOrderId != null) {
      refreshPaymentStatus();
    }
  }

  Future<bool> refreshPaymentStatus() async {
    final orderId = checkoutOrderId;
    if (orderId == null) return false;

    try {
      final row = await supabase
          .from('orders')
          .select('payment_status')
          .eq('order_id', orderId)
          .maybeSingle();
      final status = row?['payment_status']?.toString() ?? 'pending';
      if (mounted) setState(() => paymentStatus = status);
      if (status.toLowerCase() != 'paid') return false;

      await (await preferences).remove(checkoutOrderKey);

      if (mounted) {
        setState(() {
          qrCodeImage = null;
          qrExpiresAt = null;
        });
      }
      if (!cartClearedForPayment) {
        await widget.onPaymentConfirmed();
        cartClearedForPayment = true;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> showPaymentQr() async {
    final image = qrCodeImage;
    final expiresAt = qrExpiresAt;
    final orderId = checkoutOrderId;
    final amount = paymentAmount;
    if (image == null ||
        expiresAt == null ||
        orderId == null ||
        amount == null) {
      return;
    }

    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => _QrPaymentScreen(
          image: image,
          expiresAt: expiresAt,
          amount: amount,
          orderId: orderId,
          onCheckPayment: refreshPaymentStatus,
          onQrExpired: () {
            if (!mounted) return;
            setState(() {
              qrCodeImage = null;
              qrExpiresAt = null;
              paymentQrExpired = true;
            });
          },
          onGenerateNew: payNow,
        ),
      ),
    );
  }

  Future<void> goToPayment() async {
    if (savedAddresses.isEmpty) {
      final shouldCreateAddress = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Shipping address required'),
          content: const Text(
            'Create a shipping address before continuing with your order.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Not now'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.pop(dialogContext, true),
              icon: const Icon(Icons.add_location_alt_outlined),
              label: const Text('Create address'),
            ),
          ],
        ),
      );
      if (shouldCreateAddress == true) await openSavedAddresses();
      return;
    }

    if (!(addressKey.currentState?.validate() ?? false)) return;

    if (deliveryDestination == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Pin the delivery destination on the Bohol map.'),
        ),
      );
      return;
    }

    if (!await refreshDeliveryRate()) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              deliveryRateError ?? 'Could not load the delivery fee.',
            ),
          ),
        );
      }
      return;
    }

    await saveCheckoutDetails();
    if (!mounted) return;
    setState(() => currentStage = 1);
  }

  Future<void> payNow() async {
    if (busy ||
        (qrCodeImage != null &&
            qrExpiresAt != null &&
            qrExpiresAt!.isAfter(DateTime.now()))) {
      return;
    }
    if (deliveryDestination == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Pin the delivery destination before paying.'),
          ),
        );
      }
      return;
    }
    setState(() => busy = true);

    var openPaymentScreen = false;
    var paymentStep = 'preparing checkout';
    try {
      await saveCheckoutDetails();
      final currentUser = Supabase.instance.client.auth.currentUser;
      if (currentUser == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Please sign in before placing an order.'),
            ),
          );
        }
        return;
      }
      if (checkoutOrderId == null) {
        paymentStep = 'checking for an existing order';
        await restoreCheckoutOrder(currentUser.id);
      }
      if (!await refreshDeliveryRate()) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                'Could not refresh delivery fee: '
                '${deliveryRateError ?? 'Please try again.'}',
              ),
            ),
          );
        }
        return;
      }

      String createOrderId() {
        final random = math.Random.secure();
        final randomSuffix = List.generate(
          32,
          (_) => random.nextInt(16).toRadixString(16),
        ).join();
        return 'BHT-${DateTime.now().millisecondsSinceEpoch}-$randomSuffix';
      }

      var orderId = checkoutOrderId ?? createOrderId();
      final fullAddress = [
        if (houseNumber.text.trim().isNotEmpty) houseNumber.text.trim(),
        street.text.trim(),
        if (subdivision.text.trim().isNotEmpty) subdivision.text.trim(),
        if (landmark.text.trim().isNotEmpty)
          'Landmark: ${landmark.text.trim()}',
        'Barangay ${barangay.text.trim()}',
        municipality.text.trim(),
        province.text.trim(),
        region.text.trim(),
        if (postalCode.text.trim().isNotEmpty) postalCode.text.trim(),
      ].join(', ');

      final subtotal = productSubtotal;
      final effectiveRate = deliveryRate!;
      final checkoutAmount = effectiveRate.checkoutAmount(subtotal);
      final total = checkoutAmount.total;
      final feeSnapshot = checkoutAmount.orderSnapshot(
        municipality.text.trim(),
      );

      if (checkoutOrderId == null) {
        paymentStep = 'creating the order record';
        final orderData = {
          'order_id': orderId,
          'product_id': widget.cart.first.product.id,
          'user_id': currentUser.id,
          'customer_name': fullName.text.trim(),
          'contact_number': normalizePhilippineMobileNumber(contactNumber.text),
          'full_address': fullAddress,
          'destination_latitude': deliveryDestination!.latitude,
          'destination_longitude': deliveryDestination!.longitude,
          ...feeSnapshot,
          'total_amount': total,
          'payment_method': 'PayMongo',
          'payment_status': 'pending',
          'status': 'pending',
        };

        final prefs = await preferences;
        if (!await prefs.setString(checkoutOrderKey, orderId)) {
          throw StateError('Could not save the checkout retry reference.');
        }
        for (var attempt = 0; ; attempt++) {
          orderData['order_id'] = orderId;
          try {
            await supabase.from('orders').insert(orderData);
            break;
          } on PostgrestException catch (error) {
            final orderIdCollision =
                error.code == '23505' &&
                error.message.contains('orders_order_id_key');
            if (!orderIdCollision) rethrow;
            debugPrint(
              'Order ID collision detected for "$orderId" '
              'on attempt ${attempt + 1}.',
            );

            final existingOrder = await supabase
                .from('orders')
                .select('payment_status, status')
                .eq('order_id', orderId)
                .eq('user_id', currentUser.id)
                .maybeSingle();
            if (existingOrder != null &&
                !['paid', 'cancelled'].contains(
                  '${existingOrder['payment_status']}'.toLowerCase(),
                ) &&
                '${existingOrder['status']}'.toLowerCase() != 'cancelled') {
              final existingItems = await supabase
                  .from('orders_item')
                  .select('product_id, quantity')
                  .eq('order_id', orderId);
              if (existingItems.isEmpty ||
                  checkoutItemsMatchCart(existingItems)) {
                paymentStep = 'resuming the existing order';
                final updatedRows = await supabase
                    .from('orders')
                    .update({
                      'destination_latitude': deliveryDestination!.latitude,
                      'destination_longitude': deliveryDestination!.longitude,
                      ...feeSnapshot,
                      'total_amount': total,
                    })
                    .eq('order_id', orderId)
                    .eq('user_id', currentUser.id)
                    .eq('status', 'pending')
                    .select('id');
                if (updatedRows.isNotEmpty) {
                  checkoutItemsSaved = existingItems.isNotEmpty;
                  break;
                }
              }
            }

            if (attempt >= 4) {
              throw StateError(
                'The database rejected five order IDs as duplicates. '
                'Check for a database trigger or order_id default that '
                'overwrites the ID provided by the app. Last ID: $orderId.',
              );
            }
            orderId = createOrderId();
            if (!await prefs.setString(checkoutOrderKey, orderId)) {
              throw StateError('Could not save the checkout retry reference.');
            }
          }
        }
        checkoutOrderId = orderId;
        await (await preferences).setString(checkoutOrderKey, orderId);
        paymentStatus = 'pending';
      } else {
        final updatedRows = await supabase
            .from('orders')
            .update({
              'destination_latitude': deliveryDestination!.latitude,
              'destination_longitude': deliveryDestination!.longitude,
              ...feeSnapshot,
              'total_amount': total,
            })
            .eq('order_id', orderId)
            .eq('user_id', currentUser.id)
            .eq('status', 'pending')
            .select('id');
        if (updatedRows.isEmpty) {
          throw StateError(
            'Could not save the delivery pin to the pending order.',
          );
        }
      }

      if (!checkoutItemsSaved) {
        paymentStep = 'saving the appliance items';
        final orderItemsInsert = widget.cart
            .map(
              (entry) => ({
                'order_id': orderId,
                'product_id': entry.product.id,
                'product_category': entry.product.category,
                'product_model': entry.product.model,
                'price': entry.product.price,
                'quantity': entry.quantity,
                'subtotal': entry.product.price * entry.quantity,
              }),
            )
            .toList();

        await supabase.from('orders_item').insert(orderItemsInsert);
        checkoutItemsSaved = true;
      }

      if (!checkoutCartRemoved) {
        paymentStep = 'updating the cart';
        await widget.onOrderPlaced(widget.cart);
        checkoutCartRemoved = true;
      }

      paymentStep = 'creating the payment QR code';
      final response = await supabase.functions.invoke(
        'paymongo-checkout',
        body: {'order_id': orderId},
      );
      if (!mounted) return;
      final responseData = response.data;
      if (responseData is! Map ||
          responseData['qr_image'] is! String ||
          responseData['expires_at'] is! String) {
        final message = responseData is Map && responseData['error'] is String
            ? responseData['error'] as String
            : 'The payment function did not return a QR code.';
        throw Exception(message);
      }

      final expiration = DateTime.tryParse(
        responseData['expires_at'] as String,
      );
      if (expiration == null || !expiration.isAfter(DateTime.now())) {
        throw Exception('The payment function returned an expired QR code.');
      }
      final amount = responseData['amount'];
      final authoritativeAmount = amount is num
          ? amount.toDouble()
          : double.tryParse('$amount');
      final savedFee = responseData['delivery_fee'];
      final authoritativeFee = savedFee is num
          ? savedFee.toDouble()
          : double.tryParse('$savedFee');
      if (authoritativeAmount == null ||
          !authoritativeAmount.isFinite ||
          authoritativeFee == null ||
          !authoritativeFee.isFinite) {
        throw Exception('The payment function returned invalid order totals.');
      }
      if (!checkoutAmount.matchesPaymentResponse(
        amount: authoritativeAmount,
        deliveryFee: authoritativeFee,
      )) {
        throw StateError(
          'The payment service returned ${formatPrice(authoritativeAmount)} '
          'with a ${formatPrice(authoritativeFee)} delivery fee; checkout '
          'saved ${formatPrice(checkoutAmount.total)} with a '
          '${formatPrice(checkoutAmount.deliveryFee)} delivery fee. '
          'This QR was not displayed. The payment service may need an update.',
        );
      }
      if (mounted) {
        setState(() {
          qrCodeImage = responseData['qr_image'] as String;
          qrExpiresAt = expiration;
          paymentAmount = checkoutAmount.total;
          deliveryFee = authoritativeFee;
          paymentQrExpired = false;
          paymentStatus = 'pending';
        });
        openPaymentScreen = true;
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Payment failed while $paymentStep: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
    if (openPaymentScreen && mounted) await showPaymentQr();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final subtotal = productSubtotal;
    final currentCheckoutAmount = deliveryRate?.checkoutAmount(subtotal);
    final fee = currentCheckoutAmount?.deliveryFee ?? deliveryFee ?? 0;
    final total =
        paymentAmount ?? currentCheckoutAmount?.total ?? subtotal + fee;
    final qrIsActive =
        qrCodeImage != null && qrExpiresAt?.isAfter(DateTime.now()) == true;

    return Padding(
      padding: const EdgeInsets.all(16),
      child: ListView(
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Checkout',
                  style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: colorScheme.onSurface,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: busy ? null : cancelCheckout,
                icon: const Icon(Icons.close_rounded),
                label: const Text('Cancel checkout'),
              ),
            ],
          ),
          const SizedBox(height: 18),
          _CheckoutCard(
            child: Column(
              children: [
                _CheckoutStepRow(
                  title: 'Delivery address',
                  subtitle: 'Choose one of your saved addresses',
                  complete: selectedShippingAddress != null,
                  active: currentStage == 0,
                  step: 1,
                ),
                const SizedBox(height: 12),
                _CheckoutStepRow(
                  title: 'Payment',
                  subtitle: 'Continue to secure payment',
                  complete: currentStage >= 1,
                  active: currentStage == 1,
                  step: 2,
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          if (currentStage == 0)
            _CheckoutCard(
              child: Form(
                key: addressKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 46,
                          height: 46,
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: [
                                colorScheme.primary,
                                Color.lerp(
                                  colorScheme.primary,
                                  colorScheme.onSurface,
                                  0.22,
                                )!,
                              ],
                            ),
                            borderRadius: BorderRadius.circular(15),
                            boxShadow: [
                              BoxShadow(
                                color: colorScheme.primary.withValues(
                                  alpha: 0.2,
                                ),
                                blurRadius: 12,
                                offset: const Offset(0, 5),
                              ),
                            ],
                          ),
                          child: Icon(
                            Icons.location_on_rounded,
                            color: colorScheme.onPrimary,
                            size: 23,
                          ),
                        ),
                        const SizedBox(width: 13),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Shipping address',
                                style: Theme.of(context).textTheme.titleLarge
                                    ?.copyWith(
                                      fontWeight: FontWeight.w800,
                                      color: colorScheme.onSurface,
                                      letterSpacing: -0.3,
                                    ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                'Where should we deliver your order?',
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(
                                      color: colorScheme.onSurfaceVariant,
                                    ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 20),
                    if (loadingSavedAddresses) const LinearProgressIndicator(),
                    DropdownButtonFormField<String>(
                      initialValue:
                          savedAddresses.any(
                            (address) =>
                                '${address['id']}' == selectedSavedAddressId,
                          )
                          ? selectedSavedAddressId
                          : null,
                      isExpanded: true,
                      itemHeight: null,
                      menuMaxHeight: 320,
                      borderRadius: BorderRadius.circular(18),
                      dropdownColor: colorScheme.surfaceContainerLow,
                      icon: Icon(
                        Icons.keyboard_arrow_down_rounded,
                        color: colorScheme.primary,
                      ),
                      decoration: InputDecoration(
                        labelText: 'Choose a saved shipping address',
                        prefixIcon: Icon(
                          Icons.location_on_rounded,
                          color: colorScheme.primary,
                        ),
                        filled: true,
                        fillColor: colorScheme.surfaceContainerLow,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 14,
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(16),
                          borderSide: BorderSide(
                            color: colorScheme.outlineVariant.withValues(
                              alpha: 0.7,
                            ),
                          ),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(16),
                          borderSide: BorderSide(
                            color: colorScheme.primary,
                            width: 1.5,
                          ),
                        ),
                      ),
                      selectedItemBuilder: (context) => savedAddresses
                          .map(
                            (address) => Align(
                              alignment: Alignment.centerLeft,
                              child: Text(
                                '${address['recipient_name']} · ${address['municipality']}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: colorScheme.onSurface,
                                  fontSize: 14,
                                ),
                              ),
                            ),
                          )
                          .toList(),
                      items: savedAddresses.map((address) {
                        final addressId = '${address['id']}';
                        final selected = addressId == selectedSavedAddressId;
                        return DropdownMenuItem<String>(
                          value: addressId,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              vertical: 7,
                              horizontal: 8,
                            ),
                            decoration: BoxDecoration(
                              color: selected
                                  ? colorScheme.primary.withValues(alpha: 0.09)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Row(
                              children: [
                                Container(
                                  width: 36,
                                  height: 36,
                                  decoration: BoxDecoration(
                                    color: selected
                                        ? colorScheme.primary
                                        : colorScheme.surfaceContainerHighest,
                                    borderRadius: BorderRadius.circular(11),
                                  ),
                                  child: Icon(
                                    Icons.location_on_rounded,
                                    size: 19,
                                    color: selected
                                        ? colorScheme.onPrimary
                                        : colorScheme.primary,
                                  ),
                                ),
                                const SizedBox(width: 11),
                                Expanded(
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        '${address['recipient_name']}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: colorScheme.onSurface,
                                          fontWeight: FontWeight.w600,
                                          fontSize: 14,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        '${address['municipality']}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: colorScheme.onSurfaceVariant,
                                          fontSize: 12,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      }).toList(),
                      onChanged: (addressId) {
                        if (addressId == null) return;
                        selectedSavedAddressId = addressId;
                        applySavedAddress(addressId);
                      },
                      validator: (addressId) =>
                          addressId == null ||
                              !savedAddresses.any(
                                (address) => '${address['id']}' == addressId,
                              )
                          ? 'Add and select a shipping address'
                          : null,
                    ),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: openSavedAddresses,
                        icon: const Icon(Icons.add_location_alt_outlined),
                        label: Text(
                          savedAddresses.isEmpty
                              ? 'Create shipping address'
                              : 'Add or manage saved addresses',
                        ),
                      ),
                    ),
                    if (selectedShippingAddress != null) ...[
                      const SizedBox(height: 8),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: colorScheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: colorScheme.outlineVariant),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(
                              Icons.location_on_outlined,
                              color: colorScheme.primary,
                              size: 20,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '${selectedShippingAddress!['recipient_name']} · ${selectedShippingAddress!['contact_number']}',
                                    style: TextStyle(
                                      color: colorScheme.onSurface,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  const SizedBox(height: 5),
                                  Text(
                                    _formatShippingAddress(
                                      selectedShippingAddress!,
                                    ),
                                    style: TextStyle(
                                      color: colorScheme.onSurfaceVariant,
                                      height: 1.4,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      _BoholMapCanvas(destination: deliveryDestination),
                      const SizedBox(height: 8),
                      if (locatingDeliveryDestination) ...[
                        const LinearProgressIndicator(),
                        const SizedBox(height: 6),
                        const Text('Finding this barangay on the map...'),
                        const SizedBox(height: 6),
                      ],
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          onPressed: chooseDeliveryDestination,
                          icon: Icon(
                            deliveryDestination == null
                                ? Icons.add_location_alt_outlined
                                : Icons.edit_location_alt_outlined,
                          ),
                          label: Text(
                            deliveryDestination == null
                                ? 'Pin delivery destination'
                                : 'Change delivery pin',
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          'The pin is an approximate barangay or municipality location. Change it to refine the exact delivery location. Distance is straight-line only and does not include road routing.',
                          style: TextStyle(color: colorScheme.onSurfaceVariant),
                        ),
                      ),
                      const SizedBox(height: 12),
                      if (loadingDeliveryRate)
                        const LinearProgressIndicator()
                      else if (deliveryRateError != null)
                        Text(
                          deliveryRateError!,
                          style: TextStyle(color: colorScheme.error),
                        )
                      else if (deliveryFee != null)
                        Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text('Delivery fee'),
                                  if (deliveryRate?.hasActivePromotion ==
                                      true) ...[
                                    const SizedBox(height: 2),
                                    Text(
                                      deliveryRate!.promotionLabel,
                                      style: TextStyle(
                                        color: colorScheme.onSurfaceVariant,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            if (deliveryRate?.hasActivePromotion == true) ...[
                              Text(
                                formatPrice(deliveryRate!.originalDeliveryFee),
                                style: TextStyle(
                                  color: colorScheme.onSurfaceVariant,
                                  decoration: TextDecoration.lineThrough,
                                ),
                              ),
                              const SizedBox(width: 8),
                            ],
                            Text(
                              formatPrice(deliveryFee!),
                              style: const TextStyle(
                                color: blue,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                    ] else ...[
                      const SizedBox(height: 8),
                      const Text(
                        'Add a shipping address to continue. Location suggestions are available in the address form.',
                        style: TextStyle(color: textMuted),
                      ),
                    ],
                    const SizedBox(height: 18),
                    SizedBox(
                      width: double.infinity,
                      child: _MetallicActionButton(
                        onPressed: loadingSavedAddresses ? null : goToPayment,
                        icon: Icons.arrow_forward_rounded,
                        label: 'Continue to payment',
                        height: 52,
                      ),
                    ),
                  ],
                ),
              ),
            )
          else if (currentStage == 1)
            _CheckoutCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Step 2: QR Ph payment',
                    style: TextStyle(fontWeight: FontWeight.w800, fontSize: 18),
                  ),
                  const SizedBox(height: 12),
                  _CheckoutAmountRow(
                    label:
                        'Product subtotal · ${widget.cart.length} ${widget.cart.length == 1 ? 'item' : 'items'}',
                    amount: formatPrice(subtotal),
                  ),
                  const SizedBox(height: 8),
                  _CheckoutAmountRow(
                    label: 'Delivery fee · ${municipality.text.trim()}',
                    amount: deliveryFee == null
                        ? 'Unavailable'
                        : formatPrice(fee),
                  ),
                  if (loadingDeliveryRate)
                    const LinearProgressIndicator()
                  else if (deliveryRateError != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        deliveryRateError!,
                        style: TextStyle(color: colorScheme.error),
                      ),
                    ),
                  const Divider(height: 20, color: Color(0xFFEAF0F5)),
                  _CheckoutAmountRow(
                    label: 'Order total',
                    amount: deliveryFee == null && paymentAmount == null
                        ? 'Unavailable'
                        : formatPrice(total),
                    emphasize: true,
                  ),
                  const SizedBox(height: 16),
                  const Divider(height: 1, color: Color(0xFFEAF0F5)),
                  if (selectedShippingAddress != null) ...[
                    const SizedBox(height: 14),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(
                          Icons.location_on_outlined,
                          color: blue,
                          size: 20,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${selectedShippingAddress!['recipient_name']} · ${selectedShippingAddress!['contact_number']}',
                                style: const TextStyle(
                                  color: textDark,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                _formatShippingAddress(
                                  selectedShippingAddress!,
                                ),
                                style: const TextStyle(
                                  color: textMuted,
                                  height: 1.4,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: colorScheme.primaryContainer,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.lock_outline,
                          color: colorScheme.onPrimaryContainer,
                        ),
                        SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            'Scan the QR with a supported bank or payment app',
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              color: colorScheme.onPrimaryContainer,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (paymentStatus != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      'Payment status: $paymentStatus',
                      style: TextStyle(
                        color: paymentStatus!.toLowerCase() == 'paid'
                            ? Colors.green.shade700
                            : textMuted,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                  if (paymentQrExpired) ...[
                    const SizedBox(height: 16),
                    const Text(
                      'This QR code expired. Generate a new one to continue.',
                      style: TextStyle(color: textMuted),
                    ),
                  ],
                  const SizedBox(height: 18),
                  SizedBox(
                    width: double.infinity,
                    child: _MetallicActionButton(
                      onPressed: busy
                          ? null
                          : qrIsActive
                          ? showPaymentQr
                          : payNow,
                      icon: qrIsActive
                          ? Icons.qr_code_2
                          : paymentQrExpired
                          ? Icons.refresh_rounded
                          : Icons.qr_code_2,
                      label: busy
                          ? 'Generating QR code...'
                          : qrIsActive
                          ? 'View payment QR'
                          : paymentQrExpired
                          ? 'Generate new QR'
                          : qrCodeImage != null
                          ? 'QR code ready'
                          : 'Pay now',
                      height: 52,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _PayMongoQrDisplay extends StatefulWidget {
  const _PayMongoQrDisplay({
    required this.image,
    required this.expiresAt,
    required this.amount,
    required this.onExpired,
  });

  final String image;
  final DateTime expiresAt;
  final double amount;
  final VoidCallback onExpired;

  @override
  State<_PayMongoQrDisplay> createState() => _PayMongoQrDisplayState();
}

class _QrPaymentScreen extends StatefulWidget {
  const _QrPaymentScreen({
    required this.image,
    required this.expiresAt,
    required this.amount,
    required this.orderId,
    required this.onCheckPayment,
    required this.onQrExpired,
    required this.onGenerateNew,
  });

  final String image;
  final DateTime expiresAt;
  final double amount;
  final String orderId;
  final Future<bool> Function() onCheckPayment;
  final VoidCallback onQrExpired;
  final VoidCallback onGenerateNew;

  @override
  State<_QrPaymentScreen> createState() => _QrPaymentScreenState();
}

class _QrPaymentScreenState extends State<_QrPaymentScreen> {
  Timer? statusPoller;
  bool checkingPayment = false;
  bool paymentConfirmed = false;
  bool qrExpired = false;

  @override
  void initState() {
    super.initState();
    statusPoller = Timer.periodic(
      const Duration(seconds: 5),
      (_) => checkPaymentStatus(),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => checkPaymentStatus());
  }

  Future<void> checkPaymentStatus() async {
    if (checkingPayment || paymentConfirmed) return;
    setState(() => checkingPayment = true);
    try {
      final isPaid = await widget.onCheckPayment();
      if (!mounted) return;
      if (isPaid) {
        setState(() => paymentConfirmed = true);
        statusPoller?.cancel();
      }
    } catch (_) {
    } finally {
      if (mounted) setState(() => checkingPayment = false);
    }
  }

  void handleQrExpired() {
    if (qrExpired || paymentConfirmed) return;
    setState(() => qrExpired = true);
    widget.onQrExpired();
  }

  void generateNewQr() {
    Navigator.of(context).pop();
    widget.onGenerateNew();
  }

  @override
  void dispose() {
    statusPoller?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Secure payment')),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) => Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                paymentConfirmed
                                    ? 'Payment received'
                                    : qrExpired
                                    ? 'QR expired'
                                    : 'Complete your payment',
                                style: const TextStyle(
                                  fontSize: 22,
                                  fontWeight: FontWeight.w800,
                                  color: textDark,
                                ),
                              ),
                              const SizedBox(height: 5),
                              Text(
                                'Order ${widget.orderId}',
                                style: const TextStyle(color: textMuted),
                              ),
                            ],
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: paymentConfirmed
                                ? const Color(0xFFE5F5EC)
                                : qrExpired
                                ? const Color(0xFFFFEEE7)
                                : const Color(0xFFFFF2D8),
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Text(
                            paymentConfirmed
                                ? 'PAID'
                                : qrExpired
                                ? 'EXPIRED'
                                : 'PENDING',
                            style: TextStyle(
                              color: paymentConfirmed
                                  ? const Color(0xFF237A49)
                                  : qrExpired
                                  ? const Color(0xFFB64D2B)
                                  : const Color(0xFF8B5B00),
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    Container(
                      padding: const EdgeInsets.all(18),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Column(
                        children: [
                          Text(
                            formatPrice(widget.amount),
                            style: const TextStyle(
                              color: textDark,
                              fontSize: 26,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          const SizedBox(height: 16),
                          if (!paymentConfirmed)
                            _PayMongoQrDisplay(
                              image: widget.image,
                              expiresAt: widget.expiresAt,
                              amount: widget.amount,
                              onExpired: handleQrExpired,
                            )
                          else
                            const Padding(
                              padding: EdgeInsets.symmetric(vertical: 36),
                              child: Icon(
                                Icons.check_circle_rounded,
                                color: Color(0xFF26834D),
                                size: 76,
                              ),
                            ),
                          const SizedBox(height: 12),
                          Text(
                            paymentConfirmed
                                ? 'Your order is confirmed.'
                                : qrExpired
                                ? 'Generate a new QR to continue payment.'
                                : 'Scan this QR with a supported bank or payment app.',
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: textMuted,
                              height: 1.4,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    if (paymentConfirmed)
                      FilledButton.icon(
                        onPressed: () => Navigator.of(context).pop(),
                        icon: const Icon(Icons.check_rounded),
                        label: const Text('Done'),
                      )
                    else if (qrExpired)
                      FilledButton.icon(
                        onPressed: generateNewQr,
                        icon: const Icon(Icons.refresh_rounded),
                        label: const Text('Generate new QR'),
                      )
                    else
                      OutlinedButton.icon(
                        onPressed: checkingPayment ? null : checkPaymentStatus,
                        icon: checkingPayment
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.refresh_rounded),
                        label: Text(
                          checkingPayment
                              ? 'Checking payment...'
                              : 'Check payment status',
                        ),
                      ),
                    const SizedBox(height: 12),
                    const Text(
                      'Payments are securely processed by PayMongo.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: textMuted, fontSize: 12),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PayMongoQrDisplayState extends State<_PayMongoQrDisplay> {
  Timer? timer;
  late Duration remaining;
  bool expirationNotified = false;

  @override
  void initState() {
    super.initState();
    remaining = widget.expiresAt.difference(DateTime.now());
    timer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => updateCountdown(),
    );
  }

  void updateCountdown() {
    final nextRemaining = widget.expiresAt.difference(DateTime.now());
    if (!mounted) return;
    setState(() {
      remaining = nextRemaining.isNegative ? Duration.zero : nextRemaining;
    });
    if (nextRemaining <= Duration.zero) {
      timer?.cancel();
      if (!expirationNotified) {
        expirationNotified = true;
        widget.onExpired();
      }
    }
  }

  String get countdown {
    final hours = remaining.inHours.toString().padLeft(2, '0');
    final minutes = (remaining.inMinutes % 60).toString().padLeft(2, '0');
    final seconds = (remaining.inSeconds % 60).toString().padLeft(2, '0');
    return '$hours:$minutes:$seconds';
  }

  Widget buildQrImage() {
    if (widget.image.startsWith('https://')) {
      return Image.network(widget.image, fit: BoxFit.contain);
    }
    final base64Image = widget.image.startsWith('data:image/')
        ? widget.image.substring(widget.image.indexOf(',') + 1)
        : widget.image;
    try {
      return Image.memory(base64Decode(base64Image), fit: BoxFit.contain);
    } on FormatException {
      return const Icon(
        Icons.broken_image_outlined,
        size: 72,
        color: textMuted,
      );
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (remaining <= Duration.zero) {
      return const Text(
        'This QR code has expired. Generate a new one to continue.',
        textAlign: TextAlign.center,
        style: TextStyle(color: textMuted),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          'Scan to pay ${formatPrice(widget.amount)}',
          textAlign: TextAlign.center,
          style: const TextStyle(
            color: textDark,
            fontWeight: FontWeight.w800,
            fontSize: 16,
          ),
        ),
        const SizedBox(height: 12),
        Container(
          width: 260,
          height: 260,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Colors.white,
            border: Border.all(color: const Color(0xFFD8E1EA)),
            borderRadius: BorderRadius.circular(12),
          ),
          child: buildQrImage(),
        ),
        const SizedBox(height: 10),
        Text(
          'QR expires in $countdown',
          style: const TextStyle(color: textMuted, fontWeight: FontWeight.w700),
        ),
      ],
    );
  }
}

class _CheckoutStepRow extends StatelessWidget {
  const _CheckoutStepRow({
    required this.title,
    required this.subtitle,
    required this.complete,
    required this.active,
    required this.step,
  });

  final String title;
  final String subtitle;
  final bool complete;
  final bool active;
  final int step;

  @override
  Widget build(BuildContext context) {
    final isComplete = complete;
    final isActive = active;

    final colorScheme = Theme.of(context).colorScheme;
    return Row(
      children: [
        Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: isComplete
                ? colorScheme.primary
                : (isActive
                      ? colorScheme.primary
                      : colorScheme.primaryContainer),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Center(
            child: isComplete
                ? const Icon(Icons.check_rounded, color: Colors.white, size: 16)
                : Text(
                    '$step',
                    style: TextStyle(
                      color: isActive || isComplete
                          ? colorScheme.onPrimary
                          : colorScheme.onPrimaryContainer,
                      fontWeight: FontWeight.w700,
                      fontSize: 12,
                    ),
                  ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '$step. $title',
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: isActive || isComplete
                      ? colorScheme.onSurface
                      : colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: TextStyle(
                  color: colorScheme.onSurfaceVariant,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _CheckoutAmountRow extends StatelessWidget {
  const _CheckoutAmountRow({
    required this.label,
    required this.amount,
    this.emphasize = false,
  });

  final String label;
  final String amount;
  final bool emphasize;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      color: emphasize ? blue : textDark,
      fontSize: emphasize ? 18 : 14,
      fontWeight: emphasize ? FontWeight.w800 : FontWeight.w600,
    );
    return Row(
      children: [
        Expanded(child: Text(label, style: style)),
        const SizedBox(width: 12),
        Text(amount, style: style),
      ],
    );
  }
}

class _CheckoutCard extends StatelessWidget {
  const _CheckoutCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colorScheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: child,
    );
  }
}

class _NotificationsPage extends StatefulWidget {
  const _NotificationsPage({
    required this.userId,
    required this.isAdmin,
    required this.products,
    required this.onAdd,
    required this.onBuyNow,
    this.onMessage,
  });

  final String userId;
  final bool isAdmin;
  final Future<List<Product>> products;
  final ValueChanged<Product> onAdd;
  final ValueChanged<Product> onBuyNow;
  final ValueChanged<Product>? onMessage;

  @override
  State<_NotificationsPage> createState() => _NotificationsPageState();
}

class _NotificationsPageState extends State<_NotificationsPage> {
  late Stream<List<Map<String, dynamic>>> notifications;
  final Set<String> updatingNotificationIds = {};
  final Set<String> openingNotificationIds = {};
  final Set<String> expandedNotificationIds = {};
  final Set<String> selectedNotificationIds = {};
  final Set<String> locallyDeletedNotificationIds = {};
  NotificationCategory selectedCategory = NotificationCategory.all;
  bool markingAllRead = false;
  bool selectingNotifications = false;
  bool deletingSelectedNotifications = false;

  @override
  void initState() {
    super.initState();
    notifications = watchNotifications();
  }

  @override
  void didUpdateWidget(covariant _NotificationsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.userId != widget.userId) {
      selectedNotificationIds.clear();
      locallyDeletedNotificationIds.clear();
      expandedNotificationIds.clear();
      selectingNotifications = false;
      deletingSelectedNotifications = false;
      notifications = watchNotifications();
    }
  }

  Stream<List<Map<String, dynamic>>> watchNotifications() async* {
    if (widget.userId.isEmpty || !await ensureValidSupabaseSession()) {
      yield [];
      return;
    }

    yield* supabase
        .from('user_notifications')
        .stream(primaryKey: ['id'])
        .eq('user_id', widget.userId)
        .order('created_at', ascending: false)
        .asyncMap((rows) async {
          final notificationRows = rows
              .map((row) => Map<String, dynamic>.from(row))
              .toList();
          final orderReferences = notificationRows
              .where((row) => row['notification_type'] == 'order')
              .map((row) => '${row['order_reference'] ?? ''}'.trim())
              .where((reference) => reference.isNotEmpty)
              .toSet()
              .toList();
          final itemsByOrder = <String, List<Map<String, dynamic>>>{};

          if (orderReferences.isNotEmpty) {
            final itemRows = await supabase
                .from('orders_item')
                .select('order_id, product_model, quantity, price, subtotal')
                .inFilter('order_id', orderReferences);
            for (final item in itemRows) {
              final orderId = '${item['order_id']}';
              itemsByOrder
                  .putIfAbsent(orderId, () => [])
                  .add(Map<String, dynamic>.from(item));
            }
          }

          return notificationRows.map((row) {
            final orderReference = '${row['order_reference'] ?? ''}'.trim();
            return {
              ...row,
              '_order_items':
                  itemsByOrder[orderReference] ??
                  const <Map<String, dynamic>>[],
            };
          }).toList();
        });
  }

  Future<void> markRead(String id) async {
    if (updatingNotificationIds.contains(id)) return;
    setState(() => updatingNotificationIds.add(id));
    try {
      await supabase
          .from('user_notifications')
          .update({'is_read': true})
          .eq('id', id)
          .eq('user_id', widget.userId)
          .eq('is_read', false);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not mark notification as read: $error'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => updatingNotificationIds.remove(id));
    }
  }

  Future<void> openNotification(
    Map<String, dynamic> notification,
    String id,
    bool isRead,
  ) async {
    if (!isRead) await markRead(id);
    if (!mounted) return;

    setState(() {
      if (expandedNotificationIds.contains(id)) {
        expandedNotificationIds.remove(id);
      } else {
        expandedNotificationIds.add(id);
      }
    });
  }

  Future<void> openSaleAnnouncement(
    Map<String, dynamic> notification,
    String id,
  ) async {
    if (openingNotificationIds.contains(id)) return;
    setState(() => openingNotificationIds.add(id));

    try {
      final product = findSaleNotificationProduct(
        notification,
        await widget.products,
      );
      if (!mounted) return;
      if (product == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Could not find one matching product in this sale notification.',
            ),
          ),
        );
        return;
      }
      await openSaleNotificationProduct(
        context,
        product,
        onAdd: () => widget.onAdd(product),
        onBuyNow: () => widget.onBuyNow(product),
        onMessage: widget.onMessage == null
            ? null
            : () => widget.onMessage!(product),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not open the sale product: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => openingNotificationIds.remove(id));
    }
  }

  Future<void> markAllRead() async {
    if (markingAllRead) return;
    setState(() => markingAllRead = true);
    try {
      await supabase
          .from('user_notifications')
          .update({'is_read': true})
          .eq('user_id', widget.userId)
          .eq('is_read', false);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not mark notifications as read: $error'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => markingAllRead = false);
    }
  }

  void toggleNotificationSelection(String id) {
    setState(() {
      if (!selectedNotificationIds.add(id)) {
        selectedNotificationIds.remove(id);
      }
    });
  }

  Future<void> deleteSelectedNotifications() async {
    if (deletingSelectedNotifications || selectedNotificationIds.isEmpty) {
      return;
    }
    final userId = widget.userId;
    final ids = selectedNotificationIds.toList(growable: false);
    setState(() => deletingSelectedNotifications = true);
    try {
      final deletedRows = await supabase
          .from('user_notifications')
          .delete()
          .inFilter('id', ids)
          .eq('user_id', userId)
          .select('id');
      final deletedIds = deletedRows.map((row) => '${row['id']}').toSet();
      if (deletedIds.isEmpty) {
        throw StateError('No selected notifications were deleted.');
      }
      if (mounted && widget.userId == userId) {
        setState(() {
          locallyDeletedNotificationIds.addAll(deletedIds);
          selectedNotificationIds.clear();
          expandedNotificationIds.removeAll(deletedIds);
          selectingNotifications = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              deletedIds.length == 1
                  ? 'Notification deleted from your inbox.'
                  : '${deletedIds.length} notifications deleted from your inbox.',
            ),
          ),
        );
      }
    } catch (error) {
      if (mounted && widget.userId == userId) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not delete selected notifications: $error'),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => deletingSelectedNotifications = false);
      }
    }
  }

  Future<void> composeAnnouncement() async {
    final titleController = TextEditingController();
    final bodyController = TextEditingController();
    var publishing = false;
    try {
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: const Text('Store announcement'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: titleController,
                    maxLength: 120,
                    textCapitalization: TextCapitalization.sentences,
                    decoration: const InputDecoration(
                      labelText: 'Title',
                      hintText: 'Weekend appliance sale',
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: bodyController,
                    maxLength: 2000,
                    minLines: 3,
                    maxLines: 6,
                    textCapitalization: TextCapitalization.sentences,
                    decoration: const InputDecoration(
                      labelText: 'Announcement',
                      hintText: 'Share the details with your customers.',
                      alignLabelWithHint: true,
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: publishing
                    ? null
                    : () => Navigator.of(dialogContext).pop(),
                child: const Text('Cancel'),
              ),
              FilledButton.icon(
                onPressed: publishing
                    ? null
                    : () async {
                        final title = titleController.text.trim();
                        final body = bodyController.text.trim();
                        if (title.isEmpty || body.isEmpty) {
                          ScaffoldMessenger.of(dialogContext).showSnackBar(
                            const SnackBar(
                              content: Text(
                                'Enter both a title and announcement.',
                              ),
                            ),
                          );
                          return;
                        }

                        setDialogState(() => publishing = true);
                        try {
                          final user = supabase.auth.currentUser;
                          if (user == null ||
                              user.id != widget.userId ||
                              !widget.isAdmin) {
                            throw StateError(
                              'An authorized store administrator is required.',
                            );
                          }
                          await supabase.from('store_announcements').insert({
                            'created_by': user.id,
                            'title': title,
                            'body': body,
                          });
                          if (!dialogContext.mounted) return;
                          Navigator.of(dialogContext).pop();
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'Announcement sent to customers.',
                                ),
                              ),
                            );
                          }
                        } catch (error) {
                          if (dialogContext.mounted) {
                            ScaffoldMessenger.of(dialogContext).showSnackBar(
                              SnackBar(
                                content: Text(
                                  'Could not publish announcement: $error',
                                ),
                              ),
                            );
                          }
                        } finally {
                          if (dialogContext.mounted) {
                            setDialogState(() => publishing = false);
                          }
                        }
                      },
                icon: publishing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.campaign_outlined),
                label: const Text('Send'),
              ),
            ],
          ),
        ),
      );
    } finally {
      titleController.dispose();
      bodyController.dispose();
    }
  }

  IconData iconFor(Map<String, dynamic> notification) {
    if (notification['notification_type'] == 'announcement') {
      return Icons.campaign_rounded;
    }
    final title = '${notification['title'] ?? ''}'.toLowerCase();
    if (title.contains('delivered')) return Icons.task_alt_rounded;
    if (title.contains('shipped')) return Icons.local_shipping_rounded;
    if (title.contains('processing')) return Icons.inventory_2_rounded;
    if (title.contains('payment')) return Icons.verified_rounded;
    return Icons.receipt_long_rounded;
  }

  Widget buildCategoryFilter(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    const categories = [
      (category: NotificationCategory.all, label: 'All'),
      (category: NotificationCategory.announcements, label: 'Announcements'),
      (category: NotificationCategory.orderUpdates, label: 'Order updates'),
    ];

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Container(
        height: 46,
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: colorScheme.outlineVariant.withValues(alpha: 0.58),
          ),
        ),
        child: Row(
          children: [
            for (final item in categories)
              Expanded(
                child: _WaterBounce(
                  intensity: 0.28,
                  child: Semantics(
                    button: true,
                    selected: selectedCategory == item.category,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(14),
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          splashColor: colorScheme.primary.withValues(
                            alpha: 0.12,
                          ),
                          highlightColor: colorScheme.primary.withValues(
                            alpha: 0.05,
                          ),
                          onTap: () =>
                              setState(() => selectedCategory = item.category),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 260),
                            curve: Curves.easeOutCubic,
                            alignment: Alignment.center,
                            padding: const EdgeInsets.symmetric(horizontal: 3),
                            decoration: BoxDecoration(
                              gradient: selectedCategory == item.category
                                  ? LinearGradient(
                                      begin: Alignment.topLeft,
                                      end: Alignment.bottomRight,
                                      colors: [
                                        colorScheme.primary.withValues(
                                          alpha: 0.16,
                                        ),
                                        colorScheme.tertiary.withValues(
                                          alpha: 0.08,
                                        ),
                                        colorScheme.primary.withValues(
                                          alpha: 0.12,
                                        ),
                                      ],
                                    )
                                  : null,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: selectedCategory == item.category
                                    ? colorScheme.primary.withValues(
                                        alpha: 0.28,
                                      )
                                    : Colors.transparent,
                              ),
                              boxShadow: selectedCategory == item.category
                                  ? [
                                      BoxShadow(
                                        color: colorScheme.primary.withValues(
                                          alpha: 0.1,
                                        ),
                                        blurRadius: 8,
                                        offset: const Offset(0, 2),
                                      ),
                                    ]
                                  : null,
                            ),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                item.label,
                                maxLines: 1,
                                style: Theme.of(context).textTheme.labelMedium
                                    ?.copyWith(
                                      color: selectedCategory == item.category
                                          ? colorScheme.primary
                                          : colorScheme.onSurfaceVariant,
                                      fontWeight:
                                          selectedCategory == item.category
                                          ? FontWeight.w700
                                          : FontWeight.w600,
                                    ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return StreamBuilder<List<Map<String, dynamic>>>(
      stream: notifications,
      builder: (context, snapshot) {
        final rows = (snapshot.data ?? const <Map<String, dynamic>>[])
            .where(
              (notification) => !locallyDeletedNotificationIds.contains(
                '${notification['id']}',
              ),
            )
            .toList(growable: false);
        final filteredRows = filterNotificationsByCategory(
          rows,
          selectedCategory,
        );
        final unreadCount = rows
            .where((notification) => notification['is_read'] != true)
            .length;

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 16, 12),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Notifications',
                          style: Theme.of(context).textTheme.titleLarge
                              ?.copyWith(fontWeight: FontWeight.w800),
                        ),
                        Text(
                          unreadCount == 0
                              ? 'You’re all caught up'
                              : '$unreadCount unread ${unreadCount == 1 ? 'notification' : 'notifications'}',
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: colorScheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  if (widget.isAdmin)
                    IconButton(
                      tooltip: 'Publish store announcement',
                      onPressed: composeAnnouncement,
                      icon: const Icon(Icons.campaign_rounded),
                    ),
                  if (unreadCount > 0)
                    TextButton(
                      onPressed: markingAllRead ? null : markAllRead,
                      child: Text(markingAllRead ? 'Saving...' : 'Mark all'),
                    ),
                ],
              ),
            ),
            buildCategoryFilter(context),
            AnimatedSize(
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeInOutCubic,
              alignment: Alignment.topCenter,
              child: selectingNotifications
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
                        decoration: BoxDecoration(
                          color: colorScheme.primaryContainer.withValues(
                            alpha: 0.58,
                          ),
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: colorScheme.primary.withValues(alpha: 0.14),
                          ),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                '${selectedNotificationIds.length} selected',
                                style: TextStyle(
                                  color: colorScheme.onSurface,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: 'Cancel selection',
                              visualDensity: VisualDensity.compact,
                              onPressed: deletingSelectedNotifications
                                  ? null
                                  : () => setState(() {
                                      selectingNotifications = false;
                                      selectedNotificationIds.clear();
                                    }),
                              icon: const Icon(Icons.close_rounded),
                            ),
                            const SizedBox(width: 4),
                            FilledButton.icon(
                              style: FilledButton.styleFrom(
                                backgroundColor: colorScheme.error,
                                foregroundColor: colorScheme.onError,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 11,
                                ),
                              ),
                              onPressed:
                                  selectedNotificationIds.isEmpty ||
                                      deletingSelectedNotifications
                                  ? null
                                  : deleteSelectedNotifications,
                              icon: deletingSelectedNotifications
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(
                                      Icons.delete_outline_rounded,
                                      size: 18,
                                    ),
                              label: Text(
                                deletingSelectedNotifications
                                    ? 'Deleting'
                                    : 'Delete',
                              ),
                            ),
                          ],
                        ),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            Expanded(
              child: Builder(
                builder: (context) {
                  if (snapshot.hasError) {
                    return Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.error_outline_rounded, size: 40),
                            const SizedBox(height: 12),
                            Text(
                              'Could not load notifications: ${snapshot.error}',
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 12),
                            OutlinedButton.icon(
                              onPressed: () => setState(() {
                                notifications = watchNotifications();
                              }),
                              icon: const Icon(Icons.refresh_rounded),
                              label: const Text('Try again'),
                            ),
                          ],
                        ),
                      ),
                    );
                  }
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (filteredRows.isEmpty) {
                    final emptyTitle = rows.isEmpty
                        ? 'You’re all caught up'
                        : selectedCategory == NotificationCategory.announcements
                        ? 'No announcements yet'
                        : 'No order updates yet';
                    final emptyMessage = rows.isEmpty
                        ? 'Order updates and store announcements will appear here.'
                        : selectedCategory == NotificationCategory.announcements
                        ? 'New store announcements will appear here.'
                        : 'New order updates will appear here.';
                    return Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.notifications_none_rounded,
                              size: 44,
                              color: colorScheme.onSurfaceVariant,
                            ),
                            const SizedBox(height: 12),
                            Text(
                              emptyTitle,
                              style: Theme.of(context).textTheme.titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              emptyMessage,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }

                  return ListView.separated(
                    padding: EdgeInsets.fromLTRB(16, 4, 16, 20),
                    itemCount: filteredRows.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, index) {
                      final notification = filteredRows[index];
                      final isRead = notification['is_read'] == true;
                      final id = '${notification['id']}';
                      final createdAt = DateTime.tryParse(
                        '${notification['created_at'] ?? ''}',
                      )?.toLocal();
                      final type =
                          notification['notification_type'] == 'announcement'
                          ? 'Store announcement'
                          : 'Order update';
                      final isExpanded = expandedNotificationIds.contains(id);
                      final isSelected = selectedNotificationIds.contains(id);
                      final title = '${notification['title'] ?? type}';
                      final body = '${notification['body'] ?? ''}';
                      final orderReference =
                          '${notification['order_reference'] ?? ''}'.trim();
                      final orderItems =
                          (notification['_order_items']
                              as List<Map<String, dynamic>>?) ??
                          const <Map<String, dynamic>>[];
                      final itemNames = orderItems
                          .map(
                            (item) => '${item['product_model'] ?? ''}'.trim(),
                          )
                          .where((name) => name.isNotEmpty)
                          .toSet()
                          .join(', ');
                      final displayTitle = itemNames.isNotEmpty
                          ? itemNames
                          : title;

                      final isDiscountAnnouncement =
                          isSaleOrDiscountNotification(notification);

                      return _WaterBounce(
                        key: ValueKey('notification-bounce-$id'),
                        intensity: 0.24,
                        child: Card(
                          color: isSelected
                              ? colorScheme.primaryContainer.withValues(
                                  alpha: 0.72,
                                )
                              : isRead
                              ? colorScheme.surface
                              : colorScheme.primaryContainer.withValues(
                                  alpha: 0.55,
                                ),
                          child: Column(
                            children: [
                              InkWell(
                                borderRadius: BorderRadius.circular(20),
                                onTap: deletingSelectedNotifications
                                    ? null
                                    : () {
                                        if (selectingNotifications) {
                                          toggleNotificationSelection(id);
                                        } else {
                                          unawaited(
                                            openNotification(
                                              notification,
                                              id,
                                              isRead,
                                            ),
                                          );
                                        }
                                      },
                                onLongPress: deletingSelectedNotifications
                                    ? null
                                    : () {
                                        setState(() {
                                          selectingNotifications = true;
                                          selectedNotificationIds.add(id);
                                        });
                                      },
                                child: Padding(
                                  padding: const EdgeInsets.all(14),
                                  child: Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      AnimatedContainer(
                                        duration: const Duration(
                                          milliseconds: 200,
                                        ),
                                        curve: Curves.easeOutCubic,
                                        width: selectingNotifications ? 28 : 36,
                                        height: selectingNotifications
                                            ? 28
                                            : 36,
                                        margin: EdgeInsets.only(
                                          top: selectingNotifications ? 4 : 0,
                                        ),
                                        decoration: BoxDecoration(
                                          color: selectingNotifications
                                              ? isSelected
                                                    ? colorScheme.primary
                                                    : Colors.transparent
                                              : colorScheme.primaryContainer,
                                          borderRadius: BorderRadius.circular(
                                            selectingNotifications ? 14 : 12,
                                          ),
                                          border: Border.all(
                                            color: selectingNotifications
                                                ? isSelected
                                                      ? colorScheme.primary
                                                      : colorScheme.outline
                                                            .withValues(
                                                              alpha: 0.75,
                                                            )
                                                : colorScheme.primary
                                                      .withValues(alpha: 0.08),
                                            width: selectingNotifications
                                                ? 1.5
                                                : 1,
                                          ),
                                        ),
                                        child: Center(
                                          child: AnimatedSwitcher(
                                            duration: const Duration(
                                              milliseconds: 160,
                                            ),
                                            child: selectingNotifications
                                                ? isSelected
                                                      ? Icon(
                                                          Icons.check_rounded,
                                                          key: const ValueKey(
                                                            'checked',
                                                          ),
                                                          size: 18,
                                                          color: colorScheme
                                                              .onPrimary,
                                                        )
                                                      : SizedBox(
                                                          key: const ValueKey(
                                                            'unchecked',
                                                          ),
                                                          width: 8,
                                                          height: 8,
                                                        )
                                                : Icon(
                                                    iconFor(notification),
                                                    key: const ValueKey('icon'),
                                                    size: 19,
                                                    color: colorScheme.primary,
                                                  ),
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Row(
                                              children: [
                                                Expanded(
                                                  child: Text.rich(
                                                    TextSpan(
                                                      children: [
                                                        TextSpan(
                                                          text: displayTitle,
                                                          style: TextStyle(
                                                            fontWeight: isRead
                                                                ? FontWeight
                                                                      .w600
                                                                : FontWeight
                                                                      .w800,
                                                          ),
                                                        ),
                                                        if (!isExpanded &&
                                                            body.isNotEmpty)
                                                          TextSpan(
                                                            text:
                                                                ' · ${itemNames.isNotEmpty ? title : body}',
                                                            style: TextStyle(
                                                              color: colorScheme
                                                                  .onSurfaceVariant,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .normal,
                                                            ),
                                                          ),
                                                      ],
                                                    ),
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: Theme.of(
                                                      context,
                                                    ).textTheme.titleSmall,
                                                  ),
                                                ),
                                                if (!isRead &&
                                                    !selectingNotifications)
                                                  Container(
                                                    width: 8,
                                                    height: 8,
                                                    margin:
                                                        const EdgeInsets.only(
                                                          left: 8,
                                                        ),
                                                    decoration: BoxDecoration(
                                                      color:
                                                          colorScheme.primary,
                                                      shape: BoxShape.circle,
                                                    ),
                                                  ),
                                                if (updatingNotificationIds
                                                    .contains(id))
                                                  const Padding(
                                                    padding: EdgeInsets.only(
                                                      left: 8,
                                                    ),
                                                    child: SizedBox(
                                                      width: 16,
                                                      height: 16,
                                                      child:
                                                          CircularProgressIndicator(
                                                            strokeWidth: 2,
                                                          ),
                                                    ),
                                                  ),
                                              ],
                                            ),
                                            if (itemNames.isNotEmpty) ...[
                                              const SizedBox(height: 5),
                                              for (final item in orderItems)
                                                Padding(
                                                  padding:
                                                      const EdgeInsets.only(
                                                        bottom: 3,
                                                      ),
                                                  child: Text(
                                                    '${int.tryParse('${item['quantity'] ?? 0}') ?? 0} × ${formatPrice(item['price'])} each'
                                                    '${item['subtotal'] == null ? '' : ' · ${formatPrice(item['subtotal'])}'}',
                                                    style: Theme.of(context)
                                                        .textTheme
                                                        .bodySmall
                                                        ?.copyWith(
                                                          color: colorScheme
                                                              .onSurfaceVariant,
                                                        ),
                                                  ),
                                                ),
                                            ],
                                            if (orderReference.isNotEmpty)
                                              Text(
                                                'Order #$orderReference',
                                                style: Theme.of(context)
                                                    .textTheme
                                                    .labelSmall
                                                    ?.copyWith(
                                                      color: colorScheme
                                                          .onSurfaceVariant,
                                                    ),
                                              ),
                                            AnimatedSize(
                                              duration: const Duration(
                                                milliseconds: 320,
                                              ),
                                              curve: Curves.easeOutCubic,
                                              alignment: Alignment.topCenter,
                                              child: AnimatedSwitcher(
                                                duration: const Duration(
                                                  milliseconds: 260,
                                                ),
                                                switchInCurve:
                                                    Curves.easeOutCubic,
                                                switchOutCurve:
                                                    Curves.easeInCubic,
                                                transitionBuilder:
                                                    (child, animation) {
                                                      final slideAnimation =
                                                          Tween<Offset>(
                                                            begin: const Offset(
                                                              0,
                                                              0.08,
                                                            ),
                                                            end: Offset.zero,
                                                          ).animate(
                                                            CurvedAnimation(
                                                              parent: animation,
                                                              curve: Curves
                                                                  .easeOutCubic,
                                                            ),
                                                          );
                                                      return FadeTransition(
                                                        opacity: animation,
                                                        child: SlideTransition(
                                                          position:
                                                              slideAnimation,
                                                          child: child,
                                                        ),
                                                      );
                                                    },
                                                child: isExpanded
                                                    ? Padding(
                                                        key: const ValueKey(
                                                          'notification-expanded',
                                                        ),
                                                        padding:
                                                            const EdgeInsets.only(
                                                              top: 7,
                                                            ),
                                                        child: Column(
                                                          crossAxisAlignment:
                                                              CrossAxisAlignment
                                                                  .start,
                                                          children: [
                                                            Text(
                                                              itemNames
                                                                      .isNotEmpty
                                                                  ? body
                                                                        .replaceAll(
                                                                          'Your order $orderReference',
                                                                          'Your order',
                                                                        )
                                                                        .replaceAll(
                                                                          'Your payment for order $orderReference',
                                                                          'Your payment for this order',
                                                                        )
                                                                  : body,
                                                              style: TextStyle(
                                                                color: colorScheme
                                                                    .onSurfaceVariant,
                                                              ),
                                                            ),
                                                            if (isDiscountAnnouncement) ...[
                                                              const SizedBox(
                                                                height: 12,
                                                              ),
                                                              Align(
                                                                alignment: Alignment
                                                                    .centerLeft,
                                                                child: _WaterBounce(
                                                                  intensity:
                                                                      0.3,
                                                                  child: Material(
                                                                    color: Colors
                                                                        .transparent,
                                                                    child: InkWell(
                                                                      borderRadius:
                                                                          BorderRadius.circular(
                                                                            14,
                                                                          ),
                                                                      onTap: () => unawaited(
                                                                        openSaleAnnouncement(
                                                                          notification,
                                                                          id,
                                                                        ),
                                                                      ),
                                                                      child: Ink(
                                                                        padding: const EdgeInsets.symmetric(
                                                                          horizontal:
                                                                              13,
                                                                          vertical:
                                                                              8,
                                                                        ),
                                                                        decoration: BoxDecoration(
                                                                          gradient: LinearGradient(
                                                                            colors: [
                                                                              colorScheme.primary.withValues(
                                                                                alpha: 0.14,
                                                                              ),
                                                                              colorScheme.tertiary.withValues(
                                                                                alpha: 0.09,
                                                                              ),
                                                                            ],
                                                                          ),
                                                                          borderRadius: BorderRadius.circular(
                                                                            14,
                                                                          ),
                                                                          border: Border.all(
                                                                            color: colorScheme.primary.withValues(
                                                                              alpha: 0.22,
                                                                            ),
                                                                          ),
                                                                        ),
                                                                        child: Row(
                                                                          mainAxisSize:
                                                                              MainAxisSize.min,
                                                                          children: [
                                                                            Icon(
                                                                              Icons.local_offer_rounded,
                                                                              size: 16,
                                                                              color: colorScheme.primary,
                                                                            ),
                                                                            const SizedBox(
                                                                              width: 7,
                                                                            ),
                                                                            Text(
                                                                              'See sale',
                                                                              style:
                                                                                  Theme.of(
                                                                                    context,
                                                                                  ).textTheme.labelLarge?.copyWith(
                                                                                    color: colorScheme.primary,
                                                                                    fontWeight: FontWeight.w700,
                                                                                  ),
                                                                            ),
                                                                            const SizedBox(
                                                                              width: 4,
                                                                            ),
                                                                            Icon(
                                                                              Icons.arrow_forward_rounded,
                                                                              size: 16,
                                                                              color: colorScheme.primary,
                                                                            ),
                                                                            if (openingNotificationIds.contains(
                                                                              id,
                                                                            )) ...[
                                                                              const SizedBox(
                                                                                width: 8,
                                                                              ),
                                                                              SizedBox(
                                                                                width: 14,
                                                                                height: 14,
                                                                                child: CircularProgressIndicator(
                                                                                  strokeWidth: 2,
                                                                                  color: colorScheme.primary,
                                                                                ),
                                                                              ),
                                                                            ],
                                                                          ],
                                                                        ),
                                                                      ),
                                                                    ),
                                                                  ),
                                                                ),
                                                              ),
                                                            ] else
                                                              const SizedBox(
                                                                height: 9,
                                                              ),
                                                            Row(
                                                              children: [
                                                                Text(
                                                                  type,
                                                                  style: Theme.of(context)
                                                                      .textTheme
                                                                      .labelSmall
                                                                      ?.copyWith(
                                                                        color: colorScheme
                                                                            .primary,
                                                                        fontWeight:
                                                                            FontWeight.w600,
                                                                      ),
                                                                ),
                                                                if (createdAt !=
                                                                    null) ...[
                                                                  const SizedBox(
                                                                    width: 8,
                                                                  ),
                                                                  Text(
                                                                    DateFormat(
                                                                      'MMM d, h:mm a',
                                                                    ).format(
                                                                      createdAt,
                                                                    ),
                                                                    style: Theme.of(context)
                                                                        .textTheme
                                                                        .labelSmall
                                                                        ?.copyWith(
                                                                          color:
                                                                              colorScheme.onSurfaceVariant,
                                                                        ),
                                                                  ),
                                                                ],
                                                              ],
                                                            ),
                                                          ],
                                                        ),
                                                      )
                                                    : const SizedBox.shrink(
                                                        key: ValueKey(
                                                          'notification-collapsed',
                                                        ),
                                                      ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}

class _MessagesConversationCard extends StatefulWidget {
  const _MessagesConversationCard({
    required this.title,
    required this.subtitle,
    required this.avatar,
    required this.onTap,
    this.trailing,
    this.badge,
  });

  final String title;
  final String subtitle;
  final Widget avatar;
  final Widget? trailing;
  final Widget? badge;
  final VoidCallback onTap;

  @override
  State<_MessagesConversationCard> createState() =>
      _MessagesConversationCardState();
}

class _MessagesConversationCardState extends State<_MessagesConversationCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _bounceController;
  late final Animation<double> _bounceScale;

  @override
  void initState() {
    super.initState();
    _bounceController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 380),
    );
    _bounceScale = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1,
          end: 0.985,
        ).chain(CurveTween(curve: Curves.easeOut)),
        weight: 28,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 0.985,
          end: 1.012,
        ).chain(CurveTween(curve: Curves.easeOutCubic)),
        weight: 42,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 1.012,
          end: 1,
        ).chain(CurveTween(curve: Curves.easeInOutCubic)),
        weight: 30,
      ),
    ]).animate(_bounceController);
  }

  @override
  void dispose() {
    _bounceController.dispose();
    super.dispose();
  }

  void _handleTap() {
    if (MediaQuery.disableAnimationsOf(context)) {
      widget.onTap();
      return;
    }

    _bounceController.forward(from: 0);
    Future<void>.delayed(const Duration(milliseconds: 150), () {
      if (mounted) widget.onTap();
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(20),
      side: BorderSide(
        color: colorScheme.outlineVariant.withValues(alpha: 0.55),
      ),
    );

    return AnimatedBuilder(
      animation: _bounceScale,
      builder: (context, child) =>
          Transform.scale(scale: _bounceScale.value, child: child),
      child: Material(
        color: colorScheme.surfaceContainerLow,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _handleTap,
          customBorder: shape,
          splashColor: colorScheme.primary.withValues(alpha: 0.12),
          highlightColor: colorScheme.primary.withValues(alpha: 0.04),
          child: Ink(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color.lerp(
                    colorScheme.surfaceContainerLow,
                    colorScheme.primaryContainer,
                    0.16,
                  )!,
                  colorScheme.surfaceContainerLow,
                ],
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
              child: Row(
                children: [
                  widget.avatar,
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          widget.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall
                              ?.copyWith(
                                color: colorScheme.onSurface,
                                fontWeight: FontWeight.w700,
                              ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          widget.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: colorScheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  if (widget.trailing != null || widget.badge != null) ...[
                    const SizedBox(width: 8),
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        if (widget.badge != null) widget.badge!,
                        if (widget.badge != null && widget.trailing != null)
                          const SizedBox(height: 5),
                        if (widget.trailing != null) widget.trailing!,
                      ],
                    ),
                  ],
                  const SizedBox(width: 2),
                  Icon(
                    Icons.chevron_right_rounded,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MessagesCardTrailing extends StatelessWidget {
  const _MessagesCardTrailing({this.time, this.unreadCount = 0});

  final String? time;
  final int unreadCount;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (time != null)
          Text(
            time!,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        if (unreadCount > 0) ...[
          const SizedBox(height: 5),
          Container(
            constraints: const BoxConstraints(minWidth: 22, minHeight: 22),
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            decoration: BoxDecoration(
              color: colorScheme.primary,
              shape: BoxShape.circle,
            ),
            child: Text(
              unreadCount > 99 ? '99+' : '$unreadCount',
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: colorScheme.onPrimary,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class MessagesView extends StatefulWidget {
  const MessagesView({
    super.key,
    this.productMessageRequestId = 0,
    this.productToMessage,
  });

  final int productMessageRequestId;
  final Product? productToMessage;

  @override
  State<MessagesView> createState() => _MessagesViewState();
}

class _MessagesViewState extends State<MessagesView> {
  late Stream<List<Map<String, dynamic>>> messages;
  final messageController = TextEditingController();
  final conversationSearchController = TextEditingController();
  String conversationQuery = '';
  bool isStoreChatOpen = false;
  bool isAiSubscriptionOpen = false;
  int selectedAiPlan = 0;
  bool sending = false;
  final Set<String> _readAttemptedMessageIds = {};
  final Set<String> _hiddenMessageIds = {};
  final Set<String> _deletingMessageIds = {};

  @override
  void initState() {
    super.initState();
    messages = watchMessages();
  }

  @override
  void didUpdateWidget(covariant MessagesView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.productMessageRequestId != oldWidget.productMessageRequestId &&
        widget.productToMessage != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _openProductInquiry(widget.productToMessage!);
      });
    }
  }

  Future<void> _openProductInquiry(Product product) async {
    setState(() {
      isAiSubscriptionOpen = false;
      isStoreChatOpen = true;
      messages = watchMessages();
    });
    await sendMessage(productInquiryMessage(product));
  }

  @override
  void dispose() {
    messageController.dispose();
    conversationSearchController.dispose();
    super.dispose();
  }

  Stream<List<Map<String, dynamic>>> watchMessages() async* {
    final userId = supabase.auth.currentUser?.id;
    if (userId == null) {
      yield [];
      return;
    }

    if (!await ensureValidSupabaseSession()) {
      yield [];
      return;
    }

    yield* supabase
        .from('support_messages')
        .stream(primaryKey: ['id'])
        .eq('user_id', userId)
        .order('created_at', ascending: true)
        .asyncMap((rows) async {
          final hiddenRows = await supabase
              .from('support_message_hidden_for')
              .select('message_id')
              .eq('user_id', userId);
          final hiddenMessageIds = {
            ..._hiddenMessageIds,
            for (final row in hiddenRows) '${row['message_id']}',
          };
          final orderedRows = List.generate(
            rows.length,
            (index) => (index: index, message: rows[index]),
          );
          orderedRows.sort((first, second) {
            final firstCreatedAt = DateTime.tryParse(
              '${first.message['created_at'] ?? ''}',
            );
            final secondCreatedAt = DateTime.tryParse(
              '${second.message['created_at'] ?? ''}',
            );

            if (firstCreatedAt == null) {
              return secondCreatedAt == null
                  ? first.index.compareTo(second.index)
                  : -1;
            }
            if (secondCreatedAt == null) return 1;

            final timestampOrder = firstCreatedAt.compareTo(secondCreatedAt);
            return timestampOrder == 0
                ? first.index.compareTo(second.index)
                : timestampOrder;
          });
          return orderedRows
              .map((entry) => entry.message)
              .where(
                (message) => !hiddenMessageIds.contains('${message['id']}'),
              )
              .toList();
        });
  }

  Future<void> sendMessage([String? message]) async {
    final body = (message ?? messageController.text).trim();
    if (body.isEmpty || sending) return;

    final user = supabase.auth.currentUser;
    if (user == null || !await ensureValidSupabaseSession()) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Please sign in to send a message.')),
        );
      }
      return;
    }

    setState(() => sending = true);
    try {
      await supabase.from('support_messages').insert({
        'user_id': user.id,
        'sender_id': user.id,
        'body': body,
      });
      messageController.clear();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not send your message: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  Future<void> showMessageActions(
    Map<String, dynamic> message,
    String userId,
  ) async {
    final messageId = message['id'];
    if (messageId is! String ||
        message['deleted_for_everyone'] == true ||
        _deletingMessageIds.contains(messageId)) {
      return;
    }
    final isOwnMessage = message['sender_id'] == userId;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.delete_outline_rounded),
              title: const Text('Delete for me'),
              subtitle: const Text('Remove this message from your chat.'),
              onTap: () => Navigator.pop(sheetContext, 'for_me'),
            ),
            if (isOwnMessage)
              ListTile(
                leading: const Icon(Icons.delete_forever_outlined),
                title: const Text('Delete for everyone'),
                subtitle: const Text(
                  'Remove the message content for you and the store.',
                ),
                onTap: () => Navigator.pop(sheetContext, 'for_everyone'),
              ),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;

    var deleteForEveryone = action == 'for_everyone';
    if (deleteForEveryone) {
      deleteForEveryone =
          await showDialog<bool>(
            context: context,
            builder: (dialogContext) => AlertDialog(
              title: const Text('Delete for everyone?'),
              content: const Text(
                'The message content will be removed for you and the store. '
                'This cannot be undone.',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext, false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(dialogContext, true),
                  child: const Text('Delete'),
                ),
              ],
            ),
          ) ??
          false;
    }
    if (!mounted || (!deleteForEveryone && action != 'for_me')) return;

    setState(() => _deletingMessageIds.add(messageId));
    try {
      if (deleteForEveryone) {
        final result = await supabase.rpc(
          'delete_support_message_for_everyone',
          params: {'p_message_id': messageId},
        );
        if (result != true) {
          throw StateError(
            'Only your own message can be deleted for everyone.',
          );
        }
      } else {
        await supabase.from('support_message_hidden_for').insert({
          'message_id': messageId,
          'user_id': userId,
        });
        _hiddenMessageIds.add(messageId);
      }
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not delete message: $error')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _deletingMessageIds.remove(messageId));
      }
    }
  }

  Future<void> markIncomingMessagesRead(
    List<Map<String, dynamic>> rows,
    String userId,
  ) async {
    final messageIds = <String>[];
    for (final message in rows) {
      final id = message['id'];
      if (message['sender_id'] == userId ||
          message['deleted_for_everyone'] == true ||
          message['read_at'] != null ||
          id is! String ||
          !_readAttemptedMessageIds.add(id)) {
        continue;
      }
      messageIds.add(id);
    }
    if (messageIds.isEmpty) return;

    try {
      if (!await ensureValidSupabaseSession()) {
        throw StateError('Please sign in again to mark messages as read.');
      }
      final updatedMessages = await supabase
          .from('support_messages')
          .update({'read_at': DateTime.now().toUtc().toIso8601String()})
          .inFilter('id', messageIds)
          .eq('user_id', userId)
          .neq('sender_id', userId)
          .isFilter('read_at', null)
          .select('id');
      if (updatedMessages.length != messageIds.length) {
        throw StateError(
          'Some messages could not be marked as read. '
          'Check that the customer read-permission policy from '
          'supabase_delivery.sql has been applied.',
        );
      }
    } catch (error) {
      _readAttemptedMessageIds.removeAll(messageIds);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not mark messages as read: $error')),
        );
      }
    }
  }

  Widget buildConversationList(
    BuildContext context,
    List<Map<String, dynamic>> rows,
    String? userId,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final latestMessage = rows.isEmpty ? null : rows.last;
    final latestSentAt = DateTime.tryParse(
      '${latestMessage?['created_at'] ?? ''}',
    )?.toLocal();
    final search = conversationQuery.trim().toLowerCase();
    final supportPreview = latestMessage == null
        ? 'Ask us about products or your order'
        : '${latestMessage['sender_id'] == userId ? 'You: ' : ''}${latestMessage['body'] ?? ''}';
    final showSupport = 'BinSmart Home Support $supportPreview'
        .toLowerCase()
        .contains(search);
    final showAi =
        'BinSmart AI Assistant Find the right appliance for your home'
            .toLowerCase()
            .contains(search);
    final unreadCount = rows
        .where(
          (message) =>
              message['sender_id'] != userId &&
              message['read_at'] == null &&
              message['deleted_for_everyone'] != true,
        )
        .length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Messages',
                      style: Theme.of(context).textTheme.headlineSmall
                          ?.copyWith(fontWeight: FontWeight.w800),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: colorScheme.tertiaryContainer,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.support_agent_rounded,
                          size: 15,
                          color: colorScheme.onTertiaryContainer,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          'Customer care',
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(
                                color: colorScheme.onTertiaryContainer,
                                fontWeight: FontWeight.w700,
                              ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 3),
              Text(
                'How can we help you today?',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: conversationSearchController,
                onChanged: (value) => setState(() => conversationQuery = value),
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: 'Search conversations',
                  prefixIcon: const Icon(Icons.search_rounded),
                  isDense: true,
                  filled: true,
                  fillColor: colorScheme.surfaceContainerLow,
                  contentPadding: const EdgeInsets.symmetric(vertical: 14),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide(color: colorScheme.outlineVariant),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide(
                      color: colorScheme.outlineVariant.withValues(alpha: 0.7),
                    ),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide(
                      color: colorScheme.primary,
                      width: 1.4,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 20),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(0, 4, 0, 12),
                child: Row(
                  children: [
                    Text(
                      'YOUR CONVERSATIONS',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 1.1,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Divider(
                        height: 1,
                        color: colorScheme.outlineVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (showSupport)
                _MessagesConversationCard(
                  title: 'BinSmart Home Support',
                  subtitle: supportPreview,
                  avatar: CircleAvatar(
                    radius: 27,
                    backgroundColor: colorScheme.primaryContainer,
                    backgroundImage: const AssetImage(
                      'assets/images/store_support_profile.png',
                    ),
                  ),
                  trailing: _MessagesCardTrailing(
                    time: latestSentAt == null
                        ? null
                        : DateFormat('h:mm a').format(latestSentAt),
                    unreadCount: unreadCount,
                  ),
                  onTap: () => setState(() {
                    _readAttemptedMessageIds.clear();
                    messages = watchMessages();
                    isStoreChatOpen = true;
                  }),
                ),
              if (showSupport && showAi) const SizedBox(height: 12),
              if (showAi)
                _MessagesConversationCard(
                  title: 'BinSmart AI Assistant',
                  subtitle: 'Find the right appliance for your home',
                  avatar: CircleAvatar(
                    radius: 27,
                    backgroundColor: colorScheme.secondaryContainer,
                    backgroundImage: const AssetImage(
                      'assets/images/ai_assistant_profile.png',
                    ),
                  ),
                  badge: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: colorScheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      'AI help',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: colorScheme.onSecondaryContainer,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  onTap: () => setState(() {
                    messages = watchMessages();
                    isAiSubscriptionOpen = true;
                  }),
                ),
              if (!showSupport && !showAi)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 36),
                  child: Column(
                    children: [
                      Icon(
                        Icons.search_off_rounded,
                        size: 34,
                        color: colorScheme.onSurfaceVariant,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'No matching conversations',
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final userId = supabase.auth.currentUser?.id;

    if (isAiSubscriptionOpen) {
      return buildAiSubscription(context);
    }

    if (!isStoreChatOpen) {
      return StreamBuilder<List<Map<String, dynamic>>>(
        stream: messages,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.error_outline_rounded, size: 36),
                    const SizedBox(height: 10),
                    Text(
                      'Could not load conversations: ${snapshot.error}',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: () => setState(() {
                        messages = watchMessages();
                      }),
                      icon: const Icon(Icons.refresh_rounded),
                      label: const Text('Try again'),
                    ),
                  ],
                ),
              ),
            );
          }
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          return buildConversationList(
            context,
            snapshot.data ?? const [],
            userId,
          );
        },
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 14),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Back to conversations',
                onPressed: () => setState(() {
                  messages = watchMessages();
                  isStoreChatOpen = false;
                }),
                icon: const Icon(Icons.arrow_back_rounded),
              ),
              CircleAvatar(
                radius: 20,
                backgroundColor: colorScheme.primaryContainer,
                backgroundImage: const AssetImage(
                  'assets/images/store_support_profile.png',
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'BinSmart Home Support',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      'We’re here to help',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: colorScheme.outlineVariant),
        Expanded(
          child: StreamBuilder<List<Map<String, dynamic>>>(
            stream: messages,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.error_outline_rounded, size: 36),
                        const SizedBox(height: 10),
                        Text(
                          'Could not load messages: ${snapshot.error}',
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                          onPressed: () => setState(() {
                            messages = watchMessages();
                          }),
                          icon: const Icon(Icons.refresh_rounded),
                          label: const Text('Try again'),
                        ),
                      ],
                    ),
                  ),
                );
              }
              if (snapshot.connectionState == ConnectionState.waiting) {
                return const Center(child: CircularProgressIndicator());
              }

              final rows = (snapshot.data ?? const [])
                  .where(
                    (message) =>
                        !_hiddenMessageIds.contains('${message['id']}'),
                  )
                  .toList(growable: false);
              if (userId != null) {
                unawaited(markIncomingMessagesRead(rows, userId));
              }
              return ListView.builder(
                reverse: true,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 18,
                ),
                itemCount: rows.length,
                itemBuilder: (context, index) {
                  final message = rows[rows.length - index - 1];
                  final isOwnMessage = message['sender_id'] == userId;
                  final isDeletedForEveryone =
                      message['deleted_for_everyone'] == true;
                  final messageHasBeenSeen = message['read_at'] != null;
                  final sentAt = DateTime.tryParse(
                    '${message['created_at'] ?? ''}',
                  )?.toLocal();
                  final imageUrl = isDeletedForEveryone
                      ? null
                      : productInquiryImageUrl('${message['body'] ?? ''}');
                  return GestureDetector(
                    onLongPress: isDeletedForEveryone || userId == null
                        ? null
                        : () => showMessageActions(message, userId),
                    child: Align(
                      alignment: isOwnMessage
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      child: Container(
                        constraints: BoxConstraints(
                          maxWidth: MediaQuery.sizeOf(context).width * 0.78,
                        ),
                        margin: const EdgeInsets.only(bottom: 10),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: isOwnMessage
                              ? colorScheme.primaryContainer
                              : colorScheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (imageUrl != null)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(10),
                                  child: SizedBox(
                                    width: 190,
                                    height: 120,
                                    child: Image.network(
                                      imageUrl,
                                      fit: BoxFit.cover,
                                      errorBuilder: (_, _, _) => ColoredBox(
                                        color: colorScheme.surfaceContainer,
                                        child: Icon(
                                          Icons.image_not_supported_outlined,
                                          color: colorScheme.onSurfaceVariant,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            Text(
                              isDeletedForEveryone
                                  ? 'This message was deleted.'
                                  : productInquiryDisplayText(
                                      '${message['body'] ?? ''}',
                                    ),
                              style: isDeletedForEveryone
                                  ? TextStyle(
                                      color: colorScheme.onSurfaceVariant,
                                      fontStyle: FontStyle.italic,
                                    )
                                  : null,
                            ),
                            if (sentAt != null ||
                                (isOwnMessage && !isDeletedForEveryone)) ...[
                              const SizedBox(height: 4),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (sentAt != null)
                                    Text(
                                      DateFormat(
                                        'MMM d, h:mm a',
                                      ).format(sentAt),
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelSmall
                                          ?.copyWith(
                                            color: colorScheme.onSurfaceVariant,
                                          ),
                                    ),
                                  if (sentAt != null &&
                                      isOwnMessage &&
                                      !isDeletedForEveryone)
                                    const SizedBox(width: 8),
                                  if (isOwnMessage &&
                                      !isDeletedForEveryone) ...[
                                    Icon(
                                      messageHasBeenSeen
                                          ? Icons.done_all_rounded
                                          : Icons.done_rounded,
                                      size: 14,
                                      color: messageHasBeenSeen
                                          ? colorScheme.primary
                                          : colorScheme.onSurfaceVariant,
                                    ),
                                    const SizedBox(width: 3),
                                    Text(
                                      messageHasBeenSeen ? 'Seen' : 'Sent',
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelSmall
                                          ?.copyWith(
                                            color: messageHasBeenSeen
                                                ? colorScheme.primary
                                                : colorScheme.onSurfaceVariant,
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ],
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  );
                },
              );
            },
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: TextField(
                    controller: messageController,
                    enabled: !sending,
                    minLines: 1,
                    maxLines: 4,
                    maxLength: 2000,
                    textCapitalization: TextCapitalization.sentences,
                    decoration: InputDecoration(
                      hintText: 'Write a message...',
                      counterText: '',
                      filled: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: BorderSide.none,
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 12,
                      ),
                    ),
                    onSubmitted: (_) => sendMessage(),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(
                  tooltip: 'Send message',
                  onPressed: sending ? null : sendMessage,
                  icon: sending
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.send_rounded),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget buildAiSubscription(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final plans = [
      (
        title: 'Monthly',
        price: '₱599',
        period: '/ month',
        detail: 'Billed monthly · Cancel anytime',
        badge: '',
      ),
      (
        title: 'Annual',
        price: '₱6,000',
        period: '/ year',
        detail: 'Only ₱500 per month, billed annually',
        badge: 'SAVE 17%',
      ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 20, 8),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Back to conversations',
                onPressed: () => setState(() {
                  messages = watchMessages();
                  isAiSubscriptionOpen = false;
                }),
                icon: const Icon(Icons.arrow_back_rounded),
              ),
              const SizedBox(width: 2),
              CircleAvatar(
                radius: 18,
                backgroundColor: colorScheme.primaryContainer,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Image.asset(
                    'assets/images/binsmart_symbol.png',
                    fit: BoxFit.contain,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'BinSmart AI Support',
                  style: Theme.of(
                    context,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 28),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  padding: const EdgeInsets.fromLTRB(20, 22, 20, 20),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        colorScheme.primaryContainer,
                        colorScheme.secondaryContainer,
                      ],
                    ),
                    borderRadius: BorderRadius.circular(24),
                    border: Border.all(
                      color: colorScheme.primary.withValues(alpha: 0.12),
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: colorScheme.primary.withValues(alpha: 0.10),
                        blurRadius: 20,
                        offset: const Offset(0, 8),
                      ),
                    ],
                  ),
                  child: Column(
                    children: [
                      Container(
                        width: 62,
                        height: 62,
                        decoration: BoxDecoration(
                          color: colorScheme.surface.withValues(alpha: 0.82),
                          borderRadius: BorderRadius.circular(20),
                          boxShadow: [
                            BoxShadow(
                              color: colorScheme.primary.withValues(
                                alpha: 0.12,
                              ),
                              blurRadius: 14,
                              offset: const Offset(0, 5),
                            ),
                          ],
                        ),
                        child: Icon(
                          Icons.auto_awesome_rounded,
                          size: 32,
                          color: colorScheme.primary,
                        ),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        'Smarter help for your home',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w800,
                          color: colorScheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Get personalized guidance, compare appliances, and find the right fit for your home.',
                        textAlign: TextAlign.center,
                        maxLines: 3,
                        style: TextStyle(color: colorScheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 22),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Choose your plan',
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.w800),
                      ),
                    ),
                    Icon(
                      Icons.lock_outline_rounded,
                      size: 15,
                      color: colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      'Secure checkout',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  'Select a billing option to continue.',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                for (var index = 0; index < plans.length; index++) ...[
                  _AiSubscriptionPlanTile(
                    title: plans[index].title,
                    price: plans[index].price,
                    period: plans[index].period,
                    detail: plans[index].detail,
                    badge: plans[index].badge,
                    selected: selectedAiPlan == index,
                    onTap: () => setState(() => selectedAiPlan = index),
                  ),
                  if (index < plans.length - 1) const SizedBox(height: 12),
                ],
                const SizedBox(height: 20),
                FilledButton.icon(
                  onPressed: null,
                  icon: const Icon(Icons.payments_outlined),
                  label: const Text('Pay now'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(54),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: colorScheme.surfaceContainerHighest.withValues(
                      alpha: 0.65,
                    ),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: colorScheme.outlineVariant),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.info_outline_rounded,
                        size: 18,
                        color: colorScheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(
                          'Subscriptions and payment checkout are not available yet. You can review and select a plan, but Pay now is currently disabled.',
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                                height: 1.4,
                              ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _AiSubscriptionPlanTile extends StatelessWidget {
  const _AiSubscriptionPlanTile({
    required this.title,
    required this.price,
    required this.period,
    required this.detail,
    required this.badge,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final String price;
  final String period;
  final String detail;
  final String badge;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      decoration: BoxDecoration(
        color: selected
            ? colorScheme.primaryContainer.withValues(alpha: 0.46)
            : colorScheme.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: selected ? colorScheme.primary : colorScheme.outlineVariant,
          width: selected ? 1.6 : 1,
        ),
        boxShadow: [
          BoxShadow(
            color: selected
                ? colorScheme.primary.withValues(alpha: 0.10)
                : Colors.black.withValues(alpha: 0.025),
            blurRadius: selected ? 14 : 8,
            offset: Offset(0, selected ? 5 : 2),
          ),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 15),
            child: Row(
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    color: selected ? colorScheme.primary : Colors.transparent,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: selected
                          ? colorScheme.primary
                          : colorScheme.outline,
                      width: 1.5,
                    ),
                  ),
                  child: selected
                      ? Icon(
                          Icons.check_rounded,
                          size: 15,
                          color: colorScheme.onPrimary,
                        )
                      : null,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(
                            title,
                            style: Theme.of(context).textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.w800),
                          ),
                          if (badge.isNotEmpty) ...[
                            const SizedBox(width: 7),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: colorScheme.secondaryContainer,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                badge,
                                style: Theme.of(context).textTheme.labelSmall
                                    ?.copyWith(
                                      color: colorScheme.onSecondaryContainer,
                                      fontSize: 9,
                                      fontWeight: FontWeight.w800,
                                      letterSpacing: 0.3,
                                    ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        detail,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      price,
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        color: colorScheme.primary,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    Text(
                      period,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class OrdersView extends StatefulWidget {
  const OrdersView({super.key, required this.onReviewSubmitted});

  final Future<void> Function() onReviewSubmitted;

  @override
  State<OrdersView> createState() => _OrdersViewState();
}

class _ProductReviewDialog extends StatefulWidget {
  const _ProductReviewDialog({
    required this.orderId,
    required this.productId,
    required this.productName,
  });

  final String orderId;
  final String productId;
  final String productName;

  @override
  State<_ProductReviewDialog> createState() => _ProductReviewDialogState();
}

class _ReviewImageFile {
  const _ReviewImageFile({required this.file, required this.bytes});

  final PlatformFile file;
  final Uint8List bytes;
}

class _ProductReviewDialogState extends State<_ProductReviewDialog> {
  static const _maxReviewImages = 3;
  static const _maxReviewImageBytes = 5 * 1024 * 1024;
  static const _reviewImageBucket = 'product-review-images';

  late final TextEditingController commentController;
  final List<_ReviewImageFile> selectedImages = [];
  late int rating;
  bool saving = false;
  bool pickingImages = false;
  String? error;

  @override
  void initState() {
    super.initState();
    commentController = TextEditingController();
    rating = 0;
  }

  @override
  void dispose() {
    commentController.dispose();
    super.dispose();
  }

  Future<void> pickReviewImages() async {
    if (saving || pickingImages) return;
    final remaining = _maxReviewImages - selectedImages.length;
    if (remaining <= 0) return;

    setState(() {
      pickingImages = true;
      error = null;
    });
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['jpg', 'jpeg', 'png', 'webp'],
      );
      if (result.isEmpty || !mounted) return;

      final newImages = <_ReviewImageFile>[];
      var selectionError = result.length > remaining
          ? 'You can attach up to three images.'
          : null;
      for (final file in result.take(remaining)) {
        final extension = file.extension?.toLowerCase();
        if (!const {'jpg', 'jpeg', 'png', 'webp'}.contains(extension)) {
          selectionError = 'Choose JPG, PNG, or WebP images.';
          continue;
        }
        final fileSize = await file.length();
        if (!mounted) return;
        if (fileSize == null) {
          selectionError =
              'Could not read ${file.name}. Please choose it again.';
          continue;
        }
        if (fileSize > _maxReviewImageBytes) {
          selectionError = 'Each image must be 5 MB or smaller.';
          continue;
        }
        final bytes = await file.readAsBytes();
        if (!mounted) return;
        if (bytes.length > _maxReviewImageBytes) {
          selectionError = 'Each image must be 5 MB or smaller.';
          continue;
        }
        newImages.add(_ReviewImageFile(file: file, bytes: bytes));
      }
      setState(() {
        selectedImages.addAll(newImages);
        error = selectionError;
      });
    } catch (exception) {
      if (mounted) {
        setState(() => error = 'Could not choose images: $exception');
      }
    } finally {
      if (mounted) setState(() => pickingImages = false);
    }
  }

  String _imageContentType(_ReviewImageFile image) {
    return switch (image.file.extension?.toLowerCase()) {
      'jpg' || 'jpeg' => 'image/jpeg',
      'png' => 'image/png',
      'webp' => 'image/webp',
      _ => throw FormatException(
        'Unsupported review image: ${image.file.name}',
      ),
    };
  }

  Future<void> submitReview() async {
    if (rating == 0 || saving) return;
    setState(() {
      saving = true;
      error = null;
    });
    final uploadedPaths = <String>[];
    try {
      final user = supabase.auth.currentUser;
      if (user == null) throw StateError('Please sign in to submit a review.');

      final imageUrls = <String>[];
      final uploadBatch = DateTime.now().microsecondsSinceEpoch;
      for (var index = 0; index < selectedImages.length; index++) {
        final image = selectedImages[index];
        final extension = image.file.extension!.toLowerCase();
        final path = '${user.id}/$uploadBatch-$index.$extension';
        await supabase.storage
            .from(_reviewImageBucket)
            .uploadBinary(
              path,
              image.bytes,
              fileOptions: FileOptions(contentType: _imageContentType(image)),
            );
        uploadedPaths.add(path);
        imageUrls.add(
          supabase.storage.from(_reviewImageBucket).getPublicUrl(path),
        );
      }

      await supabase.rpc(
        'submit_product_review',
        params: {
          'p_order_id': widget.orderId,
          'p_product_id': widget.productId,
          'p_rating': rating,
          'p_comment': commentController.text.trim(),
          'p_image_urls': imageUrls,
        },
      );
      if (mounted) Navigator.of(context).pop(rating);
    } catch (exception) {
      if (uploadedPaths.isNotEmpty) {
        try {
          await supabase.storage.from(_reviewImageBucket).remove(uploadedPaths);
        } catch (cleanupError) {
          debugPrint('Could not clean up review images: $cleanupError');
        }
      }
      if (mounted) {
        setState(() {
          saving = false;
          error = 'Could not submit your review: $exception';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AlertDialog(
      icon: Icon(Icons.rate_review_rounded, color: colorScheme.primary),
      title: Text('How was ${widget.productName}?'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Your order was delivered. Rate this product for other customers.',
              textAlign: TextAlign.center,
              style: TextStyle(color: colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (var value = 1; value <= 5; value++)
                  IconButton(
                    tooltip: '$value star${value == 1 ? '' : 's'}',
                    onPressed: saving
                        ? null
                        : () => setState(() => rating = value),
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      value <= rating
                          ? Icons.star_rounded
                          : Icons.star_outline_rounded,
                      color: const Color(0xFFFFB547),
                      size: 34,
                    ),
                  ),
              ],
            ),
            Text(
              rating == 0 ? 'Tap a star to rate' : '$rating out of 5 stars',
              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: commentController,
              enabled: !saving,
              minLines: 2,
              maxLines: 4,
              maxLength: 2000,
              decoration: const InputDecoration(
                labelText: 'Feedback (optional)',
                hintText: 'Share what you liked or what could be better',
                alignLabelWithHint: true,
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                'Product photos (optional, up to 3)',
                style: Theme.of(
                  context,
                ).textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var index = 0; index < selectedImages.length; index++)
                  SizedBox(
                    width: 76,
                    height: 76,
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(10),
                            child: Image.memory(
                              selectedImages[index].bytes,
                              fit: BoxFit.cover,
                            ),
                          ),
                        ),
                        Positioned(
                          top: 2,
                          right: 2,
                          child: IconButton(
                            key: ValueKey('remove-review-image-$index'),
                            tooltip: 'Remove image',
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints.tightFor(
                              width: 28,
                              height: 28,
                            ),
                            style: IconButton.styleFrom(
                              backgroundColor: colorScheme.surface.withValues(
                                alpha: 0.92,
                              ),
                              foregroundColor: colorScheme.onSurface,
                            ),
                            onPressed: saving || pickingImages
                                ? null
                                : () => setState(
                                    () => selectedImages.removeAt(index),
                                  ),
                            icon: const Icon(Icons.close_rounded, size: 17),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (selectedImages.length < _maxReviewImages)
                  SizedBox(
                    width: 76,
                    height: 76,
                    child: OutlinedButton(
                      key: const ValueKey('add-review-image'),
                      onPressed: saving || pickingImages
                          ? null
                          : pickReviewImages,
                      style: OutlinedButton.styleFrom(
                        padding: EdgeInsets.zero,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      child: pickingImages
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.add_photo_alternate_outlined),
                    ),
                  ),
              ],
            ),
            if (error != null) ...[
              const SizedBox(height: 8),
              Text(
                error!,
                style: TextStyle(color: colorScheme.error),
                textAlign: TextAlign.center,
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: saving || pickingImages
              ? null
              : () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: rating == 0 || saving || pickingImages
              ? null
              : submitReview,
          child: saving
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Submit rating'),
        ),
      ],
    );
  }
}

class _DeliveredProductReviewTile extends StatefulWidget {
  const _DeliveredProductReviewTile({
    required this.orderId,
    required this.item,
    required this.onSubmitted,
  });

  final String orderId;
  final Map<String, dynamic> item;
  final Future<void> Function() onSubmitted;

  @override
  State<_DeliveredProductReviewTile> createState() =>
      _DeliveredProductReviewTileState();
}

class _DeliveredProductReviewTileState
    extends State<_DeliveredProductReviewTile> {
  int? submittedRating;

  int get rating =>
      submittedRating ?? (widget.item['rating'] as num?)?.toInt() ?? 0;

  Future<void> _refreshAfterSubmission() async {
    try {
      await widget.onSubmitted();
    } catch (exception) {
      if (mounted) {
        final colorScheme = Theme.of(context).colorScheme;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Your review was saved, but the order review area could not refresh: $exception',
            ),
            backgroundColor: colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _showSubmissionConfirmation() {
    final colorScheme = Theme.of(context).colorScheme;
    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        icon: Icon(
          Icons.check_circle_rounded,
          color: colorScheme.primary,
          size: 42,
        ),
        title: const Text('Review submitted'),
        content: const Text(
          'Thank you! Your rating and feedback have been saved.',
          textAlign: TextAlign.center,
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }

  Future<void> openReview() async {
    if (rating > 0) return;
    final submittedRating = await showDialog<int>(
      context: context,
      builder: (context) => _ProductReviewDialog(
        orderId: widget.orderId,
        productId: '${widget.item['product_id']}',
        productName: '${widget.item['product_model'] ?? 'this product'}'.trim(),
      ),
    );
    if (submittedRating != null && mounted) {
      setState(() => this.submittedRating = submittedRating);
      unawaited(_refreshAfterSubmission());
      await _showSubmissionConfirmation();
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final productName = '${widget.item['product_model'] ?? 'Product'}'.trim();
    final quantity = int.tryParse('${widget.item['quantity'] ?? 1}') ?? 1;
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${productName.isEmpty ? 'Product' : productName} · Qty $quantity',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: colorScheme.onSurface,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 4),
        if (rating > 0)
          Wrap(
            spacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var index = 1; index <= 5; index++)
                    Icon(
                      index <= rating
                          ? Icons.star_rounded
                          : Icons.star_outline_rounded,
                      size: 16,
                      color: const Color(0xFFFFB547),
                    ),
                ],
              ),
              Text(
                'Your rating',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          )
        else
          Text(
            'Share a rating and feedback',
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
      ],
    );
    final reviewButton = OutlinedButton.icon(
      onPressed: rating > 0 ? null : openReview,
      icon: Icon(
        rating > 0 ? Icons.star_rounded : Icons.star_outline_rounded,
        size: 18,
        color: rating > 0 ? const Color(0xFFFFB547) : null,
      ),
      label: Text(rating > 0 ? 'Reviewed' : 'Rate & review'),
    );

    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 400) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                details,
                const SizedBox(height: 8),
                Align(alignment: Alignment.centerRight, child: reviewButton),
              ],
            );
          }

          return Row(
            children: [
              Expanded(child: details),
              const SizedBox(width: 8),
              reviewButton,
            ],
          );
        },
      ),
    );
  }
}

class _OrdersViewState extends State<OrdersView> {
  late Stream<List<Map<String, dynamic>>> orders;
  final Set<String> payingOrderIds = {};
  final Set<String> cancelingOrderIds = {};
  final Set<String> selectedCancelledOrderIds = {};
  final Set<String> expandedOrderIds = {};
  final Map<String, ExpansionTileController> orderExpansionControllers = {};
  final Map<String, Future<List<Map<String, dynamic>>>> reviewItemsByOrder = {};
  bool deletingSelectedOrders = false;
  String selectedStatusFilter = 'All statuses';

  String statusForOrder(Map<String, dynamic> order) {
    return _displayOrderStatus('${order['status'] ?? 'pending'}');
  }

  IconData iconForStatus(String status) {
    return switch (status) {
      'All statuses' => Icons.view_list_rounded,
      'Awaiting payment' => Icons.schedule_rounded,
      'Pending' => Icons.schedule_rounded,
      'Processing' => Icons.inventory_2_outlined,
      'Shipped' => Icons.local_shipping_outlined,
      'Out for Delivery' => Icons.delivery_dining_outlined,
      'Delivered' => Icons.check_circle_outline_rounded,
      _ when status.startsWith('Payment ') => Icons.credit_card_off_rounded,
      _ => Icons.receipt_long_rounded,
    };
  }

  Color colorForStatus(String status, ColorScheme colorScheme) {
    return switch (status) {
      'All statuses' => colorScheme.primary,
      'Awaiting payment' || 'Pending' => colorScheme.tertiary,
      'Processing' => colorScheme.secondary,
      'Shipped' => colorScheme.primary,
      'Out for Delivery' => colorScheme.tertiary,
      'Delivered' =>
        colorScheme.brightness == Brightness.dark
            ? const Color(0xFF81C784)
            : const Color(0xFF2E7D32),
      'Cancelled' => colorScheme.error,
      _ when status.startsWith('Payment ') => colorScheme.error,
      _ => colorScheme.primary,
    };
  }

  @override
  void initState() {
    super.initState();
    orders = watchOrders();
  }

  Future<List<Map<String, dynamic>>> loadOrderReviewItems(String orderId) =>
      reviewItemsByOrder.putIfAbsent(orderId, () async {
        final rows =
            await supabase.rpc(
                  'get_delivered_order_reviews',
                  params: {'p_order_id': orderId},
                )
                as List;
        return rows.map((row) => Map<String, dynamic>.from(row)).toList();
      });

  Future<void> refreshOrderReviewItems(String orderId) async {
    reviewItemsByOrder.remove(orderId);
    if (mounted) setState(() {});
    await widget.onReviewSubmitted();
  }

  Widget deliveredReviewsSection(String orderId) {
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: loadOrderReviewItems(orderId),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Center(child: CircularProgressIndicator()),
          );
        }
        if (snapshot.hasError) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(
              'Could not load review actions: ${snapshot.error}',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          );
        }
        final items = snapshot.data ?? const [];
        if (items.isEmpty) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SizedBox(height: 16),
            Text(
              'Rate your delivered products',
              style: Theme.of(
                context,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 8),
            for (final item in items)
              _DeliveredProductReviewTile(
                orderId: orderId,
                item: item,
                onSubmitted: () => refreshOrderReviewItems(orderId),
              ),
          ],
        );
      },
    );
  }

  Stream<List<Map<String, dynamic>>> watchOrders() async* {
    final userId = supabase.auth.currentUser?.id;
    if (userId == null) {
      yield [];
      return;
    }

    final sessionIsValid = await ensureValidSupabaseSession();
    if (!sessionIsValid) {
      yield [];
      return;
    }

    yield* supabase
        .from('orders')
        .stream(primaryKey: ['id'])
        .eq('user_id', userId)
        .order('created_at', ascending: false)
        .asyncMap((rows) async {
          final orderRows = rows
              .map((row) => Map<String, dynamic>.from(row))
              .toList();
          if (orderRows.isEmpty) return orderRows;

          final orderIds = orderRows
              .map((order) => order['order_id'] ?? order['id'])
              .where((id) => id != null)
              .toList();

          try {
            final itemRows = await supabase
                .from('orders_item')
                .select(
                  'order_id, product_id, product_category, product_model, '
                  'quantity, price, subtotal, created_at',
                )
                .inFilter('order_id', orderIds)
                .order('created_at', ascending: true);
            final modelsByOrder = <String, List<String>>{};
            final productIdsByOrder = <String, List<String>>{};
            final productsByOrder = <String, List<Map<String, dynamic>>>{};
            for (final item in itemRows) {
              final orderId = '${item['order_id']}';
              final model = '${item['product_model'] ?? ''}'.trim();
              final productId = item['product_id']?.toString();
              if (productId != null && productId.isNotEmpty) {
                final productIds = productIdsByOrder.putIfAbsent(
                  orderId,
                  () => [],
                );
                if (!productIds.contains(productId)) productIds.add(productId);
                final orderProducts = productsByOrder.putIfAbsent(
                  orderId,
                  () => [],
                );
                orderProducts.add({
                  'product_id': productId,
                  'product_category': item['product_category'],
                  'product_model': model,
                  'quantity': item['quantity'] ?? 1,
                  'price': item['price'],
                  'subtotal': item['subtotal'],
                });
              }
              if (model.isNotEmpty) {
                final models = modelsByOrder.putIfAbsent(orderId, () => []);
                if (!models.contains(model)) models.add(model);
              }
            }

            final allProductIds = productIdsByOrder.values
                .expand((ids) => ids)
                .toSet()
                .toList();
            final imageByProductId = <String, String>{};
            if (allProductIds.isNotEmpty) {
              try {
                final products = await supabase
                    .from('products')
                    .select()
                    .inFilter('id', allProductIds);
                for (final row in products) {
                  final product = Product(Map<String, dynamic>.from(row));
                  if (product.image.isNotEmpty) {
                    imageByProductId['${product.id}'] = product.image;
                  }
                }
              } catch (error) {
                debugPrint('Could not load order product images: $error');
              }
            }

            return orderRows.map((order) {
              final orderId = '${order['order_id'] ?? order['id']}';
              final orderProducts = (productsByOrder[orderId] ?? [])
                  .map(
                    (product) => {
                      ...product,
                      'image_url':
                          imageByProductId['${product['product_id']}'] ?? '',
                    },
                  )
                  .toList(growable: false);
              final image = (productIdsByOrder[orderId] ?? const <String>[])
                  .map((id) => imageByProductId[id] ?? '')
                  .firstWhere((url) => url.isNotEmpty, orElse: () => '');
              return {
                ...order,
                '_product_models': modelsByOrder[orderId] ?? <String>[],
                '_product_image': image,
                '_order_products': orderProducts,
              };
            }).toList();
          } catch (_) {
            return orderRows
                .map(
                  (order) => {
                    ...order,
                    '_product_models': <String>[],
                    '_product_image': '',
                    '_order_products': <Map<String, dynamic>>[],
                  },
                )
                .toList();
          }
        });
  }

  Future<void> resumePayment(String orderId) async {
    if (payingOrderIds.contains(orderId)) return;
    setState(() => payingOrderIds.add(orderId));

    try {
      final response = await supabase.functions.invoke(
        'paymongo-checkout',
        body: {'order_id': orderId},
      );
      if (!mounted) return;
      final responseData = response.data;
      if (responseData is! Map ||
          responseData['qr_image'] is! String ||
          responseData['expires_at'] is! String) {
        final message = responseData is Map && responseData['error'] is String
            ? responseData['error'] as String
            : 'The payment function did not return a QR code.';
        throw Exception(message);
      }

      final expiresAt = DateTime.tryParse(responseData['expires_at'] as String);
      if (expiresAt == null || !expiresAt.isAfter(DateTime.now())) {
        throw Exception('The payment function returned an expired QR code.');
      }
      final amount = responseData['amount'] is num
          ? (responseData['amount'] as num).toDouble()
          : 0.0;
      setState(() => payingOrderIds.remove(orderId));
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => _QrPaymentScreen(
            image: responseData['qr_image'] as String,
            expiresAt: expiresAt,
            amount: amount,
            orderId: orderId,
            onCheckPayment: () async {
              final row = await supabase
                  .from('orders')
                  .select('payment_status')
                  .eq('order_id', orderId)
                  .maybeSingle();
              return row?['payment_status']?.toString().toLowerCase() == 'paid';
            },
            onQrExpired: () {},
            onGenerateNew: () {
              resumePayment(orderId);
            },
          ),
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not resume payment: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => payingOrderIds.remove(orderId));
    }
  }

  Future<void> cancelOrder(String orderId) async {
    final currentUserId = supabase.auth.currentUser?.id;
    if (currentUserId == null || cancelingOrderIds.contains(orderId)) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Cancel order?'),
        content: const Text(
          'This order is still pending and can be cancelled. If you have already paid, cancellation will not automatically issue a refund.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Keep order'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Cancel order'),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    setState(() => cancelingOrderIds.add(orderId));

    try {
      final matchingRows = await supabase
          .from('orders')
          .select('id, user_id, status, payment_status')
          .eq('order_id', orderId)
          .eq('user_id', currentUserId)
          .limit(1);

      if (matchingRows.isEmpty) {
        throw Exception(
          'The order could not be found or is not owned by this user.',
        );
      }

      final orderRow = Map<String, dynamic>.from(matchingRows.first as Map);
      final rowId = orderRow['id'];
      final currentStatus = orderRow['status']?.toString();
      if (rowId == null) {
        throw Exception('The order record is missing its database id.');
      }
      if (currentStatus == null || !_isPendingOrderStatus(currentStatus)) {
        throw Exception('Only pending orders can be cancelled.');
      }

      final updates = <String, dynamic>{'status': 'cancelled'};
      if ('${orderRow['payment_status'] ?? ''}'.trim().toLowerCase() !=
          'paid') {
        updates['payment_status'] = 'cancelled';
      }
      final updatedRows = await supabase
          .from('orders')
          .update(updates)
          .eq('id', rowId)
          .eq('user_id', currentUserId)
          .eq('status', currentStatus)
          .select('id');
      if (updatedRows.isEmpty) {
        throw Exception(
          'The order is no longer pending and cannot be cancelled.',
        );
      }

      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Order cancelled.')));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not cancel order: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => cancelingOrderIds.remove(orderId));
    }
  }

  void toggleCancelledOrderSelection(String orderId) {
    setState(() {
      if (!selectedCancelledOrderIds.add(orderId)) {
        selectedCancelledOrderIds.remove(orderId);
      }
    });
  }

  Future<void> deleteSelectedCancelledOrders() async {
    if (deletingSelectedOrders || selectedCancelledOrderIds.isEmpty) return;
    final orderIds = selectedCancelledOrderIds.toList(growable: false);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          'Delete ${orderIds.length == 1 ? 'cancelled order' : 'cancelled orders'}?',
        ),
        content: Text(
          'This permanently deletes ${orderIds.length == 1 ? 'this order' : 'these orders'} and its order items.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Keep orders'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => deletingSelectedOrders = true);
    final deletedOrderIds = <String>[];
    final errors = <String>[];
    try {
      for (final orderId in orderIds) {
        try {
          final deleted = await supabase.rpc(
            'delete_cancelled_customer_order',
            params: {'p_order_id': orderId},
          );
          if (deleted != true) {
            throw StateError(
              'The order is no longer cancelled or is not available.',
            );
          }
          deletedOrderIds.add(orderId);
        } catch (error) {
          errors.add(error.toString());
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          selectedCancelledOrderIds.removeAll(deletedOrderIds);
          deletingSelectedOrders = false;
        });
        final message = errors.isEmpty
            ? '${deletedOrderIds.length} cancelled ${deletedOrderIds.length == 1 ? 'order' : 'orders'} deleted.'
            : deletedOrderIds.isEmpty
            ? 'Could not delete cancelled orders: ${errors.first}'
            : '${deletedOrderIds.length} deleted; ${errors.length} could not be deleted: ${errors.first}';
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return StreamBuilder<List<Map<String, dynamic>>>(
      stream: orders,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: Text(
              'Could not load orders.\n${snapshot.error}',
              textAlign: TextAlign.center,
            ),
          );
        }

        final rows = snapshot.data ?? [];
        if (rows.isEmpty) {
          return const Center(
            child: Text('Your orders and pending payments will appear here.'),
          );
        }

        final statusCounts = <String, int>{'All statuses': rows.length};
        for (final order in rows) {
          final status = statusForOrder(order);
          statusCounts.update(status, (count) => count + 1, ifAbsent: () => 1);
        }
        final statusOptions = statusCounts.keys
            .where((status) => status != 'All statuses')
            .toList();
        final activeStatusFilter =
            statusCounts.containsKey(selectedStatusFilter)
            ? selectedStatusFilter
            : 'All statuses';
        final filteredRows = activeStatusFilter == 'All statuses'
            ? rows
            : rows
                  .where((order) => statusForOrder(order) == activeStatusFilter)
                  .toList();

        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              'Order status',
              style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.w800,
                color: colorScheme.onSurface,
              ),
            ),
            if (selectedCancelledOrderIds.isNotEmpty) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Text(
                    '${selectedCancelledOrderIds.length} selected',
                    style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    tooltip: 'Delete selected cancelled orders',
                    onPressed: deletingSelectedOrders
                        ? null
                        : deleteSelectedCancelledOrders,
                    icon: deletingSelectedOrders
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.delete_outline_rounded),
                    color: colorScheme.error,
                  ),
                  IconButton(
                    tooltip: 'Clear selection',
                    onPressed: deletingSelectedOrders
                        ? null
                        : () => setState(selectedCancelledOrderIds.clear),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                Icon(Icons.tune_rounded, size: 17, color: colorScheme.primary),
                const SizedBox(width: 7),
                Text(
                  'FILTER',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const Spacer(),
                Text(
                  '${filteredRows.length} of ${rows.length} orders',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 9),
            SizedBox(
              height: 46,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: statusOptions.length + 1,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (context, index) {
                  final status = index == 0
                      ? 'All statuses'
                      : statusOptions[index - 1];
                  final selected = status == activeStatusFilter;
                  final accent = colorForStatus(status, colorScheme);
                  final tintAlpha =
                      Theme.of(context).brightness == Brightness.dark
                      ? 0.24
                      : 0.12;
                  return _WaterBounce(
                    child: Semantics(
                      button: true,
                      selected: selected,
                      label: '$status, ${statusCounts[status]} orders',
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: () =>
                              setState(() => selectedStatusFilter = status),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 180),
                            curve: Curves.easeOutCubic,
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            decoration: BoxDecoration(
                              color: selected
                                  ? Color.alphaBlend(
                                      accent.withValues(alpha: tintAlpha),
                                      colorScheme.surface,
                                    )
                                  : colorScheme.surface,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: selected
                                    ? accent.withValues(alpha: 0.48)
                                    : colorScheme.outlineVariant.withValues(
                                        alpha: 0.72,
                                      ),
                              ),
                              boxShadow: selected
                                  ? [
                                      BoxShadow(
                                        color: accent.withValues(alpha: 0.09),
                                        blurRadius: 12,
                                        offset: const Offset(0, 4),
                                      ),
                                    ]
                                  : null,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                AnimatedSwitcher(
                                  duration: const Duration(milliseconds: 220),
                                  transitionBuilder: (child, animation) =>
                                      ScaleTransition(
                                        scale: animation,
                                        child: FadeTransition(
                                          opacity: animation,
                                          child: child,
                                        ),
                                      ),
                                  child: Icon(
                                    iconForStatus(status),
                                    key: ValueKey<String>('$status-icon'),
                                    size: 17,
                                    color: accent,
                                  ),
                                ),
                                const SizedBox(width: 7),
                                Text(
                                  status,
                                  style: TextStyle(
                                    color: selected
                                        ? accent
                                        : colorScheme.onSurface,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(width: 7),
                                Container(
                                  constraints: const BoxConstraints(
                                    minWidth: 21,
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 5,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: selected
                                        ? accent.withValues(alpha: 0.14)
                                        : colorScheme.surfaceContainerHighest
                                              .withValues(alpha: 0.75),
                                    borderRadius: BorderRadius.circular(20),
                                  ),
                                  child: Text(
                                    '${statusCounts[status]}',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      color: selected
                                          ? accent
                                          : colorScheme.onSurfaceVariant,
                                      fontSize: 10,
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 14),
            AnimatedSize(
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeInOutCubic,
              alignment: Alignment.topCenter,
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 260),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                transitionBuilder: (child, animation) => FadeTransition(
                  opacity: animation,
                  child: SlideTransition(
                    position: Tween<Offset>(
                      begin: const Offset(0, 0.025),
                      end: Offset.zero,
                    ).animate(animation),
                    child: child,
                  ),
                ),
                child: Column(
                  key: ValueKey<String>(activeStatusFilter),
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (filteredRows.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 24),
                        child: Center(
                          child: Text('No orders match this status.'),
                        ),
                      ),
                    ...filteredRows.map((order) {
                      final orderKey = '${order['order_id'] ?? order['id']}';
                      final productModels =
                          (order['_product_models'] as List<String>? ??
                          const []);
                      final orderProducts =
                          (order['_order_products']
                              as List<Map<String, dynamic>>?) ??
                          const <Map<String, dynamic>>[];
                      final productImage = '${order['_product_image'] ?? ''}'
                          .trim();
                      final orderStatus = '${order['status'] ?? 'pending'}';
                      final deliveryDestination = _boholMapPointFrom(
                        order['destination_latitude'],
                        order['destination_longitude'],
                      );
                      final paymentStatus =
                          '${order['payment_status'] ?? 'pending'}';
                      final paymentComplete =
                          paymentStatus.trim().toLowerCase() == 'paid';
                      final paymentPending =
                          paymentStatus.trim().toLowerCase() == 'pending';
                      final paymentExpired =
                          paymentStatus.trim().toLowerCase() == 'expired';
                      final paymentRetryable = paymentPending || paymentExpired;
                      final isPendingOrder = _isPendingOrderStatus(orderStatus);
                      final isCancelledOrder =
                          orderStatus.trim().toLowerCase() == 'cancelled';
                      final isSelectingCancelledOrders =
                          selectedCancelledOrderIds.isNotEmpty;
                      final isSelected = selectedCancelledOrderIds.contains(
                        orderKey,
                      );
                      final statusLabel = statusForOrder(order);
                      final isPaying = payingOrderIds.contains(orderKey);
                      final isCancelling = cancelingOrderIds.contains(orderKey);
                      final isExpanded = expandedOrderIds.contains(orderKey);
                      final expansionController = orderExpansionControllers
                          .putIfAbsent(orderKey, ExpansionTileController.new);
                      return TweenAnimationBuilder<double>(
                        key: ValueKey('$activeStatusFilter-$orderKey'),
                        tween: Tween(begin: 0, end: 1),
                        duration: const Duration(milliseconds: 380),
                        curve: Curves.easeOutBack,
                        builder: (context, value, child) => Opacity(
                          opacity: Curves.easeOutCubic.transform(
                            value.clamp(0.0, 1.0),
                          ),
                          child: Transform.scale(
                            scale: 0.94 + (0.06 * value),
                            alignment: Alignment.topCenter,
                            child: child,
                          ),
                        ),
                        child: _WaterBounce(
                          key: ValueKey('order-bounce-$orderKey'),
                          intensity: 0.18,
                          child: GestureDetector(
                            onLongPress: isCancelledOrder
                                ? () => toggleCancelledOrderSelection(orderKey)
                                : null,
                            onTap:
                                isSelectingCancelledOrders && isCancelledOrder
                                ? () => toggleCancelledOrderSelection(orderKey)
                                : null,
                            child: Container(
                              margin: const EdgeInsets.only(bottom: 12),
                              decoration: BoxDecoration(
                                color: isSelected
                                    ? colorScheme.errorContainer.withValues(
                                        alpha: 0.32,
                                      )
                                    : colorScheme.surface,
                                border: Border.all(
                                  color: isSelected
                                      ? colorScheme.error
                                      : colorScheme.outlineVariant,
                                ),
                                borderRadius: BorderRadius.circular(18),
                              ),
                              child: Theme(
                                data: Theme.of(
                                  context,
                                ).copyWith(dividerColor: Colors.transparent),
                                child: ExpansionTile(
                                  key: PageStorageKey<String>(orderKey),
                                  enabled:
                                      !(isSelectingCancelledOrders &&
                                          isCancelledOrder),
                                  controller: expansionController,
                                  expansionAnimationStyle: const AnimationStyle(
                                    duration: Duration(milliseconds: 440),
                                    reverseDuration: Duration(
                                      milliseconds: 360,
                                    ),
                                    curve: Curves.easeOutCubic,
                                    reverseCurve: Curves.easeInOutCubic,
                                  ),
                                  onExpansionChanged: (expanded) {
                                    setState(() {
                                      if (expanded) {
                                        expandedOrderIds.add(orderKey);
                                      } else {
                                        expandedOrderIds.remove(orderKey);
                                      }
                                    });
                                  },
                                  trailing: AnimatedRotation(
                                    turns: isExpanded ? 0.5 : 0,
                                    duration: const Duration(milliseconds: 320),
                                    curve: Curves.easeOutCubic,
                                    child: Icon(
                                      Icons.keyboard_arrow_down_rounded,
                                      color: colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                  tilePadding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 4,
                                  ),
                                  childrenPadding: const EdgeInsets.fromLTRB(
                                    16,
                                    0,
                                    16,
                                    16,
                                  ),
                                  leading:
                                      isSelectingCancelledOrders &&
                                          isCancelledOrder
                                      ? Icon(
                                          isSelected
                                              ? Icons.check_box_rounded
                                              : Icons
                                                    .check_box_outline_blank_rounded,
                                          color: isSelected
                                              ? colorScheme.error
                                              : colorScheme.onSurfaceVariant,
                                        )
                                      : Container(
                                          width: 44,
                                          height: 44,
                                          decoration: BoxDecoration(
                                            color: colorScheme.primaryContainer,
                                            borderRadius: BorderRadius.circular(
                                              12,
                                            ),
                                          ),
                                          child: Stack(
                                            children: [
                                              ClipRRect(
                                                borderRadius:
                                                    BorderRadius.circular(12),
                                                child: SizedBox.expand(
                                                  child: productImage.isEmpty
                                                      ? Icon(
                                                          Icons
                                                              .local_shipping_outlined,
                                                          color: colorScheme
                                                              .onPrimaryContainer,
                                                        )
                                                      : Image.network(
                                                          productImage,
                                                          fit: BoxFit.cover,
                                                          errorBuilder: (_, _, _) => Icon(
                                                            Icons
                                                                .local_shipping_outlined,
                                                            color: colorScheme
                                                                .onPrimaryContainer,
                                                          ),
                                                        ),
                                                ),
                                              ),
                                              if (paymentRetryable)
                                                Positioned(
                                                  top: 3,
                                                  left: 3,
                                                  child: Tooltip(
                                                    message: 'Payment unpaid',
                                                    child: Container(
                                                      width: 15,
                                                      height: 15,
                                                      decoration: BoxDecoration(
                                                        color:
                                                            colorScheme.surface,
                                                        shape: BoxShape.circle,
                                                        border: Border.all(
                                                          color: colorScheme
                                                              .primary,
                                                          width: 2,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ),
                                  title: Text(
                                    productModels.isEmpty
                                        ? 'Item details unavailable'
                                        : productModels.join(', '),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  subtitle: Text.rich(
                                    TextSpan(
                                      style: TextStyle(
                                        color: colorScheme.onSurfaceVariant,
                                      ),
                                      children: [
                                        TextSpan(
                                          text:
                                              '${_formatOrderDateTime(order['created_at'])}\n',
                                        ),
                                        TextSpan(
                                          text: statusLabel,
                                          style: statusLabel == 'Delivered'
                                              ? TextStyle(
                                                  color:
                                                      colorScheme.brightness ==
                                                          Brightness.dark
                                                      ? const Color(0xFF81C784)
                                                      : const Color(0xFF2E7D32),
                                                  fontWeight: FontWeight.w700,
                                                )
                                              : null,
                                        ),
                                        TextSpan(
                                          text: ' · Payment $paymentStatus',
                                        ),
                                      ],
                                    ),
                                  ),
                                  children: [
                                    AnimatedSwitcher(
                                      duration: const Duration(
                                        milliseconds: 380,
                                      ),
                                      switchInCurve: Curves.easeOutCubic,
                                      switchOutCurve: Curves.easeInCubic,
                                      transitionBuilder: (child, animation) {
                                        final slide =
                                            Tween<Offset>(
                                              begin: const Offset(0, 0.045),
                                              end: Offset.zero,
                                            ).animate(
                                              CurvedAnimation(
                                                parent: animation,
                                                curve: Curves.easeOutCubic,
                                              ),
                                            );
                                        return FadeTransition(
                                          opacity: animation,
                                          child: SlideTransition(
                                            position: slide,
                                            child: child,
                                          ),
                                        );
                                      },
                                      child: isExpanded
                                          ? Column(
                                              key: ValueKey(
                                                'order-details-$orderKey',
                                              ),
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.stretch,
                                              children: [
                                                const Divider(height: 1),
                                                const SizedBox(height: 14),
                                                _BoholMapCanvas(
                                                  destination:
                                                      deliveryDestination,
                                                ),
                                                if (orderProducts
                                                    .isNotEmpty) ...[
                                                  const SizedBox(height: 16),
                                                  Text(
                                                    'Items in this order (${orderProducts.length})',
                                                    style: Theme.of(context)
                                                        .textTheme
                                                        .titleMedium
                                                        ?.copyWith(
                                                          fontWeight:
                                                              FontWeight.w800,
                                                          color: colorScheme
                                                              .onSurface,
                                                        ),
                                                  ),
                                                  const SizedBox(height: 10),
                                                  for (final item
                                                      in orderProducts)
                                                    _OrderProductLine(
                                                      item: item,
                                                      colorScheme: colorScheme,
                                                    ),
                                                ],
                                                const SizedBox(height: 8),
                                                Text(
                                                  deliveryDestination == null
                                                      ? 'No delivery pin was saved for this order.'
                                                      : 'Destination pin saved · Road routing is not available yet.',
                                                  style: TextStyle(
                                                    color: colorScheme
                                                        .onSurfaceVariant,
                                                    fontSize: 12,
                                                  ),
                                                ),
                                                const SizedBox(height: 16),
                                                Align(
                                                  alignment:
                                                      Alignment.centerLeft,
                                                  child: Text(
                                                    'Order progress',
                                                    style: Theme.of(context)
                                                        .textTheme
                                                        .titleMedium
                                                        ?.copyWith(
                                                          fontWeight:
                                                              FontWeight.w800,
                                                          color: colorScheme
                                                              .onSurface,
                                                        ),
                                                  ),
                                                ),
                                                const SizedBox(height: 14),
                                                if (!paymentComplete)
                                                  Container(
                                                    width: double.infinity,
                                                    padding:
                                                        const EdgeInsets.all(
                                                          14,
                                                        ),
                                                    decoration: BoxDecoration(
                                                      color: colorScheme
                                                          .tertiaryContainer,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            12,
                                                          ),
                                                    ),
                                                    child: Text(
                                                      paymentPending
                                                          ? 'Complete payment to begin processing this order.'
                                                          : paymentExpired
                                                          ? 'This QR expired before payment. Generate a new QR to continue.'
                                                          : 'Order processing has not started because payment is $paymentStatus.',
                                                      style: TextStyle(
                                                        color: colorScheme
                                                            .onTertiaryContainer,
                                                        fontWeight:
                                                            FontWeight.w600,
                                                      ),
                                                    ),
                                                  ),
                                                if (_displayOrderStatus(
                                                      orderStatus,
                                                    ) !=
                                                    'Cancelled')
                                                  _OrderProgressTimeline(
                                                    status: orderStatus,
                                                  ),
                                                if (_displayOrderStatus(
                                                          orderStatus,
                                                        ) ==
                                                        'Delivered' &&
                                                    isExpanded)
                                                  deliveredReviewsSection(
                                                    orderKey,
                                                  ),
                                                if (paymentRetryable ||
                                                    isPendingOrder) ...[
                                                  const SizedBox(height: 16),
                                                  Row(
                                                    children: [
                                                      if (paymentRetryable)
                                                        Expanded(
                                                          child: _MetallicActionButton(
                                                            onPressed: isPaying
                                                                ? null
                                                                : () =>
                                                                      resumePayment(
                                                                        orderKey,
                                                                      ),
                                                            icon: isPaying
                                                                ? Icons
                                                                      .hourglass_top_rounded
                                                                : Icons
                                                                      .payment_rounded,
                                                            label: isPaying
                                                                ? 'Preparing QR...'
                                                                : paymentExpired
                                                                ? 'Generate new QR'
                                                                : 'Pay now',
                                                            height: 48,
                                                          ),
                                                        ),
                                                      if (paymentRetryable &&
                                                          isPendingOrder)
                                                        const SizedBox(
                                                          width: 12,
                                                        ),
                                                      if (isPendingOrder)
                                                        Expanded(
                                                          child: _MetallicActionButton(
                                                            onPressed:
                                                                isCancelling
                                                                ? null
                                                                : () =>
                                                                      cancelOrder(
                                                                        orderKey,
                                                                      ),
                                                            icon: isCancelling
                                                                ? Icons
                                                                      .hourglass_top_rounded
                                                                : Icons
                                                                      .cancel_outlined,
                                                            label: isCancelling
                                                                ? 'Cancelling...'
                                                                : 'Cancel order',
                                                            tint: colorScheme
                                                                .error,
                                                            height: 48,
                                                          ),
                                                        ),
                                                    ],
                                                  ),
                                                ],
                                                const SizedBox(height: 16),
                                                Material(
                                                  color: Colors.transparent,
                                                  child: InkWell(
                                                    onTap: expansionController
                                                        .collapse,
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          12,
                                                        ),
                                                    child: Padding(
                                                      padding:
                                                          const EdgeInsets.all(
                                                            8,
                                                          ),
                                                      child: Column(
                                                        crossAxisAlignment:
                                                            CrossAxisAlignment
                                                                .stretch,
                                                        children: [
                                                          _OrderDetailLine(
                                                            label:
                                                                'Delivery fee · ${order['delivery_municipality'] ?? ''}',
                                                            value: formatPrice(
                                                              order['delivery_fee'] ??
                                                                  0,
                                                            ),
                                                          ),
                                                          _OrderDetailLine(
                                                            label: 'Total',
                                                            value: formatPrice(
                                                              order['total_amount'],
                                                            ),
                                                          ),
                                                          if ('${order['full_address'] ?? order['shipping_address'] ?? ''}'
                                                              .trim()
                                                              .isNotEmpty)
                                                            _OrderDetailLine(
                                                              label:
                                                                  'Delivery address',
                                                              value:
                                                                  '${order['full_address'] ?? order['shipping_address']}',
                                                            ),
                                                          const SizedBox(
                                                            height: 8,
                                                          ),
                                                          Align(
                                                            alignment: Alignment
                                                                .center,
                                                            child: Text(
                                                              'Tap to collapse order',
                                                              style: Theme.of(context)
                                                                  .textTheme
                                                                  .labelSmall
                                                                  ?.copyWith(
                                                                    color: colorScheme
                                                                        .onSurfaceVariant,
                                                                  ),
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            )
                                          : const SizedBox.shrink(
                                              key: ValueKey(
                                                'order-details-hidden',
                                              ),
                                            ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    }),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _OrderProductLine extends StatelessWidget {
  const _OrderProductLine({required this.item, required this.colorScheme});

  final Map<String, dynamic> item;
  final ColorScheme colorScheme;

  @override
  Widget build(BuildContext context) {
    final quantityValue = item['quantity'];
    final quantity = quantityValue is num
        ? quantityValue.toInt()
        : int.tryParse('$quantityValue') ?? 1;
    final price = item['price'];
    final subtotal =
        item['subtotal'] ?? (price is num ? price * quantity : null);
    final imageUrl = '${item['image_url'] ?? ''}'.trim();
    final model = '${item['product_model'] ?? 'Appliance'}'.trim();
    final category = '${item['product_category'] ?? ''}'.trim();

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              width: 58,
              height: 58,
              child: imageUrl.isEmpty
                  ? ColoredBox(
                      color: colorScheme.primaryContainer,
                      child: Icon(
                        Icons.kitchen_outlined,
                        color: colorScheme.onPrimaryContainer,
                      ),
                    )
                  : Image.network(
                      imageUrl,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => ColoredBox(
                        color: colorScheme.primaryContainer,
                        child: Icon(
                          Icons.broken_image_outlined,
                          color: colorScheme.onPrimaryContainer,
                        ),
                      ),
                    ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  model.isEmpty ? 'Appliance' : model,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: colorScheme.onSurface,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (category.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    category,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: colorScheme.onSurfaceVariant,
                      fontSize: 11,
                    ),
                  ),
                ],
                const SizedBox(height: 4),
                Text(
                  '$quantity × ${formatPrice(price)} each',
                  style: TextStyle(
                    color: colorScheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(
            formatPrice(subtotal),
            textAlign: TextAlign.end,
            style: TextStyle(
              color: colorScheme.primary,
              fontWeight: FontWeight.w800,
            ),
          ),
        ],
      ),
    );
  }
}

class _OrderProgressTimeline extends StatelessWidget {
  const _OrderProgressTimeline({required this.status});

  final String status;

  static const steps = [
    ('Pending', 'Your order is waiting to be processed.'),
    ('Processing', 'Your order is being prepared.'),
    ('Shipped', 'Your order has been shipped.'),
    ('Out for Delivery', 'Your order is on its way to you.'),
    ('Delivered', 'Your order has been delivered.'),
  ];

  @override
  Widget build(BuildContext context) {
    final currentStep = _orderProgressStep(status);
    final displayStatus = _displayOrderStatus(status);
    final isDelivered =
        currentStep == steps.length - 1 && displayStatus == 'Delivered';
    final progress = isDelivered ? 1.0 : (currentStep + 1) / steps.length;
    final colorScheme = Theme.of(context).colorScheme;
    final deliveredGreen = colorScheme.brightness == Brightness.dark
        ? const Color(0xFF81C784)
        : const Color(0xFF2E7D32);
    final deliveredCheckColor = colorScheme.brightness == Brightness.dark
        ? const Color(0xFF173A1A)
        : Colors.white;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: colorScheme.outlineVariant.withValues(alpha: 0.72),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'DELIVERY JOURNEY',
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 1.1,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: (isDelivered ? deliveredGreen : colorScheme.primary)
                      .withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  isDelivered ? 'COMPLETE' : 'IN PROGRESS',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: isDelivered ? deliveredGreen : colorScheme.primary,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.4,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 5,
              backgroundColor: colorScheme.surfaceContainerHighest,
              color: isDelivered ? deliveredGreen : colorScheme.primary,
            ),
          ),
          const SizedBox(height: 14),
          for (var index = 0; index < steps.length; index++) ...[
            Builder(
              builder: (context) {
                final complete =
                    index < currentStep ||
                    (isDelivered && index == currentStep);
                final active = index == currentStep && !isDelivered;
                final stepColor = complete
                    ? isDelivered
                          ? deliveredGreen
                          : colorScheme.tertiary
                    : colorScheme.primary;
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 280),
                      curve: Curves.easeOutCubic,
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: complete || active
                            ? stepColor
                            : colorScheme.surface,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: complete || active
                              ? stepColor
                              : colorScheme.outlineVariant,
                          width: active ? 2 : 1,
                        ),
                        boxShadow: active
                            ? [
                                BoxShadow(
                                  color: stepColor.withValues(alpha: 0.2),
                                  blurRadius: 10,
                                  offset: const Offset(0, 3),
                                ),
                              ]
                            : null,
                      ),
                      child: Center(
                        child: complete
                            ? Icon(
                                Icons.check_rounded,
                                color: isDelivered
                                    ? deliveredCheckColor
                                    : colorScheme.onTertiary,
                                size: 18,
                              )
                            : Text(
                                '${index + 1}',
                                style: TextStyle(
                                  color: active
                                      ? colorScheme.onPrimary
                                      : colorScheme.onSurfaceVariant,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 280),
                        curve: Curves.easeOutCubic,
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
                        decoration: BoxDecoration(
                          color: active
                              ? colorScheme.primaryContainer.withValues(
                                  alpha: 0.42,
                                )
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(13),
                          border: Border.all(
                            color: active
                                ? colorScheme.primary.withValues(alpha: 0.18)
                                : Colors.transparent,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    steps[index].$1,
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleSmall
                                        ?.copyWith(
                                          color: colorScheme.onSurface,
                                          fontWeight: FontWeight.w800,
                                        ),
                                  ),
                                ),
                                if (active)
                                  Text(
                                    'CURRENT',
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelSmall
                                        ?.copyWith(
                                          color: colorScheme.primary,
                                          fontWeight: FontWeight.w800,
                                          letterSpacing: 0.5,
                                        ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 3),
                            Text(
                              steps[index].$2,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(
                                    color: colorScheme.onSurfaceVariant,
                                    height: 1.35,
                                  ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ],
          Align(
            alignment: Alignment.centerRight,
            child: Text(
              'Step ${isDelivered ? steps.length : currentStep + 1} of ${steps.length}',
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _BoholMapPoint {
  const _BoholMapPoint(this.latitude, this.longitude);

  final double latitude;
  final double longitude;
}

const _storeMapPoint = _BoholMapPoint(9.8920384, 123.8741559);
final _boholBounds = LatLngBounds(LatLng(9.35, 123.55), LatLng(10.39, 124.74));

double _distanceFromStoreKm(_BoholMapPoint destination) {
  const degreesToRadians = math.pi / 180;
  final latitudeDifference =
      (destination.latitude - _storeMapPoint.latitude) * degreesToRadians;
  final longitudeDifference =
      (destination.longitude - _storeMapPoint.longitude) * degreesToRadians;
  final startLatitude = _storeMapPoint.latitude * degreesToRadians;
  final destinationLatitude = destination.latitude * degreesToRadians;
  final haversine =
      math.pow(math.sin(latitudeDifference / 2), 2) +
      math.cos(startLatitude) *
          math.cos(destinationLatitude) *
          math.pow(math.sin(longitudeDifference / 2), 2);
  return 6371 * 2 * math.asin(math.sqrt(haversine));
}

class _BoholMapCanvas extends StatelessWidget {
  const _BoholMapCanvas({
    this.destination,
    this.onDestinationSelected,
    this.minimumHeight = 190,
  });

  final _BoholMapPoint? destination;
  final ValueChanged<_BoholMapPoint>? onDestinationSelected;
  final double minimumHeight;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AspectRatio(
      aspectRatio: 1.45,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: minimumHeight),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(14),
          child: Stack(
            children: [
              FlutterMap(
                key: ValueKey(destination == null),
                options: MapOptions(
                  initialCenter: LatLng(
                    destination?.latitude ?? _storeMapPoint.latitude,
                    destination?.longitude ?? _storeMapPoint.longitude,
                  ),
                  initialZoom: destination == null ? 10 : 13,
                  minZoom: 8,
                  maxZoom: 19,
                  cameraConstraint: CameraConstraint.contain(
                    bounds: _boholBounds,
                  ),
                  onTap: onDestinationSelected == null
                      ? null
                      : (_, point) {
                          if (_boholBounds.contains(point)) {
                            onDestinationSelected!(
                              _BoholMapPoint(point.latitude, point.longitude),
                            );
                          }
                        },
                  interactionOptions: const InteractionOptions(
                    flags: InteractiveFlag.all,
                  ),
                ),
                children: [
                  TileLayer(
                    urlTemplate:
                        'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                    userAgentPackageName: 'com.example.appliancesuser',
                    maxNativeZoom: 19,
                    maxZoom: 19,
                  ),
                  MarkerLayer(
                    markers: [
                      Marker(
                        point: LatLng(
                          _storeMapPoint.latitude,
                          _storeMapPoint.longitude,
                        ),
                        width: 48,
                        height: 54,
                        alignment: Alignment.bottomCenter,
                        child: _BoholMapMarker(
                          color: colorScheme.tertiary,
                          icon: Icons.storefront_rounded,
                          label: 'Store · Calape Public Market',
                        ),
                      ),
                      if (destination != null)
                        Marker(
                          point: LatLng(
                            destination!.latitude,
                            destination!.longitude,
                          ),
                          width: 48,
                          height: 54,
                          alignment: Alignment.bottomCenter,
                          child: _BoholMapMarker(
                            color: colorScheme.primary,
                            icon: Icons.location_on,
                            label: 'Delivery destination',
                          ),
                        ),
                    ],
                  ),
                ],
              ),
              Positioned(
                right: 6,
                bottom: 6,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: colorScheme.surface.withValues(alpha: 0.9),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 2,
                    ),
                    child: InkWell(
                      onTap: () async {
                        final opened = await launchUrl(
                          Uri.https('www.openstreetmap.org', '/copyright'),
                        );
                        if (!opened && context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                'Could not open OpenStreetMap attribution.',
                              ),
                            ),
                          );
                        }
                      },
                      child: const Text(
                        '© OpenStreetMap contributors',
                        style: TextStyle(
                          fontSize: 9,
                          color: Colors.black87,
                          decoration: TextDecoration.underline,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (onDestinationSelected != null)
                Positioned(
                  left: 8,
                  top: 8,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: colorScheme.surface.withValues(alpha: 0.92),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 6,
                      ),
                      child: Text(
                        'Pin the destination · pinch to zoom',
                        style: TextStyle(
                          color: colorScheme.onSurface,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
              if (destination != null)
                Positioned(
                  right: 8,
                  top: 8,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: colorScheme.surface.withValues(alpha: 0.92),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 6,
                      ),
                      child: Text(
                        '~${_distanceFromStoreKm(destination!).toStringAsFixed(1)} km from store',
                        style: TextStyle(
                          color: colorScheme.onSurface,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BoholMapMarker extends StatelessWidget {
  const _BoholMapMarker({
    required this.color,
    required this.icon,
    required this.label,
  });

  final Color color;
  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: label,
    child: Icon(
      icon,
      color: color,
      size: 38,
      shadows: const [Shadow(color: Colors.white, blurRadius: 3)],
    ),
  );
}

class _BoholMapPickerDialog extends StatelessWidget {
  const _BoholMapPickerDialog();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('Pin the delivery destination'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Choose the delivery location on the live map. Zoom in to see '
              'available barangay labels. Road routing is not included.',
            ),
            const SizedBox(height: 14),
            _BoholMapCanvas(
              minimumHeight: 250,
              onDestinationSelected: (point) =>
                  Navigator.of(context).pop(point),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 16,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.storefront_outlined,
                      color: colorScheme.tertiary,
                    ),
                    const SizedBox(width: 4),
                    const Text('Calape Public Market'),
                  ],
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.location_on, color: colorScheme.primary),
                    const SizedBox(width: 4),
                    const Text('Delivery destination'),
                  ],
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
      ],
    );
  }
}

class _OrderDetailLine extends StatelessWidget {
  const _OrderDetailLine({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 112,
            child: Text(label, style: const TextStyle(color: textMuted)),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

String _formatOrderDateTime(Object? value) {
  final dateTime = DateTime.tryParse('$value')?.toLocal();
  if (dateTime == null) return 'Order time unavailable';

  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  final hour = dateTime.hour % 12 == 0 ? 12 : dateTime.hour % 12;
  final minute = dateTime.minute.toString().padLeft(2, '0');
  final period = dateTime.hour < 12 ? 'AM' : 'PM';
  return '${months[dateTime.month - 1]} ${dateTime.day}, ${dateTime.year} · $hour:$minute $period';
}

_BoholMapPoint? _boholMapPointFrom(Object? latitude, Object? longitude) {
  final parsedLatitude = latitude is num
      ? latitude.toDouble()
      : double.tryParse('$latitude');
  final parsedLongitude = longitude is num
      ? longitude.toDouble()
      : double.tryParse('$longitude');
  if (parsedLatitude == null ||
      parsedLongitude == null ||
      !_boholBounds.contains(LatLng(parsedLatitude, parsedLongitude))) {
    return null;
  }
  return _BoholMapPoint(parsedLatitude, parsedLongitude);
}

String _displayOrderStatus(String status) {
  final normalized = status
      .toLowerCase()
      .replaceAll(RegExp(r'[_-]+'), ' ')
      .trim();
  if (normalized.contains('out for delivery') ||
      normalized == 'received' ||
      normalized.contains('to receive')) {
    return 'Out for Delivery';
  }
  if (normalized.contains('deliver') ||
      normalized == 'complete' ||
      normalized == 'completed') {
    return 'Delivered';
  }
  if (normalized.contains('ship') || normalized.contains('transit')) {
    return 'Shipped';
  }
  if (normalized.contains('prepar') || normalized.contains('processing')) {
    return 'Processing';
  }
  if (normalized == 'pending' || normalized.isEmpty) return 'Pending';
  return normalized[0].toUpperCase() + normalized.substring(1);
}

bool _isPendingOrderStatus(String status) =>
    status.toLowerCase().replaceAll(RegExp(r'[_-]+'), ' ').trim() == 'pending';

int _orderProgressStep(String status) {
  switch (_displayOrderStatus(status)) {
    case 'Processing':
      return 1;
    case 'Shipped':
      return 2;
    case 'Out for Delivery':
      return 3;
    case 'Delivered':
      return 4;
    default:
      return 0;
  }
}
