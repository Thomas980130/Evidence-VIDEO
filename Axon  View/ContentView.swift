import SwiftUI

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var deviceService = DeviceConnectionService()
    @StateObject private var licenseService = LicenseService()
    @State private var isShowingLaunchAnimation = true
    @State private var navigationPath = NavigationPath()
    @State private var navigationGeneration = UUID()

    var body: some View {
        ZStack {
            Group {
                if licenseService.hasAppAccess {
                    NavigationStack(path: $navigationPath) {
                        HomeView()
                    }
                    .id(navigationGeneration)
                } else {
                    LicenseActivationView()
                }
            }
            .environmentObject(deviceService)
            .environmentObject(licenseService)
            .accessibilityHidden(isShowingLaunchAnimation)
            .allowsHitTesting(!isShowingLaunchAnimation)

            if isShowingLaunchAnimation {
                AxonLaunchAnimationView {
                    withAnimation(.easeOut(duration: 0.2)) {
                        isShowingLaunchAnimation = false
                    }
                }
                .transition(.opacity)
                .zIndex(1)
            }
        }
        .preferredColorScheme(.dark)
        .tint(Theme.blue)
        .sheet(item: Binding(
            get: { deviceService.pendingHostKey },
            set: { if $0 == nil { deviceService.rejectPendingHostKey() } }
        )) { prompt in
            SSHHostKeyConfirmationView(
                prompt: prompt,
                onTrust: deviceService.approvePendingHostKey,
                onCancel: deviceService.rejectPendingHostKey
            )
        }
        .overlay {
            if let announcement = licenseService.pendingAnnouncement {
                LicenseAnnouncementDialog(
                    announcement: announcement,
                    dismiss: licenseService.dismissAnnouncement
                )
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .zIndex(2)
            }
        }
        .onChange(of: deviceService.successfulConnectionID) { _ in
            navigationPath = NavigationPath()
            navigationGeneration = UUID()
        }
        .animation(.easeOut(duration: 0.2), value: licenseService.pendingAnnouncement?.id)
        .onChange(of: scenePhase) { phase in
            updateWatchAccess(phase: phase, hasAccess: licenseService.hasAppAccess)
            switch phase {
            case .active:
                deviceService.sceneDidBecomeActive()
                Task { await licenseService.refreshCurrent() }
            case .background:
                deviceService.sceneDidEnterBackground()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
        .task {
            EvidenceWatchRelay.shared.activate()
            await licenseService.bootstrap()
            updateWatchAccess(phase: scenePhase, hasAccess: licenseService.hasAppAccess)
            await licenseService.runPeriodicRefresh()
        }
        .onChange(of: licenseService.hasAppAccess) { access in
            updateWatchAccess(phase: scenePhase, hasAccess: access)
        }
    }

    private func updateWatchAccess(phase: ScenePhase, hasAccess: Bool) {
        EvidenceWatchRelay.shared.setAllowed(
            phase == .active && hasAccess,
            deniedStatus: hasAccess
                ? "請解鎖 iPhone，並回到 Evidence VIDEO 的即時畫面"
                : "請先在 iPhone 完成 Evidence VIDEO 授權"
        )
    }
}

private struct AxonLaunchAnimationView: View {
    let completion: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: LaunchPhase = .initial
    @State private var completed = false

    fileprivate enum LaunchPhase {
        case initial
        case shutterSweep
        case titleVisible
        case finishing
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                AxonLaunchPalette.background
                    .ignoresSafeArea()

                AxonLaunchShutter(progress: shutterProgress)
                    .fill(AxonLaunchPalette.shutter)

                AxonLaunchLogoBadge()
                    .frame(width: 174, height: 174)

                Text("EVIDENCE VIDEO")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .tracking(2.2)
                    .foregroundStyle(.white)
                    .opacity(titleOpacity)
                    .offset(y: 112)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .task { await play() }
    }

    private var titleOpacity: Double {
        switch phase {
        case .initial, .shutterSweep: 0
        case .titleVisible, .finishing: 1
        }
    }

    private var shutterProgress: CGFloat {
        switch phase {
        case .initial:
            0
        case .shutterSweep, .titleVisible, .finishing:
            1
        }
    }

    @MainActor
    private func play() async {
        guard !completed else { return }

        if reduceMotion {
            finish()
            return
        }

        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        withAnimation(.timingCurve(0.68, 0.02, 0.32, 1, duration: 0.5)) {
            phase = .shutterSweep
        }

        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.16)) {
            phase = .titleVisible
        }

        try? await Task.sleep(for: .milliseconds(340))
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.16)) {
            phase = .finishing
        }

        try? await Task.sleep(for: .milliseconds(160))
        guard !Task.isCancelled else { return }
        finish()
    }

    @MainActor
    private func finish() {
        guard !completed else { return }
        completed = true
        completion()
    }
}

