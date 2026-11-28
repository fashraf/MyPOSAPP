/// The few sentences the app itself shows — the offline page, the admin PIN
/// and the setup screen — in both languages.
///
/// Arabic first, as in the web app (POSFO src/device/strings.ts). Everything
/// else the cashier sees is the web app, which carries its own strings.
class ShellStrings {
  const ShellStrings._(this.lang);

  final String lang;

  static ShellStrings of(String lang) =>
      ShellStrings._(lang == 'en' ? 'en' : 'ar');

  bool get rtl => lang == 'ar';

  String _t(String ar, String en) => lang == 'ar' ? ar : en;

  String get offlineTitle =>
      _t('تعذّر الوصول إلى نقطة البيع', 'Cannot reach the POS');
  String get offlineBody => _t(
    'تحقّق من اتصال هذا الجهاز بالإنترنت، ثم أعد المحاولة. الطلبات المحفوظة على الجهاز لن تضيع.',
    'Check the internet connection on this device, then try again. Orders saved on this device are kept.',
  );
  String get tryAgain => _t('إعادة المحاولة', 'Try again');
  String get adminHint => _t(
    'للمسؤول: اضغط مطولًا على الأيقونة لتغيير الخادم.',
    'Admin: long-press the icon to change the server.',
  );

  String get pinTitle => _t('رمز المسؤول', 'Admin PIN');
  String get pinBody => _t(
    'أدخل رمز المسؤول لتغيير خادم نقطة البيع.',
    'Enter the admin PIN to change the POS server.',
  );
  String get pinWrong => _t('الرمز غير صحيح.', 'That PIN is not correct.');
  String get cancel => _t('إلغاء', 'Cancel');
  String get confirm => _t('تأكيد', 'Confirm');
  String get changeServer => _t('تغيير الخادم', 'Change server');

  String get setupBody => _t(
    'أدخل عنوان خادم نقطة البيع. يلزم ذلك مرة واحدة فقط على هذا الجهاز.',
    'Enter the address of your POS server. You only need to do this once on this device.',
  );
  String get serverAddress => _t('عنوان الخادم', 'Server address');
  String get newPin => _t('رمز المسؤول (اختياري)', 'Admin PIN (optional)');
  String get newPinHint => _t(
    'يحمي «تغيير الخادم». اتركه فارغًا للإبقاء على الرمز الحالي.',
    'Protects "Change server". Leave blank to keep the current PIN.',
  );
  String get connect => _t('اتصال', 'Connect');
  String get checking => _t('جارٍ التحقق…', 'Checking…');
  String get badAddress => _t(
    'أدخل عنوان نقطة البيع، مثل https://pos.example.com',
    'Enter the address of your POS, for example https://pos.example.com',
  );
  String get pinTooShort => _t(
    'يجب أن يتكون الرمز من 4 أرقام على الأقل.',
    'The PIN must be at least 4 digits.',
  );
}
