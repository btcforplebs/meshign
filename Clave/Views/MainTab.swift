import Foundation

/// Tab identity for `MainTabView`. Lives as a top-level enum so `AppState`
/// can hold the current selection (`appState.selectedTab`) and sibling tabs
/// can route between each other without a direct reference — e.g.
/// `ConnectTabView` routes to `.home` after a successful pairing.
enum MainTab: Hashable, CaseIterable {
    case home, connect, apps, mesh, settings

    var title: String {
        switch self {
        case .home: "Home"
        case .connect: "Connect"
        case .apps: "Apps"
        case .mesh: "Mesh"
        case .settings: "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .home: "house"
        case .connect: "qrcode"
        case .apps: "square.grid.2x2"
        case .mesh: "point.3.filled.connected.trianglepath.dotted"
        case .settings: "gearshape"
        }
    }
}
