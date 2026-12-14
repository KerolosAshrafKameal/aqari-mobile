import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;

import '../config/aqari_ai_config.dart';
import '../state/aqari_app_state.dart';
import 'aqari_supabase_service.dart';

class AqariChatMessage {
  final bool isUser;
  final String text;
  final DateTime timestamp;
  final bool isError;

  const AqariChatMessage({
    required this.isUser,
    required this.text,
    required this.timestamp,
    this.isError = false,
  });
}

class AqariAiChatService {
  AqariAiChatService._();
  static final AqariAiChatService instance = AqariAiChatService._();

  String? _cachedKnowledge;

  /// Loads and caches all registered knowledge/database asset files.
  Future<String> loadKnowledgeBase() async {
    if (_cachedKnowledge != null) return _cachedKnowledge!;
    final buffer = StringBuffer();
    for (final file in AqariAiConfig.knowledgeFiles) {
      try {
        final content = await rootBundle.loadString(file.assetPath);
        buffer.writeln('### FILE: ${file.fileName} ###');
        buffer.writeln(file.description);
        buffer.writeln(content.trim());
        buffer.writeln();
      } catch (_) {
        // Optional user-added file missing or unreadable; skip cleanly.
      }
    }
    _cachedKnowledge = buffer.toString().trim();
    return _cachedKnowledge!;
  }

  /// Clears cached knowledge content (useful if knowledge files are reloaded).
  void clearKnowledgeCache() {
    _cachedKnowledge = null;
  }

  /// Builds a live snapshot of sales listings & this user's own DB records.
  String buildLiveDatabaseContext() {
    final st = AqariAppState.instance;
    final supa = AqariSupabaseService.instance;
    final buf = StringBuffer();

    buf.writeln('=== CURRENT USER DATABASE RECORD ===');
    buf.writeln('Signed In: ${supa.isSignedIn}');
    buf.writeln('DB User ID: ${st.currentDbUserId ?? supa.currentUserId ?? 'Guest/Preview'}');
    buf.writeln('Full Name: ${st.currentUserName}');
    buf.writeln('Email: ${st.currentUserEmail.isNotEmpty ? st.currentUserEmail : 'Not signed in'}');
    buf.writeln('Phone: ${st.currentUserPhone.isNotEmpty ? st.currentUserPhone : 'Not recorded'}');
    buf.writeln('Locked Role: ${st.lockedRole ?? 'Not locked yet'}');
    buf.writeln('Preferred Locale: ${st.locale}');
    buf.writeln();

    buf.writeln('=== SALES CATALOG & UNITS IN DATABASE (${st.publishedUnits.length} Published) ===');
    for (final u in st.publishedUnits) {
      buf.writeln(
        '- Unit #${u.unitId} | "${u.title}" / "${u.titleAr}" | Type: ${u.unitType} | Purpose: ${u.purpose} '
        '| Location: ${u.district}, ${u.city}, ${u.governorate} | Area: ${u.areaSqm.round()} sqm '
        '| Beds: ${u.bedrooms}, Baths: ${u.bathrooms} | Finishing: ${u.finishing} | Handover: ${u.handoverLabel} '
        '| Listed Price: ${u.formattedPriceEgp} EGP | Down Payment: ${u.downPayment.round()} EGP '
        '| Monthly Installment: ${u.monthlyInstallment.round()} EGP (${u.durationMonths} months) '
        '| Seller/Developer: ${u.developerName} (${u.sellerType})',
      );
    }
    buf.writeln();

    buf.writeln('=== USER FAVORITE UNITS (${st.favoriteUnitIds.length}) ===');
    if (st.favoriteUnitIds.isEmpty) {
      buf.writeln('- None');
    } else {
      for (final fid in st.favoriteUnitIds) {
        final match = st.allUnits.where((u) => u.unitId == fid).toList();
        buf.writeln(
          match.isNotEmpty
              ? '- Unit #$fid: ${match.first.title} (${match.first.formattedPriceEgp} EGP)'
              : '- Unit #$fid',
        );
      }
    }
    buf.writeln();

    buf.writeln('=== USER VIEWING REQUESTS (${st.viewingRequests.length}) ===');
    if (st.viewingRequests.isEmpty) {
      buf.writeln('- None');
    } else {
      for (final v in st.viewingRequests) {
        buf.writeln(
          '- Viewing #VR-${v.viewingId} | Unit #${v.unitId} (${v.unitTitle}) '
          '| Date: ${v.preferredDate} | Slot: ${v.preferredSlot} | Status: ${v.status}',
        );
      }
    }
    buf.writeln();

    buf.writeln('=== USER PURCHASE REQUESTS & TRANSACTIONS (${st.purchaseRequests.length}) ===');
    if (st.purchaseRequests.isEmpty) {
      buf.writeln('- None');
    } else {
      for (final p in st.purchaseRequests) {
        buf.writeln(
          '- Purchase Request #PR-${p.requestId} | Unit #${p.unitId} (${p.unitTitle}) '
          '| Seller Capacity: ${p.sellerCapacity} | Listed Price: ${p.listedPrice.round()} EGP '
          '| Buyer Fee (${p.buyerRate}%): ${p.buyerCommissionAmount.round()} EGP '
          '| Buyer Total: ${p.buyerTotal.round()} EGP | Status: ${p.status} '
          '| Transfer Ref: ${p.transferRef ?? 'Not submitted'}',
        );
      }
    }
    buf.writeln();

    buf.writeln('=== USER OWNED PROPERTY LISTINGS (${st.ownerUnits.length}) ===');
    for (final o in st.ownerUnits) {
      buf.writeln(
        '- Unit #${o.unitId} | "${o.title}" | Status: ${o.status} | Price: ${o.formattedPriceEgp} EGP',
      );
    }
    buf.writeln();

    buf.writeln('=== USER NOTIFICATIONS (${st.notifications.length}, Unread: ${st.unreadNotificationsCount}) ===');
    for (final n in st.notifications.take(5)) {
      buf.writeln('- [${n.isRead ? 'Read' : 'Unread'}] ${n.title}: ${n.body}');
    }
    return buf.toString().trim();
  }

