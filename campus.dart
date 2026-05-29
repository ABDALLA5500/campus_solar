import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:provider/provider.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_localizations/flutter_localizations.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  
  try {
    await Firebase.initializeApp();
  } catch (e) {
    debugPrint("Firebase başlatma hatası: $e");
  }

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => UserProvider()),
        ChangeNotifierProvider(create: (_) => ChargingProvider()),
      ],
      child: const CampusSolarChargeApp(),
    ),
  );
}

// ==========================================
// MERNİS DOĞRULAMA SERVİSİ (SOAP XML)
// ==========================================
class MernisService {
  static String toMernisUpperCase(String text) {
    return text
        .trim()
        .replaceAll('i', 'İ')
        .replaceAll('ı', 'I')
        .replaceAll('ş', 'Ş')
        .replaceAll('ç', 'Ç')
        .replaceAll('ğ', 'Ğ')
        .replaceAll('ü', 'Ü')
        .replaceAll('ö', 'Ö')
        .toUpperCase();
  }

  static Future<bool> dogrula({
    required String identityNo,
    required String ad,
    required String soyad,
    required String dogumYili,
  }) async {
    final temizId = identityNo.trim();
    if (temizId.length != 11 || int.tryParse(temizId) == null) return false;
    
    final url = Uri.parse("https://tckimlik.nvi.gov.tr/Service/KPSPublic.asmx");
    String soapEnvelope = "";
    String soapAction = "";

    final mernisAd = toMernisUpperCase(ad);
    final mernisSoyad = toMernisUpperCase(soyad);
    final mernisYil = dogumYili.trim();

    if (temizId.startsWith('9')) {
      soapAction = "http://tckimlik.nvi.gov.tr/WS/YabanciKimlikNoDogrula";
      soapEnvelope = '''<?xml version="1.0" encoding="utf-8"?>
<soap:Envelope xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema" xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">
  <soap:Body>
    <YabanciKimlikNoDogrula xmlns="http://tckimlik.nvi.gov.tr/WS">
      <KimlikNo>$temizId</KimlikNo>
      <Ad>$mernisAd</Ad>
      <Soyad>$mernisSoyad</Soyad>
      <DogumYili>$mernisYil</DogumYili>
    </YabanciKimlikNoDogrula>
  </soap:Body>
</soap:Envelope>''';
    } else {
      soapAction = "http://tckimlik.nvi.gov.tr/WS/TCKimlikNoDogrula";
      soapEnvelope = '''<?xml version="1.0" encoding="utf-8"?>
<soap:Envelope xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema" xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">
  <soap:Body>
    <TCKimlikNoDogrula xmlns="http://tckimlik.nvi.gov.tr/WS">
      <TCKimlikNo>$temizId</TCKimlikNo>
      <Ad>$mernisAd</Ad>
      <Soyad>$mernisSoyad</Soyad>
      <DogumYili>$mernisYil</DogumYili>
    </TCKimlikNoDogrula>
  </soap:Body>
</soap:Envelope>''';
    }

    try {
      final response = await http.post(
        url,
        headers: {
          "Content-Type": "text/xml; charset=utf-8",
          "SOAPAction": soapAction,
        },
        body: soapEnvelope,
      ).timeout(const Duration(seconds: 8));

      if (response.statusCode == 200) {
        if (temizId.startsWith('9')) {
          return response.body.contains("<YabanciKimlikNoDogrulaResult>true</YabanciKimlikNoDogrulaResult>");
        } else {
          return response.body.contains("<TCKimlikNoDogrulaResult>true</TCKimlikNoDogrulaResult>");
        }
      }
      return false;
    } catch (e) {
      debugPrint("Mernis bağlantı hatası: $e");
      return false;
    }
  }
}

// ==========================================
// DATA & MODELS LAYER
// ==========================================
class UserModel {
  final String uid;
  final String name;
  final String phone;
  final String identity;
  final DateTime createdAt;

  UserModel({
    required this.uid,
    required this.name,
    required this.phone,
    required this.identity,
    required this.createdAt,
  });

  factory UserModel.fromFirestore(String id, Map<String, dynamic> data) {
    return UserModel(
      uid: id,
      name: data['name'] ?? 'Bilinmiyor',
      phone: data['phone'] ?? '',
      identity: data['identity'] ?? '',
      createdAt: (data['createdAt'] as Timestamp?)?.toDate() ?? DateTime.now(),
    );
  }
}

