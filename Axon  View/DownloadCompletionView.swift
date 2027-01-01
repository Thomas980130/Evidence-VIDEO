import AVKit
import SwiftUI

struct AxonVideoThumbnailView: View {
    let url: URL
    let size: CGSize

    @State private var image: UIImage?
    @State private var isLoading = true

    init(url: URL, size: CGSize = CGSize(width: 76, height: 43)) {
        self.url = url
        self.size = size
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else if isLoading {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "film")
                    .foregroundStyle(Theme.muted)
            }
        }
        .frame(width: size.width, height: size.height)
        .background(Theme.background.opacity(0.7))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: url) {
            isLoading = true
            image = await AxonVideoThumbnailGenerator.firstFrame(for: url, maximumSize: size)
            isLoading = false
        }
    }
}

struct AxonDownloadCompletionView: View {
    let download: AxonLocalDownload
    let model: String

    @Environment(\.dismiss) private var dismiss
    @State private var isVideoPreviewPresented = false
    @State private var isSavingToPhotos = false
    @State private var resultMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 52))
                        .foregroundStyle(Theme.green)

                    VStack(spacing: 7) {
                        Text("下載完成")
                            .font(.title2.weight(.bold))
                        AxonVideoThumbnailView(url: download.localURL, size: CGSize(width: 180, height: 102))
                        Text(download.name)
                            .font(.body)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                        Text(ByteCountFormatter.string(fromByteCount: download.size, countStyle: .file))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Label("已儲存到 App 文件", systemImage: "folder.fill")
                            .font(.subheadline.weight(.semibold))
                        Text(AxonLocalDownloadStore.filesAppLocation(for: model))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text("也可以在下方的「已下載到 iPhone」清單再次開啟或分享。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))

                    Button {
                        isVideoPreviewPresented = true
                    } label: {
                        Label("開啟影片", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    ShareLink(item: download.localURL) {
                        Label("分享 / 儲存到檔案", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        saveToPhotos()
                    } label: {
                        Label(isSavingToPhotos ? "正在存到照片..." : "存到照片", systemImage: "photo.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(isSavingToPhotos)

                }
                .padding(24)
                .readableWidth(608)
            }
            .navigationTitle("影片已下載")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .sheet(isPresented: $isVideoPreviewPresented) {
            AxonDownloadedVideoPlayer(url: download.localURL, title: download.name)
        }
        .alert("下載影片", isPresented: Binding(
            get: { resultMessage != nil },
            set: { if !$0 { resultMessage = nil } }
        )) {
            Button("了解", role: .cancel) { resultMessage = nil }
        } message: {
            Text(resultMessage ?? "")
        }
    }

    private func saveToPhotos() {
        guard !isSavingToPhotos else { return }
        isSavingToPhotos = true
        Task {
            defer { isSavingToPhotos = false }
            do {
                try await AxonPhotoLibrarySaver.saveVideo(at: download.localURL)
                resultMessage = "影片已存到照片圖庫。"
            } catch {
                resultMessage = error.localizedDescription
            }
        }
    }
}

private struct AxonDownloadedVideoPlayer: View {
    let url: URL
    let title: String

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        NavigationStack {
            Group {
                if let player {
                    VideoPlayer(player: player)
                        .background(.black)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .task(id: url) {
            let player = AVPlayer(url: url)
            self.player = player
            player.play()
        }
        .onDisappear {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
        }
    }
}
