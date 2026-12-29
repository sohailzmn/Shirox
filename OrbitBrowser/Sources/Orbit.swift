import SwiftUI
import WebKit

extension Color {
    static let orbit = Color(red: 0.35, green: 0.94, blue: 0.79)
    static let night = Color(red: 0.043, green: 0.052, blue: 0.084)
    static let slate = Color(red: 0.087, green: 0.11, blue: 0.155)
}

@MainActor final class Tabs: ObservableObject {
    let library: Library
    @Published private(set) var list: [BrowserTab]
    @Published var current: BrowserTab
    init() {
        let saved = Library()
        library = saved
        let first = BrowserTab(library: saved)
        current = first
        list = [first]
    }
    func select(_ tab: BrowserTab) {
        guard current !== tab else { return }
        current.pauseTab()
        current = tab
    }
    func add() {
        let tab = BrowserTab(library: library)
        list.append(tab)
        select(tab)
    }
    func remove(_ tab: BrowserTab) {
        if current === tab {
            if let other = list.last(where: { $0 !== tab }) { select(other) }
            else { add() }
        }
        tab.close()
        list.removeAll { $0 === tab }
    }
}

@main struct OrbitApp: App {
    @StateObject private var tabs = Tabs()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            Browser(tab: tabs.current, library: tabs.library)
                .id(tabs.current.id)
                .environmentObject(tabs)
                .preferredColorScheme(.dark)
                .tint(.orbit)
                .onChange(of: phase) { if $0 != .active { tabs.current.save() } }
                #if ORBIT_SMOKE && targetEnvironment(simulator)
                .task {
                    guard !ProcessInfo.processInfo.arguments.contains("--home") else { return }
                    UserDefaults.standard.set(false, forKey: "chapters")
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    await Smoke.run(tab: tabs.current)
                }
                #endif
        }
    }
}

struct WebSurface: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct OrbitLogo: View {
    var body: some View {
        ZStack {
            Circle().stroke(.white, lineWidth: 4.5).frame(width: 43, height: 43)
            Ellipse().stroke(.white, lineWidth: 2.4).frame(width: 70, height: 19).rotationEffect(.degrees(-33))
            Circle().fill(.white).frame(width: 9, height: 9).offset(x: 24, y: -19)
        }.frame(width: 70, height: 62).accessibilityHidden(true)
    }
}

struct StartBackground: View {
    static let photo: UIImage? = {
        guard let path = Bundle.main.path(forResource: "Alps", ofType: "jpg") else { return nil }
        return UIImage(contentsOfFile: path)
    }()

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let photo = Self.photo {
                    Image(uiImage: photo).resizable().scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height).clipped()
                }
                LinearGradient(colors: [.black.opacity(0.13), .black.opacity(0.32), Color.night.opacity(0.16), .black.opacity(0.6)],
                               startPoint: .top, endPoint: .bottom)
            }
        }.ignoresSafeArea().allowsHitTesting(false)
    }
}

struct Tool: View {
    let icon: String
    let title: String
    let action: () -> Void
    init(_ icon: String, _ title: String, _ action: @escaping () -> Void) {
        self.icon = icon; self.title = title; self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 18, weight: .medium))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.accessibilityLabel(title)
    }
}

enum Panel: String, Identifiable {
    case tabs, protection, library
    var id: String { rawValue }
}

struct Browser: View {
    @ObservedObject var tab: BrowserTab
    @ObservedObject var library: Library
    @ObservedObject var filters = Filters.shared
    @EnvironmentObject private var tabs: Tabs
    @Environment(\.verticalSizeClass) private var vertical
    @State private var address = ""
    @State private var panel: Panel?
    @State private var home = false
    @FocusState private var focused: Bool
    var isHome: Bool { home || tab.location == nil }

