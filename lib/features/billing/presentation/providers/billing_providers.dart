import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:in_app_purchase/in_app_purchase.dart';

import '../../../../core/firebase/firebase_providers.dart';
import '../../data/billing_repository.dart';
import '../../domain/billing_models.dart';

const bool storePurchasesEnabled = true;

final inAppPurchaseProvider = Provider<InAppPurchase>((ref) {
  return InAppPurchase.instance;
});

final billingRepositoryProvider = Provider<BillingRepository>((ref) {
  return BillingRepository(
    functions: ref.watch(firebaseFunctionsProvider),
    store: ref.watch(inAppPurchaseProvider),
  );
});

class BillingState {
  const BillingState({
    this.loading = false,
    this.storeAvailable = false,
    this.catalog,
    this.status,
    this.products = const <BillingStoreProduct>[],
    this.pendingPurchases = const <BillingPurchaseSnapshot>[],
    this.message,
    this.error,
  });

  final bool loading;
  final bool storeAvailable;
  final BillingCatalog? catalog;
  final BillingStatus? status;
  final List<BillingStoreProduct> products;
  final List<BillingPurchaseSnapshot> pendingPurchases;
  final String? message;
  final String? error;

  BillingState copyWith({
    bool? loading,
    bool? storeAvailable,
    BillingCatalog? catalog,
    BillingStatus? status,
    List<BillingStoreProduct>? products,
    List<BillingPurchaseSnapshot>? pendingPurchases,
    String? message,
    String? error,
    bool clearMessage = false,
    bool clearError = false,
  }) {
    return BillingState(
      loading: loading ?? this.loading,
      storeAvailable: storeAvailable ?? this.storeAvailable,
      catalog: catalog ?? this.catalog,
      status: status ?? this.status,
      products: products ?? this.products,
      pendingPurchases: pendingPurchases ?? this.pendingPurchases,
      message: clearMessage ? null : (message ?? this.message),
      error: clearError ? null : (error ?? this.error),
    );
  }
}

final billingControllerProvider =
StateNotifierProvider<BillingController, BillingState>((ref) {
  final auth = ref.watch(firebaseAuthProvider);
  final controller = BillingController(
    ref.watch(billingRepositoryProvider),
    currentUid: () => auth.currentUser?.uid,
  );

  ref.onDispose(controller.dispose);

  return controller;
});

class BillingController extends StateNotifier<BillingState> {
  BillingController(
      this._repository, {
        required String? Function() currentUid,
      }) : _currentUid = currentUid,
        super(const BillingState()) {
    _purchaseSubscription = _repository.purchaseStream.listen(
      _handlePurchaseUpdates,
      onError: (Object error, StackTrace stackTrace) {
        state = state.copyWith(
          error: 'Mağaza satın alma güncellemesi alınamadı: $error',
          clearMessage: true,
        );
      },
    );
  }

  final BillingRepository _repository;
  final String? Function() _currentUid;

  // Oturum açılmadan gelen satın alma güncellemeleri (örn. uygulama açılışında
  // StoreKit'in yenileme teslimi) kullanıcı girişinden sonra işlenir.
  final List<PurchaseDetails> _deferredPurchases = <PurchaseDetails>[];

  // Android açılış senkronu sırasında "zaten doğrulanmış" bildirimleri gizlenir.
  DateTime? _silentUntil;
  bool _autoSyncDone = false;

