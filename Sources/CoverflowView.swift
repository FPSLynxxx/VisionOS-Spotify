import SwiftUI

struct CoverflowView: View {
    @ObservedObject var model: SpotifyWebViewModel

    @State private var selectedIndex: Int = 0
    @State private var dragOffset: CGFloat = 0

    private var items: [CoverflowItem] {
        model.cachedCoverflowItems
    }

    var body: some View {
        VStack(spacing: 24) {
            // Top subtle exit pill
            HStack {
                Spacer()
                Button {
                    model.toggleCoverflow()
                } label: {
                    Label("Back to Library", systemImage: "square.grid.2x2")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .glassBackgroundEffect(in: Capsule(), displayMode: model.isFrameless ? .never : .always)
            }
            .padding(.horizontal, 28)

            Spacer(minLength: 0)

            if items.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "rectangle.stack.fill")
                        .font(.system(size: 48))
                        .foregroundStyle(.white.opacity(0.7))
                    Text("Open Home or Library first to load your albums & mixes")
                        .font(.headline)
                        .foregroundStyle(.white.opacity(0.85))
                }
                .padding(32)
                .glassBackgroundEffect(
                    in: RoundedRectangle(cornerRadius: 26, style: .continuous),
                    displayMode: model.isFrameless ? .never : .always
                )
            } else {
                // 3D Spatial Fanned Coverflow Carousel. Cards are laid out on a continuous position, so a
                // drag scrubs through many covers at once and a flick carries on with momentum.
                ZStack {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        let delta = Double(index) - position
                        if abs(delta) <= 3.5 {
                            coverflowCard(item: item, delta: delta)
                                .zIndex(10 - abs(delta))
                                .onTapGesture {
                                    if index == selectedIndex {
                                        model.openCoverflowItem(item)
                                    } else {
                                        withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
                                            selectedIndex = index
                                        }
                                    }
                                }
                        }
                    }
                }
                .frame(height: 440)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 8)
                        .onChanged { value in
                            dragOffset = value.translation.width
                        }
                        .onEnded { value in
                            // Flick momentum: land where the predicted end of the swipe points.
                            let target = (Double(selectedIndex) - Double(value.predictedEndTranslation.width / Self.pointsPerCard)).rounded()
                            withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
                                selectedIndex = Int(min(max(target, 0), Double(items.count - 1)))
                                dragOffset = 0
                            }
                        }
                )

                // Left / Right Eye-Tracking Stepper Buttons
                HStack(spacing: 18) {
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                            selectedIndex = max(0, selectedIndex - 1)
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .bold))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .glassBackgroundEffect(in: Circle(), displayMode: model.isFrameless ? .never : .always)
                    .disabled(selectedIndex <= 0)

                    Text("\(min(selectedIndex + 1, items.count)) / \(items.count)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassBackgroundEffect(in: Capsule(), displayMode: model.isFrameless ? .never : .always)

                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                            selectedIndex = min(items.count - 1, selectedIndex + 1)
                        }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 16, weight: .bold))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .glassBackgroundEffect(in: Circle(), displayMode: model.isFrameless ? .never : .always)
                    .disabled(selectedIndex >= items.count - 1)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 16)
        .onChange(of: items.count) { _, newCount in
            if selectedIndex >= newCount {
                selectedIndex = max(0, newCount - 1)
            }
        }
    }

    /// Horizontal drag distance that moves the carousel by one cover.
    private static let pointsPerCard: CGFloat = 120

    /// Fractional carousel position: the selected index shifted by the live drag.
    private var position: Double {
        let raw = Double(selectedIndex) - Double(dragOffset / Self.pointsPerCard)
        return min(max(raw, -0.4), Double(max(items.count - 1, 0)) + 0.4)
    }

    private func coverflowCard(item: CoverflowItem, delta: Double) -> some View {
        let absDelta = abs(delta)
        let sign: Double = delta < 0 ? -1 : 1
        // Interpolate continuously: the center card is flat; within one step it turns to ±34° and
        // slides out to ±210pt, beyond that cards stack every 115pt and shrink.
        let angle = -34 * max(-1, min(1, delta))
        let scale = absDelta <= 1 ? 1.0 - 0.14 * absDelta : max(0.68, 0.86 - (absDelta - 1) * 0.11)
        let xOffset = absDelta <= 1 ? delta * 210 : sign * (210 + (absDelta - 1) * 115)
        let opacity = absDelta <= 1 ? 1.0 - 0.12 * absDelta : max(0.45, 0.88 - (absDelta - 1) * 0.22)
        let isCenter = absDelta < 0.5

        return VStack(spacing: 12) {
            AsyncImage(url: URL(string: item.artworkURL)) { image in
                image
                    .resizable()
                    .aspectRatio(1, contentMode: .fill)
            } placeholder: {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.white.opacity(0.1))
            }
            .frame(width: 300, height: 300)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

            VStack(spacing: 3) {
                Text(item.title)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }
            }
            .frame(width: 290)
        }
        .padding(14)
        .frame(width: 328)
        .glassBackgroundEffect(
            in: RoundedRectangle(cornerRadius: 24, style: .continuous),
            displayMode: model.isFrameless ? .never : .always
        )
        .overlay {
            if !model.isFrameless {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(.white.opacity(isCenter ? 0.34 : 0.18), lineWidth: 1)
            }
        }
        .shadow(color: .black.opacity(isCenter ? 0.42 : 0.22), radius: isCenter ? 28 : 14, y: 12)
        .scaleEffect(scale)
        .rotation3DEffect(.degrees(angle), axis: (x: 0, y: 1, z: 0), perspective: 0.55)
        .offset(x: xOffset)
        .opacity(opacity)
    }
}
