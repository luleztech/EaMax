import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import 'package:provider/provider.dart';

import 'app/streaming_app.dart';
import 'config/app_version.dart';
import 'firebase_options.dart';
import 'services/fcm_notifications.dart';
import 'services/radio_player_controller.dart';
import 'theme/app_theme.dart';
import 'utils/player_orientation.dart';
import 'utils/system_ui.dart';
import 'utils/tz_payment_config.dart';
import 'widgets/capture_gate.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Avoid CanvasKit font fetch failures when Google Fonts CDN is unreachable.
  GoogleFonts.config.allowRuntimeFetching = !kIsWeb;
  if (!kIsWeb) {
    await PlayerOrientation.lockHomePortrait();
    await AppSystemUi.init();
  }
  await initAppVersion();
  unawaited(TzPaymentConfig.loadLearned());
  if (!kIsWeb) {
    await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
    FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
  }
  final themeController = await ThemeController.load();
  runApp(EamaxApp(themeController: themeController));
  if (!kIsWeb) {
    // AdMob init does heavy work on the Android main thread (known ANR source).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future<void>.delayed(const Duration(seconds: 3), () async {
        try {
          await MobileAds.instance.initialize();
        } catch (e, st) {
          debugPrint('MobileAds init failed: $e\n$st');
        }
      });
    });
  }
}

class EamaxApp extends StatelessWidget {
  const EamaxApp({super.key, required this.themeController});

  final ThemeController themeController;

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: themeController),
        ChangeNotifierProvider(create: (_) => AppNav()),
        ChangeNotifierProvider.value(value: RadioPlayerController.instance),
      ],
      child: Consumer<ThemeController>(
        builder: (context, tc, _) {
          return MaterialApp(
            title: 'EaMax',
            debugShowCheckedModeBanner: false,
            theme: buildAppTheme(tc.colors),
            builder: (context, child) {
              return DefaultTextStyle.merge(
                style: const TextStyle(decoration: TextDecoration.none),
                child: CaptureGate(
                  child: StatusBarBackdrop(child: child ?? const SizedBox.shrink()),
                ),
              );
            },
            home: const AnnotatedRegion<SystemUiOverlayStyle>(
              value: AppSystemUi.overlayStyle,
              child: StreamingApp(),
            ),
          );
        },
      ),
    );
  }
}
