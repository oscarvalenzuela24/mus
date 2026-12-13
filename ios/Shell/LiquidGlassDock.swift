import SwiftUI
import UIKit

enum DockTab: String, CaseIterable, Identifiable {
    case home
    case library
    case downloads
    case search

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "Inicio"
        case .library: return "Biblioteca"
        case .downloads: return "Descargas"
        case .search: return "Buscar"
        }
    }

    var symbol: String {
        switch self {
        case .home: return "house.fill"
        case .library: return "music.note.list"
        case .downloads: return "arrow.down.circle.fill"
        case .search: return "magnifyingglass"
        }
    }

    static let primaryTabs: [DockTab] = [.home, .library, .downloads]
}

@MainActor
final class LiquidGlassDockState: ObservableObject {
    @Published var activeTab: DockTab = .home
    @Published var isVisible: Bool = true
    @Published var showMiniPlayer: Bool = false
    @Published var trackTitle: String = ""
    @Published var trackArtist: String = ""
    @Published var isPlaying: Bool = false
    @Published var progress: Double = 0
    @Published var artwork: UIImage? = nil
}

struct LiquidGlassDockView: View {
    @ObservedObject var state: LiquidGlassDockState
    let onSelectTab: (DockTab) -> Void
    let onExpandPlayer: () -> Void
    let onPlayPause: () -> Void
    let onNext: () -> Void

    @Namespace private var tabNamespace

    var body: some View {
        Group {
            if state.isVisible {
                dockStack
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.86), value: state.isVisible)
        .animation(.spring(response: 0.34, dampingFraction: 0.84), value: state.showMiniPlayer)
        .animation(.spring(response: 0.30, dampingFraction: 0.82), value: state.activeTab)
    }