private enum AxonLaunchPalette {
    static let background = Color(red: 0.035, green: 0.055, blue: 0.082)
    static let shutter = Color(red: 0.075, green: 0.115, blue: 0.165)
}

private struct AxonLaunchLogoBadge: View {
    var body: some View {
        Image("EvidenceLaunchMark")
            .renderingMode(.original)
            .resizable()
            .scaledToFit()
            .frame(width: 174, height: 174)
    }
}

private struct AxonLaunchShutter: Shape {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let startTop = rect.maxX + rect.height * 0.5
        let endTop = rect.minX - rect.height * 0.5
        let leadingTop = startTop + (endTop - startTop) * progress
        let leadingBottom = leadingTop - rect.height * 0.5

        var path = Path()
        path.move(to: CGPoint(x: leadingTop, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: leadingBottom, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}


private struct HomeView: View {
    @EnvironmentObject private var service: DeviceConnectionService
    @EnvironmentObject private var licenseService: LicenseService

    var body: some View {
        // Keep both roots alive while a connection changes state. Replacing the
        // NavigationStack root was dismissing the Wi-Fi connection page even
        // though the SSH session itself remained connected.
        ZStack {
            DisconnectedHomeView()
                .opacity(service.isConnected ? 0 : 1)
                .allowsHitTesting(!service.isConnected)
                .accessibilityHidden(service.isConnected)
            connectedContent
                .opacity(service.isConnected ? 1 : 0)
                .allowsHitTesting(service.isConnected)
                .accessibilityHidden(!service.isConnected)
        }
        .background(Theme.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }

    @ViewBuilder
    private var connectedContent: some View {
        if let device = service.connectedDevice,
           licenseService.hasAccess(to: device) {
            ConnectedHomeView()
        } else if let device = service.connectedDevice {
            CameraLicenseMismatchView(device: device)
        } else {
            Color.clear
        }
    }
}

private struct DisconnectedHomeView: View {
    @EnvironmentObject private var service: DeviceConnectionService

    private var isConnecting: Bool { service.state == .connecting || service.state == .scanning }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                NavigationLink { SettingsView() } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.title2).frame(width: 52, height: 52)
                        .background(.white.opacity(0.12), in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.14)))
                }
                .accessibilityLabel("設定")
                Spacer()
                Text("連接攝影機").font(.title2.weight(.semibold))
                Spacer()
                Color.clear.frame(width: 52, height: 52)
            }
            .padding(.horizontal, 24).padding(.top, 18)
            Spacer()
            Image(systemName: "bolt.fill")
                .font(.system(size: 48, weight: .medium)).foregroundStyle(Theme.blue)
                .shadow(color: Theme.blue.opacity(0.3), radius: 15)
            Text(service.lostDevice.map { "\($0.modelName) 連線已中斷" } ?? "您的攝影機目前未連接到您的 iPhone")
                .font(.title3.weight(.medium)).multilineTextAlignment(.center)
                .foregroundStyle(.white.opacity(0.85)).padding(.top, 28).padding(.horizontal, 42)
            Text(service.lostDevice == nil ? "加入攝影機 Wi-Fi 後，透過 SSH 管理設備" : service.connectionStatus)
                .font(.subheadline).foregroundStyle(Theme.muted).padding(.top, 10)
                .multilineTextAlignment(.center).padding(.horizontal, 28)
            Spacer()
            if service.lostDevice != nil {
                Button(action: service.reconnectLostDevice) {
                    HStack(spacing: 10) {
                        if isConnecting { ProgressView().tint(.white) }
                        Text(isConnecting ? "正在重新連線…" : "重新連線")
                    }
                    .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 19)
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(isConnecting)
                .readableWidth()
                .padding(.horizontal, 28).padding(.bottom, 12)
            }
            NavigationLink { CameraConnectionView() } label: {
                Text("連接攝影機").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 19)
            }
            .buttonStyle(PrimaryButtonStyle()).readableWidth()
            .padding(.horizontal, 28).padding(.bottom, 12)
            NavigationLink { DeviceManagementView() } label: {
                Label("設備管理", systemImage: "rectangle.3.group")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
            }
            .buttonStyle(SecondaryButtonStyle())
            .readableWidth()
            .padding(.horizontal, 28)
            .padding(.bottom, 28)
        }
    }
}

