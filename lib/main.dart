import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'dart:async';
import 'dart:convert';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart'; // Import dotenv
import 'package:flutter_application/features/dashboard/core/dashboard_screen.dart';
import 'package:flutter_application/features/auth/core/login_screen.dart'; // Import new LoginScreen
import 'package:flutter_application/features/auth/core/force_password_change_screen.dart';
import 'package:flutter_application/shared/providers/theme_simple.dart';
import 'package:flutter_application/shared/widgets/orientation_guard.dart';
import 'package:flutter_application/shared/widgets/loading_screen.dart';
import 'package:flutter_application/shared/services/auth_service.dart';
import 'package:flutter_application/shared/services/network_monitor.dart';
import 'package:flutter_application/shared/services/in_app_update_service.dart';

import 'package:flutter_application/shared/services/notification_service.dart';
import 'package:flutter_application/shared/services/local_notification_service.dart';
import 'package:flutter_application/shared/services/dashboard_provider.dart';
import 'package:flutter_application/features/attendance/core/attendance_provider.dart';
import 'package:flutter_application/features/leave/core/leave_provider.dart';
import 'package:flutter_application/features/leave/core/leave_service.dart'; // Import LeaveService
import 'package:flutter_application/shared/services/permission_service.dart'; // Import PermissionService
import 'package:flutter_application/shared/services/chatbot_service.dart'; // Import ChatbotService
import 'package:flutter_application/shared/widgets/chatbot_fab.dart'; // Import ChatbotOverlayManager
import 'package:flutter_application/shared/services/socket_service.dart';
import 'package:flutter_application/features/collaboration/core/chat_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_application/shared/services/context_storage.dart';
import 'package:flutter_application/shared/services/context_service.dart';
import 'package:flutter_application/shared/services/context_lifecycle_observer.dart';
import 'package:flutter_application/shared/widgets/update_gate.dart';

import 'package:flutter_application/shared/utils/error_logger.dart';

@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  // Must re-initialise Firebase in the background isolate
  await Firebase.initializeApp();
  debugPrint('FCM background message received: ${message.messageId}');

  // R6: Handle silent ContextAPI bump in background isolate
  if (message.data['type'] == 'CONTEXT_BUMP') {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('context_dirty_at', DateTime.now().millisecondsSinceEpoch);
      debugPrint('FCM context bump recorded in background isolate: scope=${message.data['scope']} v=${message.data['version']}');
    } catch (e) {
      debugPrint('FCM background error recording dirty flag: $e');
    }
    return; // Silent push - do not display user notification
  }

  // Eagerly initialize local notification settings inside the background isolate
  await LocalNotificationService.initialize();

  // Only display a local notification if the message does not contain a notification payload
  // AND the data payload explicitly provides a non-empty title (indicating a custom data-only notification).
  // This prevents displaying duplicate or empty/meaningless notifications (e.g., "MANO" with no body)
  // when Android background isolates receive notification messages where message.notification is parsed as null.
  if (message.notification == null) {
    final dataTitle = message.data['title'];
    final dataBody = message.data['body'];
    if (dataTitle != null && dataTitle.toString().trim().isNotEmpty) {
      await LocalNotificationService.showNotification(
        title: dataTitle.toString(),
        body: dataBody?.toString() ?? '',
        data: message.data,
      );
    }
  }
}