    var body: some View {
        ZStack {
            (tab.expanded ? Color.black : Color.night).ignoresSafeArea()
            if isHome { StartBackground() }
            VStack(spacing: 0) {
                if !isHome && !tab.expanded {
                    HStack(spacing: 1) {
                        if vertical == .compact {
                            Tool("chevron.left", "Zurück", goBack)
                            Tool("house", "Startseite", showHome)
                        }
                        addressBar.padding(.horizontal, 4)
                        if vertical == .compact {
                            Tool("square.on.square", "Tabs") { panel = .tabs }
                        }
                    }.padding(.horizontal, 6).padding(.vertical, 5)
                    if tab.loading { ProgressView().progressViewStyle(.linear).frame(height: 2) }
                }
                if isHome {
                    homeScreen
                } else if let failure = tab.failure {
                    Spacer()
                    VStack(spacing: 18) {
                        Image(systemName: "network.slash").font(.largeTitle).foregroundColor(.orbit)
                        Text(failure).multilineTextAlignment(.center)
                        Button("Erneut versuchen", action: tab.reload).buttonStyle(.borderedProminent).foregroundColor(.black)
                        Button("Zur Startseite", action: showHome)
                    }.padding(28)
                    Spacer()
                } else {
                    WebSurface(web: tab.web)
                        .ignoresSafeArea(.container, edges: tab.expanded ? .all : [])
                        .allowsHitTesting(!tab.expanded)
                        .accessibilityHidden(tab.expanded)
                        .overlay(alignment: .bottomTrailing) { if !focused && !tab.expanded { skipOverlay } }
                    if let episode = tab.episode, !focused && !tab.expanded { playerBar(episode) }
                }
                if !focused && !tab.expanded && (vertical != .compact || isHome) { toolbar }
            }
            if tab.expanded { Cinema(tab: tab) }
            if let notice = tab.notice {
                VStack {
                    Text(notice).font(.subheadline.weight(.semibold)).padding(.horizontal, 18).padding(.vertical, 12)
                        .background(.regularMaterial, in: Capsule())
                    Spacer()
                }.padding(.top, 62).allowsHitTesting(false)
            }
        }
        .statusBarHidden(tab.expanded)
        .persistentSystemOverlays(tab.expanded ? .hidden : .automatic)
        .onChange(of: tab.expanded) { full in if full { focused = false; panel = nil } }
        .onChange(of: tab.location) { url in
            if !focused { address = url?.absoluteString ?? "" }
            if url != nil { home = false }
        }
        .onAppear { address = tab.location?.absoluteString ?? "" }
        .sheet(item: $panel) { item in
            BrowserSheet(panel: item, tab: tab, library: library) { url in
                panel = nil
                show(url)
            }.environmentObject(tabs).tint(.orbit)
        }
    }

    private func show(_ url: URL) {
        focused = false; home = false; address = url.absoluteString; tab.open(url)
    }
    private func showHome() {
        tab.pauseTab()
        if tab.expanded { tab.enlarge() }
        focused = false; home = true; address = ""
    }
    private func goBack() {
        if home, tab.location != nil { home = false; address = tab.location?.absoluteString ?? "" }
        else if tab.back { tab.history(true) }
        else { showHome() }
    }