private struct ConnectedHomeView: View {
    @EnvironmentObject private var service: DeviceConnectionService
    @EnvironmentObject private var licenseService: LicenseService

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("EVIDENCE VIDEO").font(.caption.weight(.bold)).foregroundStyle(Theme.blue)
                        Text(service.connectedDevice?.modelName ?? "攝影機").font(.title2.weight(.bold))
                    }
                    Spacer()
                    NavigationLink { SettingsView() } label: {
                        Image(systemName: "gearshape").font(.title3).frame(width: 44, height: 44).background(Theme.card, in: Circle())
                    }
                    .accessibilityLabel("設定")
                }.padding(.top, 14)
                connectionCard
                Button(action: service.disconnect) {
                    Label("斷開連接", systemImage: "link.badge.minus")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                }
                .foregroundStyle(.white)
                .background(Theme.red, in: RoundedRectangle(cornerRadius: 8))
                NavigationLink { DeviceManagementView() } label: { DashboardRow(icon: "rectangle.3.group", title: "設備管理", subtitle: "查看已記錄設備並再次連接") }
                NavigationLink { ActiveSSHManagerView() } label: { DashboardRow(icon: "video.fill", title: "影片與即時畫面", subtitle: "下載、刪除與查看設備畫面") }
                HStack {
                    Label("授權狀態", systemImage: "checkmark.shield.fill")
                        .foregroundStyle(Theme.green)
                    Spacer()
                    Text(licenseService.statusSummary)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.muted)
                }
                .padding(15)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
            }.padding(.horizontal, 20).padding(.bottom, 30).readableWidth(720)
        }
    }

    private var connectionCard: some View {
        HStack(spacing: 16) {
            Image(systemName: "terminal.fill")
                .font(.system(size: 30))
                .foregroundStyle(Theme.green)
            VStack(alignment: .leading, spacing: 4) {
                Text("SSH 已連線").font(.headline)
                Text(service.connectionStatus).font(.subheadline).foregroundStyle(Theme.muted)
            }
            Spacer()
            VStack(spacing: 3) {
                Image(systemName: "wifi").font(.title3)
                Text(service.connectedDevice?.host ?? "--").font(.caption2.weight(.bold))
            }.foregroundStyle(Theme.blue)
        }
        .padding(18).background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct ActiveSSHManagerView: View {
    @EnvironmentObject private var service: DeviceConnectionService
    @EnvironmentObject private var licenseService: LicenseService

    var body: some View {
        // Keep the page after a lost session: finished downloads can still be
        // shared once the iPhone has left the camera Wi-Fi.
        let device = service.connectedDevice ?? service.lostDevice
        if let device, !licenseService.hasAccess(to: device) {
            CameraLicenseMismatchView(device: device)
        } else {
            Group {
                switch device?.modelName {
                case "BODY 3":
                    Body3ManagerView(manager: service.body3Manager)
                case "BODY 4":
                    Body4ManagerView(manager: service.body4Manager)
                default:
                    ConnectionRequiredView()
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if service.lostDevice != nil { LostSessionBanner() }
            }
        }
    }
}

private struct LostSessionBanner: View {
    @EnvironmentObject private var service: DeviceConnectionService

    private var isConnecting: Bool { service.state == .connecting || service.state == .scanning }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "wifi.slash").foregroundStyle(Theme.red)
            Text(service.connectionStatus)
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
            if isConnecting {
                ProgressView()
            } else {
                Button("重新連線", action: service.reconnectLostDevice)
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Theme.card)
    }
}