void main() async {
  Provider.debugCheckInvalidValueType = null;
  WidgetsFlutterBinding.ensureInitialized();
  ErrorLogger.setupGlobalErrorHandling();
  await Firebase.initializeApp();

  // Register background handler BEFORE any other FCM setup
  FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);

  await LocalNotificationService.initialize(
    onNotificationTap: (response) {
      // Foreground / resumed-from-background tap:
      // Navigate to notifications screen via the global navigator key.
      Map<String, dynamic>? data;
      if (response.payload != null) {
        try {
          data = jsonDecode(response.payload!) as Map<String, dynamic>;
        } catch (e) {
          debugPrint('Error parsing notification payload: $e');
        }
      }
      NotificationService.handleNotificationNavigation(data);
    },
  );

  // Load environment variables
  await dotenv.load(fileName: ".env");

  // Forcefully close/hide the navigation button section so app occupies the screen space properly
  forceCloseSystemNavigationBar();

  // Request Permissions on Launch
  final permissionService = PermissionService();
  await permissionService.requestInitialPermissions();

  // Initialize namespaced persistent storage and cache app package info (Stage M1, M2)
  final prefs = await SharedPreferences.getInstance();
  final contextStorage = ContextStorage(prefs);
  await contextStorage.init();
  await AuthService.cachePackageMetadata();

  final authService = AuthService();
  await authService.init();

  final contextService = ContextService(
    storage: contextStorage,
    dioProvider: () => authService.dio,
  );
  authService.setContextHooks(contextService);

  final socketService = SocketService(authService, contextService);

  final lifecycleObserver = ContextLifecycleObserver(
    contextService: contextService,
    socketService: socketService,
  );
  lifecycleObserver.register();

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AuthService>.value(value: authService),
        ChangeNotifierProvider<SocketService>.value(value: socketService),
        ChangeNotifierProvider<NetworkMonitor>.value(value: NetworkMonitor()),
        ChangeNotifierProxyProvider<AuthService, ContextService>(
          create: (_) => contextService,
          update: (_, auth, previous) {
            final cs = previous ?? contextService;
            final user = auth.user;
            if (user != null) {
              cs.onIdentityChanged(int.tryParse(user.id), user.orgId);
            } else {
              cs.onLogout();
            }
            return cs;
          },
        ),
        ChangeNotifierProxyProvider2<AuthService, SocketService, NotificationService>(
          create: (context) => NotificationService(
            context.read<AuthService>(),
            context.read<SocketService>(),
            context.read<ContextService>(),
          ),
          update: (context, auth, socket, previous) {
            final service = previous ??
                NotificationService(
                  auth,
                  socket,
                  context.read<ContextService>(),
                );
            service.updateAuthAndSocket(auth, socket, context.read<ContextService>());
            return service;
          },
        ),
        ChangeNotifierProvider<DashboardProvider>(
          create: (_) => DashboardProvider(authService),
        ),
        ChangeNotifierProxyProvider2<AuthService, ContextService, AttendanceProvider>(
          create: (context) => AttendanceProvider(
            context.read<AuthService>(),
            context.read<ContextService>(),
          ),
          update: (context, auth, cs, previous) =>
              previous ?? AttendanceProvider(auth, cs),
        ),
        ChangeNotifierProxyProvider<AuthService, LeaveProvider>(
          create: (context) => LeaveProvider(context.read<AuthService>()),
          update: (context, auth, previous) => previous ?? LeaveProvider(auth),
        ),
        ProxyProvider<AuthService, LeaveService>(
          update: (_, auth, _) => LeaveService(auth.dio),
        ),
        ChangeNotifierProxyProvider<AuthService, ChatbotService>(
          create: (context) => ChatbotService(context.read<AuthService>()),
          update: (context, auth, previous) =>
              previous ?? ChatbotService(auth),
        ),
        ChangeNotifierProvider<ChatService>(
          create: (context) {
            final chatService = ChatService(context.read<AuthService>().dio);
            chatService.initializeSocketListening(context.read<SocketService>());
            return chatService;
          },
        ),
        Provider<PermissionService>.value(value: permissionService),
      ],
      child: const AttendanceApp(),
    ),
  );
}

const MethodChannel _settingsChannel = MethodChannel('co.mano.attendance/settings');

void forceCloseSystemNavigationBar() {
  SystemChrome.setEnabledSystemUIMode(
    SystemUiMode.manual,
    overlays: [SystemUiOverlay.top],
  );
  try {
    _settingsChannel.invokeMethod('hideNavigationBar');
  } catch (_) {}
}

class AttendanceApp extends StatefulWidget {
  const AttendanceApp({super.key});

  @override
  State<AttendanceApp> createState() => _AttendanceAppState();
}

class _AttendanceAppState extends State<AttendanceApp> with WidgetsBindingObserver {
  Timer? _navBarAutoCloseTimer;
  bool _isNavBarOverlayVisible = false;