  /// Sends conversation history to OpenRouter strictly grounded in live DB & knowledge files.
  Future<String> sendMessage({
    required List<AqariChatMessage> history,
    required String userMessage,
    required bool isArabic,
  }) async {
    // Refresh live Supabase catalog & user rows before composing prompt.
    try {
      await AqariSupabaseService.instance
          .loadCatalogAndUserData()
          .timeout(const Duration(seconds: 6));
    } catch (_) {}

    final knowledge = await loadKnowledgeBase();
    final liveDbContext = buildLiveDatabaseContext();
    final systemPrompt = AqariAiConfig.buildSystemPrompt(
      loadedKnowledgeContent: knowledge,
      liveDatabaseContext: liveDbContext,
      isArabic: isArabic,
    );

    final messages = <Map<String, String>>[
      {'role': 'system', 'content': systemPrompt},
      for (final msg in history.where((m) => !m.isError))
        {
          'role': msg.isUser ? 'user' : 'assistant',
          'content': msg.text,
        },
      {'role': 'user', 'content': userMessage},
    ];

    final payload = jsonEncode({
      'model': AqariAiConfig.openRouterModel,
      'messages': messages,
      'temperature': AqariAiConfig.openRouterTemperature,
      'max_tokens': AqariAiConfig.openRouterMaxTokens,
    });

    final uri = Uri.parse(AqariAiConfig.openRouterBaseUrl);
    final headers = <String, String>{
      'Content-Type': 'application/json; charset=utf-8',
      'Authorization': 'Bearer ${AqariAiConfig.openRouterApiKey}',
      if (!kIsWeb) 'HTTP-Referer': 'https://aqari.app',
      if (!kIsWeb) 'X-Title': 'AQARI Real Estate Assistant',
    };

    final res = await http
        .post(uri, headers: headers, body: payload)
        .timeout(const Duration(seconds: 45));
    final body = utf8.decode(res.bodyBytes);

    if (res.statusCode < 200 || res.statusCode >= 300) {
      String errDetail = 'HTTP ${res.statusCode}';
      try {
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        final errObj = decoded['error'];
        if (errObj is Map && errObj['message'] != null) {
          errDetail = errObj['message'].toString();
        }
      } catch (_) {}
      throw Exception(errDetail);
    }

    try {
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      final choices = decoded['choices'];
      if (choices is List && choices.isNotEmpty) {
        final msg = choices.first['message'];
        if (msg is Map && msg['content'] != null) {
          final reply = sanitizePlainTextResponse(msg['content'].toString());
          if (reply.isNotEmpty) return reply;
        }
      }
    } catch (_) {}
    throw Exception('Empty OpenRouter content');
  }

