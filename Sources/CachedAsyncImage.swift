import SwiftUI
import UIKit

/// Shared in-memory artwork cache so switching between Library, Detail, Search, and Coverflow
/// renders covers immediately with zero flicker or redundant downloads.
@MainActor
final class ArtworkImageCache {
    static let shared = ArtworkImageCache()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 180
        // Cap decoded bitmap RAM (~96 MB) to prevent visionOS jetsam terminations during sleep.
        c.totalCostLimit = 96 * 1024 * 1024
        return c
    }()

    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    func image(for urlString: String) -> UIImage? {
        cache.object(forKey: urlString as NSString)
    }

    func load(_ urlString: String) async -> UIImage? {
        if let cached = cache.object(forKey: urlString as NSString) {
            return cached
        }
        if let existing = inFlight[urlString] {
            return await existing.value
        }
        let task = Task<UIImage?, Never> {
            guard let url = URL(string: urlString) else { return nil }
            let decoded: UIImage? = await Task.detached(priority: .utility) {
                guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
                return UIImage(data: data)?.preparingForDisplay()
            }.value
            return decoded
        }
        inFlight[urlString] = task
        let result = await task.value
        if inFlight[urlString] == task {
            inFlight[urlString] = nil
        }
        if let result {
            let cost = result.cgImage.map { $0.bytesPerRow * $0.height }
                ?? Int(result.size.width * result.size.height * result.scale * result.scale * 4)
            cache.setObject(result, forKey: urlString as NSString, cost: max(cost, 1))
        }
        return result
    }
}

/// Drop-in replacement for `AsyncImage` backed by `ArtworkImageCache.shared`.
struct CachedAsyncImage<Placeholder: View>: View {
    let urlString: String
    @ViewBuilder let placeholder: () -> Placeholder

    @State private var loadedImage: UIImage?
    @State private var loadedURL: String = ""

    private var currentImage: UIImage? {
        if loadedURL == urlString, let loadedImage {
            return loadedImage
        }
        return ArtworkImageCache.shared.image(for: urlString)
    }

    var body: some View {
        Group {
            if let image = currentImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder()
            }
        }
        .task(id: urlString) {
            guard !urlString.isEmpty else {
                loadedImage = nil
                loadedURL = ""
                return
            }
            if let cached = ArtworkImageCache.shared.image(for: urlString) {
                loadedImage = cached
                loadedURL = urlString
                return
            }
            let target = urlString
            let img = await ArtworkImageCache.shared.load(target)
            guard !Task.isCancelled else { return }
            loadedImage = img
            loadedURL = target
        }
    }
}