private struct CameraConnectionView: View {
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(CameraModel.allCases) { camera in
                    NavigationLink { WiFiDirectConnectView(camera: camera) } label: {
                        CameraSelectionRow(camera: camera)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .background(Color.black)
        .navigationTitle("選擇您的攝影機")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct DeviceManagementView: View {
    @EnvironmentObject private var service: DeviceConnectionService
    @State private var selectedIndex = 0
    @State private var pendingForget: SavedCamera?

    var body: some View {
        Group {
            if service.savedDevices.isEmpty {
                EvidenceEmptyStateView(
                    title: "尚無設備記錄",
                    systemImage: "rectangle.3.group",
                    message: "完成 SSH 連線後，設備會出現在這裡。"
                )
            } else {
                TabView(selection: $selectedIndex) {
                    ForEach(Array(service.savedDevices.enumerated()), id: \.element.id) { index, camera in
                        savedCameraCard(camera)
                            .readableWidth()
                            .tag(index)
                            .padding(.horizontal, 20)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .automatic))
            }
        }
        .background(Theme.background)
        .navigationTitle("設備管理")
        .navigationBarTitleDisplayMode(.inline)
        .alert("移除設備記錄？", isPresented: Binding(
            get: { pendingForget != nil },
            set: { if !$0 { pendingForget = nil } }
        )) {
            Button("移除", role: .destructive) {
                if let camera = pendingForget { service.forget(camera) }
                pendingForget = nil
            }
            Button("取消", role: .cancel) { pendingForget = nil }
        } message: {
            Text("只會移除 App 內的設備記錄，不會刪除攝影機中的資料。")
        }
    }

    private func savedCameraCard(_ camera: SavedCamera) -> some View {
        VStack(spacing: 20) {
            CameraModelGlyph(modelName: camera.modelName)
                .frame(width: 188, height: 168)
            VStack(spacing: 6) {
                Text(camera.modelName)
                    .font(.title2.weight(.bold))
                Text(camera.serialNumber ?? camera.name)
                    .font(.subheadline)
                    .foregroundStyle(Theme.muted)
                Text(camera.lastKnownIP.map { "最近 IP：\($0)" } ?? "尚未找到 Wi-Fi IP")
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
            }
            if service.connectedDevice?.id == camera.id {
                NavigationLink { ActiveSSHManagerView() } label: {
                    Label("影片與即時畫面", systemImage: "video.fill")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(PrimaryButtonStyle())
            } else if service.state == .connecting {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(Theme.blue)
                    Text("正在連接設備…")
                        .font(.headline)
                        .foregroundStyle(Theme.blue)
                    Text("正在等待 SSH 授權，請保持攝影機 Wi-Fi 連線。")
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            } else {
                Button {
                    service.reconnect(camera)
                } label: {
                    Label("再次連接", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(service.state == .connecting)
            }
            Button("移除設備記錄", role: .destructive) {
                pendingForget = camera
            }
            .font(.subheadline)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
    }

}

private struct WiFiDirectConnectView: View {
    let camera: CameraModel

    var body: some View {
        WiFiConnectContent(camera: camera)
    }
}

private struct WiFiConnectContent: View {
    let camera: CameraModel
    @EnvironmentObject private var service: DeviceConnectionService
    @State private var host = ""
    @State private var username = AxonCredentials.username
    @State private var password = ""

    private var credentials: SSHCredentials {
        SSHCredentials(username: username, password: password)
    }

    var body: some View {
        Form {
            Section("攝影機 Wi-Fi") {
                Label("請先在 iPhone 的 Wi-Fi 設定加入攝影機網路。", systemImage: "wifi")
                    .foregroundStyle(Theme.blue)
                Text("攝影機 Wi-Fi 常態開啟後，可直接搜尋 SSH 或輸入固定 IP 連線。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("SSH 認證") {
                TextField("帳號", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.username)
                SecureField("密碼", text: $password)
                    .textContentType(.password)
                Text("帳號與密碼只在這次初始連線使用；密碼會安全保存於此 iPhone 的 Keychain，進入設備管理後不需要再輸入。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("SSH 端點") {
                TextField("IPv4、IPv6 或 fe80::...%en0", text: $host)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                Text("支援 IPv4、IPv6 與 IPv6 link-local scope，例如 fe80::1%en0。首次連線會要求確認 SSH 主機指紋。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("搜尋會先快速檢查常見位址；若未找到，會自動精確掃描目前網段。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    service.searchAndConnectSSH(modelName: camera.name, credentials: credentials)
                } label: {
                    Label(service.isSearchingWiFi ? "正在搜尋 SSH..." : "搜尋並連接", systemImage: "network")
                }
                .disabled(
                    service.isSearchingWiFi ||
                    service.state == .connecting ||
                    service.isConnected ||
                    !credentials.isValid
                )
                if let ip = service.discoveredWiFiIP {
                    Text("已找到：\(ip)")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
            Section {
                Button {
                    let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !normalized.isEmpty else { return }
                    service.connectSSH(modelName: camera.name, host: normalized, credentials: credentials)
                } label: {
                    Label(service.state == .connecting ? "正在連接..." : "連接 \(camera.name)", systemImage: "arrow.right.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .disabled(
                    host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    service.state == .connecting ||
                    service.isConnected ||
                    !credentials.isValid
                )
            } footer: {
                Text("SSH 驗證成功後會自動返回首頁；連線會維持到你按首頁的斷開連接。")
            }
            if service.state == .connecting || service.state == .scanning || service.connectionStatus != "尚未連接" {
                Section("連線狀態") {
                    if service.state == .connecting || service.state == .scanning {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(service.connectionStatus)
                        }
                    } else {
                        Text(service.connectionStatus)
                            .foregroundStyle(service.state == .connected ? Theme.green : Theme.red)
                    }
                }
            }
            if service.isConnected {
                Section {
                    NavigationLink { ActiveSSHManagerView() } label: {
                        Label("開啟影片與即時畫面", systemImage: "video.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .foregroundStyle(Theme.blue)
                } footer: {
                    Text("已連線後，下載影片、刪除影片與即時畫面會直接使用目前的 SSH 連線。")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Wi-Fi 連線")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if host.isEmpty { host = service.rememberedHost(for: camera.name) ?? "" }
            if password.isEmpty { password = service.savedPassword }
        }
        .onChange(of: service.discoveredWiFiIP) { ip in
            if let ip { host = ip }
        }
    }
}

private struct SSHHostKeyConfirmationView: View {
    let prompt: SSHHostKeyPrompt
    let onTrust: () -> Void
    let onCancel: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 22) {
                Image(systemName: "key.horizontal.fill")
                    .font(.system(size: 38))
                    .foregroundStyle(Theme.blue)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 12)

                Text(prompt.replacesExistingKey ? "SSH 主機金鑰已變更" : "確認 SSH 主機")
                    .font(.title2.weight(.bold))
                Text(
                    prompt.replacesExistingKey
                        ? "設備目前提供的主機金鑰與上次連線不同。請比對本次指紋；確認後只信任這次 SSH 連線。"
                        : "請比對設備提供的 SSH 指紋；確認後只信任這次 SSH 連線。下次連線會重新確認。"
                )
                    .font(.subheadline)
                    .foregroundStyle(Theme.muted)

                VStack(alignment: .leading, spacing: 12) {
                    hostKeyRow(title: "主機", value: prompt.host)
                    hostKeyRow(title: "演算法", value: prompt.algorithm)
                    hostKeyRow(title: "指紋", value: prompt.fingerprint, monospaced: true)
                }
                .padding(16)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))

                Spacer()

                Button {
                    onTrust()
                    dismiss()
                } label: {
                    Label("信任並連接", systemImage: "checkmark.shield.fill")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 15)
                }
                .buttonStyle(PrimaryButtonStyle())

                Button("取消") {
                    onCancel()
                    dismiss()
                }
                .foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 10)
            }
            .padding(24)
            .readableWidth(608)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("主機金鑰")
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled()
    }

    private func hostKeyRow(title: String, value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.muted)
            Text(value)
                .font(monospaced ? .system(.footnote, design: .monospaced) : .subheadline)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SettingsView: View {
    @EnvironmentObject private var service: DeviceConnectionService
    @EnvironmentObject private var licenseService: LicenseService
    @AppStorage("axon.selectedAgency") private var selectedAgency = "未設定"
    @State private var activeNotice: SettingsNotice?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 25) {
                SettingsGroup(title: "攝影機") {
                    NavigationLink { CameraConnectionView() } label: { SettingsRow(icon: "video.fill", title: service.connectedDevice?.modelName ?? "連接攝影機", subtitle: service.isConnected ? "SSH 已連線" : "尚未連接", chevron: true) }
                }
                SettingsGroup(title: "裝置與資料") {
                    mediaAndLiveLink
                    Button { activeNotice = .watchPreview } label: {
                        SettingsRow(icon: "applewatch", title: "Apple Watch 預覽", subtitle: "在配對手錶觀看即時畫面", chevron: true)
                    }
                }
                SettingsGroup(title: "支援") {
                    Button { activeNotice = .contactDevelopment } label: {
                        SettingsRow(icon: "questionmark.circle", title: "聯絡我們", subtitle: "功能開發中", chevron: true)
                    }
                }
                SettingsGroup(title: "帳號") {
                    NavigationLink { AgencySelectionView(selection: $selectedAgency) } label: {
                        SettingsRow(icon: "building.2", title: "單位", subtitle: selectedAgency, chevron: true)
                    }
                }
                SettingsGroup(title: "授權") {
                    NavigationLink { LicenseDetailsView() } label: {
                        SettingsRow(
                            icon: "checkmark.shield",
                            title: "Evidence VIDEO 授權",
                            subtitle: licenseService.statusSummary,
                            chevron: true
                        )
                    }
                }
            }.padding(20).readableWidth(720)
        }
        .background(Theme.background).navigationTitle("設定").navigationBarTitleDisplayMode(.inline)
        .alert(activeNotice?.title ?? "", isPresented: Binding(
            get: { activeNotice != nil },
            set: { if !$0 { activeNotice = nil } }
        )) {
            Button("知道了", role: .cancel) { activeNotice = nil }
        } message: {
            Text(activeNotice?.message ?? "")
        }
    }

    @ViewBuilder private var mediaAndLiveLink: some View {
        if service.isConnected {
            NavigationLink { ActiveSSHManagerView() } label: { SettingsRow(icon: "video.fill", title: "影片與即時畫面", subtitle: "下載、刪除與查看設備畫面", chevron: true) }
        } else {
            Button { activeNotice = .notConnected } label: { SettingsRow(icon: "video.fill", title: "影片與即時畫面", subtitle: "尚未連接設備", chevron: true) }
        }
    }

    private enum SettingsNotice {
        case notConnected
        case contactDevelopment
        case watchPreview

        var title: String {
            switch self {
            case .notConnected: "尚未連接設備"
            case .contactDevelopment: "功能開發中"
            case .watchPreview: "Apple Watch 即時預覽"
            }
        }

        var message: String {
            switch self {
            case .notConnected: "請先加入攝影機 Wi-Fi 並完成 SSH 連線，才能管理影片與即時畫面。"
            case .contactDevelopment: "聯絡我們功能正在開發，完成後會在這裡提供客服方式。"
            case .watchPreview: (EvidenceWatchRelay.shared.companionProblem().map { "目前狀態：\($0)\n\n" } ?? "") + "請先在配對 Apple Watch 安裝 Evidence VIDEO，並在 iPhone 開啟攝影機即時畫面，再打開手錶 App。\n\n預覽通常每 1 至 2 秒更新一張，依攝影機與連線速度而定。直播期間 iPhone 不會自動鎖定；手動鎖屏、切到背景或離開即時畫面頁會停止預覽。需要 watchOS 9 或以上。"
            }
        }
    }
}

private struct DashboardRow: View {
    let icon: String; let title: String; let subtitle: String; var value: String? = nil
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.title3).foregroundStyle(Theme.blue).frame(width: 40, height: 40).background(Theme.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) { Text(title).font(.headline); Text(subtitle).font(.caption).foregroundStyle(Theme.muted) }
            Spacer(); if let value { Text(value).font(.caption.weight(.bold)).foregroundStyle(Theme.blue) }; Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.muted)
        }.padding(15).background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct SettingsGroup<Content: View>: View {
    let title: String; @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 9) { Text(title.uppercased()).font(.caption.weight(.bold)).foregroundStyle(Theme.muted).padding(.leading, 4); VStack(spacing: 1) { content }.background(Theme.card, in: RoundedRectangle(cornerRadius: 8)) }
    }
}

private struct SettingsRow: View {
    let icon: String; let title: String; let subtitle: String; var chevron = false
    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: icon).frame(width: 22).foregroundStyle(Theme.blue)
            VStack(alignment: .leading, spacing: 3) { Text(title).foregroundStyle(Theme.text); Text(subtitle).font(.caption).foregroundStyle(Theme.muted) }
            Spacer(); if chevron { Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.muted) }
        }.padding(.horizontal, 14).padding(.vertical, 13).contentShape(Rectangle())
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.foregroundStyle(.white).background(configuration.isPressed ? Theme.blue.opacity(0.75) : Theme.blue, in: RoundedRectangle(cornerRadius: 8)).scaleEffect(configuration.isPressed ? 0.98 : 1) }
}

private struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.font(.headline).foregroundStyle(Theme.text).background(configuration.isPressed ? Theme.card.opacity(0.6) : Theme.card, in: RoundedRectangle(cornerRadius: 8)) }
}

private struct ConnectionRequiredView: View {
    var body: some View {
        EvidenceEmptyStateView(
            title: "尚未連接設備",
            systemImage: "network.slash",
            message: "請先加入攝影機 Wi-Fi 並完成 SSH 連線，才能管理影片與即時畫面。"
        )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(30)
    }
}

struct EvidenceEmptyStateView: View {
    let title: String
    let systemImage: String
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 36, weight: .regular))
                .foregroundStyle(Theme.muted)
            Text(title)
                .font(.headline)
                .foregroundStyle(Theme.text)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(30)
    }
}

private enum CameraModel: String, CaseIterable, Identifiable {
    case body4, body3

    var id: String { rawValue }
    var name: String {
        switch self {
        case .body4: "BODY 4"
        case .body3: "BODY 3"
        }
    }
}

private struct CameraSelectionRow: View {
    let camera: CameraModel

    var body: some View {
        HStack(spacing: 18) {
            CameraModelGlyph(modelName: camera.name)
                .frame(width: 142, height: 144)
            Text(camera.name)
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 27, weight: .light))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 22)
        .frame(maxWidth: .infinity, minHeight: 192)
        .background(Theme.cameraSelection)
    }
}

