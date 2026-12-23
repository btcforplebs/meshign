import SwiftUI

/// The Mesh tab (Night Vault): the FIPS node as a radar. This phone sits in
/// the middle, peers sit on rings by round-trip time, linked ones joined by
/// a line. Under it: link stats, the node key, and the closest peers.
/// Reads `FipsMeshStore`: FIPS Node's bridge (mock only in DEBUG stills).
struct MeshTabView: View {
    @State private var store = FipsMeshStore.shared
    @State private var path = NavigationPath()

    var body: some View {
        let s = store.status
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    NightTopline { nodePill(s) }
                        .padding(.top, 8)
                    MetalTitle("Mesh")
                        .padding(.top, 14)

                    if s.reachability == .running {
                        MeshRadar(peers: s.peers) { npub in path.append(MeshNavTarget.peer(npub: npub)) }
                            .frame(height: 290)
                            .padding(.top, 4)
                        NightStats(items: [
                            .init(value: s.peerFeed ? "\(s.linkedCount) of \(s.peers.count)" : "–", label: "peers linked", color: NV.mint),
                            .init(value: bestPath(s), label: "best path"),
                            .init(value: MeshFormat.duration(s.uptime), label: "node up"),
                        ])
                        nodeKey(s).padding(.top, 16)
                        peerList(s).padding(.top, 10)
                    } else {
                        offState(s).padding(.top, 28)
                    }

                    if store.isMock {
                        Label("Design preview: sample peers, not live data", systemImage: "paintpalette")
                            .font(.caption)
                            .foregroundStyle(NV.faint)
                            .padding(.top, 18)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
            .nightPage()
            .toolbar(.hidden, for: .navigationBar)
            .onAppear { store.startPolling() }
            .navigationDestination(for: MeshNavTarget.self) { target in
                Group {
                    switch target {
                    case .node: MeshNodeView()
                    case .peers: MeshPeersView()
                    case .peer(let npub): MeshPeerDetailView(npub: npub)
                    }
                }
                .scrollContentBackground(.hidden)
                .background(NightBackdrop())
            }
            .task {
                #if DEBUG
                if ProcessInfo.processInfo.environment["MESHIGN_STILL"] == "mesh-peer" {
                    await store.refresh()
                    if let p = store.status.sortedPeers.first(where: { $0.link == .up }) {
                        path.append(MeshNavTarget.peer(npub: p.npub))
                    }
                }
                #endif
            }
        }
    }

    // MARK: - Pieces

    @ViewBuilder
    private func nodePill(_ s: FipsMeshStatus) -> some View {
        switch s.reachability {
        case .running: GlowPill(text: "FIPS Node on", color: NV.mint, filled: false)
        case .stopped: GlowPill(text: "FIPS Node off", color: NV.amber, filled: false)
        case .unreachable: GlowPill(text: "No FIPS Node", color: NV.faint, filled: false)
        }
    }

    private func bestPath(_ s: FipsMeshStatus) -> String {
        guard let ms = s.peers.filter({ $0.link == .up }).compactMap(\.srttMs).min() else { return "–" }
        return "\(ms) ms"
    }

    private func nodeKey(_ s: FipsMeshStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Eyebrow("Node key")
                Text("this \(Here.device) on the mesh, not your address")
                    .font(.system(size: 12))
                    .foregroundStyle(NV.muted)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            HStack {
                Text(MeshFormat.shortNpub(s.nodeNpub))
                    .font(.system(size: 15, design: .monospaced))
                    .foregroundStyle(NV.silver)
                Spacer()
                CopyKeyButton(value: s.nodeNpub)
            }
            if !s.meshAddress.isEmpty {
                Text(s.meshAddress)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(NV.muted)
                    .textSelection(.enabled)
            }
        }
    }

    private func peerList(_ s: FipsMeshStatus) -> some View {
        VStack(spacing: 0) {
            ForEach(s.sortedPeers.prefix(4)) { peer in
                Button { path.append(MeshNavTarget.peer(npub: peer.npub)) } label: {
                    HStack(spacing: 10) {
                        Circle().fill(MeshRadar.color(peer)).frame(width: 7, height: 7)
                        Text(peer.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(NV.silver)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(how(peer))
                            .font(.system(size: 12))
                            .foregroundStyle(NV.muted)
                            .lineLimit(1)
                        Text(peer.link == .up ? (peer.srttMs.map { "\($0) ms" } ?? "–") : peer.link.label)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(NV.silver)
                            .frame(minWidth: 52, alignment: .trailing)
                    }
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                Hairline()
            }
            if s.peers.count > 4 {
                Button { path.append(MeshNavTarget.peers) } label: {
                    Text("All \(s.peers.count) peers")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(NV.periwinkle)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.plain)
            }
            Button { path.append(MeshNavTarget.node) } label: {
                Text("Node details")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(NV.periwinkle)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .buttonStyle(.plain)
        }
    }

    private func how(_ p: FipsMeshPeer) -> String {
        let where_: String? = switch p.origin {
        case .nearby: "nearby"
        case .recommended: "public node"
        case .discovered: "found"
        case nil: nil
        }
        return [p.transport?.rawValue, where_].compactMap { $0 }.joined(separator: " · ")
    }

    private func offState(_ s: FipsMeshStatus) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(NV.amber)
                .accessibilityHidden(true)
            Text(s.reachability == .stopped ? "FIPS Node is off" : "FIPS Node isn't running")
                .font(.headline).foregroundStyle(NV.silver)
            Text("Meshign signs through the FIPS Node app's mesh. Turn it on to see your peers here.")
                .font(.subheadline).foregroundStyle(NV.muted)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity)
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(NV.hairline, lineWidth: 1))
    }
}

