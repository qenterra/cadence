import QenTerraMediaComponents
import SwiftUI

enum HomeHorizontalShelfEdge: Hashable {
    case leading
    case trailing
}

struct HomeShelfDirections: Equatable {
    let canScrollBack: Bool
    let canScrollForward: Bool

    init(visibleRect: CGRect = .zero, contentWidth: CGFloat = 0) {
        let tolerance: CGFloat = 2
        let overflows = visibleRect.width > 0 && contentWidth > visibleRect.width + tolerance
        canScrollBack = overflows && visibleRect.minX > tolerance
        canScrollForward = overflows && visibleRect.maxX < contentWidth - tolerance
    }

    func preservingFocus(_ current: HomeHorizontalShelfEdge?) -> HomeHorizontalShelfEdge? {
        switch current {
        case .leading where !canScrollBack: canScrollForward ? .trailing : nil
        case .trailing where !canScrollForward: canScrollBack ? .leading : nil
        default: current
        }
    }
}

struct HomeHorizontalShelf<Content: View>: View {
    @ViewBuilder let content: Content

    @State private var directions = HomeShelfDirections()
    @FocusState private var focusedEdge: HomeHorizontalShelfEdge?

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ScrollViewReader { proxy in
            ZStack {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 0) {
                        Color.clear
                            .frame(width: 0, height: 1)
                            .id(HomeHorizontalShelfEdge.leading)
                        HStack(alignment: .top, spacing: CadenceLayout.contentGap) {
                            content
                        }
                        Color.clear
                            .frame(width: 0, height: 1)
                            .id(HomeHorizontalShelfEdge.trailing)
                    }
                }
                .scrollIndicators(.hidden)
                .onScrollGeometryChange(for: HomeShelfDirections.self) { geometry in
                    HomeShelfDirections(visibleRect: geometry.visibleRect, contentWidth: geometry.contentSize.width)
                } action: { _, updated in
                    let nextFocus = updated.preservingFocus(focusedEdge)
                    directions = updated
                    if focusedEdge != nextFocus {
                        focusedEdge = nextFocus
                    }
                }

                if directions.canScrollBack || directions.canScrollForward {
                    HStack {
                        if directions.canScrollBack {
                            shelfArrow(systemImage: "chevron.backward", label: "Scroll to Start") {
                                proxy.scrollTo(HomeHorizontalShelfEdge.leading, anchor: .leading)
                            }
                            .focused($focusedEdge, equals: .leading)
                        }
                        Spacer()
                        if directions.canScrollForward {
                            shelfArrow(systemImage: "chevron.forward", label: "Scroll to End") {
                                proxy.scrollTo(HomeHorizontalShelfEdge.trailing, anchor: .trailing)
                            }
                            .focused($focusedEdge, equals: .trailing)
                        }
                    }
                    .padding(.horizontal, 8)
                    .allowsHitTesting(true)
                }
            }
        }
    }

    private func shelfArrow(
        systemImage: String,
        label: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
        }
        .buttonStyle(HomeShelfArrowStyle())
        .accessibilityLabel(label)
    }
}

struct HomeShelfArrowFeedback {
    let glyphScale: CGFloat
    let emphasizesOutline: Bool
    let releaseDuration: Double?

    init(isPressed: Bool, reduceMotion: Bool) {
        glyphScale = isPressed && !reduceMotion ? 0.94 : 1
        emphasizesOutline = isPressed
        releaseDuration = isPressed || reduceMotion ? nil : CadenceTheme.motionPress
    }
}

private struct HomeShelfArrowStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let feedback = HomeShelfArrowFeedback(
            isPressed: configuration.isPressed,
            reduceMotion: reduceMotion
        )
        return configuration.label
            .scaleEffect(feedback.glyphScale)
            .animation(
                feedback.releaseDuration.map { .easeOut(duration: $0) },
                value: configuration.isPressed
            )
            .frame(width: 36, height: 52)
            .background(.regularMaterial, in: Capsule())
            .overlay {
                Capsule().strokeBorder(
                    feedback.emphasizesOutline ? Color.primary : CadenceTheme.separator,
                    lineWidth: feedback.emphasizesOutline ? 1.5 : 0.5
                )
            }
            .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
            .contentShape(Rectangle())
    }
}