class UsageLogModel {
  final String id;
  final String stationQr;
  final DateTime startedAt;
  final int durationSeconds;
  final String status;

  UsageLogModel({
    required this.id,
    required this.stationQr,
    required this.startedAt,
    required this.durationSeconds,
    required this.status,
  });

  factory UsageLogModel.fromFirestore(String id, Map<String, dynamic> data) {
    return UsageLogModel(
      id: id,
      stationQr: data['stationQr'] ?? 'Bilinmeyen İstasyon',
      startedAt: (data['startedAt'] as Timestamp?)?.toDate() ?? DateTime.now(),
      durationSeconds: data['durationRequestedSeconds'] ?? 0,
      status: data['status'] ?? 'completed',
    );
  }
}

// ==========================================
// STATE MANAGEMENT & BUSINESS LOGIC
// ==========================================
class UserProvider extends ChangeNotifier {
  final FirebaseFirestore _firestore = FirebaseFirestore.instance;
  UserModel? _currentUser;
  bool _isLoading = false;

  UserModel? get currentUser => _currentUser;
  bool get isLoading => _isLoading;

  void _setLoading(bool val) {
    _isLoading = val;
    notifyListeners();
  }

  Future<Result<void>> login(String phone) async {
    final cleanPhone = phone.trim().replaceAll(' ', '');
    if (cleanPhone.isEmpty || cleanPhone.length < 10) {
      return Result.fail("Geçerli bir telefon numarası giriniz.");
    }
    _setLoading(true);

    try {
      final querySnapshot = await _firestore
          .collection("users")
          .where("phone", isEqualTo: cleanPhone)
          .limit(1)
          .get()
          .timeout(const Duration(seconds: 10));

      if (querySnapshot.docs.isEmpty) {
        _setLoading(false);
        return Result.fail("Bu telefon numarasına ait kayıt bulunamadı.");
      }

      final doc = querySnapshot.docs.first;
      _currentUser = UserModel.fromFirestore(doc.id, doc.data());
      _setLoading(false);
      return Result.success(null);
    } catch (e) {
      _setLoading(false);
      return Result.fail("Giriş başarısız: $e");
    }
  }

  Future<Result<void>> register({
    required String firstName,
    required String lastName,
    required String phone,
    required String identity,
    required String birthYear,
    bool bypassMernis = false,
  }) async {
    final cleanPhone = phone.trim().replaceAll(' ', '');
    if (firstName.trim().isEmpty || lastName.trim().isEmpty || cleanPhone.isEmpty || identity.trim().isEmpty || birthYear.trim().isEmpty) {
      return Result.fail("Lütfen tüm alanları eksiksiz doldurun.");
    }

    _setLoading(true);

    if (!bypassMernis) {
      bool isRealPerson = await MernisService.dogrula(
        identityNo: identity.trim(),
        ad: firstName.trim(),
        soyad: lastName.trim(),
        dogumYili: birthYear.trim(),
      );

      if (!isRealPerson) {
        _setLoading(false);
        return Result.fail("Kimlik bilgileri Nüfus Müdürlüğü kayıtlarıyla uyuşmadı!");
      }
    }

    try {
      final checks = await Future.wait([
        _firestore.collection("users").where("phone", isEqualTo: cleanPhone).limit(1).get(),
        _firestore.collection("users").where("identity", isEqualTo: identity.trim()).limit(1).get(),
      ]);

      if (checks[0].docs.isNotEmpty) {
        _setLoading(false);
        return Result.fail("Bu telefon numarası zaten kayıtlı.");
      }
      if (checks[1].docs.isNotEmpty) {
        _setLoading(false);
        return Result.fail("Bu kimlik numarası zaten kayıtlı.");
      }

      final tamAd = "${MernisService.toMernisUpperCase(firstName)} ${MernisService.toMernisUpperCase(lastName)}";

      final docRef = await _firestore.collection("users").add({
        "name": tamAd,
        "phone": cleanPhone,
        "identity": identity.trim(),
        "createdAt": FieldValue.serverTimestamp(),
      });

      _currentUser = UserModel(
        uid: docRef.id,
        name: tamAd,
        phone: cleanPhone,
        identity: identity.trim(),
        createdAt: DateTime.now(),
      );

      _setLoading(false);
      return Result.success(null);
    } catch (e) {
      _setLoading(false);
      return Result.fail("Kayıt işlemi başarısız: $e");
    }
  }

