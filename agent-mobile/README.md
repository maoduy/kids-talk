# agent-mobile — ứng dụng điện thoại (Android / iPhone), cho con và cho bố mẹ

[Tiếng Việt](#tiếng-việt) · [English](#english)

Một ứng dụng Flutter, hai chế độ, chọn khi ghép nối (theo mã QR):

- **Điện thoại của con.** Làm cùng việc với agent trên máy tính (`agent/`, `agent-win/`):
  - nhận tin của bố mẹ và đọc to; trả lời nhanh, ghi âm
  - việc cần làm, gọi thoại, khóa máy
  - dùng API `/agent/*`
- **Điện thoại của bố mẹ.** Giống trang web của bố mẹ (`worker/public/`):
  - nhắn tin cho từng con hoặc tất cả, ghi âm, giao việc
  - xem máy con, khóa/mở máy, chụp màn hình, gọi và "gọi tự trả lời", thêm máy của con
  - khi con gọi, điện thoại **đổ chuông như cuộc gọi thường**, kể cả khi đóng ứng dụng
  - dùng API `/api/*`

Cả hai dùng chung relay và khóa gia đình (mã hoá giống hệt `worker/public/crypto.js`). Bố mẹ dùng trang web
hay ứng dụng đều được, hoặc cả hai: ví dụ Bố dùng web, Mẹ dùng ứng dụng.

## Tiếng Việt

### Điện thoại của bố mẹ

Ghép nối, một trong hai cách:
- Trên trang web đã đăng nhập: Cài đặt → **Ứng dụng điện thoại của bố mẹ** → chọn Bố/Mẹ → **Tạo mã**. Mở
  ứng dụng → **Quét mã QR**. Mã có khóa gia đình nên không cần nhập lại.
- Không dùng trang web: mở ứng dụng → **Bố mẹ: đăng nhập bằng mã thiết lập / mã mời**, rồi nhập:
  - địa chỉ relay
  - `SETUP_CODE` (người đầu tiên, khi chưa có ai) hoặc mã mời 6 số (tạo trong Cài đặt của web hoặc ứng dụng)
  - khóa gia đình, nếu gia đình đã bật mã hoá

| | Android | iPhone |
|---|---|---|
| Tin của con khi đóng ứng dụng | ✅ dịch vụ nền, thông báo có nội dung (giải mã trên máy) | ✅ Apple Push ("Mở ứng dụng để đọc" nếu đã mã hoá) |
| Con gọi | ✅ đổ chuông toàn màn hình | ✅ CallKit, cần VoIP push |
| Mọi việc khác của trang web | ✅ | ✅ |

Gỡ một ứng dụng của bố mẹ: Cài đặt (web hoặc ứng dụng) → "Ứng dụng của bố mẹ đã ghép" → ✕.

Còn thiếu: thông báo "quá hạn, con chưa xong" chỉ tới qua web push và Apple push, chưa tới Android.

### Điện thoại của con

### Làm được gì trên mỗi loại điện thoại

| | Android | iPhone |
|---|---|---|
| Nhận tin khi đóng ứng dụng | ✅ dịch vụ nền giữ kết nối 25 giây như máy tính | ✅ thông báo Apple Push (cần tài khoản Apple Developer) |
| Đọc to tin nhắn (giọng tiếng Việt của máy) | ✅ cả khi màn hình tắt, tạm dừng YouTube/nhạc | ⚠️ chỉ khi con mở ứng dụng (iOS không cho phát tiếng từ thông báo) |
| Phát lặp lại 10 giây/lần | ✅ | ⚠️ khi ứng dụng đang mở |
| Trả lời nhanh trên thông báo, nhắn chữ, ghi âm | ✅ | ✅ |
| Việc cần làm, nhắc khi tới hạn | ✅ | ⚠️ nhắc khi mở ứng dụng |
| Bố mẹ gọi con | ✅ đổ chuông toàn màn hình, cả khi khóa màn hình | ✅ CallKit (như cuộc gọi thường), cần VoIP push |
| "Gọi tự trả lời" | ✅ tự mở và nghe máy (cần quyền "Hiện trên ứng dụng khác") | ❌ iOS bắt con bấm Nghe |
| Con gọi bố mẹ | ✅ | ✅ |
| Khóa máy từ xa | ✅ khóa màn hình ngay mỗi lần con mở (quyền quản trị thiết bị) | ❌ chỉ hiện màn hình khóa trong ứng dụng |
| Giờ dùng máy (tự khóa ngoài giờ) | ✅ vẫn nghe được cuộc gọi của bố mẹ khi đang khóa | ❌ dùng Thời gian sử dụng của Apple |
| Ứng dụng đang mở, thời gian dùng hôm nay | ✅ (quyền "Truy cập dữ liệu sử dụng") | ❌ |
| Chụp màn hình từ xa | ❌ Android bắt con bấm cho phép mỗi lần | ❌ |
| Chặn ứng dụng, giới hạn phút mỗi ngày cho từng ứng dụng | ✅ khi bật "Bố mẹ quản lý" (Device Owner, bên dưới) | ❌ |
| Con không gỡ, tắt hay xoá dữ liệu ứng dụng; không khôi phục cài đặt gốc | ✅ khi bật "Bố mẹ quản lý" | ❌ |

Vì sao iPhone ít hơn: iOS không cho ứng dụng thường chạy nền, khóa máy hay xem ứng dụng khác. Muốn khóa và
giới hạn thời gian trên iPhone, hãy dùng **Thời gian sử dụng** (Screen Time) có sẵn của Apple. Làm điều đó
trong ứng dụng này cần quyền Family Controls mà Apple phải duyệt riêng; chưa làm.

### Cài lên điện thoại Android của con

Cần trên máy của bạn: [Flutter](https://docs.flutter.dev/get-started/install) 3.41+ và Android SDK.

```bash
cd agent-mobile
flutter build apk --release
# cắm điện thoại (bật Gỡ lỗi USB) rồi:
flutter install --release      # hoặc chép build/app/outputs/flutter-apk/app-release.apk sang điện thoại
```

Trên điện thoại của con:
1. Mở **Gọi điện - Nhắn tin con** → **Quét mã QR**. Trên điện thoại bố mẹ: Cài đặt → **Thêm máy của con** →
   nhập tên → **Tạo mã cài** → quét mã QR hiện ra. (Mã có token và khóa gia đình: đừng chụp gửi qua chat.)
2. Vào tab **Cài đặt** của ứng dụng và cho phép hết các mục:
   - Thông báo, Micro.
   - Chạy nền (không tối ưu pin).
   - Hiện trên ứng dụng khác (để tự mở cuộc gọi).
   - Truy cập dữ liệu sử dụng.
   - **Cho phép khóa máy** (quản trị thiết bị).
3. Một số hãng (Xiaomi, Oppo, Vivo, Samsung…) còn tự tắt ứng dụng nền: bật "Tự khởi động" và khóa ứng dụng
   trong danh sách đa nhiệm. Xem [dontkillmyapp.com](https://dontkillmyapp.com).

Con gỡ được ứng dụng không? Khi đã bật "Cho phép khóa máy", con phải tắt quyền quản trị trong Cài đặt trước
rồi mới gỡ được (bố mẹ thấy máy mất kết nối). Muốn chặn hẳn, bật **Bố mẹ quản lý** bên dưới.

### Bố mẹ quản lý ứng dụng (Android Device Owner)

Ứng dụng trở thành "chủ thiết bị" (Device Owner), cách Android có sẵn để gia đình hay công ty quản lý điện
thoại. **Không cần root.** Khi bật:

- Bố mẹ (web hoặc ứng dụng) có thẻ **📱 Ứng dụng trên điện thoại**: danh sách ứng dụng của con, thời gian dùng
  hôm nay; mỗi ứng dụng chọn **Cho dùng**, **Chặn**, hoặc **15 phút … 3 giờ mỗi ngày**. Hết giờ thì ứng dụng tạm
  dừng (biểu tượng xám) đến 0:00. Điện thoại tự làm theo đồng hồ và số liệu của nó, cả khi mất mạng.
- Con không gỡ, buộc dừng hay xoá dữ liệu ứng dụng này; không khôi phục cài đặt gốc, không vào chế độ an toàn,
  không tạo người dùng khác. Nút "Gỡ ghép nối" trên máy con biến mất.
- Tuỳ chọn: con không tự cài/gỡ ứng dụng; chặn tùy chọn nhà phát triển.
- Ứng dụng tự có quyền micro, camera, thông báo. ("Truy cập dữ liệu sử dụng" vẫn phải bật tay một lần.)
- Không bao giờ chặn được: ứng dụng này, màn hình chính, ứng dụng Điện thoại, Cài đặt.
- Quy định được mã hoá bằng khóa gia đình: relay không biết con có ứng dụng gì.
- Android luôn ghi "Thiết bị này do … quản lý" trong Cài đặt: con biết máy đang được quản lý.

**Bật (một lần, xoá sạch điện thoại):**

1. Sao lưu ảnh, danh bạ của con. **Khôi phục cài đặt gốc** điện thoại.
2. Lúc cài đặt ban đầu: kết nối Wi-Fi nhưng **bỏ qua đăng nhập tài khoản Google** (Device Owner chỉ bật được khi
   máy chưa có tài khoản nào). Vào Cài đặt → Giới thiệu điện thoại → bấm 7 lần vào "Số hiệu bản dựng" → Tùy chọn
   nhà phát triển → bật **Gỡ lỗi USB**.
3. Cắm vào máy tính:

   ```bash
   adb install build/app/outputs/flutter-apk/app-release.apk
   adb shell dpm set-device-owner app.kidstalk.kids_talk_kid/app.kidstalk.kt_device.KtAdminReceiver
   ```

   Phải thấy `Success: Device owner set to package …`. Nếu báo "already some accounts on the device": còn tài
   khoản (Google, Samsung, Xiaomi…), gỡ hết trong Cài đặt → Tài khoản rồi chạy lại.
4. Mở ứng dụng, ghép nối bằng mã QR như trên, bật "Truy cập dữ liệu sử dụng". Bây giờ mới thêm tài khoản Google
   của con.
5. Tắt Gỡ lỗi USB (hoặc bật "Chặn tùy chọn nhà phát triển" trong thẻ của bố mẹ).

Cập nhật ứng dụng sau này: `adb install -r app-release.apk` như thường (cần bật lại Gỡ lỗi USB nếu đã chặn).

**Tắt:** thẻ của bố mẹ → **Thôi quản lý điện thoại** (bấm hai lần). Điện thoại bỏ chặn mọi ứng dụng, gỡ mọi
quy định, thôi là Device Owner; sau đó con gỡ được ứng dụng như thường. Không cần khôi phục cài đặt gốc.

Giới hạn: relay (hay ai chiếm được relay) có thể gửi "Thôi quản lý", như việc mở khóa máy. Đọc nội dung bên trong
Zalo, Messenger… thì không ứng dụng nào làm được, kể cả với root.

### Cài lên iPhone của con

Cần: một máy Mac có Xcode, một **tài khoản Apple Developer** (99 USD/năm; tài khoản miễn phí không có Push),
iPhone iOS 15+.

1. Trên developer.apple.com:
   - Tạo App ID có bật **Push Notifications**. Bundle id phải là của bạn, ví dụ `com.<tên-bạn>.kidstalk`.
   - Vào Keys → tạo key **Apple Push Notifications service (APNs)** → tải file `AuthKey_XXXXXX.p8`. Ghi lại Key ID và Team ID.
2. Mở `agent-mobile/ios/Runner.xcworkspace` bằng Xcode:
   - Runner → Signing & Capabilities: chọn Team.
   - Đổi Bundle Identifier thành bundle id của bạn.
   - Thêm capability **Push Notifications** và **Background Modes** (đã có voip, audio, remote-notification).
3. Cài lên iPhone: `flutter run --release` khi iPhone cắm vào Mac. Hoặc Archive rồi cài qua TestFlight.
4. Thêm 4 secret cho relay:
   ```bash
   cd worker
   npx wrangler secret put APNS_KEY      # dán toàn bộ nội dung file .p8
   npx wrangler secret put APNS_KEY_ID
   npx wrangler secret put APNS_TEAM_ID
   npx wrangler secret put APNS_TOPIC    # bundle id ở trên
   ```
5. Ghép nối bằng mã QR như Android, rồi cho phép thông báo và micro.

Bản chạy từ Xcode (Debug) dùng máy chủ APNs "sandbox", bản TestFlight/Release dùng máy chủ thật; ứng dụng tự
báo cho relay biết. Khi chưa có 4 secret, iPhone vẫn nhận tin và cuộc gọi lúc đang mở ứng dụng.

### Giới hạn và việc còn lại

- Chưa thử đủ trên nhiều máy thật. Cần thử: Android 14/15 của nhiều hãng; CallKit + WebRTC trên iPhone
  (âm thanh khi nghe máy lúc iPhone đang khóa); và việc gửi APNs từ Cloudflare Worker.
- Android: không tự nghe ("trả lời sau tiếng bíp") như máy tính, vì không có bộ nhận giọng nói Silero.
  Con giữ nút 🎤 để ghi âm.
- Trên điện thoại không có chế độ ẩn. Ứng dụng luôn hiện biểu tượng và một thông báo thường trực trên Android.

## English

One Flutter app with two modes, chosen by the QR code it is paired with:

- **The child's phone** does the same job as the computer agents (`/agent/*`).
- **A parent's phone** does everything the parents' web app does (`/api/*`, with an app token `pt_…` instead
  of the passkey cookie). A child's call rings like a phone call, even with the app closed:
  - Android: a foreground service long-polls `/api/wait`
  - iPhone: Apple push, VoIP for calls

Parents can use the web app, this app, or both. Pair a parent phone from the signed-in web app (Cài đặt →
"Ứng dụng điện thoại của bố mẹ" → Tạo mã), or in the app with the relay URL plus `SETUP_CODE` (first parent)
or a 6-digit invite code. Revoke a paired parent phone in Cài đặt.

**Child's phone:**

**Android** gets almost everything:
- A foreground service keeps the 25 s long-poll open.
- Messages are read aloud with the phone's Vietnamese TTS, even with the screen off.
- Calls ring full-screen; auto-answer works with "display over other apps".
- `DevicePolicyManager.lockNow()` locks the phone while it is locked remotely.
- `UsageStatsManager` provides the open app and today's screen time.

**iPhone** is limited by iOS:
- No background running, remote lock or screen time; use Apple's own Screen Time for those.
- The relay wakes the phone with Apple push: an alert for messages and tasks, a VoIP push for calls (shown with CallKit).
- Messages are read aloud when the app is opened. Auto-answer is impossible.

Build: `flutter build apk --release` for Android. For iOS, open `ios/Runner.xcworkspace` in Xcode, then:
1. Set your Team and your own bundle id.
2. Add the Push Notifications capability.
3. Create an APNs key (.p8).
4. Set the relay secrets `APNS_KEY`, `APNS_KEY_ID`, `APNS_TEAM_ID` and `APNS_TOPIC` (= the bundle id).

Pair by scanning the QR code from the parents' app ("Thêm máy của con"), then grant the permissions listed in
the app's Settings tab.

Tests: `flutter test` checks the encryption and the pairing code against `worker/public/crypto.js` (needs Node).