    private var addressBar: some View {
        HStack(spacing: 0) {
            if isHome {
                Image(systemName: "magnifyingglass").font(.system(size: 19, weight: .medium))
                    .frame(width: 44, height: 44)
            } else {
                Tool(filters.ready ? "checkmark.shield.fill" : "shield", "Schutz") { panel = .protection }
                .foregroundColor(filters.ready ? .orbit : .orange)
            }
            TextField("", text: $address, prompt: Text("Suchen oder Adresse eingeben").foregroundColor(.white.opacity(0.9)))
                .font(.system(size: 16)).textInputAutocapitalization(.never).autocorrectionDisabled()
                .keyboardType(.webSearch).submitLabel(.go).focused($focused)
                .onSubmit {
                    focused = false
                    home = false
                    tab.submit(address)
                }
            if focused {
                Tool("xmark.circle.fill", "Eingabe löschen") {
                    if address.isEmpty { focused = false; address = isHome ? "" : tab.location?.absoluteString ?? "" }
                    else { address = "" }
                }
            } else if !isHome {
                Tool(tab.loading ? "xmark" : "arrow.clockwise", tab.loading ? "Stopp" : "Neu laden") {
                    if tab.loading { tab.web.stopLoading(); tab.loading = false }
                    else { tab.reload() }
                }
            } else {
                Tool("arrow.right", "Adresse öffnen") {
                    if address.isEmpty { focused = true } else { home = false; tab.submit(address) }
                }.foregroundColor(.orbit)
            }
        }
        .frame(minHeight: isHome ? 58 : 44)
        .padding(.horizontal, isHome ? 6 : 0)
        .orbitGlass(in: Capsule())
        .overlay(Capsule().stroke(focused ? Color.orbit : Color.clear))
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            Tool("chevron.left", "Zurück", goBack).disabled(isHome && tab.location == nil)
            Spacer()
            Tool("chevron.right", "Vorwärts") { tab.history(false) }.disabled(!tab.forward || isHome)
            Spacer()
            Tool(isHome ? "plus" : "house", isHome ? "Neuer Tab" : "Startseite") {
                if isHome { tabs.add() } else { showHome() }
            }
            Spacer()
            Tool("book", "Mediathek") { panel = .library }
            Spacer()
            Button { panel = .tabs } label: {
                Text("\(tabs.list.count)").font(.system(size: 12, weight: .semibold, design: .rounded))
                    .frame(width: 22, height: 22).overlay(RoundedRectangle(cornerRadius: 6).stroke(lineWidth: 1.65))
                    .frame(width: 44, height: 44)
            }.accessibilityLabel("Tabs")
            Spacer()
            Tool("ellipsis", "Einstellungen") { panel = .protection }
        }
        .buttonStyle(.plain).foregroundColor(.white)
        .padding(.horizontal, 12).padding(.vertical, 5)
        .frame(maxWidth: 450)
        .orbitGlass(in: Capsule())
        .padding(.horizontal, 12).padding(.vertical, isHome ? 12 : 5)
    }

    private var homeScreen: some View {
        GeometryReader { geo in
            let wide = geo.size.width > 600
            let short = geo.size.height < 500
            ScrollView {
                VStack(spacing: 0) {
                    HStack {
                        Button { panel = .protection } label: {
                            HStack(spacing: 8) {
                                Image(systemName: filters.ready ? "checkmark.shield.fill" : "shield")
                                    .foregroundColor(filters.ready ? .orbit : .orange)
                                Text(filters.ready ? "Schutz aktiv" : filters.message)
                                    .font(.subheadline.weight(.medium)).lineLimit(2)
                            }.padding(.horizontal, 16).frame(minHeight: 44)
                        }.orbitGlass(in: Capsule())
                        Spacer()
                        Tool("gearshape", "Einstellungen") { panel = .protection }
                            .orbitGlass(in: Circle(), interactive: true)
                    }
                    .buttonStyle(.plain).padding(.horizontal, wide ? 28 : 18).padding(.top, short ? 6 : 16)
                    VStack(spacing: 0) {
                        if !focused && !short {
                            HStack(spacing: 12) {
                                OrbitLogo()
                                Text("Orbit").font(.system(size: wide ? 66 : 51, weight: .semibold, design: .rounded))
                                    .tracking(-2.2)
                            }.shadow(color: .black.opacity(0.35), radius: 15, y: 5)
                             .padding(.bottom, wide ? 32 : 24)
                        }
                        addressBar
                        HStack(spacing: wide ? 36 : 24) {
                            favorite("AniWorld", "aniworld.to", anime: true)
                            favorite("SerienStream", "serienstream.to", anime: false)
                        }.padding(.top, short ? 14 : 26)
                        if !library.visits.isEmpty {
                            HStack {
                                Text("Weiterschauen").font(.title2.bold())
                                Spacer()
                                Button("Alle") { panel = .library }
                            }.padding(.top, 40).padding(.bottom, 14)
                            ForEach(Array(library.visits.prefix(3))) { item in
                                Button { show(item.target) } label: {
                                    VisitRow(visit: item).padding(18)
                                        .orbitGlass(in: RoundedRectangle(cornerRadius: 25))
                                }.buttonStyle(.plain).padding(.bottom, 10)
                            }
                        }
                        if !library.bookmarks.isEmpty {
                            Text("Lesezeichen").font(.title2.bold()).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 22).padding(.bottom, 12)
                            ForEach(Array(library.bookmarks.prefix(6)), id: \.self) { link in
                                Button { show(link) } label: {
                                    HStack {
                                        Image(systemName: "bookmark")
                                        Text(link.host ?? "").lineLimit(1)
                                        Spacer()
                                        Image(systemName: "arrow.up.right").font(.footnote)
                                    }.padding(16).orbitGlass(in: Capsule())
                                }.buttonStyle(.plain).padding(.bottom, 8)
                            }
                        }
                    }
                    .frame(maxWidth: 620)
                    .padding(.horizontal, 20)
                    .padding(.top, focused || short ? 16 : max(44, geo.size.height * (wide ? 0.18 : 0.12)))
                    .padding(.bottom, 26)
                }.frame(maxWidth: .infinity)
            }.scrollIndicators(.hidden).scrollDismissesKeyboard(.interactively)
        }
    }

    private func favorite(_ name: String, _ host: String, anime: Bool) -> some View {
        Button { show(URL(string: "https://\(host)/")!) } label: {
            VStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(LinearGradient(colors: anime ? [Color(red: 1,green: 0.42,blue: 0.29),Color(red: 0.86,green: 0.13,blue: 0.28)] : [Color(red: 0.22,green: 0.68,blue: 1),Color(red: 0.18,green: 0.26,blue: 0.90)],startPoint: .topLeading, endPoint: .bottomTrailing))
                    if anime {
                        Image(systemName: "play.fill").font(.system(size: 25, weight: .bold)).offset(x: 2,y: 2)
                        Image(systemName: "sparkle").font(.system(size: 15, weight: .semibold)).offset(x: 13,y: -11)
                    } else {
                        Image(systemName: "rectangle.stack.fill").font(.system(size: 28, weight: .medium))
                        Image(systemName: "play.fill").font(.system(size: 11, weight: .bold)).foregroundColor(.blue)
                            .offset(x: 1, y: 4)
                    }
                }
                .frame(width: 62, height: 62)
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.white.opacity(0.32), lineWidth: 0.7))
                .shadow(color: .black.opacity(0.20), radius: 12, y: 6)
                Text(name).font(.system(size: 14, weight: .medium)).lineLimit(1)
                    .shadow(color: .black.opacity(0.9), radius: 4, y: 1)
            }.frame(width: 100)
        }.buttonStyle(.plain)
    }

    private var skipOverlay: some View {
        VStack(alignment: .trailing, spacing: 9) {
            if let value = tab.manualResume {
                overlayButton("Bei \(clockText(value)) fortsetzen", "play.fill") { tab.seek(value) }
                overlayButton("Von vorn", "arrow.counterclockwise") { tab.manualResume = nil; tab.seek(0) }
            } else if let skip = tab.skip {
                let name = skip.kind == "intro" ? "Intro" : skip.kind == "recap" ? "Rückblick" : "Abspann"
                let estimated = EpisodeSkips.isEstimate(skip, cues: tab.cues)
                overlayButton(estimated ? "\(name) bis ca. \(clockText(skip.end))" : "\(name) überspringen",
                              "forward.end.fill") { tab.seek(skip.end) }
            }
            if let next = tab.next, tab.duration > 0, tab.position >= tab.duration - 120 {
                overlayButton("Nächste Folge", "play.fill") { show(next) }
            }
        }.padding(.trailing, 14).padding(.bottom, 20)
    }

    private func overlayButton(_ label: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: symbol).font(.subheadline.bold()).foregroundColor(.white)
                .padding(.horizontal, 15).frame(minHeight: 44).orbitGlass(in: Capsule(), interactive: true)
                .shadow(color: .black.opacity(0.35), radius: 5)
        }.buttonStyle(.plain)
    }

    private func playerBar(_ episode: Episode) -> some View {
        VStack(spacing: 0) {
            if tab.duration > 0 { ProgressView(value: tab.position, total: tab.duration).tint(.orbit) }
            HStack(spacing: 1) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(episode.series).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(episode.label + (tab.audio.isEmpty ? "" : " · \(tab.audio.uppercased())"))
                        .font(.caption).foregroundColor(.secondary).lineLimit(1)
                }.padding(.leading, 14)
                Spacer(minLength: 3)
                if tab.duration > 0 {
                    Tool("gobackward.10", "10 Sekunden zurück") { tab.seek(tab.position-10) }
                    Tool(tab.playing ? "pause.fill" : "play.fill", tab.playing ? "Pause" : "Abspielen", tab.toggle)
                    Tool("goforward.10", "10 Sekunden vor") { tab.seek(tab.position+10) }
                    Button(action: tab.enlarge) {
                        HStack(spacing: 7) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                            if UIDevice.current.userInterfaceIdiom == .pad { Text("Vollbild").font(.subheadline.bold()) }
                        }.padding(.horizontal, 13).frame(minWidth: 44,minHeight: 40)
                    }.orbitGlass(in: Capsule(), interactive: true).accessibilityLabel("Orbit-Vollbild")
                }
                if let url = tab.next {
                    Button { show(url) } label: {
                        HStack(spacing: 6) {
                            if tab.duration == 0 || UIDevice.current.userInterfaceIdiom == .pad {
                                Text("Nächste Folge").font(.subheadline.weight(.medium))
                            }
                            Image(systemName: "forward.end.fill")
                        }.padding(.horizontal, 10).frame(minWidth: 44, minHeight: 44)
                    }.accessibilityLabel("Nächste Folge")
                }
            }.padding(.trailing, 5).frame(minHeight: 56)
        }.background(.thinMaterial)
    }
}