  void logout() {
    _currentUser = null;
    notifyListeners();
  }
}

class ChargingProvider extends ChangeNotifier {
  final FirebaseFirestore _firestore = FirebaseFirestore.instance;
  
  String systemStatus = "İstasyon Seçiniz";
  String qrStatus = "Okutulmadı";
  
  int batteryLevel = 94; 
  int activePorts = 0;   
  bool isCharging = false;
  
  Timer? _chargingTimer;
  int remainingSeconds = 0;
  String? _currentUsageDocId;

  String get formattedTime {
    final minutes = remainingSeconds ~/ 60;
    final seconds = remainingSeconds % 60;
    return "${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}";
  }

  void setBatteryLevel(int level) {
    batteryLevel = level;
    if (batteryLevel < 20 && isCharging) {
      stopCharging();
    }
    notifyListeners();
  }

  void processScannedQr(String code) {
    qrStatus = code;
    systemStatus = "İstasyon Bağlandı";
    notifyListeners();
  }

  Future<Result<void>> startCharging(UserModel? user) async {
    if (user == null) return Result.fail("Oturum geçersiz.");
    if (isCharging) return Result.fail("Şarj işlemi zaten devam ediyor.");
    if (qrStatus == "Okutulmadı") return Result.fail("Lütfen önce QR kodunu taratın.");
    if (batteryLevel < 20) return Result.fail("İstasyon enerjisi kritik seviyede! Şarj başlatılamaz.");

    try {
      final docRef = await _firestore.collection("usage").add({
        "userId": user.uid,
        "userName": user.name,
        "userPhone": user.phone,
        "stationQr": qrStatus,
        "startedAt": FieldValue.serverTimestamp(),
        "durationRequestedSeconds": 300,
        "status": "active"
      });

      _currentUsageDocId = docRef.id;
      isCharging = true;
      systemStatus = "Akım Veriliyor";
      activePorts = 1;
      remainingSeconds = 300;
      notifyListeners();

      _chargingTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (remainingSeconds <= 1) {
          stopCharging();
        } else {
          remainingSeconds--;
          if (remainingSeconds % 30 == 0 && batteryLevel > 5) {
            batteryLevel--;
          }
        }
        notifyListeners();
      });

      return Result.success(null);
    } catch (e) {
      return Result.fail("Hata: $e");
    }
  }

  Future<void> stopCharging() async {
    _chargingTimer?.cancel();
    isCharging = false;
    systemStatus = "Hazır / Beklemede";
    activePorts = 0;
    remainingSeconds = 0;
    
    if (_currentUsageDocId != null) {
      await _firestore.collection("usage").doc(_currentUsageDocId!).update({
        "status": "completed",
        "endedAt": FieldValue.serverTimestamp(),
      });
      _currentUsageDocId = null;
    }
    notifyListeners();
  }

  void resetLocalInterface() {
    _chargingTimer?.cancel();
    isCharging = false;
    systemStatus = "İstasyon Seçiniz";
    qrStatus = "Okutulmadı";
    activePorts = 0;
    remainingSeconds = 0;
    notifyListeners();
  }

  Stream<List<UsageLogModel>> getUserLogs(String userId) {
    return _firestore
        .collection("usage")
        .where("userId", isEqualTo: userId)
        .snapshots()
        .map((snapshot) {
          final liste = snapshot.docs
              .map((doc) => UsageLogModel.fromFirestore(doc.id, doc.data()))
              .toList();
          liste.sort((a, b) => b.startedAt.compareTo(a.startedAt));
          return liste;
        });
  }

  Stream<int> getDailyUserCount() {
    final simdi = DateTime.now();
    final bugunBaslangic = DateTime(simdi.year, simdi.month, simdi.day);
    
    return _firestore
        .collection("usage")
        .where("startedAt", isGreaterThanOrEqualTo: bugunBaslangic)
        .snapshots()
        .map((snapshot) {
          final tekilKullanicilar = <String>{};
          for (var doc in snapshot.docs) {
            final data = doc.data();
            if (data['userId'] != null) {
              tekilKullanicilar.add(data['userId'].toString());
            }
          }
          return tekilKullanicilar.length;
        });
  }
}

