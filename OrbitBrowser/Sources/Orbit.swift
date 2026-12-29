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
            Circle().fill(LinearGradient(colors: [.orbit, .cyan, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 50, height: 50)
            Ellipse().stroke(.white, lineWidth: 3.5).frame(width: 79, height: 28)
                .rotationEffect(.degrees(-31))
            Circle().fill(.white).frame(width: 9, height: 9).offset(x: 28, y: -23)
        }.frame(width: 80, height: 70).accessibilityHidden(true)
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
            Color.night.ignoresSafeArea()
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
                        .overlay(alignment: .bottomTrailing) { if !focused { skipOverlay } }
                    if let episode = tab.episode, !focused { playerBar(episode) }
                }
                if !focused && !tab.expanded && (vertical != .compact || isHome) { toolbar }
            }
            if let notice = tab.notice {
                VStack {
                    Text(notice).font(.subheadline.weight(.semibold)).padding(.horizontal, 18).padding(.vertical, 12)
                        .background(.regularMaterial, in: Capsule())
                    Spacer()
                }.padding(.top, 62).allowsHitTesting(false)
            }
        }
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
            Tool(filters.ready ? "checkmark.shield.fill" : "shield", "Schutz") { panel = .protection }
                .foregroundColor(filters.ready ? .orbit : .orange)
            TextField("Suchen oder Adresse eingeben", text: $address)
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
                Tool("arrow.up.right", "Adresse öffnen") {
                    if address.isEmpty { focused = true } else { home = false; tab.submit(address) }
                }.foregroundColor(.orbit)
            }
        }
        .frame(minHeight: isHome ? 58 : 44)
        .padding(.horizontal, isHome ? 6 : 0)
        .background(Color.slate, in: RoundedRectangle(cornerRadius: isHome ? 22 : 15))
        .overlay(RoundedRectangle(cornerRadius: isHome ? 22 : 15).stroke(focused ? Color.orbit : Color.white.opacity(0.10)))
    }

    private var toolbar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 0) {
                Tool("chevron.left", "Zurück", goBack).disabled(isHome && tab.location == nil)
                Spacer()
                Tool("chevron.right", "Vorwärts") { tab.history(false) }.disabled(!tab.forward || isHome)
                Spacer()
                Tool(isHome ? "plus" : "house", isHome ? "Neuer Tab" : "Startseite") {
                    if isHome { tabs.add() } else { showHome() }
                }
                Spacer()
                Tool("bookmark", "Mediathek") { panel = .library }
                Spacer()
                Button { panel = .tabs } label: {
                    Text("\(tabs.list.count)").font(.system(size: 13, weight: .bold, design: .rounded))
                        .frame(width: 23, height: 23).overlay(RoundedRectangle(cornerRadius: 6).stroke(lineWidth: 1.8))
                        .frame(width: 44, height: 44)
                }.accessibilityLabel("Tabs")
                Spacer()
                Tool("slider.horizontal.3", "Einstellungen") { panel = .protection }
            }.foregroundStyle(.primary).buttonStyle(.plain)
             .frame(maxWidth: 640).padding(.horizontal, 14).padding(.vertical, 4)
        }.background(Color.night)
    }

    private var homeScreen: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(spacing: 12) {
                    HStack(spacing: 6) {
                        OrbitLogo()
                        Text("Orbit").font(.system(size: 48, weight: .bold, design: .rounded)).tracking(-1.5)
                    }.padding(.trailing, 16)
                    addressBar
                    Button { panel = .protection } label: {
                        Label(filters.ready ? "Werbung, Pop-ups und Weiterleitungen filtern" : filters.message,
                              systemImage: filters.ready ? "checkmark.shield" : "shield")
                            .font(.caption.weight(.medium)).multilineTextAlignment(.center)
                            .foregroundStyle(filters.ready ? Color.orbit : .orange)
                    }
                }.padding(.bottom, 8)
                VStack(alignment: .leading, spacing: 12) {
                    Text("Schnellzugriff").font(.title3.bold())
                    HStack(spacing: 12) {
                        favorite("AniWorld", "aniworld.to", "sparkles.tv.fill", .orbit)
                        favorite("SerienStream", "serienstream.to", "play.rectangle.on.rectangle.fill", Color(red: 0.70, green: 0.64, blue: 1))
                    }
                }
                if !library.visits.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Weiterschauen").font(.title3.bold())
                            Spacer()
                            Button("Alle") { panel = .library }.font(.subheadline)
                        }
                        ForEach(Array(library.visits.prefix(4))) { item in
                            Button { show(item.target) } label: {
                                VisitRow(visit: item).padding(14).background(Color.slate, in: RoundedRectangle(cornerRadius: 18))
                            }.buttonStyle(.plain)
                        }
                    }
                }
                if !library.bookmarks.isEmpty {
                    Text("Lesezeichen").font(.title3.bold())
                    ForEach(Array(library.bookmarks.prefix(6)), id: \.self) { link in
                        Button { show(link) } label: {
                            Label(link.host ?? "", systemImage: "bookmark.fill").lineLimit(1)
                        }
                    }
                }
            }.frame(maxWidth: 660).padding(.horizontal, 20)
             .padding(.top, focused || vertical == .compact ? 12 : 86).padding(.bottom, 36)
             .frame(maxWidth: .infinity)
        }.scrollDismissesKeyboard(.interactively)
        .background(RadialGradient(colors: [Color.teal.opacity(0.14), .clear], center: .top, startRadius: 0, endRadius: 480))
    }

    private func favorite(_ name: String, _ host: String, _ symbol: String, _ color: Color) -> some View {
        Button { show(URL(string: "https://\(host)/")!) } label: {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Image(systemName: symbol).font(.system(size: 23)).foregroundColor(color)
                    Spacer()
                    Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).font(.headline).lineLimit(1).minimumScaleFactor(0.7)
                    Text(host).font(.caption).foregroundColor(.secondary).lineLimit(1)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
             .background(LinearGradient(colors: [color.opacity(0.14), Color.slate], startPoint: .topLeading, endPoint: .bottomTrailing),
                         in: RoundedRectangle(cornerRadius: 22))
             .overlay(RoundedRectangle(cornerRadius: 22).stroke(color.opacity(0.16)))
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
            Label(label, systemImage: symbol).font(.subheadline.bold()).foregroundColor(.black)
                .padding(.horizontal, 15).frame(minHeight: 44).background(.white, in: Capsule())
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
                    Tool(tab.expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                         tab.expanded ? "Verkleinern" : "Vergrößern", tab.enlarge)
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
        }.background(Color.slate)
    }
}

func clockText(_ value: Double) -> String {
    let seconds = Int(max(0, min(value, 86400)))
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
            Text("Orbit 1.0 · Filterdaten [AdAway](https://github.com/AdAway/adaway.github.io) von Kicelo, Dominik Schuermann und Mitwirkenden, [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/). Die Hostliste wird in WebKit-Regeln umgewandelt.")
        }
    }
}
