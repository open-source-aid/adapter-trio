import SwiftUI

/// Sizes and the pure rules of the hero sheet, from Rockit's `DeviceSheet`.
public enum DeviceSheet {
    public static let overhang: CGFloat = 96
    public static let heroHeight: CGFloat = 190
    public static let heroToCard: CGFloat = 16
    public static let cornerRadius: CGFloat = 28
    public static let sidePadding: CGFloat = 16
    public static let bottomPadding: CGFloat = 16
    public static let lineGap: CGFloat = 12
    public static let minHeadroom: CGFloat = 60
    public static let closeDrag: CGFloat = 56
    public static let dim = 0.8
    /// A flick down this fast (points per second) closes from any distance.
    public static let flingSpeed: CGFloat = 500
    public static let rubberBand: CGFloat = 12

    public static func contentTop(
        heroHeight: CGFloat = heroHeight,
        overhang: CGFloat = overhang,
        bottomInset: CGFloat,
        gap: CGFloat = heroToCard
    ) -> CGFloat {
        max(0, heroHeight - overhang - bottomInset) + gap
    }

    public static func height(
        overhang: CGFloat = overhang,
        contentTop: CGFloat,
        contentHeight: CGFloat
    ) -> CGFloat {
        overhang + contentTop + contentHeight + bottomPadding
    }

    public static func shown(_ height: CGFloat, available: CGFloat) -> CGFloat {
        max(0, min(height, available - minHeadroom))
    }

    public static func swipeCloses(dx: CGFloat, dy: CGFloat, threshold: CGFloat = closeDrag) -> Bool {
        dy >= threshold && dy > abs(dx)
    }

    public static func follow(_ dy: CGFloat) -> CGFloat {
        dy >= 0 ? dy : -rubberBand * (1 - exp(dy / 40))
    }

    public static func dragCloses(dx: CGFloat = 0, dy: CGFloat, velocity: CGFloat) -> Bool {
        if velocity <= -flingSpeed { return false }
        if velocity >= flingSpeed, dy > 0, dy > abs(dx) { return true }
        return swipeCloses(dx: dx, dy: dy)
    }
}

private struct HeroSheetShownKey: EnvironmentKey { static let defaultValue = true }

extension EnvironmentValues {
    var heroSheetShown: Bool {
        get { self[HeroSheetShownKey.self] }
        set { self[HeroSheetShownKey.self] = newValue }
    }
}

/// The dim, the card at the bottom and the hero centred over the card's top edge.
public struct HeroSheetFrame<Hero: View, Content: View>: View {
    var overhang: CGFloat?
    var bottomInset: CGFloat = 0
    var heroGap: CGFloat = DeviceSheet.heroToCard
    /// False locks the sheet open: a step in flight a stray tap must not close.
    var dismissable = true
    /// Hold the sheet at least this fraction of the available height.
    var minFraction: CGFloat?
    let onClose: () -> Void
    @ViewBuilder var hero: () -> Hero
    @ViewBuilder var content: () -> Content

    @Environment(\.heroSheetShown) private var shown
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var heroHeight: CGFloat = DeviceSheet.heroHeight
    @State private var contentHeight: CGFloat = 0
    @State private var drag: CGFloat = 0
    @State private var closing = false

    public init(
        overhang: CGFloat? = DeviceSheet.overhang,
        bottomInset: CGFloat = 0,
        heroGap: CGFloat = DeviceSheet.heroToCard,
        dismissable: Bool = true,
        minFraction: CGFloat? = nil,
        onClose: @escaping () -> Void,
        @ViewBuilder hero: @escaping () -> Hero,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.overhang = overhang
        self.bottomInset = bottomInset
        self.heroGap = heroGap
        self.dismissable = dismissable
        self.minFraction = minFraction
        self.onClose = onClose
        self.hero = hero
        self.content = content
    }

    static var cardColour: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    private var lift: CGFloat { overhang ?? heroHeight / 2 }
    private var top: CGFloat {
        DeviceSheet.contentTop(heroHeight: heroHeight, overhang: lift, bottomInset: bottomInset, gap: heroGap)
    }

