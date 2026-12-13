import Combine
import SwiftUI
import UIKit

// =============================================================================
// mus iOS — Dock 100 % nativo (Camino 1)
//
// Sustituye a LiquidGlassDock.swift (bórralo del proyecto: este archivo
// redeclara DockTab y LiquidGlassDockState).
//
//  • UITabBarController de UIKit: en iOS 26 trae de serie el Liquid Glass
//    flotante, el arrastre del dedo entre pestañas y el círculo de Buscar
//    separado (UISearchTab). En iOS 18–25 es la tab bar clásica; en iOS < 18,
//    la tab bar de siempre con 4 items.
//  • Mini-player: UITabAccessory en iOS 26 (el mismo que Apple Music);
//    en iOS < 26 una cápsula de material sobre la tab bar.
//  • Hay UN solo WKWebViewController (no se recrea nunca). Cada pestaña es un
//    "slot" vacío; al seleccionarla, el web se re-ancla a ese slot en el mismo
//    ciclo de ejecución (sin animación) y se avisa al JS con __musDockTab().
// =============================================================================

// MARK: - Modelo (misma API que usaba WebShell)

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
}

@MainActor
final class LiquidGlassDockState: ObservableObject {
    @Published var activeTab: DockTab = .home
    @Published var isVisible: Bool = false
    @Published var showMiniPlayer: Bool = false
    @Published var trackTitle: String = ""
    @Published var trackArtist: String = ""
    @Published var isPlaying: Bool = false
    @Published var progress: Double = 0
    @Published var artwork: UIImage? = nil
    @Published var edgeHex: String = ""   // color del album (--edge del JS) para el progreso (§77)

    var hasActiveTrack: Bool { showMiniPlayer && !trackTitle.isEmpty }

    /// Valor para `--mus-dock-h` en el CSS (se SUMA a env(safe-area-inset-bottom)).
    /// iOS 26+: UIKit ya mete tab bar + mini-player en el safe area del web → 0.
    /// iOS < 26: la cápsula del mini-player flota sobre la tab bar → altura propia.
    var reservedBottomInsetPx: Int {
        if #available(iOS 26.0, *) {
            // §79 (capturas): el flotante NO va en el safe area del web en iOS 26/27.
            guard isVisible else { return 0 }
            return hasActiveTrack ? 128 : 72
        }
        guard isVisible, hasActiveTrack else { return 0 }
        return 68
    }
}

// MARK: - Háptica

@MainActor
private enum DockHaptics {
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func swipe() { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
}

// MARK: - Mini-player (SwiftUI)

private struct MusMiniPlayerView: View {
    @ObservedObject var state: LiquidGlassDockState
    /// iOS < 26: no hay accesorio del sistema, así que se dibuja su propia cápsula.
    let legacyCapsule: Bool
    let onExpand: () -> Void
    let onPlayPause: () -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void

    @State private var drag: CGSize = .zero
    @State private var nextTaps = 0

