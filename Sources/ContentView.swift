import SwiftUI

struct ContentView: View {
    @StateObject private var model = SpotifyWebViewModel()

    var body: some View {
        SpotifyWebView(model: model)
            .ignoresSafeArea(.container, edges: .bottom)
            .overlay(alignment: .top) {
                if model.isLoading {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(.green)
                }
            }
            .ornament(attachmentAnchor: .scene(.bottom)) {
                HStack(spacing: 16) {
                    Button {
                        model.goBack()
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(!model.canGoBack)
                    .help("Back")

                    Button {
                        model.goForward()
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .disabled(!model.canGoForward)
                    .help("Forward")

                    Button {
                        model.reload()
                    } label: {
                        Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                    }
                    .help(model.isLoading ? "Stop" : "Reload")

                    Button {
                        model.goHome()
                    } label: {
                        Image(systemName: "house")
                    }
                    .help("Spotify Home")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassBackgroundEffect()
            }
    }
}
