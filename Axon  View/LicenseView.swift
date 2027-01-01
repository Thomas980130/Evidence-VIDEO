import SwiftUI

struct LicenseActivationView: View {
    @EnvironmentObject private var licenseService: LicenseService
    @State private var licenseKey = ""

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("EVIDENCE VIDEO")
                        .font(.system(size: 38, weight: .light))
                        .padding(.top, max(proxy.safeAreaInsets.top + 28, 52))

                    Spacer(minLength: 90)

                    VStack(alignment: .leading, spacing: 18) {
                        Text("授權碼").font(.title2.weight(.bold))
                        Text("輸入發行端提供的 License Key 以啟用這台 iPhone。首次啟用需要網路連線。")
                            .foregroundStyle(Theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                        keyField
                        Button(action: activate) {
                            HStack(spacing: 10) {
                                if licenseService.isBusy || licenseService.accessState == .checking {
                                    ProgressView().tint(.white)
                                }
                                Text(licenseService.isBusy ? "正在授權…" : "授權")
                            }
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .frame(height: 56)
                        }
                        .buttonStyle(PrimaryButtonStyle())
                        .disabled(licenseService.isBusy || licenseService.accessState == .checking || !LicenseKeyFormat.isValid(licenseKey))

                        if let message = licenseService.message {
                            Label(message, systemImage: "exclamationmark.triangle.fill")
                                .font(.subheadline)
                                .foregroundStyle(Theme.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if licenseService.accessState == .unavailable {
                            Button("重新驗證") { Task { await licenseService.refreshCurrent() } }
                                .foregroundStyle(Theme.blue)
                        }
                    }

                    Spacer(minLength: 90)
                    Text("如果授權失敗，請聯絡管理員詢問。")
                        .font(.subheadline)
                        .foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, max(proxy.safeAreaInsets.bottom + 24, 36))
                }
                .padding(.horizontal, 28)
                .readableWidth(616)
                .frame(minHeight: proxy.size.height, alignment: .top)
            }
        }
        .background(Theme.background.ignoresSafeArea())
    }

    private var keyField: some View {
        TextField("輸入 License Key", text: $licenseKey)
            .font(.system(.body, design: .monospaced))
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            .keyboardType(.asciiCapable)
            .submitLabel(.go)
            .onSubmit(activate)
        .padding(.horizontal, 16)
        .frame(height: 58)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.12)))
    }

    private func activate() {
        guard !licenseService.isBusy else { return }
        let normalized = LicenseKeyFormat.normalized(licenseKey)
        licenseKey = normalized
        Task {
            await licenseService.activate(licenseKey: normalized)
            if licenseService.hasAppAccess {
                licenseKey = ""
            }
        }
    }
}

struct CameraLicenseMismatchView: View {
    let device: CameraDevice
    @EnvironmentObject private var licenseService: LicenseService
    @EnvironmentObject private var deviceService: DeviceConnectionService

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "video.badge.exclamationmark")
                .font(.system(size: 50)).foregroundStyle(Theme.red)
            Text("此攝影機無法使用").font(.title2.weight(.bold))
            Text("目前授權只允許使用已登記清單內的攝影機。請確認型號與序號，或聯絡管理員修改授權資料。")
                .font(.subheadline).foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
            VStack(spacing: 12) {
                identityRow("授權設備", expectedCamera)
                identityRow("目前連線", "\(device.modelName) · \(device.serialNumber)")
            }
            .padding(18)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
            Button { deviceService.disconnect() } label: {
                Label("斷開攝影機", systemImage: "link.badge.minus")
                    .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 15)
            }
            .foregroundStyle(.white)
            .background(Theme.red, in: RoundedRectangle(cornerRadius: 8))
            Spacer()
        }
        .padding(.horizontal, 24)
        .background(Theme.background.ignoresSafeArea())
    }

    private var expectedCamera: String {
        guard let cameras = licenseService.entitlement?.cameras, !cameras.isEmpty else { return "未取得" }
        return cameras.map { "\($0.model) · \($0.serial)" }.joined(separator: "\n")
    }

    private func identityRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title).foregroundStyle(Theme.muted)
            Spacer()
            Text(value).font(.system(.subheadline, design: .monospaced).weight(.semibold))
                .multilineTextAlignment(.trailing)
        }
    }
}

struct LicenseDetailsView: View {
    @EnvironmentObject private var licenseService: LicenseService
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsLogout = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 14) {
                    Label("授權使用中", systemImage: "checkmark.shield.fill")
                        .font(.headline).foregroundStyle(Theme.green)
                    detailRow("狀態", licenseService.statusSummary)
                    Text("登記攝影機")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.muted)
                    if let cameras = licenseService.entitlement?.cameras {
                        ForEach(cameras, id: \.storageKey) { camera in
                            detailRow(camera.model, camera.serial, monospaced: true)
                        }
                    }
                }
                .padding(18)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))

                Text("登出只會移除此 iPhone 內的登入狀態，不會解除伺服器上的手機綁定。授權碼仍無法在其他手機使用，除非管理員從後台解除綁定。")
                    .font(.footnote).foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Button(role: .destructive) { confirmsLogout = true } label: {
                    Label("登出授權", systemImage: "rectangle.portrait.and.arrow.right")
                        .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 15)
                }
                .foregroundStyle(.white)
                .background(Theme.red, in: RoundedRectangle(cornerRadius: 8))
            }
            .padding(20)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("授權")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("登出此 iPhone 的授權？", isPresented: $confirmsLogout, titleVisibility: .visible) {
            Button("登出授權", role: .destructive) {
                licenseService.logout()
                dismiss()
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("此操作不會解除手機綁定。")
        }
    }

    private func detailRow(_ title: String, _ value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .top) {
            Text(title).foregroundStyle(Theme.muted)
            Spacer()
            Text(value)
                .font(monospaced ? .system(.subheadline, design: .monospaced) : .subheadline)
                .multilineTextAlignment(.trailing).textSelection(.enabled)
        }
    }
}

struct LicenseAnnouncementDialog: View {
    let announcement: LicenseAnnouncement
    let dismiss: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.72)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Image(systemName: icon)
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(color)
                    .frame(width: 58, height: 58)
                    .background(color.opacity(0.14), in: Circle())

                Text("系統公告")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(color)
                    .padding(.top, 16)

                Text(announcement.title)
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                    .padding(.top, 7)

                ScrollView {
                    Text(announcement.body)
                        .font(.body)
                        .foregroundStyle(Theme.muted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxHeight: 210)
                .padding(.top, 14)

                Divider()
                    .overlay(.white.opacity(0.1))
                    .padding(.vertical, 20)

                Button(action: dismiss) {
                    Label("我知道了", systemImage: "checkmark")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                }
                .buttonStyle(PrimaryButtonStyle())
            }
            .padding(24)
            .frame(maxWidth: 360)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(.white.opacity(0.12), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.5), radius: 28, y: 14)
            .padding(.horizontal, 24)
        }
        .accessibilityAddTraits(.isModal)
    }

    private var icon: String {
        switch announcement.severity.lowercased() {
        case "important": "exclamationmark.triangle.fill"
        case "maintenance": "wrench.and.screwdriver.fill"
        default: "megaphone.fill"
        }
    }

    private var color: Color {
        announcement.severity.lowercased() == "important" ? Theme.red : Theme.blue
    }
}