    var body: some View {
        let row = HStack(spacing: 10) {
            // Zona de portada + título: toque y deslizamiento. Va aparte de los
            // botones para que los gestos nunca se pisen.
            HStack(spacing: 10) {
                cover
                VStack(alignment: .leading, spacing: 1) {
                    Text(state.trackTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !state.trackArtist.isEmpty {
                        Text(state.trackArtist)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .offset(x: drag.width * 0.35)
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                DockHaptics.tap()
                onExpand()
            }
            .gesture(swipe)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(state.trackTitle), \(state.trackArtist)")
            .accessibilityHint("Abre el reproductor")
            .accessibilityAddTraits(.isButton)

            Button {
                DockHaptics.tap()
                onPlayPause()
            } label: {
                playPauseIcon
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(state.isPlaying ? "Pausar" : "Reproducir")

            Button {
                DockHaptics.tap()
                nextTaps += 1
                onNext()
            } label: {
                nextIcon
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Siguiente canción")
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        // Sin altura fija: el accesorio del sistema decide su alto y esto lo rellena.
        .frame(maxWidth: .infinity, minHeight: 50, idealHeight: 52)
        .offset(y: drag.height)
        .overlay(alignment: .bottom) {
            progressLine
                .padding(.horizontal, 24)
                .padding(.bottom, 3)
                .allowsHitTesting(false)
        }

        if legacyCapsule {
            row
                .frame(height: 52)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
        } else {
            row // el accesorio de iOS 26 ya aporta la cápsula Liquid Glass
        }
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { v in
                let dx = v.translation.width, dy = v.translation.height
                drag = abs(dy) > abs(dx) ? CGSize(width: 0, height: min(0, max(-18, dy * 0.3))) : CGSize(width: min(36, max(-36, dx)), height: 0)
            }
            .onEnded { v in
                let dx = v.translation.width, dy = v.translation.height
                let px = v.predictedEndTranslation.width, py = v.predictedEndTranslation.height
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { drag = .zero }
                if abs(dy) > abs(dx) {
                    if dy < -24 || py < -55 { DockHaptics.swipe(); onExpand() }
                } else if dx < -44 || px < -85 {
                    DockHaptics.tap(); nextTaps += 1; onNext()
                } else if dx > 44 || px > 85 {
                    DockHaptics.tap(); onPrevious()
                }
            }
    }

    private var progressLine: some View {
        let p = min(max(state.progress, 0), 1)
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.14))
                Capsule().fill(state.edgeHex.isEmpty ? AnyShapeStyle(Color.primary.opacity(0.7)) : AnyShapeStyle(LinearGradient(colors: [edgeColor, Color.white], startPoint: .leading, endPoint: .trailing))).frame(width: max(0, geo.size.width * p))
            }
        }
        .frame(height: 2)
        .animation(.linear(duration: 0.25), value: p)
    }

    private var edgeColor: Color {
        var hex = state.edgeHex.trimmingCharacters(in: .whitespaces)
        if hex.hasPrefix("#") { hex = String(hex.dropFirst()) }
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        guard hex.count == 6, let v = UInt64(hex, radix: 16) else { return Color.primary.opacity(0.7) }
        return Color(red: Double((v >> 16) & 0xFF) / 255.0, green: Double((v >> 8) & 0xFF) / 255.0, blue: Double(v & 0xFF) / 255.0)
    }

    @ViewBuilder private var playPauseIcon: some View {
        let icon = Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
        if #available(iOS 17.0, *) {
            icon.contentTransition(.symbolEffect(.replace))
        } else {
            icon
        }
    }

    @ViewBuilder private var nextIcon: some View {
        let icon = Image(systemName: "forward.fill")
        if #available(iOS 17.0, *) {
            icon.symbolEffect(.bounce.byLayer, value: nextTaps)
        } else {
            icon
        }
    }

    @ViewBuilder private var cover: some View {
        if let img = state.artwork {
            Image(uiImage: img)
                .resizable().scaledToFill()
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.white.opacity(0.2), lineWidth: 0.5))
                .scaleEffect(state.isPlaying ? 1 : 0.9)
                .animation(.spring(response: 0.3, dampingFraction: 0.72), value: state.isPlaying)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.12))
                Image(systemName: "music.note").font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
            }
            .frame(width: 36, height: 36)
        }
    }
}

// MARK: - Slot de pestaña (vacío: solo recibe el web compartido)

@MainActor
private final class MusTabSlotViewController: UIViewController {
    var onActivate: ((MusTabSlotViewController) -> Void)?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        onActivate?(self)
    }
}

// MARK: - UITabBarController

@MainActor
final class MusTabBarController: UITabBarController, UITabBarControllerDelegate {
    /// Único web de la app (la web no se recarga al cambiar de pestaña).
    let web: WKWebViewController
    private var dock: LiquidGlassDockState { web.dockState }

    private var slots: [DockTab: MusTabSlotViewController] = [:]
    private var nativeTabs: [DockTab: AnyObject] = [:]   // UITab (iOS 18+), guardado como AnyObject
    private var bag = Set<AnyCancellable>()
    private var isSyncing = false
    private var hasAppeared = false

    private var miniHost: UIHostingController<MusMiniPlayerView>?
    private var accessoryContainer: UIView?
    private var cachedAccessory: AnyObject?   // UITabAccessory unico (iOS 26): no reenvolver la vista en cada montaje (§76)
    private var accessoryMounted = false
    private var legacyMini: UIView?

