# Evidence VIDEO

> 用 iPhone 管理隨身攝影機的影片，抬起手腕也能看一眼現場。

Evidence VIDEO 是一款用 SwiftUI 打造的 iPhone／iPad App，附 Apple Watch 配套 App。手機加入攝影機的 Wi-Fi 後，就能透過 SSH 查看即時畫面、預覽與下載影片。目前支援 Body 3 與 Body 4 兩種機型。影片只在攝影機和你的手機之間傳輸，不會上傳到雲端。

<p align="center">
  <img src="docs/screenshots/framed/01-home.png" width="250" alt="已連線的首頁">
  <img src="docs/screenshots/framed/02-live.png" width="250" alt="即時畫面">
  <img src="docs/screenshots/framed/03-media.png" width="250" alt="影片列表與下載進度">
</p>
<p align="center">
  <img src="docs/screenshots/framed/04-devices.png" width="250" alt="設備管理">
  <img src="docs/screenshots/framed/05-settings.png" width="250" alt="設定">
  <img src="docs/screenshots/framed/06-license.png" width="250" alt="授權啟用">
</p>

> 截圖使用模擬器與示範資料，影片畫面是用程式畫出來的，不是真實錄影。

## Apple Watch

<p align="center">
  <img src="docs/screenshots/framed/07-watch.png" width="230" alt="Apple Watch 即時預覽">
</p>

iPhone 開著直播頁時，配對的 Apple Watch 可以看到低流量預覽，通常每 1 至 2 秒更新一張。超過 3 秒的舊畫面會自動隱藏，不會被誤認成現場畫面。

## 功能

- **自動尋找攝影機**：掃描目前的 Wi-Fi 找出攝影機，也可以手動輸入 IPv4／IPv6 位址
- **連線前確認身分**：每次連線都會顯示 SSH 主機指紋，由你確認後才登入
- **即時畫面**：Body 3 走 RTP／H.264，Body 4 走 SSH／H.264，都在手機本機解碼，可放大成橫向全螢幕
- **影片管理**：列表縮圖、遠端預覽、下載與刪除
- **續傳下載**：可暫停與繼續，斷線後從中斷的位置接著下載，完成後核對檔案大小並計算 SHA-256
- **匯出**：分享、存到照片，或從「檔案」App 取用
- **斷線處理**：Wi-Fi 中斷時會提示，按一下就能重新連線
- **設備管理**：記住連過的攝影機，方便再次連線
- **摺疊螢幕**：iPhone Duo 半開時，影片與按鈕會分別排在摺痕兩側

## 隱私與安全

- SSH 密碼與授權憑證存在 iOS Keychain，不寫入 `UserDefaults` 或記錄檔
- 只接受數字格式的 IP 位址；遠端檔案操作限定在允許的影片資料夾
- 手錶預覽只傳送縮小的圖片，不含密碼、授權資料或影片檔
- 授權檢查會連到授權伺服器；攝影機 Wi-Fi 沒有網際網路時，可離線使用最多 72 小時

## 開始使用

需求：Xcode 27 以上、iOS／iPadOS 16 以上、watchOS 9 以上。

```bash
git clone https://github.com/Thomas980130/Evidence-VIDEO.git
cd Evidence-VIDEO
open "Axon  View.xcodeproj"
```

1. 在 **Signing & Capabilities** 把 iPhone 與 EvidenceWatch 兩個 target 換成你自己的 Team 與 Bundle Identifier。
2. 公開版**不含攝影機密碼**。請在你自己的副本中，填入 `Axon  View/SSHConnectionSecurity.swift` 的 `factoryPassword`，而且不要提交到 git。
3. 選擇 `Axon  View` scheme 與裝置後按 Run，手錶 App 會一起安裝。

App 第一次開啟時需要授權碼。授權伺服器的程式碼不在這個 repo 裡。即時畫面與下載需要真的攝影機，模擬器只能看介面。

## 專案結構

```text
Axon  View/
├── ContentView.swift               首頁、連線、設備管理、設定
├── DeviceConnectionService.swift   連線狀態、Wi-Fi 掃描、重新連線
├── SSHConnectionSecurity.swift     位址檢查、Keychain、主機指紋
├── SSHSessionHealth.swift          偵測連線是否已中斷
├── Body3SSHService.swift           Body 3 的影片與直播
├── Body4SSHService.swift           Body 4 的影片與直播
├── LiveView.swift                  H.264 解碼與即時畫面
├── MediaTransfer.swift             下載進度、儲存與驗證
├── EvidenceWatchRelay.swift        傳送預覽到手錶
├── LicenseService.swift            授權檢查
└── AdaptiveLayout.swift            寬螢幕與摺疊螢幕版面
EvidenceWatch/                      Apple Watch App
Axon  ViewTests/                    單元測試（Swift Testing）
Vendor/                             Citadel 與 swift-nio-ssh（含本專案的小幅修改）
docs/screenshots/                   截圖
```

專案檔名沿用開發初期的名稱，App 顯示的名稱是 Evidence VIDEO。

## 注意

- 請只用在你擁有或已獲授權管理的攝影機。
- 刪除影片無法復原；請遵守你所在單位的證據保存規定。
- 這是獨立開發的專案，與攝影機製造商沒有從屬、合作或背書關係。文中的產品名稱與商標屬於各自的所有人。

## 第三方套件

- [Citadel](https://github.com/orlandos-nl/Citadel)：MIT，授權條款在 `Vendor/Citadel/LICENSE`
- [swift-nio-ssh](https://github.com/Wellz26/swift-nio-ssh)：Apache 2.0，授權條款在 `Vendor/swift-nio-ssh/LICENSE.txt`，修改說明在 `LOCAL_CHANGES.md`