  /// Sends conversation history to OpenRouter strictly grounded in live DB & knowledge files.
  /// Automatically serves a live-database Egyptian-colloquial/MSA/EN grounded response
  /// if OpenRouter returns a network/CORS/rate-limit error so chat never crashes.
  Future<String> sendMessageWithFallback({
    required List<AqariChatMessage> history,
    required String userMessage,
    required bool isArabic,
  }) async {
    try {
      return await sendMessage(
        history: history,
        userMessage: userMessage,
        isArabic: isArabic,
      );
    } catch (_) {
      return _buildLocalDbFallbackReply(
        userMessage: userMessage,
        isArabic: isArabic,
      );
    }
  }

  String _buildLocalDbFallbackReply({
    required String userMessage,
    required bool isArabic,
  }) {
    final st = AqariAppState.instance;
    final hasArabicChars = RegExp(r'[\u0600-\u06FF]').hasMatch(userMessage);
    final replyAr = hasArabicChars || isArabic;
    final norm = AqariAppState.normalizeArabic(userMessage);

    final offTopicHints = [
      'weather', 'طقس', 'جو', 'football', 'كورة', 'ماتش', 'recipe', 'طبخ',
      'اكلات', 'movie', 'فيلم', 'song', 'اغنية', 'code', 'برمجة', 'python',
    ];
    final aqariHints = [
      'aqari', 'عقار', 'عقاري', 'شقة', 'شقه', 'فيلا', 'فيل', 'بنتهاوس',
      'تاون', 'دوبلكس', 'شاليه', 'متر', 'غرف', 'سعر', 'اسعار', 'بكام',
      'كم', 'مقدم', 'قسط', 'تقسيط', 'كاش', 'ميفيدا', 'زايد', 'اكتوبر',
      'تجمع', 'عاصمة', 'عاصمه', 'مراسي', 'ساحل', 'جونة', 'جونه', 'معادي',
      'معاينة', 'حجز', 'طلب', 'مفضلة', 'محفظة', 'عقارات', 'بحث', 'بيانات',
      'unit', 'villa', 'apartment', 'penthouse', 'townhouse', 'chalet',
      'price', 'cairo', 'zayed', 'october', 'capital', 'coast', 'viewing',
      'purchase', 'favorite', 'portfolio', 'listing', 'developer', 'payment',
      'مرحبا', 'اهلا', 'السلام', 'hello', 'hi', 'help', 'مساعدة',
    ];

    if (offTopicHints.any(norm.contains) && !aqariHints.any(norm.contains)) {
      return replyAr
          ? 'أنا مساعد عقاري المتخصص حصرياً في منصة عقاري والعقارات المصرية، ولا يمكنني المساعدة في موضوعات خارج المنصة. اسألني عن العقارات المتاحة أو الأسعار أو طلبات المعاينة والشراء الخاصة بحسابك.'
          : 'I am exclusively the AQARI real estate assistant and can only help with AQARI properties, pricing, payment plans, and your account requests.';
    }

    if (norm.contains('حجز') ||
        norm.contains('معاينة') ||
        norm.contains('معاينه') ||
        norm.contains('viewing')) {
      if (st.viewingRequests.isEmpty) {
        return replyAr
            ? 'لا توجد طلبات معاينة مسجلة حالياً على حسابك. يمكنك فتح أي عقار والضغط على احجز طلب معاينة لاختيار ميعاد متاح، وسيقوم الأدمن بمراجعته.'
            : 'You currently have no viewing requests recorded in your account. Open any property and tap Book Viewing Request to reserve an available slot for admin approval.';
      }
      final lines = st.viewingRequests.take(5).map(
        (v) => replyAr
            ? '• طلب #VR-${v.viewingId}: ${v.unitTitle} (${v.preferredDate} - ${v.preferredSlot}) - الحالة: ${v.status}'
            : '• Request #VR-${v.viewingId}: ${v.unitTitle} (${v.preferredDate} - ${v.preferredSlot}) - Status: ${v.status}',
      );
      return '${replyAr ? 'طلبات المعاينة المسجلة في حسابك:\n\n' : 'Your registered viewing requests:\n\n'}${lines.join('\n')}';
    }

    if (norm.contains('شراء') ||
        norm.contains('تحويل') ||
        norm.contains('purchase') ||
        norm.contains('payment') ||
        norm.contains('حالة الطلب')) {
      if (st.purchaseRequests.isEmpty) {
        return replyAr
            ? 'لا توجد طلبات شراء مسجلة حالياً في قاعدة البيانات لحسابك.'
            : 'There are currently no purchase requests recorded for your account.';
      }
      final lines = st.purchaseRequests.take(5).map(
        (p) => replyAr
            ? '• طلب #PR-${p.requestId}: ${p.unitTitle} | السعر: ${p.listedPrice.round()} جنيه | الحالة: ${p.status}'
            : '• Request #PR-${p.requestId}: ${p.unitTitle} | Price: ${p.listedPrice.round()} EGP | Status: ${p.status}',
      );
      return '${replyAr ? 'طلبات الشراء الخاصة بك في قاعدة البيانات:\n\n' : 'Your database purchase requests:\n\n'}${lines.join('\n')}';
    }

    final matches = st.filterUnits(queryOverride: userMessage);
    final list = matches.isNotEmpty ? matches : st.publishedUnits;
    if (list.isEmpty) {
      return replyAr
          ? 'لا توجد عقارات متاحة مطابقة حالياً في قاعدة البيانات المعتمدة.'
          : 'No matching verified properties are currently available in the database.';
    }

    final top = list.take(3).toList();
    final formatted = <String>[];
    for (var i = 0; i < top.length; i++) {
      final u = top[i];
      if (replyAr) {
        formatted.add(
          '${i + 1}. اسم العقار: ${u.localizedTitle}\n'
          'الموقع: ${u.district}، ${u.city}، ${u.governorate}\n'
          'السعر: ${u.formattedPriceEgp} جنيه\n'
          'المساحة: ${u.areaSqm.round()} متر مربع\n'
          'عدد الغرف: ${u.bedrooms}\n'
          'عدد الحمامات: ${u.bathrooms}\n'
          'المطور العقاري: ${u.developerName}\n'
          'حالة التسليم: ${u.handoverLabel}\n'
          'نظام السداد: ${u.monthlyInstallment > 0 ? 'مقدم ${(u.downPayment / 1000000).toStringAsFixed(2)} مليون جنيه وتقسيط ${u.durationMonths} شهر' : 'كاش'}',
        );
      } else {
        formatted.add(
          '${i + 1}. Property: ${u.title}\n'
          'Location: ${u.district}, ${u.city}, ${u.governorate}\n'
          'Price: ${u.formattedPriceEgp} EGP\n'
          'Area: ${u.areaSqm.round()} m²\n'
          'Bedrooms: ${u.bedrooms} | Bathrooms: ${u.bathrooms}\n'
          'Developer: ${u.developerName}\n'
          'Handover: ${u.handoverLabel}\n'
          'Payment Plan: ${u.monthlyInstallment > 0 ? '${(u.downPayment / 1000000).toStringAsFixed(2)}M EGP down + ${u.durationMonths} months' : 'Full Cash'}',
        );
      }
    }
    return sanitizePlainTextResponse(formatted.join('\n\n'));
  }

