import Foundation
import Photos

enum AxonPhotoLibrarySaver {
    enum Error: LocalizedError {
        case notAuthorized
        case missingFile

        var errorDescription: String? {
            switch self {
            case .notAuthorized: "沒有照片圖庫寫入權限，影片仍保留在 App 文件中。"
            case .missingFile: "找不到已下載的影片檔案。"
            }
        }
    }

    static func saveVideo(at url: URL) async throws {
        guard FileManager.default.fileExists(atPath: url.path) else { throw Error.missingFile }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw Error.notAuthorized }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .video, fileURL: url, options: nil)
        }
    }
}
