import SwiftUI
import UIKit

/// Shared in-memory artwork cache so switching between Library, Detail, Search, and Coverflow
/// renders covers immediately with zero flicker or redundant downloads.
@MainActor
final class ArtworkImageCache {
    static let shared = ArtworkImageCache()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 250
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
        inFlight[urlString] = nil
        if let result {
            cache.setObject(result, forKey: urlString as NSString)
        }
        return result
    }
}

/// Drop-in replacement for `AsyncImage` backed by `ArtworkImageCache.shared`.
struct CachedAsyncImage<Placeholder: View>: View {
    let urlString: String
    @ViewBuilder let placeholder: () -> Placeholder

    @State private var loadedImage: UIImage?

    var body: some View {
        Group {
            if let image = loadedImage ?? ArtworkImageCache.shared.image(for: urlString) {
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
                return
            }
            if let cached = ArtworkImageCache.shared.image(for: urlString) {
                loadedImage = cached
                return
            }
            loadedImage = await ArtworkImageCache.shared.load(urlString)
        }
    }
}