  bool get _isSilent {
    final until = _silentUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  StreamSubscription<List<PurchaseDetails>>? _purchaseSubscription;

  final Set<String> _processingPurchases = <String>{};

  Future<void> initialize() async {
    if (state.loading) return;

    state = state.copyWith(loading: true, clearError: true, clearMessage: true);

    try {
      final catalog = await _repository.getCatalog();

      final status = await _repository.getMyStatus();

      final storeAvailable = await _repository.isStoreAvailable();

      // Mağaza ürünleri alınamasa bile üyelik ve kredi bilgisi korunur.
      var products = const <BillingStoreProduct>[];
      String? storeError;
      if (storeAvailable) {
        try {
          products = await _repository.loadStoreProducts(catalog);
        } catch (error) {
          debugPrint('[BILLING] Store products failed: $error');
          storeError =
          'Mağaza paketleri şu anda yüklenemiyor. Lütfen tekrar dene.';
        }
      }

      state = state.copyWith(
        loading: false,
        catalog: catalog,
        status: status,
        storeAvailable: storeAvailable,
        products: products,
        error: storeError,
        clearError: storeError == null,
      );

      _flushDeferredPurchases();
      unawaited(_autoSyncAndroidSubscription(storeAvailable));
    } catch (error) {
      state = state.copyWith(
        loading: false,
        error: 'Ödeme bilgileri yüklenemedi: $error',
      );
    }
  }

  void _flushDeferredPurchases() {
    if (_deferredPurchases.isEmpty || _currentUid() == null) return;
    final pending = List<PurchaseDetails>.of(_deferredPurchases);
    _deferredPurchases.clear();
    for (final purchase in pending) {
      unawaited(_processPurchase(purchase));
    }
  }

  /// Android'de abonelik yenilemeleri mağazadan otomatik teslim edilmez.
  /// Oturum başına bir kez sessizce sahip olunan satın almaları sorgulayıp
  /// sunucuya doğrulatır; böylece yenilenen abonelik süresi güncellenir.
  Future<void> _autoSyncAndroidSubscription(bool storeAvailable) async {
    if (_autoSyncDone || !storeAvailable) return;
    if (_repository.platformKey != 'android') return;
    if (_currentUid() == null) return;
    _autoSyncDone = true;

    _silentUntil = DateTime.now().add(const Duration(seconds: 30));
    try {
      await _repository.restorePurchases();
    } catch (error) {
      debugPrint('[BILLING] Silent Android sync failed: $error');
    }
  }

  Future<void> refreshStatus() async {
    try {
      final status = await _repository.getMyStatus();

      state = state.copyWith(status: status, clearError: true);
    } catch (error) {
      state = state.copyWith(error: 'Üyelik durumu yenilenemedi: $error');
    }
  }

  Future<void> restorePurchases() async {
    if (!state.storeAvailable) {
      state = state.copyWith(
        error: 'Mağaza bağlantısı şu anda kullanılamıyor.',
      );
      return;
    }

    try {
      await _repository.restorePurchases();

      state = state.copyWith(
        message: 'Satın alma kayıtları kontrol ediliyor.',
        clearError: true,
      );
    } catch (error) {
      state = state.copyWith(error: 'Satın almalar geri yüklenemedi: $error');
    }
  }

  Future<void> buy(BillingStoreProduct item) async {
    if (!storePurchasesEnabled) {
      return;
    }

    if (!state.storeAvailable) {
      state = state.copyWith(
        error: 'Mağaza bağlantısı şu anda kullanılamıyor.',
        clearMessage: true,
      );
      return;
    }

    try {
      state = state.copyWith(clearError: true, clearMessage: true);

      final started = await _repository.startPurchase(
        item,
        accountId: _currentUid(),
      );

      if (!started) {
        state = state.copyWith(error: 'Satın alma akışı başlatılamadı.');
      }
    } catch (error) {
      state = state.copyWith(error: 'Satın alma başlatılamadı: $error');
    }
  }

  void clearFeedback() {
    state = state.copyWith(clearMessage: true, clearError: true);
  }

  void _handlePurchaseUpdates(List<PurchaseDetails> purchases) {
    final snapshots = purchases
        .map(
          (purchase) => BillingPurchaseSnapshot(
        productId: purchase.productID,
        status: purchase.status,
        pendingCompletePurchase: purchase.pendingCompletePurchase,
        purchaseId: purchase.purchaseID,
        errorMessage: purchase.error?.message,
      ),
    )
        .toList(growable: false);

    state = state.copyWith(pendingPurchases: snapshots);

    for (final purchase in purchases) {
      if (_currentUid() == null &&
          (purchase.status == PurchaseStatus.purchased ||
              purchase.status == PurchaseStatus.restored)) {
        _deferredPurchases.add(purchase);
        continue;
      }
      unawaited(_processPurchase(purchase));
    }
  }

  Future<void> _finishIfPending(PurchaseDetails purchase) async {
    if (!purchase.pendingCompletePurchase) return;
    try {
      await _repository.completePurchase(purchase);
    } catch (error) {
      debugPrint('[BILLING] completePurchase failed: $error');
    }
  }

  Future<void> _processPurchase(PurchaseDetails purchase) async {
    switch (purchase.status) {
      case PurchaseStatus.pending:
        if (_isSilent && purchase.status == PurchaseStatus.pending) return;
        state = state.copyWith(
          message: 'Satın alma mağaza tarafından işleniyor.',
          clearError: true,
        );
        return;

      case PurchaseStatus.error:
      // Başarısız StoreKit işlemleri kapatılmazsa kuyrukta kalır.
        await _finishIfPending(purchase);
        state = state.copyWith(
          error:
          purchase.error?.message ??
              'Satın alma sırasında bir hata oluştu.',
          clearMessage: true,
        );
        return;

      case PurchaseStatus.canceled:
        await _finishIfPending(purchase);
        state = state.copyWith(
          message: 'Satın alma iptal edildi.',
          clearError: true,
        );
        return;

      case PurchaseStatus.purchased:
      case PurchaseStatus.restored:
        await _verifyAndCompletePurchase(purchase);
        return;
    }
  }

  Future<void> _verifyAndCompletePurchase(PurchaseDetails purchase) async {
    final silent = _isSilent && purchase.status == PurchaseStatus.restored;
    final isApple = defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS;

    String verificationId;
    if (isApple) {
      // On Apple platforms purchaseID is the StoreKit transaction identifier.
      // Do not send Apple's signed verification payload as a Google purchase token.
      verificationId = (purchase.purchaseID ?? '').trim();
      if (verificationId.isEmpty) {
        state = state.copyWith(
          error: 'App Store transaction kimliği alınamadı.',
          clearMessage: true,
        );
        return;
      }
    } else {
      verificationId = purchase.verificationData.serverVerificationData.trim();
      if (verificationId.isEmpty) {
        state = state.copyWith(
          error: 'Satın alma doğrulama bilgisi alınamadı.',
          clearMessage: true,
        );
        return;
      }
    }

    final processingKey = '${purchase.productID}:$verificationId';

    if (!_processingPurchases.add(processingKey)) {
      return;
    }

    try {
      if (!silent) {
        state = state.copyWith(
          message: 'Satın alma güvenli şekilde doğrulanıyor...',
          clearError: true,
        );
      }

      final result = isApple
          ? await _repository.verifyApplePurchase(
        storeProductId: purchase.productID,
        transactionId: verificationId,
      )
          : await _repository.verifyGooglePlayPurchase(
        storeProductId: purchase.productID,
        purchaseToken: verificationId,
      );

      final ok = result['ok'] == true;
      final fulfilled = result['fulfilled'] == true;
      final replay = result['replay'] == true;

      // Backend'in güncel başarılı cevabı `ok: true` döndürüyor.
      // Eski sürümlerle uyumluluk için `fulfilled` alanını da kabul ediyoruz.
      if (!ok && !fulfilled && !replay) {
        throw StateError('Sunucu satın almayı onaylamadı.');
      }

      // Backend başarılı olduktan sonra satın alma artık başarısız sayılmamalı.
      // Dönen güncel bakiyeyi ekrana hemen yansıt.
      final subscriptionResult = result['subscription'];
      final subscriptionActive = subscriptionResult is Map
          ? subscriptionResult['active'] == true
          : true;
      final successMessage = (silent && replay)
          ? null
          : _successMessage(
        purchase.productID,
        replay: replay,
        subscriptionActive: subscriptionActive,
      );

      final returnedBalance = (result['creditBalance'] as num?)?.toInt();
      final currentStatus = state.status;
      if (returnedBalance != null && currentStatus != null) {
        state = state.copyWith(
          status: BillingStatus(
            creditBalance: returnedBalance,
            subscription: currentStatus.subscription,
          ),
          message: successMessage,
          clearError: true,
        );
      } else {
        state = state.copyWith(
          message: successMessage,
          clearError: true,
        );
      }

      // Mağaza completion, backend fulfillment'tan ayrıdır.
      // Burada oluşan hata kullanıcıya "satın alma başarısız" gösterilmemeli.
      if (purchase.pendingCompletePurchase) {
        try {
          await _repository.completePurchase(purchase);
        } catch (error) {
          debugPrint(
            '[BILLING] Purchase fulfilled by backend but completePurchase '
                'failed: $error',
          );
        }
      }

      // Sunucudan son durumu çek. Geçici refresh hatası başarılı satın almayı
      // hata durumuna çevirmesin.
      try {
        final refreshedStatus = await _repository.getMyStatus();
        state = state.copyWith(
          status: refreshedStatus,
          message: successMessage,
          clearError: true,
        );
      } catch (error) {
        debugPrint(
          '[BILLING] Purchase fulfilled but billing status refresh failed: '
              '$error',
        );
      }
    } catch (error) {
      if (!silent) {
        state = state.copyWith(
          error: 'Satın alma doğrulanamadı: $error',
          clearMessage: true,
        );
      } else {
        debugPrint('[BILLING] Silent sync verification failed: $error');
      }
    } finally {
      _processingPurchases.remove(processingKey);
    }
  }

  String _successMessage(
      String storeProductId, {
        required bool replay,
        bool subscriptionActive = true,
      }) {
    final catalog = state.catalog;

    BillingCatalogProduct? product;

    if (catalog != null) {
      for (final item in catalog.products) {
        if (item.storeProductIdFor(_repository.platformKey) == storeProductId) {
          product = item;
          break;
        }
      }
    }

    if (replay) {
      return 'Satın alma daha önce doğrulanmış. Hesap bilgileri yenilendi.';
    }

    if (product?.type == BillingProductType.credits) {
      return '${product?.credits ?? 0} AI kredisi hesabına eklendi.';
    }

    if (product?.type == BillingProductType.subscription) {
      return subscriptionActive
          ? 'Premium üyeliğin etkinleştirildi.'
          : 'Bu abonelik süresi dolmuş; Premium etkinleştirilmedi.';
    }

    return 'Satın alma başarıyla doğrulandı.';
  }

  @override
  void dispose() {
    _purchaseSubscription?.cancel();
    super.dispose();
  }
}