  void _scheduleNavBarAutoClose() {
    _navBarAutoCloseTimer?.cancel();
    _navBarAutoCloseTimer = Timer(const Duration(seconds: 5), () {
      forceCloseSystemNavigationBar();
      _isNavBarOverlayVisible = false;
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    forceCloseSystemNavigationBar();

    SystemChrome.setSystemUIChangeCallback((systemOverlaysAreVisible) async {
      _isNavBarOverlayVisible = systemOverlaysAreVisible;
      if (systemOverlaysAreVisible) {
        _scheduleNavBarAutoClose();
      } else {
        _navBarAutoCloseTimer?.cancel();
      }
    });
  }

  @override
  void dispose() {
    _navBarAutoCloseTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      forceCloseSystemNavigationBar();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: themeNotifier,
      builder: (context, currentMode, child) {
        final isDark = currentMode == ThemeMode.dark ||
            (currentMode == ThemeMode.system &&
                MediaQuery.platformBrightnessOf(context) == Brightness.dark);

        SystemChrome.setSystemUIOverlayStyle(
          SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
            statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
            systemNavigationBarColor: Colors.transparent,
            systemNavigationBarDividerColor: Colors.transparent,
            systemNavigationBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
          ),
        );

        return Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (_) {
            // Close the nav section immediately when the user starts using the screen
            if (_isNavBarOverlayVisible || (_navBarAutoCloseTimer != null && _navBarAutoCloseTimer!.isActive)) {
              _navBarAutoCloseTimer?.cancel();
              _isNavBarOverlayVisible = false;
              forceCloseSystemNavigationBar();
            }
          },
          child: MaterialApp(
            navigatorKey: navigatorKey,
            title: 'Admin Dashboard',
            debugShowCheckedModeBanner: false,
            theme: _buildTheme(Brightness.light),
            darkTheme: _buildTheme(Brightness.dark),
            themeMode: currentMode,
            builder: (context, child) {
              return UpdateGate(
                contextService: context.read<ContextService>(),
                child: child ?? const SizedBox.shrink(),
              );
            },
            // Check for existing session or show login
            home: const AuthWrapper(),
          ),
        );
      },
    );
  }

  ThemeData _buildTheme(Brightness brightness) {
    final isDark = brightness == Brightness.dark;
    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      visualDensity: const VisualDensity(horizontal: -1.0, vertical: -1.0),
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      colorScheme: ColorScheme.fromSeed(
        brightness: brightness, // Explicitly match the brightness
        seedColor: isDark ? const Color(0xFF2F81F7) : const Color(0xFF5B60F6),
        primary: isDark ? const Color(0xFF2F81F7) : const Color(0xFF5B60F6),

        surface: isDark ? const Color(0xFF161B22) : const Color(0xFFFFFFFF),
        onSurface: isDark ? const Color(0xFFE6EDF3) : const Color(0xFF0D1117),
        secondary: isDark ? const Color(0xFF8D96A0) : const Color(0xFF64748B),
      ),
      scaffoldBackgroundColor: isDark
          ? const Color(0xFF0D1117)
          : const Color(0xFFF8FAFC),
      fontFamily: GoogleFonts.poppins().fontFamily,
      cardColor: isDark ? const Color(0xFF161B22) : const Color(0xFFFFFFFF),
      cardTheme: CardThemeData(
        color: isDark ? const Color(0xFF161B22) : const Color(0xFFFFFFFF),
        surfaceTintColor: Colors.transparent,
        margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
        shape: RoundedRectangleBorder(
          side: BorderSide(
            color: isDark ? const Color(0xFF30363D) : const Color(0xFFE2E8F0),
            width: 1,
          ),
          borderRadius: BorderRadius.circular(10),
        ),
      ),
      listTileTheme: const ListTileThemeData(
        dense: true,
        visualDensity: VisualDensity(horizontal: -1.0, vertical: -1.0),
        contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      ),
      inputDecorationTheme: const InputDecorationTheme(
        isDense: true,
        contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      ),
      buttonTheme: const ButtonThemeData(
        alignedDropdown: true,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: isDark
            ? const Color(0xFF0D1117)
            : const Color(0xFFFFFFFF),
        surfaceTintColor: Colors.transparent,
      ),
      dividerColor: isDark ? const Color(0xFF30363D) : const Color(0xFFE2E8F0),
      textTheme:
          GoogleFonts.poppinsTextTheme(
            isDark ? ThemeData.dark().textTheme : ThemeData.light().textTheme,
          ).apply(
            bodyColor: isDark
                ? const Color(0xFFE6EDF3)
                : const Color(0xFF0D1117),
            displayColor: isDark
                ? const Color(0xFFE6EDF3)
                : const Color(0xFF0D1117),
          ),
    );
  }
}