    public var body: some View {
        GeometryReader { geo in
            let full = DeviceSheet.height(overhang: lift, contentTop: top, contentHeight: contentHeight)
            let available = geo.size.height
            let base = DeviceSheet.shown(full, available: available)
            let height = minFraction.map { max(base, min(available, $0 * available)) } ?? base
            ZStack(alignment: .bottom) {
                Color.black.opacity(shown ? DeviceSheet.dim : 0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { if dismissable { onClose() } }
                    .accessibilityHidden(true)
                ZStack(alignment: .top) {
                    card.padding(.top, lift)
                    hero()
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { heroHeight = $0 }
                        .frame(maxWidth: .infinity)
                        .simultaneousGesture(closeSwipe)
                        .accessibilityAction(named: Text("Close", bundle: .module)) { if dismissable { onClose() } }
                }
                .frame(height: height, alignment: .top)
                .offset(y: shown ? drag : (reduceMotion ? drag : height + geo.safeAreaInsets.bottom + 40))
                .opacity(reduceMotion && !shown ? 0 : 1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .onChange(of: shown) { _, on in if !on { closing = false } }
        .accessibilityAction(.escape) { if dismissable { onClose() } }
    }

    private var closeSwipe: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onChanged { v in
                if dismissable, v.translation.height > abs(v.translation.width) {
                    drag = max(0, v.translation.height)
                }
            }
            .onEnded { v in
                guard dismissable else { return }
                let down = v.translation.height > abs(v.translation.width)
                release(dx: v.translation.width, dy: down ? v.translation.height : 0, velocity: down ? v.velocity.height : 0)
            }
    }

    private func release(dx: CGFloat = 0, dy: CGFloat, velocity: CGFloat) {
        let back = { withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.85)) { drag = 0 } }
        guard DeviceSheet.dragCloses(dx: dx, dy: dy, velocity: velocity) else { back(); return }
        closing = true
        onClose()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            if closing { closing = false; back() }
        }
    }

    private var card: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) { content() }
                .padding(.horizontal, DeviceSheet.sidePadding)
                .padding(.top, top)
                .padding(.bottom, DeviceSheet.bottomPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { h in
                    contentHeight = max(0, h - top - DeviceSheet.bottomPadding)
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            UnevenRoundedRectangle(
                topLeadingRadius: DeviceSheet.cornerRadius,
                topTrailingRadius: DeviceSheet.cornerRadius,
                style: .continuous
            )
            .fill(Self.cardColour)
            .ignoresSafeArea(edges: .bottom)
        )
    }
}

public extension View {
    /// Rockit's `heroSheet(item:)`: a layer of its own, not a system sheet.
    func heroSheet<Item: Equatable, Sheet: View>(
        item: Binding<Item?>,
        @ViewBuilder sheet: @escaping (Item) -> Sheet
    ) -> some View {
        modifier(HeroSheetItemPresenter(item: item, sheet: sheet))
    }
}

private struct HeroSheetItemPresenter<Item: Equatable, Sheet: View>: ViewModifier {
    @Binding var item: Item?
    @ViewBuilder var sheet: (Item) -> Sheet

    @State private var last: Item?
    @State private var cover = false
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var motion: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.38, dampingFraction: 0.9)
    }

    private func instantly(_ change: () -> Void) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t, change)
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                if cover, let showing = item ?? last {
                    sheet(showing)
                        .environment(\.heroSheetShown, shown)
                        .accessibilityAddTraits(.isModal)
                        .onAppear { withAnimation(motion) { shown = true } }
                }
            }
            .onChange(of: item, initial: true) { _, now in
                if let now {
                    last = now
                    shown = false
                    instantly { cover = true }
                } else if cover {
                    withAnimation(motion) { shown = false } completion: {
                        if item == nil { instantly { cover = false } }
                    }
                }
            }
    }
}