    init(web: WKWebViewController) {
        self.web = web
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Ciclo de vida

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        overrideUserInterfaceStyle = .dark          // la app es oscura: el cristal y el teclado también
        delegate = self
        if #available(iOS 18.0, *) { mode = .tabBar } // en iPad, barra inferior, no barra lateral
        tabBar.tintColor = .white
        if #available(iOS 26.0, *) { tabBarMinimizeBehavior = .onScrollDown } /* §81: se minimiza al desplazar, como las capturas */

        configureTabs()
        buildMiniPlayer()
        setBarHidden(true, animated: false)          // oculta hasta que el JS diga que hay Inicio/Biblioteca
        bind()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
        apply()
    }

    // MARK: Pestañas

    private func slot(for kind: DockTab) -> MusTabSlotViewController {
        if let s = slots[kind] { return s }
        let s = MusTabSlotViewController()
        s.onActivate = { [weak self] slot in self?.attachWeb(to: slot) }
        slots[kind] = s
        return s
    }

    private func configureTabs() {
        if #available(iOS 26.0, *) {
            var list: [UITab] = []
            for kind in [DockTab.home, .library, .downloads] {
                let t = UITab(title: kind.title, image: UIImage(systemName: kind.symbol), identifier: kind.rawValue) { [weak self] _ in
                    self?.slot(for: kind) ?? UIViewController()
                }
                nativeTabs[kind] = t
                list.append(t)
            }
            // Circulo de lupa separado a la derecha (iOS 26): UISearchTab con el
            // default de activacion y SIN searchController nativo en el slot:
            // no abre buscador del sistema, manda el JS (§76). Fuera la linea
            // automaticallyActivatesSearch=false (ademas de iOS 26, apagaba el circulo).
            let search = UISearchTab { [weak self] _ in self?.slot(for: .search) ?? UIViewController() }
            search.title = DockTab.search.title
            nativeTabs[.search] = search
            list.append(search)
            tabs = list
        } else if #available(iOS 18.0, *) {
            var list: [UITab] = []
            for kind in [DockTab.home, .library, .downloads, .search] {
                let t = UITab(title: kind.title, image: UIImage(systemName: kind.symbol), identifier: kind.rawValue) { [weak self] _ in
                    self?.slot(for: kind) ?? UIViewController()
                }
                nativeTabs[kind] = t
                list.append(t)
            }
            tabs = list
        } else {
            let order: [DockTab] = [.home, .library, .downloads, .search]
            viewControllers = order.enumerated().map { i, kind in
                let vc = slot(for: kind)
                vc.tabBarItem = UITabBarItem(title: kind.title, image: UIImage(systemName: kind.symbol), tag: i)
                return vc
            }
        }
    }

    private func kind(ofNativeTab tab: AnyObject) -> DockTab? {
        nativeTabs.first(where: { $0.value === tab })?.key
    }

    private func select(_ target: DockTab) {
        isSyncing = true
        defer { isSyncing = false }
        if #available(iOS 18.0, *) {
            if let t = nativeTabs[target] as? UITab, selectedTab !== t { selectedTab = t }
        } else {
            let order: [DockTab] = [.home, .library, .downloads, .search]
            if let i = order.firstIndex(of: target), selectedIndex != i { selectedIndex = i }
        }
    }

    // MARK: Web compartido

    private func attachWeb(to slot: MusTabSlotViewController) {
        guard web.parent !== slot else { return }
        UIView.performWithoutAnimation {
            if web.parent != nil {
                web.willMove(toParent: nil)
                web.view.removeFromSuperview()
                web.removeFromParent()
            }
            slot.addChild(web)
            web.view.translatesAutoresizingMaskIntoConstraints = false
            slot.view.addSubview(web.view)
            NSLayoutConstraint.activate([
                web.view.topAnchor.constraint(equalTo: slot.view.topAnchor),
                web.view.bottomAnchor.constraint(equalTo: slot.view.bottomAnchor),
                web.view.leadingAnchor.constraint(equalTo: slot.view.leadingAnchor),
                web.view.trailingAnchor.constraint(equalTo: slot.view.trailingAnchor),
            ])
            web.didMove(toParent: slot)
            web.dockEvalJS("window.__musForeground && window.__musForeground()") /* rearmar polls tras re-anclar (§77) */
            slot.view.layoutIfNeeded()
        }
    }

    // MARK: Estado (JS → nativo)

    private func bind() {
        // Un solo punto de reconciliación; varios cambios seguidos se agrupan en uno.
        dock.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.apply() }
            .store(in: &bag)
    }

    private var lastApplySig = ""

    private func apply() {
        guard isViewLoaded else { return }
        // objectWillChange salta por CUALQUIER campo (progreso incluido):
        // lo estructural (barra/pestana/mini) solo se reconcilia si cambio (§76).
        // El progreso y la caratula se actualizan solos: el mini-player observa el estado.
        let sig = "\(dock.isVisible)|\(dock.activeTab.rawValue)|\(dock.hasActiveTrack)"
        if sig == lastApplySig { return }
        lastApplySig = sig
        let animated = hasAppeared
        setBarHidden(!dock.isVisible, animated: animated)
        if !isSyncing { select(dock.activeTab) }
        updateMiniPlayer(animated: animated)
    }

    private func setBarHidden(_ hidden: Bool, animated: Bool) {
        if #available(iOS 18.0, *) {
            if isTabBarHidden != hidden { setTabBarHidden(hidden, animated: animated) }
        } else {
            tabBar.isHidden = hidden
        }
    }

    // MARK: Mini-player

    private func buildMiniPlayer() {
        let legacy: Bool
        if #available(iOS 26.0, *) { legacy = false } else { legacy = true }

        let content = MusMiniPlayerView(
            state: dock,
            legacyCapsule: legacy,
            onExpand: { [weak self] in self?.web.dockAction("expand") },
            onPlayPause: { [weak self] in self?.web.dockAction("playPause") },
            onNext: { [weak self] in self?.web.dockAction("next") },
            onPrevious: { [weak self] in self?.web.dockAction("prev") }
        )
        let hc = UIHostingController(rootView: content)
        hc.view.backgroundColor = .clear
        if #available(iOS 16.0, *) { hc.sizingOptions = [.intrinsicContentSize] }
        if #available(iOS 16.4, *) { hc.safeAreaRegions = [] }
        hc.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(hc)
        hc.didMove(toParent: self)
        miniHost = hc

        let container = UIView()
        container.backgroundColor = .clear
        container.addSubview(hc.view)
        NSLayoutConstraint.activate([
            hc.view.topAnchor.constraint(equalTo: container.topAnchor),
            hc.view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            hc.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hc.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])

        if legacy {
            container.translatesAutoresizingMaskIntoConstraints = false
            container.isHidden = true
            container.alpha = 0
            view.addSubview(container)
            NSLayoutConstraint.activate([
                container.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
                container.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
                container.bottomAnchor.constraint(equalTo: tabBar.topAnchor, constant: -10),
                container.heightAnchor.constraint(equalToConstant: 52),
            ])
            legacyMini = container
        } else {
            accessoryContainer = container
            if #available(iOS 26.0, *) { cachedAccessory = UITabAccessory(contentView: container) }
        }
    }

    private func updateMiniPlayer(animated: Bool) {
        let want = dock.isVisible && dock.hasActiveTrack
        guard want != accessoryMounted else { return }
        accessoryMounted = want

        if #available(iOS 26.0, *) {
            if want, let acc = cachedAccessory as? UITabAccessory {
                setBottomAccessory(acc, animated: animated)
            } else {
                setBottomAccessory(nil, animated: animated)
            }
        } else if let m = legacyMini {
            if want {
                m.isHidden = false
                if animated { m.transform = CGAffineTransform(translationX: 0, y: 12) }
            }
            let changes = {
                m.alpha = want ? 1 : 0
                m.transform = want ? .identity : CGAffineTransform(translationX: 0, y: 12)
            }
            if animated {
                UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0, options: [], animations: changes) { _ in
                    if !want { m.isHidden = true }
                }
            } else {
                changes()
                m.isHidden = !want
            }
        }
    }

    // MARK: UITabBarControllerDelegate (nativo → JS)

    private func userSelected(_ kind: DockTab) {
        guard !isSyncing else { return }
        DockHaptics.tap()
        if dock.activeTab != kind { dock.activeTab = kind }
        web.dockSelectTab(kind) // también al tocar la pestaña ya activa: el JS vuelve a la raíz
    }

    @available(iOS 18.0, *)
    func tabBarController(_ tabBarController: UITabBarController, didSelectTab selectedTab: UITab, previousTab: UITab?) {
        if let k = kind(ofNativeTab: selectedTab) { userSelected(k) }
    }

    func tabBarController(_ tabBarController: UITabBarController, didSelect viewController: UIViewController) {
        if let k = slots.first(where: { $0.value === viewController })?.key { userSelected(k) }
    }
}