class AuthWrapper extends StatefulWidget {
  const AuthWrapper({super.key});

  @override
  State<AuthWrapper> createState() => _AuthWrapperState();
}

class _AuthWrapperState extends State<AuthWrapper> {
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    // Force eager initialization of NotificationService to request FCM permissions and register token at startup
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        Provider.of<NotificationService>(context, listen: false);
        // Check for app updates via Google Play Store
        InAppUpdateService.checkForUpdates(context);
      }
    });
    _checkAuth();
    // Register reconnect callback to reload data when network is restored
    NetworkMonitor().addReconnectCallback(_onNetworkReconnected);
  }

  @override
  void dispose() {
    NetworkMonitor().removeReconnectCallback(_onNetworkReconnected);
    super.dispose();
  }

  /// Called by NetworkMonitor whenever the device regains internet connectivity.
  void _onNetworkReconnected() {
    if (!mounted) return;
    final authService = context.read<AuthService>();
    if (authService.isAuthenticated) {
      // Re-check auth status to ensure token is still valid
      authService.checkAuthStatus();
      // Refresh notifications
      context.read<NotificationService>().fetchNotifications();
      // Refresh chats
      context.read<ChatService>().getRooms();
      // Refresh dashboard data
      context.read<DashboardProvider>().fetchDashboardData(forceRefresh: true);
      // Refresh attendance records & policy & correction counts
      context.read<AttendanceProvider>().fetchRecords(DateTime.now(), forceRefresh: true);
      context.read<AttendanceProvider>().checkMissedPunch();
      context.read<AttendanceProvider>().fetchPendingCorrectionCount(userId: authService.user?.employeeId);
      // Refresh leaves (both personal history and admin pending requests)
      context.read<LeaveProvider>().fetchMyLeaves(forceRefresh: true);
      context.read<LeaveProvider>().fetchPendingRequests(forceRefresh: true);
    }
  }

  Future<void> _checkAuth() async {
    try {
      final authService = Provider.of<AuthService>(context, listen: false);

      // Check auth status (Refresh -> Get User) with safety timeout
      await authService.checkAuthStatus().timeout(
        const Duration(seconds: 8),
        onTimeout: () {
          debugPrint("Auth check timed out after 8s");
          return null;
        },
      );

      // If authenticated, fetch notifications and chats
      if (authService.isAuthenticated && mounted) {
        Provider.of<NotificationService>(
          context,
          listen: false,
        ).fetchNotifications();
        Provider.of<ChatService>(
          context,
          listen: false,
        ).getRooms();
      }
    } catch (e) {
      debugPrint("Error checking auth status: $e");
    } finally {
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const LoadingScreen(message: "Initializing MANO...");
    }

    // Watch for auth changes
    final authService = context.watch<AuthService>();
    final isAuthenticated = authService.isAuthenticated;
    final user = authService.user;

    if (isAuthenticated && user != null) {
      if (user.forcePasswordChange) {
        return const OrientationGuard(
          key: ValueKey('force_password_change'),
          child: ForcePasswordChangeScreen(),
        );
      }
      return const OrientationGuard(
        key: ValueKey('auth_dashboard'),
        child: DashboardScreen(),
      );
    }

    // Ensure no residual chatbot overlay lingers on login screen
    ChatbotOverlayManager.destroyAll();

    // Use the new LoginScreen wrapped in OrientationGuard
    return const OrientationGuard(
      key: ValueKey('auth_login'),
      child: LoginScreen(),
    );
  }
}

// [upd:2026-04-29T17:00:00+05:30]

// [upd:2026-05-08T09:00:00+05:30]