private struct CopyKeyButton: View {
    let value: String
    @State private var copied = false
    var body: some View {
        Button {
            UIPasteboard.general.string = value
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 17))
                .foregroundStyle(NV.periwinkle)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel(copied ? "Copied" : "Copy node key")
    }
}

// MARK: - Radar

/// This phone in the middle, peers on three rings by round-trip time
/// (inner < 25 ms, middle < 100 ms, outer slower or not linked).
/// Angles come from each peer's key, so a peer keeps its place.
struct MeshRadar: View {
    let peers: [FipsMeshPeer]
    var onTap: (String) -> Void = { _ in }

    static func color(_ p: FipsMeshPeer) -> Color {
        guard p.link == .up, let ms = p.srttMs else { return NV.faint }
        if ms < 50 { return NV.mint }
        if ms > 100 { return NV.amber }
        return NV.periwinkle
    }

    /// Short label for the radar: the name before any "(…)", else a
    /// short key, at most 12 characters.
    static func shortName(_ p: FipsMeshPeer) -> String {
        let base = p.displayName?.components(separatedBy: " (").first
            ?? (String(p.npub.prefix(8)) + "…" + String(p.npub.suffix(4)))
        return base.count > 12 ? String(base.prefix(11)) + "…" : base
    }

    private func ring(_ p: FipsMeshPeer) -> Int {
        guard p.link == .up, let ms = p.srttMs else { return 2 }
        return ms < 25 ? 0 : (ms < 100 ? 1 : 2)
    }

    /// Peers spread evenly round the circle in key order, so each keeps
    /// its place between refreshes and none stack on another.
    private func angle(_ p: FipsMeshPeer, index _: Int) -> Double {
        let order = peers.map(\.npub).sorted()
        let i = Double(order.firstIndex(of: p.npub) ?? 0)
        return -Double.pi / 2 + 0.35 + i * 2 * .pi / Double(max(order.count, 1))
    }

    var body: some View {
        GeometryReader { geo in
            let c = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let maxR = min(geo.size.width, geo.size.height) / 2 - 26
            let radii = [maxR * 0.52, maxR * 0.78, maxR]
            let placed: [(FipsMeshPeer, CGPoint)] = peers.enumerated().map { i, p in
                let a = angle(p, index: i), r = radii[ring(p)]
                return (p, CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a) * 0.82))
            }
            ZStack {
                Canvas { ctx, _ in
                    for (i, r) in radii.enumerated() {
                        let rect = CGRect(x: c.x - r, y: c.y - r * 0.82, width: r * 2, height: r * 1.64)
                        ctx.stroke(Path(ellipseIn: rect),
                                   with: .color(NV.periwinkle.opacity([0.35, 0.22, 0.14][i])),
                                   style: StrokeStyle(lineWidth: 1, dash: i == 0 ? [] : [3, 5]))
                    }
                    for (p, pt) in placed where p.link == .up {
                        var line = Path(); line.move(to: c); line.addLine(to: pt)
                        ctx.stroke(line, with: .color(Self.color(p).opacity(0.55)), lineWidth: 1.5)
                    }
                }
                .accessibilityHidden(true)

                ForEach(placed, id: \.0.id) { p, pt in
                    let on = p.link == .up
                    Button { onTap(p.npub) } label: {
                        VStack(spacing: 3) {
                            Circle()
                                .fill(on ? Self.color(p) : NV.ink)
                                .overlay(Circle().stroke(Self.color(p), lineWidth: 2))
                                .frame(width: on ? 14 : 10, height: on ? 14 : 10)
                                .shadow(color: on ? Self.color(p).opacity(0.6) : .clear, radius: 5)
                            Text(Self.shortName(p))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(on ? NV.silver : NV.muted)
                                .lineLimit(1)
                            if on, let ms = p.srttMs {
                                Text("\(ms) ms")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(Self.color(p))
                            }
                        }
                        .fixedSize()
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .position(x: pt.x, y: pt.y + (on ? 12 : 8))
                    .accessibilityLabel("\(p.displayName ?? "Peer"), \(on ? (p.srttMs.map { "\($0) milliseconds" } ?? "linked") : p.link.label)")
                }

                VStack(spacing: 4) {
                    Image("ClaveLogo")
                        .resizable()
                        .frame(width: 42, height: 42)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .shadow(color: NV.periwinkle.opacity(0.5), radius: 10)
                    Text("This \(Here.device)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(NV.silver)
                }
                .position(x: c.x, y: c.y + 8)
                .accessibilityElement(children: .combine)
            }
        }
    }
}