class Result<T> {
  final T? data;
  final String? exception;
  final bool isSuccess;
  Result.success(this.data) : exception = null, isSuccess = true;
  Result.fail(this.exception) : data = null, isSuccess = false;
}

// ==========================================
// UI LAYER
// ==========================================
class CampusSolarChargeApp extends StatelessWidget {
  const CampusSolarChargeApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [Locale('tr', 'TR')],
      locale: const Locale('tr', 'TR'),
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2E7D32)),
        scaffoldBackgroundColor: const Color(0xFFF4F6F4),
      ),
      home: const AuthScreen(),
    );
  }
}

class AuthScreen extends StatefulWidget {
  const AuthScreen({super.key});
  @override
  State<AuthScreen> createState() => _AuthScreenState();
}

class _AuthScreenState extends State<AuthScreen> {
  final _firstNameController = TextEditingController();
  final _lastNameController = TextEditingController();
  final _phoneController = TextEditingController();
  final _idController = TextEditingController();
  final _birthYearController = TextEditingController(); 
  bool _isRegisterMode = false;
  bool _bypassActive = false;

  @override
  void dispose() {
    _firstNameController.dispose();
    _lastNameController.dispose();
    _phoneController.dispose();
    _idController.dispose();
    _birthYearController.dispose();
    super.dispose();
  }

  Future<void> _selectDate(BuildContext context) async {
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: DateTime(2005),
      firstDate: DateTime(1940),
      lastDate: DateTime.now(),
      locale: const Locale('tr', 'TR'),
    );
    if (picked != null) {
      setState(() {
        String gun = picked.day.toString().padLeft(2, '0');
        String ay = picked.month.toString().padLeft(2, '0');
        String yil = picked.year.toString();
        _birthYearController.text = "$gun.$ay.$yil";
      });
    }
  }

  void _showFeedback(String msg, {bool isError = true}) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), backgroundColor: isError ? Colors.redAccent : Colors.green),
    );
  }

  @override
  Widget build(BuildContext context) {
    final userProvider = Provider.of<UserProvider>(context);

    return Scaffold(
      body: GestureDetector(
        onTap: () => FocusScope.of(context).unfocus(),
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Container(
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                color: Colors.white, 
                borderRadius: BorderRadius.circular(28),
                boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.08), blurRadius: 15, spreadRadius: 2)]
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.solar_power_rounded, size: 64, color: Color(0xFF2E7D32)),
                  const SizedBox(height: 10),
                  const Text("CAMPUS SOLAR", style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold, color: Color(0xFF1E4620), letterSpacing: 1.1)),
                  const Text("Akıllı Kampüs Şarj Terminali", style: TextStyle(fontSize: 12, color: Colors.black45)),
                  const SizedBox(height: 24),
                  
                  if (_isRegisterMode) ...[
                    _buildField(controller: _firstNameController, hint: "Adınız", icon: Icons.person_outline),
                    const SizedBox(height: 12),
                    _buildField(controller: _lastNameController, hint: "Soyadınız", icon: Icons.person_outline),
                    const SizedBox(height: 12),
                  ],
                  _buildField(controller: _phoneController, hint: "Telefon Numarası (Örn: 5051234567)", icon: Icons.phone_android_outlined, type: TextInputType.phone),
                  const SizedBox(height: 12),
                  if (_isRegisterMode) ...[
                    _buildField(controller: _idController, hint: "T.C. / Yabancı Kimlik No", icon: Icons.pin_outlined, type: TextInputType.number),
                    const SizedBox(height: 12),
                    GestureDetector(
                      onTap: () => _selectDate(context),
                      child: AbsorbPointer(
                        child: _buildField(controller: _birthYearController, hint: "Doğum Tarihi", icon: Icons.calendar_month_rounded),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                      decoration: BoxDecoration(color: Colors.grey.shade50, borderRadius: BorderRadius.circular(12), border: Border.all(color: Colors.grey.shade200)),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text("Mernis Bypass (Akademik Test)", style: TextStyle(fontSize: 12, color: Colors.black54, fontWeight: FontWeight.w500)),
                          Switch(value: _bypassActive, activeColor: const Color(0xFF2E7D32), onChanged: (val) => setState(() => _bypassActive = val)),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                  ],
                  
                  SizedBox(
                    width: double.infinity, height: 52,
                    child: ElevatedButton(
                      onPressed: userProvider.isLoading ? null : _handleAuth,
                      style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2E7D32), foregroundColor: Colors.white, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)), elevation: 2),
                      child: userProvider.isLoading
                          ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.5))
                          : Text(_isRegisterMode ? "Güvenli Kayıt Ol" : "Güvenli Giriş Yap", style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextButton(
                    onPressed: () => setState(() => _isRegisterMode = !_isRegisterMode),
                    child: Text(_isRegisterMode ? "Zaten üye misiniz? Giriş yapın" : "Kampüste yeni misiniz? Hesap açın", style: const TextStyle(fontWeight: FontWeight.w600)),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildField({required TextEditingController controller, required String hint, required IconData icon, TextInputType type = TextInputType.text}) {
    return TextField(
      controller: controller,
      keyboardType: type,
      style: const TextStyle(fontSize: 15),
      decoration: InputDecoration(
        hintText: hint, hintStyle: TextStyle(color: Colors.grey.shade400, fontSize: 14), prefixIcon: Icon(icon, size: 22, color: const Color(0xFF2E7D32)), filled: true, fillColor: Colors.white,
        contentPadding: const EdgeInsets.symmetric(vertical: 16, horizontal: 16),
        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide(color: Colors.grey.shade200, width: 1.5)),
        focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: const BorderSide(color: Color(0xFF2E7D32), width: 2)),
      ),
    );
  }

  Future<void> _handleAuth() async {
    final provider = Provider.of<UserProvider>(context, listen: false);
    Result<void> res;

    if (_isRegisterMode) {
      String sadeceYil = _birthYearController.text.length >= 4 
          ? _birthYearController.text.substring(_birthYearController.text.length - 4)
          : "";
      res = await provider.register(
        firstName: _firstNameController.text,
        lastName: _lastNameController.text,
        phone: _phoneController.text,
        identity: _idController.text,
        birthYear: sadeceYil,
        bypassMernis: _bypassActive,
      );
    } else {
      res = await provider.login(_phoneController.text);
    }

    if (!mounted) return;
    if (res.isSuccess) {
      Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => const HomeScreen()));
    } else {
      _showFeedback(res.exception ?? "Hata");
    }
  }
}