func clockText(_ value: Double) -> String {
    let seconds = Int(max(0, min(value, 86400)))
    if seconds >= 3600 { return String(format: "%d:%02d:%02d", seconds/3600, seconds/60%60, seconds%60) }
    return String(format: "%d:%02d", seconds/60, seconds%60)
}

struct VisitRow: View {
    let visit: Visit
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: visit.finished ? "checkmark.circle.fill" : "play.circle.fill")
                .font(.title).foregroundColor(.orbit)
            VStack(alignment: .leading, spacing: 6) {
                Text(visit.series).font(.headline).lineLimit(1)
                HStack {
                    Text(visit.label)
                    Spacer()
                    Text(visit.finished && visit.next != nil ? "Nächste Folge" :
                         "\(clockText(visit.current)) / \(clockText(visit.duration))")
                }.font(.caption).foregroundStyle(.secondary)
                ProgressView(value: visit.current, total: visit.duration).tint(.orbit)
            }
        }.contentShape(Rectangle())
    }
}

struct BrowserSheet: View {
    let panel: Panel
    @ObservedObject var tab: BrowserTab
    @ObservedObject var library: Library
    @ObservedObject var filters = Filters.shared
    @EnvironmentObject private var tabs: Tabs
    @Environment(\.dismiss) private var dismiss
    @AppStorage("chapters") private var chapters = false
    @AppStorage("autoNext") private var autoNext = false
    @State private var confirm = false
    let open: (URL) -> Void