    @ViewBuilder
    private var dockStack: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 14) {
                VStack(spacing: 10) {
                    if state.showMiniPlayer && !state.trackTitle.isEmpty {
                        miniPlayerBar
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    navigationRow
                }
            }
        } else {
            VStack(spacing: 10) {
                if state.showMiniPlayer && !state.trackTitle.isEmpty {
                    miniPlayerBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                navigationRow
            }
        }
    }

    private var miniPlayerBar: some View {
        HStack(spacing: 11) {
            Button(action: onExpandPlayer) {
                HStack(spacing: 10) {
                    coverThumb
                    VStack(alignment: .leading, spacing: 1) {
                        Text(state.trackTitle)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if !state.trackArtist.isEmpty {
                            Text(state.trackArtist)
                                .font(.system(size: 11.5, weight: .regular))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Abrir reproductor, \(state.trackTitle)")

            Button {
                hapticLight()
                onPlayPause()
            } label: {
                Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .musSymbolSwap()
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(state.isPlaying ? "Pausar" : "Reproducir")

            Button {
                hapticLight()
                onNext()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 32, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Siguiente")
        }
        .padding(.leading, 8)
        .padding(.trailing, 10)
        .frame(height: 54)
        .simultaneousGesture(
            DragGesture(minimumDistance: 24).onEnded { v in
                let dx = v.translation.width, dy = v.translation.height
                if dy < -28, abs(dy) > abs(dx) {
                    hapticLight(); onExpandPlayer()
                } else if dx < -44, abs(dx) > abs(dy) {
                    hapticLight(); onNext()
                }
            }
        )
        .overlay(alignment: .bottom) {
            GeometryReader { geo in
                let clamped = min(max(state.progress, 0), 1)
                Capsule()
                    .fill(Color.primary.opacity(0.32))
                    .frame(width: max(0, (geo.size.width - 36) * clamped), height: 2)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 2)
            }
            .allowsHitTesting(false)
        }
        .musGlassCapsule(interactive: true)
    }

    @ViewBuilder
    private var coverThumb: some View {
        if let img = state.artwork {
            Image(uiImage: img)
                .resizable()
                .scaledToFill()
                .frame(width: 38, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .transition(.opacity)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.primary.opacity(0.12))
                Image(systemName: "music.note")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 38, height: 38)
        }
    }

    private var navigationRow: some View {
        HStack(spacing: 12) {
            HStack(spacing: 2) {
                ForEach(DockTab.primaryTabs) { tab in
                    let selected = state.activeTab == tab
                    Button {
                        hapticLight()
                        state.activeTab = tab
                        onSelectTab(tab)
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: tab.symbol)
                                .font(.system(size: 17, weight: selected ? .semibold : .medium))
                            Text(tab.title)
                                .font(.system(size: 10, weight: selected ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(0.78))
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(Color.primary.opacity(0.11))
                                    .matchedGeometryEffect(id: "musActiveTab", in: tabNamespace)
                            }
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tab.title)
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                }
            }
            .padding(5)
            .frame(height: 58)
            .musGlassCapsule(interactive: true)

            let searchSelected = state.activeTab == .search
            Button {
                hapticLight()
                state.activeTab = .search
                onSelectTab(.search)
            } label: {
                Image(systemName: DockTab.search.symbol)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(searchSelected ? Color.accentColor : Color.primary)
                    .frame(width: 58, height: 58)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .musGlassCircle(interactive: true, highlighted: searchSelected)
            .accessibilityLabel("Buscar")
        }
    }

    private func hapticLight() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

private extension View {
    /// Play/pausa con transición de símbolo en iOS 17+; en versiones anteriores, igual que antes.
    @ViewBuilder
    func musSymbolSwap() -> some View {
        if #available(iOS 17.0, *) {
            self.contentTransition(.symbolEffect(.replace))
        } else {
            self
        }
    }

    @ViewBuilder
    func musGlassCapsule(interactive: Bool = true) -> some View {
        if #available(iOS 26.0, *) {
            if interactive {
                self.glassEffect(.regular.interactive(), in: Capsule())
            } else {
                self.glassEffect(.regular, in: Capsule())
            }
        } else {
            self
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
        }
    }

    @ViewBuilder
    func musGlassCircle(interactive: Bool = true, highlighted: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            if highlighted {
                self.glassEffect(.regular.tint(.accentColor.opacity(0.22)).interactive(), in: Circle())
            } else if interactive {
                self.glassEffect(.regular.interactive(), in: Circle())
            } else {
                self.glassEffect(.regular, in: Circle())
            }
        } else {
            self
                .background(.ultraThinMaterial, in: Circle())
                .overlay(
                    Circle().strokeBorder(
                        highlighted ? Color.accentColor.opacity(0.55) : Color.white.opacity(0.18),
                        lineWidth: highlighted ? 1.2 : 0.75
                    )
                )
                .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
        }
    }
}

/// Controlador de montaje seguro sobre WKWebView:
/// se ancla solo al borde inferior con tamaño intrínseco, así los gestos y el scroll
/// en el resto de la pantalla siguen llegando intactos al WKWebView.
@MainActor
final class LiquidGlassDockHost {
    let state = LiquidGlassDockState()
    let hostingController: UIHostingController<LiquidGlassDockView>

    init(
        onSelectTab: @escaping (DockTab) -> Void,
        onExpandPlayer: @escaping () -> Void,
        onPlayPause: @escaping () -> Void,
        onNext: @escaping () -> Void
    ) {
        let root = LiquidGlassDockView(
            state: state,
            onSelectTab: onSelectTab,
            onExpandPlayer: onExpandPlayer,
            onPlayPause: onPlayPause,
            onNext: onNext
        )
        let hc = UIHostingController(rootView: root)
        hc.view.backgroundColor = .clear
        hc.view.translatesAutoresizingMaskIntoConstraints = false
        if #available(iOS 16.0, *) {
            hc.sizingOptions = .intrinsicContentSize
        }
        self.hostingController = hc
    }

    func mount(in parent: UIViewController) {
        parent.addChild(hostingController)
        parent.view.addSubview(hostingController.view)
        NSLayoutConstraint.activate([
            hostingController.view.leadingAnchor.constraint(equalTo: parent.view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: parent.view.trailingAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: parent.view.safeAreaLayoutGuide.bottomAnchor),
        ])
        hostingController.didMove(toParent: parent)
    }

    /// Altura reservada para inyectar en CSS (`--mus-dock-h`) y que las listas no queden tapadas.
    var reservedBottomInsetPx: Int {
        guard state.isVisible else { return 0 }
        return (state.showMiniPlayer && !state.trackTitle.isEmpty) ? 142 : 76
    }
}