// ==========================================
// HOME & TERMINAL LAYER
// ==========================================
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _currentNavbarIndex = 0;
  @override
  Widget build(BuildContext context) {
    final userProvider = Provider.of<UserProvider>(context);
    final chargeProvider = Provider.of<ChargingProvider>(context);
    final user = userProvider.currentUser;

    final List<Widget> tabs = [
      _buildTerminalTab(context, user, chargeProvider),
      _buildLogsTab(user, chargeProvider),
      _buildAnalyticsTab(user, chargeProvider),
    ];

    return Scaffold(
      appBar: AppBar(
        title: const Text("CAMPUS SOLAR", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 20, letterSpacing: 1.1)),
        centerTitle: true,
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        actions: [
          IconButton(
            icon: const Icon(Icons.logout_rounded, color: Colors.redAccent),
            onPressed: () {
              // Çıkış yapmadan önce kullanıcıya onay soran modern diyalog penceresi
              showDialog(
                context: context,
                builder: (BuildContext dialogContext) {
                  return AlertDialog(
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                    title: const Text("Çıkış Yap", style: TextStyle(fontWeight: FontWeight.bold)),
                    content: const Text("Hesabınızdan çıkış yapmak istediğinize emin misiniz?"),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(dialogContext), 
                        child: const Text("İptal", style: TextStyle(color: Colors.grey, fontWeight: FontWeight.bold)),
                      ),
                      ElevatedButton(
                        onPressed: () {
                          Navigator.pop(dialogContext); // Onay penceresini kapat
                          
                          chargeProvider.resetLocalInterface();
                          userProvider.logout();
                          
                          Navigator.of(context).pushAndRemoveUntil(
                            MaterialPageRoute(builder: (_) => const AuthScreen()),
                            (Route<dynamic> route) => false,
                          );
                        },
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.redAccent,
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                        child: const Text("Çıkış Yap", style: TextStyle(fontWeight: FontWeight.bold)),
                      ),
                    ],
                  );
                },
              );
            }
          )
        ]
      ),
      body: Column(children: [Expanded(child: tabs[_currentNavbarIndex]), _buildSystemNavbar()]),
    );
  }

  Widget _buildTerminalTab(BuildContext context, UserModel? user, ChargingProvider chargeProvider) {
    bool isBatteryLow = chargeProvider.batteryLevel < 20;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(children: [
        Align(
          alignment: Alignment.centerLeft,
          child: Text("Hoş geldiniz, ${user?.name ?? ''}", style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Color(0xFF1E4620))),
        ),
        const SizedBox(height: 15),

        if (isBatteryLow)
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 15),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: Colors.red.shade50, borderRadius: BorderRadius.circular(16), border: Border.all(color: Colors.red.shade300, width: 1.5)),
            child: Row(children: [
              const Icon(Icons.warning_amber_rounded, color: Colors.red, size: 32),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: const [
                    Text("KRİTİK ENERJİ SEVİYESİ!", style: TextStyle(fontWeight: FontWeight.bold, color: Colors.red, fontSize: 14)),
                    Text("Güneş paneli üretimi yetersiz. Akü seviyesi düşüktür.", style: TextStyle(color: Colors.black87, fontSize: 12)),
                  ],
                ),
              )
            ]),
          ),

        Container(
          width: double.infinity, padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: isBatteryLow 
                  ? [Colors.red.shade900, Colors.red.shade800] 
                  : (chargeProvider.isCharging ? [Colors.blue.shade800, Colors.blue.shade600] : [const Color(0xFF2E7D32), const Color(0xFF4CAF50)]),
              begin: Alignment.topLeft, end: Alignment.bottomRight
            ),
            borderRadius: BorderRadius.circular(24),
            boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.1), blurRadius: 10, offset: const Offset(0, 4))]
          ),
          child: Column(children: [
            Text(isBatteryLow ? "SİSTEM DEVRE DIŞI" : (chargeProvider.isCharging ? "ŞARJ DEVAM EDİYOR" : "SİSTEM KULLANIMA HAZIR"), style: const TextStyle(color: Colors.white70, fontWeight: FontWeight.bold, fontSize: 13, letterSpacing: 1.2)),
            const SizedBox(height: 8),
            Text(chargeProvider.isCharging ? chargeProvider.formattedTime : "05:00", style: const TextStyle(fontSize: 54, fontWeight: FontWeight.bold, color: Colors.white, letterSpacing: 2)),
          ]),
        ),
        const SizedBox(height: 16),

        Row(children: [
          Expanded(
            child: StreamBuilder<int>(
              stream: chargeProvider.getDailyUserCount(),
              builder: (context, snapshot) {
                int count = snapshot.data ?? 0;
                return _buildStatusCard("Günlük Kullanıcı", "$count Kişi", Icons.people_alt_rounded, Colors.orange.shade700);
              }
            ),
          ),
          const SizedBox(width: 10),
          Expanded(child: _buildStatusCard("Aktif Port", "${chargeProvider.activePorts} / 2 Slot", Icons.power_rounded, Colors.purple.shade700)),
          const SizedBox(width: 10),
          Expanded(child: _buildStatusCard("Batarya Durumu", "%${chargeProvider.batteryLevel}", isBatteryLow ? Icons.battery_alert_rounded : Icons.battery_charging_full_rounded, isBatteryLow ? Colors.red : Colors.teal.shade700)),
        ]),
        const SizedBox(height: 16),

        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(18), border: Border.all(color: Colors.grey.shade200)),
          child: Column(children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text("Akademik Panel Simülatörü", style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Colors.black87)),
                Text("%${chargeProvider.batteryLevel}", style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: isBatteryLow ? Colors.red : Colors.green.shade700)),
              ],
            ),
            Slider(
              value: chargeProvider.batteryLevel.toDouble(),
              min: 0, max: 100,
              divisions: 100,
              activeColor: isBatteryLow ? Colors.red : const Color(0xFF2E7D32),
              inactiveColor: Colors.grey.shade200,
              onChanged: (double value) {
                chargeProvider.setBatteryLevel(value.toInt());
              },
            ),
          ]),
        ),
        const SizedBox(height: 16),

        Container(
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16), border: Border.all(color: Colors.grey.shade200)),
          child: ListTile(
            leading: const Icon(Icons.qr_code_2_rounded, color: Color(0xFF2E7D32)),
            title: const Text("Bağlı İstasyon Kodu", style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
            trailing: Text(chargeProvider.qrStatus, style: TextStyle(fontWeight: FontWeight.bold, color: chargeProvider.qrStatus == "Okutulmadı" ? Colors.grey : const Color(0xFF2E7D32))),
          ),
        ),
        const SizedBox(height: 20),
        
        Row(children: [
          Expanded(
            child: SizedBox(
              height: 48,
              child: ElevatedButton(
                onPressed: (chargeProvider.isCharging || isBatteryLow) ? null : () => chargeProvider.startCharging(user), 
                style: ElevatedButton.styleFrom(backgroundColor: Colors.green.shade700, foregroundColor: Colors.white, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))), 
                child: const Text("İstasyonu Başlat", style: TextStyle(fontWeight: FontWeight.bold))
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: SizedBox(
              height: 48,
              child: ElevatedButton(
                onPressed: chargeProvider.isCharging ? chargeProvider.stopCharging : null, 
                style: ElevatedButton.styleFrom(backgroundColor: Colors.red.shade700, foregroundColor: Colors.white, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))), 
                child: const Text("Enerjiyi Kes", style: TextStyle(fontWeight: FontWeight.bold))
              ),
            ),
          ),
        ]),
        const SizedBox(height: 12),
        SizedBox(
          width: double.infinity, 
          height: 50,
          child: OutlinedButton.icon(
            onPressed: isBatteryLow ? null : () async {
              final res = await Navigator.push<String>(context, MaterialPageRoute(builder: (_) => const QrScannerScreen()));
              if (res != null) chargeProvider.processScannedQr(res);
            }, 
            style: OutlinedButton.styleFrom(side: const BorderSide(color: Color(0xFF2E7D32), width: 1.5), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)), foregroundColor: const Color(0xFF2E7D32)),
            icon: const Icon(Icons.qr_code_scanner_rounded), 
            label: const Text("QR Barkod Tara", style: TextStyle(fontWeight: FontWeight.bold))
          )
        ),
      ]),
    );
  }

  Widget _buildStatusCard(String title, String val, IconData icon, Color color) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white, 
        borderRadius: BorderRadius.circular(18), 
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.04), blurRadius: 6, offset: const Offset(0, 2))]
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(color: color.withOpacity(0.1), borderRadius: BorderRadius.circular(8)),
          child: Icon(icon, color: color, size: 22),
        ),
        const SizedBox(height: 12),
        Text(title, style: const TextStyle(fontSize: 11, color: Colors.black45, fontWeight: FontWeight.bold)),
        const SizedBox(height: 2),
        Text(val, style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: color)),
      ]),
    );
  }

  Widget _buildLogsTab(UserModel? user, ChargingProvider provider) {
    if (user == null) return const Center(child: Text("Yükleniyor..."));
    return StreamBuilder<List<UsageLogModel>>(
      stream: provider.getUserLogs(user.uid),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (!snapshot.hasData || snapshot.data!.isEmpty) {
          return Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.history_toggle_off_rounded, size: 64, color: Colors.grey.shade400),
                const SizedBox(height: 12),
                Text("Henüz bir şarj kaydınız bulunmuyor.", style: TextStyle(color: Colors.grey.shade600, fontSize: 15)),
              ],
            ),
          );
        }
        final logs = snapshot.data!;
        return ListView.builder(
          padding: const EdgeInsets.all(16),
          itemCount: logs.length, 
          itemBuilder: (context, i) {
            final log = logs[i];
            return Card(
              color: Colors.white,
              surfaceTintColor: Colors.transparent,
              elevation: 0,
              margin: const EdgeInsets.only(bottom: 12),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: Colors.grey.shade200)),
              child: ListTile(
                leading: Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(color: log.status == 'active' ? Colors.blue.shade50 : Colors.green.shade50, shape: BoxShape.circle),
                  child: Icon(log.status == 'active' ? Icons.bolt_rounded : Icons.check_circle_rounded, color: log.status == 'active' ? Colors.blue : Colors.green),
                ),
                title: Text("İstasyon: ${log.stationQr}", style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                subtitle: Text("${log.startedAt.day}.${log.startedAt.month}.${log.startedAt.year} - ${log.startedAt.hour}:${log.startedAt.minute.toString().padLeft(2, '0')}", style: TextStyle(color: Colors.grey.shade600, fontSize: 13)),
                trailing: Text("${log.durationSeconds} sn", style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.black87)),
              ),
            );
          }
        );
      },
    );
  }

  Widget _buildAnalyticsTab(UserModel? user, ChargingProvider provider) {
    if (user == null) return const Center(child: Text("Yükleniyor..."));
    return StreamBuilder<List<UsageLogModel>>(
      stream: provider.getUserLogs(user.uid),
      builder: (context, snapshot) {
        int toplamSaniye = 0;
        if (snapshot.hasData) {
          for (var log in snapshot.data!) {
            toplamSaniye += log.durationSeconds;
          }
        }
        double co2Tasarruf = (toplamSaniye * 0.0004); 

        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(20), border: Border.all(color: Colors.grey.shade200)),
              child: Column(children: [
                Icon(Icons.eco_rounded, size: 48, color: Colors.green.shade600),
                const SizedBox(height: 10),
                const Text("Yeşil Doğa Kazanımı", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                const SizedBox(height: 4),
                Text("${co2Tasarruf.toStringAsFixed(4)} kg CO₂ Engellendi", style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold, color: Colors.green.shade700)),
                const SizedBox(height: 4),
                Text("Toplam Güneş Gücü Kullanımı: $toplamSaniye Saniye", style: const TextStyle(fontSize: 12, color: Colors.black45)),
              ]),
            ),
            const SizedBox(height: 16),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(20), border: Border.all(color: Colors.grey.shade200)),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text("Solar Verimlilik Grafiği (Anlık)", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                  const SizedBox(height: 15),
                  SizedBox(
                    height: 120,
                    width: double.infinity,
                    child: CustomPaint(painter: ChartPainter()),
                  )
                ],
              ),
            )
          ]),
        );
      }
    );
  }

  Widget _buildSystemNavbar() {
    return BottomNavigationBar(
      currentIndex: _currentNavbarIndex, 
      onTap: (i) => setState(() => _currentNavbarIndex = i),
      backgroundColor: Colors.white,
      selectedItemColor: const Color(0xFF2E7D32),
      unselectedItemColor: Colors.grey,
      selectedLabelStyle: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
      items: const [
        BottomNavigationBarItem(icon: Icon(Icons.bolt_rounded), label: "Terminal"),
        BottomNavigationBarItem(icon: Icon(Icons.history_rounded), label: "Loglar"),
        BottomNavigationBarItem(icon: Icon(Icons.analytics_rounded), label: "Analiz"),
      ]
    );
  }
}

class ChartPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paintLine = Paint()..color = const Color(0xFF2E7D32)..strokeWidth = 3.5..style = PaintingStyle.stroke..strokeCap = StrokeCap.round;
    final paintFill = Paint()..shader = LinearGradient(colors: [const Color(0xFF2E7D32).withOpacity(0.3), const Color(0xFF2E7D32).withOpacity(0.0)], begin: Alignment.topCenter, end: Alignment.bottomCenter).createShader(Rect.fromLTRB(0, 0, size.width, size.height));
    
    final path = Path()..moveTo(0, size.height * 0.8)..lineTo(size.width * 0.2, size.height * 0.6)..lineTo(size.width * 0.4, size.height * 0.3)..lineTo(size.width * 0.6, size.height * 0.5)..lineTo(size.width * 0.8, size.height * 0.1)..lineTo(size.width, size.height * 0.4);
    canvas.drawPath(path, paintLine);
    
    final fillPath = Path.from(path)..lineTo(size.width, size.height)..lineTo(0, size.height)..close();
    canvas.drawPath(fillPath, paintFill);
  }
  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class QrScannerScreen extends StatefulWidget {
  const QrScannerScreen({super.key});
  @override
  State<QrScannerScreen> createState() => _QrScannerScreenState();
}

class _QrScannerScreenState extends State<QrScannerScreen> {
  bool _hasDetected = false;
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text("QR Kodunu Okutun"), centerTitle: true),
      body: MobileScanner(onDetect: (capture) {
        if (_hasDetected) return;
        final code = capture.barcodes.first.rawValue;
        if (code != null) {
          _hasDetected = true;
          Navigator.pop(context, code);
        }
      }),
    );
  }
}