    var body: some View {
        NavigationStack {
            List {
                switch panel {
                case .tabs: tabPanel
                case .library: libraryPanel
                case .protection: controls
                }
            }.navigationTitle(panel == .tabs ? "Tabs" : panel == .library ? "Mediathek" : "Schutz & Player")
             .toolbar {
                 ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
             }
        }
    }

    @ViewBuilder private var tabPanel: some View {
        Button { dismiss(); tabs.add() } label: { Label("Neuer Tab", systemImage: "plus") }
        ForEach(tabs.list) { item in
            HStack {
                Button { dismiss(); tabs.select(item) } label: {
                    HStack {
                        Image(systemName: item === tab ? "checkmark.circle.fill" : "globe")
                            .foregroundStyle(item === tab ? Color.orbit : .secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.pageTitle.isEmpty ? item.location?.host ?? "Startseite" : item.pageTitle).lineLimit(1)
                            if let host = item.location?.host { Text(host).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Tool("xmark", "Schließen") { tabs.remove(item) }.buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder private var libraryPanel: some View {
        Section("Lesezeichen") {
            if let url = tab.location {
                Button(library.bookmarks.contains(url) ? "Lesezeichen entfernen" : "Seite merken") { library.toggle(url) }
            } else if library.bookmarks.isEmpty { Text("Noch keine Lesezeichen").foregroundStyle(.secondary) }
            ForEach(library.bookmarks, id: \.self) { link in
                Button { open(link) } label: { Text(link.absoluteString).lineLimit(2) }
            }.onDelete { library.bookmarks.remove(atOffsets: $0) }
        }
        Section("Angesehene Folgen") {
            if library.visits.isEmpty { Text("Noch keine Folgen angesehen").foregroundStyle(.secondary) }
            ForEach(library.visits) { visit in
                Button { open(visit.url) } label: { VisitRow(visit: visit) }.buttonStyle(.plain)
            }.onDelete { library.visits.remove(atOffsets: $0) }
        }
    }

    @ViewBuilder private var controls: some View {
        Section {
            Label(filters.message, systemImage: filters.ready ? "checkmark.shield.fill" : "shield")
                .foregroundColor(filters.ready ? .orbit : .orange)
            LabeledContent("AdAway-Hosts", value: String(filters.hosts.count))
            LabeledContent("Pop-ups", value: "Gesperrt")
            LabeledContent("Automatische Zielwechsel", value: "Nur gleiche Website")
            LabeledContent("Blockierte Aktionen im Tab", value: String(tab.blocked))
            if filters.ready {
                Button(filters.updating ? "Wird aktualisiert …" : "Filter aktualisieren") { Task { await filters.update() } }
                    .disabled(filters.updating)
            } else { Button("Schutz erneut laden") { filters.start() } }
        } header: { Text("Browserschutz") } footer: {
            Text("Der Zähler erfasst abgelehnte Navigationen und Dialoge. WebKit zählt ausgefilterte Anfragen nicht mit. Die Filterliste liegt lokal auf deinem Gerät.")
        }
        Section {
            Toggle("Nächste Folge automatisch öffnen", isOn: $autoNext)
            Toggle("Anime-Kapitel online ergänzen", isOn: $chapters)
                .onChange(of: chapters) { _ in tabs.list.forEach { $0.checkChapters() } }
        } header: { Text("Player") } footer: {
            Text("Orbit erkennt Folgen auf AniWorld und SerienStream. Bei der Online-Suche erhalten Jikan und AniSkip je nach Bedarf Titel, Serien-ID, Folgennummer und Laufzeit. Geschätzte Sprünge bleiben manuell.")
        }
        Section {
            Button("Websitedaten löschen", role: .destructive) { confirm = true }
                .confirmationDialog("Cookies und Website-Speicher in Orbit löschen? Du wirst abgemeldet.", isPresented: $confirm, titleVisibility: .visible) {
                    Button("Websitedaten löschen", role: .destructive) {
                        WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
                    }
                }
        } footer: {
            Text("Orbit 1.1 · [Hintergrundbild auf Unsplash](https://images.unsplash.com/photo-1519681393784-d120267933ba) · Filterdaten [AdAway](https://github.com/AdAway/adaway.github.io) von Kicelo, Dominik Schuermann und Mitwirkenden, [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/). Die Hostliste wird in WebKit-Regeln umgewandelt.")
        }
    }
}
