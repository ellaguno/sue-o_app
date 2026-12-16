import CoreData
import SwiftUI
import UIKit

@main
struct SomniaApp: App {
    @StateObject private var monitor = MonitorController()
    let container: NSPersistentContainer

    init() {
        do {
            container = try SomniaStore.container(inMemory: DemoMode.isActive)
        } catch {
            fatalError("No se pudo abrir la base de datos: \(error)")
        }
        // iOS 15: las listas no tienen scrollContentBackground; se aclara su
        // fondo para que se vea el color de la app.
        UITableView.appearance().backgroundColor = .clear
        if DemoMode.isActive {
            DemoMode.seed(container.viewContext)
            return
        }
        // Si iOS terminó la app a media noche, esa noche quedó abierta.
        MonitorController.closeDanglingSessions(in: container.viewContext)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(monitor)
                .environment(\.managedObjectContext, container.viewContext)
                .preferredColorScheme(.dark)
                .tint(Theme.moon)
        }
    }
}

/// Navegación de una sola columna (NavigationStack es de iOS 16).
struct Nav<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        NavigationView { content() }
            .navigationViewStyle(.stack)
    }
}

extension View {
    /// Fondo de una lista con el color de la app (iOS 15 y posteriores).
    @ViewBuilder
    func listBackground(_ color: Color) -> some View {
        if #available(iOS 16.0, *) {
            scrollContentBackground(.hidden).background(color)
        } else {
            background(color)
        }
    }
}

/// Bienvenida la primera vez; después, la pantalla de inicio.
struct RootView: View {
    @AppStorage("onboardingDone") private var onboardingDone = false

    var body: some View {
        if DemoMode.isActive {
            DemoRootView()
        } else if onboardingDone {
            Nav { HomeView() }
        } else {
            WelcomeView { onboardingDone = true }
        }
    }
}

enum Theme {
    static let night = Color(red: 0.06, green: 0.07, blue: 0.13)
    static let surface = Color(red: 0.10, green: 0.12, blue: 0.19)
    static let moon = Color(red: 0.62, green: 0.71, blue: 1.0)

    static func color(_ category: SomniaCategory) -> Color {
        switch category {
        case .snoring: return Color(red: 0.89, green: 0.34, blue: 0.18)
        case .breathing: return Color(red: 0.09, green: 0.64, blue: 0.60)
        case .cough: return Color(red: 0.95, green: 0.65, blue: 0.07)
        case .speech: return Color(red: 0.48, green: 0.42, blue: 0.96)
        case .movement: return Color(red: 0.31, green: 0.56, blue: 0.85)
        case .environment: return Color(red: 0.60, green: 0.63, blue: 0.65)
        case .other: return Color(red: 0.75, green: 0.77, blue: 0.79)
        }
    }

    /// dBFS -> dB aproximados para mostrar.
    static func db(_ dbfs: Double) -> Int { Int((dbfs + DbMeter.calibrationOffset).rounded()) }

    static func duration(minutes: Int?) -> String {
        guard let m = minutes else { return "—" }
        return String(format: "%dh %02dm", m / 60, m % 60)
    }
}

/// Pantalla inicial en modo demostración (capturas del App Store).
private struct DemoRootView: View {
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "start", ascending: false)])
    private var sessions: FetchedResults<SleepSession>

    var body: some View {
        switch DemoMode.shot {
        case "welcome":
            WelcomeView {}
        case "night":
            if let night = sessions.first {
                Nav { NightView(night: night) }
            }
        case "trends":
            Nav { TrendsView() }
        case "settings":
            Nav { SettingsView() }
        default:
            Nav { HomeView() }
        }
    }
}