private struct CameraModelGlyph: View {
    let modelName: String

    private var isSlim: Bool {
        let name = modelName.replacingOccurrences(of: " ", with: "").uppercased()
        return name.contains("MINI") || name.contains("FLEX")
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: isSlim ? 18 : 24, style: .continuous)
                .fill(Color(red: 0.11, green: 0.16, blue: 0.22))
                .overlay {
                    RoundedRectangle(cornerRadius: isSlim ? 18 : 24, style: .continuous)
                        .stroke(Theme.blue.opacity(0.5), lineWidth: 2)
                }

            VStack(spacing: isSlim ? 12 : 18) {
                ZStack {
                    Circle()
                        .fill(Theme.background)
                        .overlay(Circle().stroke(Theme.green, lineWidth: 5))
                    Circle()
                        .fill(Theme.blue.opacity(0.8))
                        .frame(width: isSlim ? 28 : 42, height: isSlim ? 28 : 42)
                }
                .frame(width: isSlim ? 54 : 76, height: isSlim ? 54 : 76)

                HStack(spacing: 7) {
                    Capsule().fill(Theme.green).frame(width: 28, height: 5)
                    Capsule().fill(Theme.green.opacity(0.45)).frame(width: 15, height: 5)
                }
            }
        }
        .aspectRatio(isSlim ? 0.82 : 0.72, contentMode: .fit)
        .accessibilityLabel("攝影機示意圖，\(modelName)")
    }
}

enum Theme {
    static let background = Color(red: 0.06, green: 0.07, blue: 0.09)
    static let card = Color(red: 0.13, green: 0.15, blue: 0.19)
    static let cameraSelection = Color(red: 0.23, green: 0.25, blue: 0.28)
    static let blue = Color(red: 0.16, green: 0.43, blue: 0.84)
    static let green = Color(red: 0.18, green: 0.78, blue: 0.58)
    static let red = Color(red: 0.91, green: 0.26, blue: 0.28)
    static let text = Color.white.opacity(0.93)
    static let muted = Color.white.opacity(0.52)
}

#Preview { ContentView() }
