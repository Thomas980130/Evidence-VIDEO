import AVKit
import Combine
import SwiftUI

@MainActor
private final class AxonRemoteVideoPreviewModel: ObservableObject {
    nonisolated deinit {} // See AGENTS.md: isolated deinit crash before iOS 26.4

    let proxy = AxonLoopbackMediaProxy()
    @Published var player: AVPlayer?
    @Published var isLoading = true
    @Published var errorMessage: String?

    func attach(_ url: URL) {
        guard errorMessage == nil else { return }
        let player = AVPlayer(url: url)
        self.player = player
        isLoading = false
        player.play()
    }

    func fail(_ error: Error) {
        isLoading = false
        errorMessage = error.localizedDescription
    }

    func stop() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        let proxy = self.proxy
        Task { await proxy.stop() }
    }
}

struct AxonRemoteVideoPreviewView: View {
    let title: String
    let prepare: @MainActor (AxonLoopbackMediaProxy) async throws -> URL
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = AxonRemoteVideoPreviewModel()
    @State private var acceptsPlayback = true

    var body: some View {
        NavigationStack {
            Group {
                if let player = model.player {
                    VideoPlayer(player: player)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .background(.black)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else if model.isLoading {
                    VStack(spacing: 14) {
                        ProgressView()
                        Text("正在建立低畫質預覽")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 220)
                } else {
                    EvidenceEmptyStateView(
                        title: "預覽無法播放",
                        systemImage: "video.slash",
                        message: model.errorMessage ?? "設備未回傳可播放的 MP4 資料。"
                    )
                }
            }
            .padding(20)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .task {
            do {
                let url = try await prepare(model.proxy)
                guard !Task.isCancelled, acceptsPlayback else {
                    model.stop()
                    return
                }
                model.attach(url)
            } catch is CancellationError {
                model.stop()
            } catch {
                if acceptsPlayback { model.fail(error) }
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                acceptsPlayback = false
                model.stop()
            }
        }
        .onDisappear {
            model.stop()
        }
    }
}
