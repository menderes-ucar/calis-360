/// Uygulama içi yasal bağlantılar.
///
/// App Store (Guideline 3.1.2) ve Google Play, abonelik ekranında Gizlilik
/// Politikası ve Kullanım Koşulları bağlantılarını ister.
class AppLegalLinks {
  const AppLegalLinks._();

  /// Apple'ın standart lisans sözleşmesi (kendi EULA'n yoksa geçerlidir).
  static const String termsOfUseUrl =
      'https://www.apple.com/legal/internet-services/itunes/dev/stdeula/';

  /// YAYINDAN ÖNCE DOLDUR: yayımlanmış Gizlilik Politikası adresin.
  /// Boş bırakılırsa ekranda bağlantı gösterilmez; mağaza incelemesinde
  /// reddedilme riski vardır.
  static const String privacyPolicyUrl =
      'https://docs.google.com/document/d/1N_Mz_cK7JWA4FYP8h5gAgYZn0-DkJZMYZsWQbm6Y62c/preview';

  static const String appleManageSubscriptionsUrl =
      'https://apps.apple.com/account/subscriptions';

  static const String googleManageSubscriptionsUrl =
      'https://play.google.com/store/account/subscriptions';
}
