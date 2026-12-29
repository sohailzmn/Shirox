import SwiftUI
import UIKit

extension View {
    @ViewBuilder func orbitGlass<S: Shape>(in shape: S, interactive: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            if interactive { self.glassEffect(.clear.tint(.black.opacity(0.22)).interactive(), in: shape) }
            else { self.glassEffect(.regular, in: shape) }
        } else {
            self.background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(Color.white.opacity(0.20), lineWidth: 0.8).allowsHitTesting(false))
        }
    }
}

struct Cinema: View {
    @ObservedObject var tab: BrowserTab
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var visible = true
    @State private var dragging: Double?
    @State private var hideTask: Task<Void, Never>?
    @State private var feedbackTask: Task<Void, Never>?
    @State private var jump: Int?
    private var transition: Animation? { reducedMotion ? nil : .easeInOut(duration: 0.22) }
    private var position: Double { dragging ?? tab.position }
    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 440
            let narrow = geo.size.width < 540
            let margin: CGFloat = narrow || compact ? 16 : 32
            ZStack {
                gestureSurface
                if visible {
                    LinearGradient(stops: [
                        .init(color: .black.opacity(0.58), location: 0),
                        .init(color: .clear, location: 0.31),
                        .init(color: .clear, location: 0.61),
                        .init(color: .black.opacity(0.66), location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea().allowsHitTesting(false)
                    transport(small: compact || narrow)
                        .offset(y: compact ? -13 : 0)
                } else if tab.buffering {
                    ProgressView().tint(.white).controlSize(.large).allowsHitTesting(false)
                }
                VStack(spacing: compact ? 2 : 12) {
                    if visible { header(narrow: narrow) }
                    Spacer(minLength: 0)
                    actionRow(narrow: narrow, compact: compact)
                    if visible { timeline(narrow: narrow) }
                }
                .padding(.horizontal, margin)
                .padding(.top, compact ? 8 : margin)
                .padding(.bottom, compact ? 3 : margin)
                if let jump {
                    Image(systemName: jump > 0 ? "goforward.10" : "gobackward.10")
                        .font(.system(size: 30, weight: .semibold)).frame(width: 80, height: 80)
                        .orbitGlass(in: Circle())
                        .offset(x: (jump > 0 ? 1 : -1) * geo.size.width * 0.30)
                        .allowsHitTesting(false)
                }
            }
        }
        .foregroundStyle(.white).tint(.white).buttonStyle(.plain)
        .onAppear { reveal() }
        .onDisappear { hideTask?.cancel(); feedbackTask?.cancel() }
        .onChange(of: tab.playing) { _ in reveal() }
        .onChange(of: tab.pip) { pip in if pip { tab.leavePlayer() } }
        .onChange(of: voiceOver) { _ in reveal() }
        .accessibilityAction(.escape) { tab.leavePlayer() }
    }

    private func reveal() {
        hideTask?.cancel()
        withAnimation(transition) { visible = true }
        guard !voiceOver, tab.playing, dragging == nil else { return }
        hideTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 3_900_000_000) } catch { return }
            if tab.playing, dragging == nil { withAnimation(transition) { visible = false } }
        }
    }

    private func doubleTap(_ side: Int) {
        if side == 0 { tab.toggle(); reveal(); return }
        tab.seek(tab.position + Double(side * 10))
        jump = side
        feedbackTask?.cancel()
        feedbackTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 470_000_000) } catch { return }
            withAnimation(transition) { jump = nil }
        }
        if visible { reveal() }
    }

    private var gestureSurface: some View {
        HStack(spacing: 0) {
            ForEach(-1...1, id: \.self) { side in
                Color.clear.contentShape(Rectangle())
                    .onTapGesture(count: 2) { doubleTap(side) }
                    .onTapGesture {
                        if visible && !voiceOver {
                            hideTask?.cancel()
                            withAnimation(transition) { visible = false }
                        } else { reveal() }
                    }
                    .accessibilityHidden(true)
            }
        }
        .ignoresSafeArea()
        .simultaneousGesture(DragGesture(minimumDistance: 28).onEnded { v in
            if v.translation.height > 100 && abs(v.translation.width) < 70 { tab.leavePlayer() }
        })
    }

    private func glyph(_ name: String, _ accessibility: String, size: CGFloat = 48,
                       font: CGFloat = 19, action: @escaping () -> Void) -> some View {
        Button { action(); reveal() } label: {
            Image(systemName: name).font(.system(size: font, weight: .medium))
                .frame(width: size, height: size).contentShape(Circle())
        }.accessibilityLabel(accessibility)
    }

    private func header(narrow: Bool) -> some View {
        HStack(spacing: narrow ? 10 : 18) {
            glyph("chevron.down", "Vollbild verlassen", action: tab.leavePlayer)
                .orbitGlass(in: Circle(), interactive: true)
            if let ep = tab.episode {
                VStack(alignment: .leading, spacing: 3) {
                    Text(ep.series).font(.system(size: narrow ? 17 : 23, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.8)
                    Text(narrow ? ep.label : "Staffel \(ep.season)  ·  Folge \(ep.number)" +
                         (tab.audio.isEmpty ? "" : "  ·  \(tab.audio.uppercased())"))
                        .font(.system(size: narrow ? 12 : 15, weight: .medium)).foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1)
                }.shadow(color: .black.opacity(0.45), radius: 5)
            }
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                glyph(tab.muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                      tab.muted ? "Ton einschalten" : "Stummschalten", action: tab.toggleMute)
                if tab.canCaption && !narrow {
                    glyph(tab.captions ? "captions.bubble.fill" : "captions.bubble", "Untertitel", action: tab.toggleCaptions)
                }
                if tab.canPiP && !narrow {
                    glyph("pip.enter", "Bild in Bild", action: tab.togglePiP)
                }
                Menu {
                    Button(action: tab.toggleFill) {
                        Label(tab.filled ? "Ganzes Bild zeigen" : "Bildschirm ausfüllen",
                              systemImage: tab.filled ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }
                    if tab.canCaption {
                        Button(tab.captions ? "Untertitel aus" : "Untertitel ein", action: tab.toggleCaptions)
                    }
                    if tab.canPiP { Button("Bild in Bild", action: tab.togglePiP) }
                    Menu("Geschwindigkeit") { speedOptions }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 20, weight: .bold)).frame(width: 46, height: 48)
                }.accessibilityLabel("Wiedergabeoptionen")
            }.padding(.horizontal, 4).orbitGlass(in: Capsule())
        }
    }

    private func transport(small: Bool) -> some View {
        HStack(spacing: small ? 20 : 32) {
            glyph("gobackward.10", "10 Sekunden zurück", size: small ? 52 : 64, font: small ? 22 : 27) {
                tab.seek(tab.position-10)
            }.orbitGlass(in: Circle(), interactive: true)
            Button { tab.toggle(); reveal() } label: {
                ZStack {
                    if tab.buffering && tab.playing { ProgressView().controlSize(.large).tint(.white) }
                    else {
                        Image(systemName: tab.playing ? "pause.fill" : "play.fill")
                            .font(.system(size: small ? 28 : 38, weight: .semibold))
                            .offset(x: tab.playing ? 0 : 2)
                    }
                }.frame(width: small ? 74 : 94, height: small ? 74 : 94).contentShape(Circle())
            }.accessibilityLabel(tab.playing ? "Pause" : "Abspielen")
                .keyboardShortcut(.space, modifiers: [])
                .orbitGlass(in: Circle(), interactive: true)
            glyph("goforward.10", "10 Sekunden vor", size: small ? 52 : 64, font: small ? 22 : 27) {
                tab.seek(tab.position+10)
            }.orbitGlass(in: Circle(), interactive: true)
        }
    }

    @ViewBuilder private var speedOptions: some View {
        ForEach([0.5, 0.75, 1, 1.25, 1.5, 1.75, 2], id: \.self) { value in
            Button { tab.setRate(value); reveal() } label: {
                if abs(value-tab.rate) < 0.01 { Label(rateLabel(value), systemImage: "checkmark") }
                else { Text(rateLabel(value)) }
            }
        }
    }
    private func rateLabel(_ speed: Double) -> String {
        String(format: "%.3g", speed).replacingOccurrences(of: ".", with: ",") + "×"
    }

    private func actionRow(narrow: Bool, compact: Bool) -> some View {
        HStack(spacing: 10) {
            if visible && !narrow {
                HStack(spacing: 0) {
                    Menu { speedOptions } label: {
                        Text(rateLabel(tab.rate)).font(.system(size: 16, weight: .semibold)).monospacedDigit()
                            .frame(minWidth: 54, minHeight: 46)
                    }.accessibilityLabel("Geschwindigkeit")
                    Divider().frame(height: 17)
                    glyph(tab.filled ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                          tab.filled ? "Einpassen" : "Ausfüllen", size: 46, font: 16, action: tab.toggleFill)
                }.padding(.horizontal, 5).orbitGlass(in: Capsule())
            }
            Spacer(minLength: 0)
            if let target = tab.manualResume {
                pill("Fortsetzen bei \(clockText(target))", "play.fill") { tab.seek(target) }
            } else if let segment = tab.skip {
                let name = segment.kind == "intro" ? "Intro" : segment.kind == "outro" ? "Abspann" : "Rückblick"
                let estimated = EpisodeSkips.isEstimate(segment, cues: tab.cues)
                pill(estimated ? "\(name) bis ca. \(clockText(segment.end))" : "\(name) überspringen", "forward.end.fill") {
                    tab.seek(segment.end)
                }
            }
            if let next = tab.next, visible || tab.position >= tab.duration-100 {
                let iconOnly = (narrow || compact) && (tab.skip != nil || tab.manualResume != nil)
                pill(iconOnly ? "" : "Nächste Folge", "play.fill") { tab.open(next) }
            }
        }
        .padding(.bottom, visible ? 0 : 22)
    }

    private func pill(_ name: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button { action(); reveal() } label: {
            HStack(spacing: 9) {
                if !name.isEmpty { Text(name).font(.system(size: 15, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.78) }
                Image(systemName: symbol).font(.system(size: 13, weight: .bold))
            }.padding(.horizontal, name.isEmpty ? 0 : 19).frame(minWidth: 46, minHeight: 46)
                .contentShape(Capsule())
        }.accessibilityLabel(name.isEmpty ? "Nächste Folge" : name)
            .orbitGlass(in: Capsule(), interactive: true)
    }

    private func timeline(narrow: Bool) -> some View {
        HStack(spacing: narrow ? 11 : 18) {
            Text(clockText(position)).foregroundColor(.white)
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let ratio = min(1, max(0, position / max(1, tab.duration)))
                let offset = width * CGFloat(ratio)
                let draggingNow = dragging != nil
                let height: CGFloat = draggingNow ? 10 : 6
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.31)).frame(height: height)
                    Capsule().fill(.white).frame(width: offset, height: height)
                    Circle().fill(.white).frame(width: draggingNow ? 22 : 14)
                        .shadow(color: .black.opacity(0.22), radius: 3)
                        .offset(x: offset - (draggingNow ? 11 : 7))
                }
                .frame(width: width, height: 44, alignment: .leading)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { event in
                        hideTask?.cancel()
                        dragging = min(1.0, max(0.0, Double(event.location.x/width))) * tab.duration
                    }
                    .onEnded { event in
                        tab.seek(min(1.0, max(0.0, Double(event.location.x/width))) * tab.duration)
                        dragging = nil
                        reveal()
                    })
            }
            .frame(height: 44)
            .accessibilityElement(children: .ignore).accessibilityLabel("Wiedergabeposition")
            .accessibilityValue(clockText(position))
            .accessibilityAdjustableAction { direction in tab.seek(position + (direction == .increment ? 10 : -10)) }
            Text("−" + clockText(tab.duration-position)).foregroundColor(.white.opacity(0.8))
        }.font(.system(size: narrow ? 12 : 14, weight: .medium)).monospacedDigit()
    }
}
