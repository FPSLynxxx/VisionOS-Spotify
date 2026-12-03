import SwiftUI

/// Classic Apple Cover Flow reimagined for visionOS:
/// - True 3D stereo depth via `.offset(z:)` (center card floats +90pt forward toward the user)
/// - Continuous `Animatable` curve interpolation so flicks and taps sweep every card *along* the
///   Cover Flow path (folding flat to 0° at center, then tilting to ±48° into the side decks)
/// - Specular Liquid Glass card bevel + subtle bottom reflection matching Apple Music visionOS
struct CoverflowView: View {
    @ObservedObject var model: SpotifyWebViewModel

    @State private var selectedIndex: Int = 0
    @State private var dragOffset: CGFloat = 0

    private var items: [CoverflowItem] {
        model.cachedCoverflowItems
    }

    /// Horizontal drag distance that scrubs the deck by one album cover.
    private static let pointsPerCard: CGFloat = 115

    /// Continuous fractional deck position (animated along the true 3D Cover Flow curve).
    private var targetPosition: Double {
        let raw = Double(selectedIndex) - Double(dragOffset / Self.pointsPerCard)
        return min(max(raw, -0.45), Double(max(items.count - 1, 0)) + 0.45)
    }

    var body: some View {
        VStack(spacing: 16) {
            // Subtle top bar: counter + Back to Library pill
            HStack {
                if !items.isEmpty {
                    Text("\(min(selectedIndex + 1, items.count)) / \(items.count)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassBackgroundEffect(in: Capsule(), displayMode: model.isFrameless ? .never : .always)
                }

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
                ZStack {
                    AppleCoverflowDeck(
                        items: items,
                        position: targetPosition,
                        isFrameless: model.isFrameless,
                        onSelect: { index, item in
                            if index == selectedIndex {
                                model.openCoverflowItem(item)
                            } else {
                                withAnimation(.spring(response: 0.44, dampingFraction: 0.84)) {
                                    selectedIndex = index
                                }
                            }
                        }
                    )

                    // Subtle side eye-tracking chevrons flanking the deck
                    HStack {
                        stepperButton("chevron.left", disabled: selectedIndex <= 0) {
                            withAnimation(.spring(response: 0.40, dampingFraction: 0.84)) {
                                selectedIndex = max(0, selectedIndex - 1)
                            }
                        }
                        Spacer()
                        stepperButton("chevron.right", disabled: selectedIndex >= items.count - 1) {
                            withAnimation(.spring(response: 0.40, dampingFraction: 0.84)) {
                                selectedIndex = min(items.count - 1, selectedIndex + 1)
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                    .offset(z: 40)
                }
                .frame(height: 520)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { value in
                            dragOffset = value.translation.width
                        }
                        .onEnded { value in
                            // Classic Apple flick momentum: project velocity along the deck and snap cleanly.
                            let velocityCards = Double(value.predictedEndTranslation.width / Self.pointsPerCard)
                            let target = (Double(selectedIndex) - velocityCards).rounded()
                            withAnimation(.spring(response: 0.48, dampingFraction: 0.85)) {
                                selectedIndex = Int(min(max(target, 0), Double(items.count - 1)))
                                dragOffset = 0
                            }
                        }
                )
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
        .onChange(of: items.count) { _, newCount in
            if selectedIndex >= newCount {
                selectedIndex = max(0, newCount - 1)
            }
        }
    }

    private func stepperButton(_ icon: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.white.opacity(disabled ? 0.25 : 0.88))
                .frame(width: 48, height: 48)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .glassBackgroundEffect(in: Circle(), displayMode: model.isFrameless ? .never : .always)
        .disabled(disabled)
    }
}

/// `Animatable` deck view so SwiftUI interpolates `position` frame-by-frame along the exact
/// 3D Cover Flow curve (never cutting straight across between indices).
private struct AppleCoverflowDeck: View, Animatable {
    let items: [CoverflowItem]
    var position: Double
    let isFrameless: Bool
    let onSelect: (Int, CoverflowItem) -> Void

    var animatableData: Double {
        get { position }
        set { position = newValue }
    }

    private static func cleanSubtitle(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["Album • ", "Single • ", "EP • ", "Album · ", "Single · ", "EP · "] {
            if trimmed.hasPrefix(prefix) {
                return String(trimmed.dropFirst(prefix.count))
            }
        }
        return trimmed
    }

    var body: some View {
        ZStack {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let delta = Double(index) - position
                if abs(delta) <= 4.2 {
                    coverCard(item: item, delta: delta)
                        .zIndex(20.0 - abs(delta))
                        .onTapGesture {
                            onSelect(index, item)
                        }
                }
            }
        }
    }

    private func coverCard(item: CoverflowItem, delta: Double) -> some View {
        let absDelta = abs(delta)
        let sign: Double = delta < 0 ? -1 : 1
        let isCenter = absDelta < 0.35

        // Apple Cover Flow signature S-curve: cards stay steeply angled (±48°) in the side decks,
        // then sweep rapidly flat to 0° as they glide into the center hero slot.
        let normalizedTilt = tanh(delta * 1.55)
        let angle = -48.0 * normalizedTilt

        // Generous separation around the hero card (±245pt), then tight stacked "record crate"
        // spacing (±96pt per card) receding into the wings.
        let xOffset: CGFloat = {
            if absDelta <= 1.0 {
                // Smooth ease-out curve from center to first neighbor
                let t = absDelta
                let curved = t * (2.0 - t) * 0.35 + t * 0.65
                return CGFloat(sign * curved * 248.0)
            }
            return CGFloat(sign * (248.0 + (absDelta - 1.0) * 96.0))
        }()

        // True visionOS 3D stereo depth: hero card floats +95pt forward; side cards step back.
        let zOffset: CGFloat = {
            if absDelta <= 1.0 {
                let smooth = cos(absDelta * .pi * 0.5)
                return CGFloat(95.0 * smooth - 25.0 * (1.0 - smooth))
            }
            return CGFloat(-25.0 - (absDelta - 1.0) * 42.0)
        }()

        let scale: CGFloat = {
            if absDelta <= 1.0 {
                return CGFloat(1.0 - 0.13 * absDelta)
            }
            return CGFloat(max(0.62, 0.87 - (absDelta - 1.0) * 0.085))
        }()

        let opacity: Double = {
            if absDelta <= 1.0 {
                return 1.0 - 0.08 * absDelta
            }
            return max(0.0, 0.92 - (absDelta - 1.0) * 0.24)
        }()

        return VStack(spacing: 0) {
            // Card body matching Apple Music visionOS reference (crisp rounded artwork + glass footer)
            VStack(spacing: 12) {
                CachedAsyncImage(urlString: item.artworkURL) {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.white.opacity(0.1))
                }
                .frame(width: 332, height: 332)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .shadow(color: .black.opacity(0.28), radius: 12, y: 6)

                VStack(spacing: 3) {
                    Text(item.title)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                    let artistText = Self.cleanSubtitle(item.subtitle)
                    if !artistText.isEmpty {
                        Text(artistText)
                            .font(.headline.weight(.medium))
                            .foregroundStyle(Color.white.opacity(0.72))
                            .lineLimit(1)
                    }
                }
                .multilineTextAlignment(.center)
                .frame(width: 316)
                .padding(.bottom, 4)
            }
            .padding(12)
            .frame(width: 356)
            .glassBackgroundEffect(
                in: RoundedRectangle(cornerRadius: 26, style: .continuous),
                displayMode: isFrameless ? .never : .always
            )
            .overlay {
                if !isFrameless {
                    // Specular glass edge highlight so tilted side cards catch light cleanly
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(isCenter ? 0.45 : 0.30),
                                    Color.white.opacity(0.10),
                                    Color.white.opacity(isCenter ? 0.22 : 0.14)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.25
                        )
                }
            }
            .shadow(color: .black.opacity(isCenter ? 0.46 : 0.24), radius: isCenter ? 32 : 14, y: 14)

            // Subtle classic Apple Cover Flow mirror reflection of the bottom edge of the cover
            if !isFrameless && absDelta < 2.2 {
                CachedAsyncImage(urlString: item.artworkURL) {
                    Color.clear
                }
                .frame(width: 332, height: 332)
                .scaleEffect(y: -1)
                .frame(width: 332, height: 54, alignment: .top)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .mask(
                    LinearGradient(
                        colors: [Color.white.opacity(isCenter ? 0.22 : 0.12), Color.clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .padding(.top, 4)
                .allowsHitTesting(false)
            }
        }
        .scaleEffect(scale)
        .rotation3DEffect(
            .degrees(angle),
            axis: (x: 0, y: 1, z: 0),
            anchor: delta < 0 ? .trailing : .leading,
            perspective: 0.48
        )
        .offset(x: xOffset)
        .offset(z: zOffset)
        .opacity(opacity)
    }
}
