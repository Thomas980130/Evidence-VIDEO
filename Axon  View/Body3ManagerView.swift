//
//  Body3ManagerView.swift
//  Axon View
//

import SwiftUI

struct Body3ManagerView: View {
    @ObservedObject private var manager: Body3Manager
    @State private var pendingDelete: Body3MediaFile?
    @State private var pendingLocalDelete: AxonLocalDownload?
    @State private var previewFile: Body3MediaFile?
    @State private var completedDownload: AxonLocalDownload?
    @State private var isSavingToPhotos = false
    @State private var photoSaveMessage: String?

    init(manager: Body3Manager) {
        _manager = ObservedObject(wrappedValue: manager)
    }

    var body: some View {
        Form {
            Section("即時畫面") {
                NavigationLink {
                    Body3LiveView(manager: manager)
                } label: {
                    Label("開啟即時畫面", systemImage: "video.fill")
                }
                Text("透過目前攝影機 Wi-Fi 接收 RTP / H.264 畫面。離開畫面時會停止設備端直播。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            mediaControls
            localDownloads
        }
        .scrollContentBackground(.hidden)
        .background(Color(red: 0.06, green: 0.07, blue: 0.09))
        .navigationTitle("Body 3 管理")
        .navigationBarTitleDisplayMode(.inline)
        .alert("確認刪除影片", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )) {
            Button("刪除", role: .destructive) {
                if let pendingDelete { manager.delete(pendingDelete) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text(remoteDeletionMessage)
        }
        .alert("刪除 iPhone 影片？", isPresented: Binding(
            get: { pendingLocalDelete != nil },
            set: { if !$0 { pendingLocalDelete = nil } }
        )) {
            Button("刪除", role: .destructive) {
                if let pendingLocalDelete { manager.deleteLocalDownload(pendingLocalDelete) }
                pendingLocalDelete = nil
            }
            Button("取消", role: .cancel) { pendingLocalDelete = nil }
        } message: {
            Text("將永久刪除 \(pendingLocalDelete?.name ?? "影片")，此操作無法復原。")
        }
        .alert("存到照片", isPresented: Binding(
            get: { photoSaveMessage != nil },
            set: { if !$0 { photoSaveMessage = nil } }
        )) {
            Button("了解", role: .cancel) { photoSaveMessage = nil }
        } message: {
            Text(photoSaveMessage ?? "")
        }
        .sheet(item: Binding(
            get: { manager.thumbnailPreview },
            set: { if $0 == nil { manager.dismissThumbnailPreview() } }
        )) { preview in
            H264ThumbnailPreviewView(preview: preview)
        }
        .sheet(item: $previewFile) { file in
            AxonRemoteVideoPreviewView(title: file.name) { proxy in
                try await manager.makePreviewURL(for: file, proxy: proxy)
            }
        }
        .sheet(item: $completedDownload) { download in
            AxonDownloadCompletionView(download: download, model: "Body3")
        }
        .onAppear { manager.reloadLocalDownloads() }
        .onChange(of: manager.lastTransfer?.localURL) { localURL in
            guard let localURL, let transfer = manager.lastTransfer else { return }
            completedDownload = AxonLocalDownload(
                localURL: localURL,
                size: transfer.bytes,
                modifiedAt: Date()
            )
        }
    }

    private var mediaControls: some View {
        Section("設備影片") {
            Button("重新讀取設備影片") { manager.loadMedia() }
                .disabled(isBusy)
            if let progress = manager.transferProgress {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: progress.fractionCompleted)
                    HStack(spacing: 16) {
                        Button(manager.isTransferActive ? "暫停" : "繼續") {
                            if manager.isTransferActive {
                                manager.pauseDownload()
                            } else {
                                manager.resumeInterruptedDownloadIfNeeded()
                            }
                        }
                        Spacer()
                        Button("取消下載", role: .destructive) {
                            manager.cancelDownload()
                        }
                    }
                    Text("\(bytes(progress.bytesTransferred)) / \(bytes(progress.totalBytes)) · \(speed(progress.bytesPerSecond))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if case .failed = manager.state {
                        Label(manager.state.title, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(Theme.red)
                    }
                    if manager.isTransferActive && progress.fractionCompleted >= 1 {
                        Text("資料已接收，正在驗證完整性並儲存到 iPhone…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if case .working = manager.state {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(manager.state.title)
                }
                .font(.footnote)
                .foregroundStyle(Theme.blue)
            } else if case .failed = manager.state {
                Label(manager.state.title, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(Theme.red)
            }
            if manager.media.isEmpty {
                Text(manager.hasLoadedMedia ? "設備目前沒有可用影片" : "尚未載入影片清單")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(manager.userVisibleMedia) { file in
                HStack(spacing: 12) {
                    Button { previewFile = file } label: {
                        ZStack {
                            if let thumbnail = manager.inlineThumbnail(for: file) {
                                H264ThumbnailTileView(preview: thumbnail)
                            } else {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(Theme.background.opacity(0.7))
                                    .overlay {
                                        if manager.isInlineThumbnailPending(for: file) {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Image(systemName: "film")
                                                .foregroundStyle(Theme.muted)
                                        }
                                    }
                            }
                        }
                        .frame(width: 76, height: 43)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Theme.blue)
                    .accessibilityLabel("影片第一幀預覽")
                    .accessibilityHint("點擊可低流量預覽 \(file.name)，列表圖片由設備縮圖產生")
                    .disabled(isBusy)
                    .task(id: manager.canLoadInlineThumbnails) {
                        manager.requestInlineThumbnail(for: file)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.name)
                            .lineLimit(1)
                        Text("\(bytes(file.size))\(file.modifiedAt.map { " · \($0.formatted(date: .numeric, time: .shortened))" } ?? "")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { manager.download(file) } label: {
                        Image(systemName: "arrow.down.to.line.compact")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("下載影片")
                    .accessibilityHint("將 \(file.name) 下載到 iPhone")
                    .disabled(isBusy)
                    if file.remotePath.hasPrefix("/data/evidences/") {
                        Button(role: .destructive) { pendingDelete = file } label: {
                            Image(systemName: "trash")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("刪除影片")
                        .accessibilityHint("從設備刪除 \(file.name)")
                        .disabled(isBusy)
                    }
                }
            }
            if manager.hasMoreUserVisibleMedia {
                Text("影片數量較多，列表先顯示最近的 120 部；重新整理可取得最新清單。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text("下載會優先使用 SFTP，失敗時改用 SSH；中斷後會保留進度，下次從已完成的位元組繼續，完成後再驗證完整大小。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let transfer = manager.lastTransfer {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("最後下載", value: "\(bytes(transfer.bytes)) · 大小已驗證")
                        .font(.caption)
                    HStack {
                        Button {
                            completedDownload = AxonLocalDownload(
                                localURL: transfer.localURL,
                                size: transfer.bytes,
                                modifiedAt: Date()
                            )
                        } label: {
                            Label("開啟", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderless)
                        ShareLink(item: transfer.localURL) {
                            Label("分享 / 儲存", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.borderless)
                        Button {
                            saveToPhotos(transfer.localURL)
                        } label: {
                            Label(isSavingToPhotos ? "正在儲存…" : "存到照片", systemImage: "photo.badge.plus")
                        }
                        .buttonStyle(.borderless)
                        .disabled(isSavingToPhotos)
                    }
                }
            }
        }
    }

    private var localDownloads: some View {
        Section("已下載到 iPhone") {
            Button("重新讀取已下載影片") { manager.reloadLocalDownloads() }
            if manager.localDownloads.isEmpty {
                Text("尚未找到已完成的本機影片")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(manager.localDownloads) { file in
                HStack(spacing: 12) {
                    Button { completedDownload = file } label: {
                        ZStack(alignment: .bottomTrailing) {
                            AxonVideoThumbnailView(url: file.localURL)
                            Image(systemName: "play.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.white)
                                .background(Circle().fill(Theme.blue).padding(-3))
                                .padding(3)
                        }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Theme.green)
                    .accessibilityLabel("開啟已下載影片 \(file.name)")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.name)
                            .lineLimit(1)
                        Text("\(bytes(file.size))\(file.modifiedAt.map { " · \($0.formatted(date: .numeric, time: .shortened))" } ?? "")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    ShareLink(item: file.localURL) {
                        Image(systemName: "square.and.arrow.up")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("分享已下載影片")
                    Button(role: .destructive) { pendingLocalDelete = file } label: {
                        Image(systemName: "trash")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("刪除已下載影片")
                }
            }
            Text(AxonLocalDownloadStore.filesAppLocation(for: "Body3"))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func saveToPhotos(_ url: URL) {
        guard !isSavingToPhotos else { return }
        isSavingToPhotos = true
        Task {
            defer { isSavingToPhotos = false }
            do {
                try await AxonPhotoLibrarySaver.saveVideo(at: url)
                photoSaveMessage = "影片已存到照片圖庫。"
            } catch {
                photoSaveMessage = error.localizedDescription
            }
        }
    }

    private var isBusy: Bool {
        if case .connecting = manager.state { return true }
        if case .working = manager.state { return true }
        return false
    }

    private var remoteDeletionMessage: String {
        guard let pendingDelete,
              AxonRemoteMediaDeletion.target(for: pendingDelete.remotePath)?.removesDirectory == true else {
            return "此操作無法復原，將從設備移除 \(pendingDelete?.name ?? "影片")。"
        }
        return "此操作無法復原，將刪除影片所在的整個設備資料夾，包括同資料夾內的參數檔案。"
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func speed(_ value: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(max(0, value)), countStyle: .file) + "/秒"
    }
}