  /// Strips any raw Markdown formatting (**bold**, *italic*, * bullets,
  /// headings, horizontal rules, or pipe/ASCII tables) so responses stay pure plain text.
  static String sanitizePlainTextResponse(String raw) {
    final normalizedLines = <String>[];
    for (final originalLine in raw.replaceAll('\r\n', '\n').split('\n')) {
      var line = originalLine.trimRight();

      // Remove horizontal separators like ---, ___, ===, ***
      if (RegExp(r'^\s*[-_=*]{3,}\s*$').hasMatch(line)) {
        continue;
      }
      // Remove markdown table separator rows like |---|---| or |:---:|
      if (RegExp(r'^\s*\|?[\s:\-|\+]+\|\s*$').hasMatch(line)) {
        continue;
      }

      // Convert pipe-table rows cleanly into readable space/comma text
      if (line.contains('|')) {
        final cells = line
            .split('|')
            .map((c) => c.trim())
            .where((c) => c.isNotEmpty)
            .toList();
        line = cells.join(' • ');
      }

      // Strip leading Markdown heading hashes (#, ##, ###)
      line = line.replaceFirst(RegExp(r'^\s*#{1,6}\s+'), '');

      // Convert leading asterisk bullets (* item) to clean bullet (• item)
      line = line.replaceFirst(RegExp(r'^\s*\*\s+'), '• ');

      // Strip bold/italic/code/underscore formatting wrappers & stray asterisks
      line = line.replaceAll('**', '');
      line = line.replaceAll('__', '');
      line = line.replaceAll('`', '');
      line = line.replaceAll('*', '');

      normalizedLines.add(line);
    }

    return normalizedLines
        .join('\n')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
  }
}
