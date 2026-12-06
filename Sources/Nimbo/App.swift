import AppKit
import SwiftUI
import UserNotifications

@main
struct NimboApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: appDelegate.model)
        } label: {
            MenuBarLabel(model: appDelegate.model)
        }
        .menuBarExtraStyle(.menu)
    }
}

struct MenuBarLabel: View {
    @ObservedObject var model: AuthModel

    var body: some View {
        Image(nsImage: StatusIcon.image(for: model.overallState, refreshing: model.isRefreshing || model.loginInProgress))
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let model = AuthModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `Nimbo --check`: print the detected state and exit (for debugging from Terminal).
        if CommandLine.arguments.contains("--check") {
            Task {
                await model.refresh()
                print("providers=\(Provider.allCases.filter(model.isEnabled).map(\.rawValue))")
                if model.isEnabled(.gcloud) {
                    print("gcloud: state=\(model.state) adc=\(model.adc) account=\(model.account ?? "-") project=\(model.project ?? "-") accounts=\(model.accounts) expires=\(model.gcloudExpiry.map(expiryText) ?? "-")")
                }
                if model.isEnabled(.aws) {
                    print("aws: available=\(model.awsAvailable)")
                    for p in model.awsProfiles {
                        print("  \(p.name): state=\(p.state) sso=\(p.usesSSO) identity=\(p.identity ?? "-") expires=\(p.expiry.map(expiryText) ?? "-")")
                    }
                }
                if model.isEnabled(.heroku) {
                    print("heroku: available=\(model.herokuAvailable) state=\(model.herokuState) account=\(model.herokuAccount ?? "-") expires=\(model.herokuExpiry.map(expiryText) ?? "-")")
                }
                print("overall=\(model.overallState)")
                exit(0)
            }
            return
        }
        // `Nimbo --register-login-item`: enable "open at login" for this bundle and exit.
        if CommandLine.arguments.contains("--register-login-item") {
            model.setLaunchAtLogin(true)
            print("launchAtLogin=\(model.launchAtLogin) \(model.loginMessage ?? "")")
            exit(model.launchAtLogin ? 0 : 1)
        }
        if CommandLine.arguments.contains("--unregister-login-item") {
            model.setLaunchAtLogin(false)
            print("launchAtLogin=\(model.launchAtLogin) \(model.loginMessage ?? "")")
            exit(model.launchAtLogin ? 1 : 0)
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // Clicking the "session expired" notification starts the login right away.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let profile = info["profile"] as? String
        Task { @MainActor in
            if info["provider"] as? String == "aws", let profile {
                self.model.login(.aws(profile: profile))
            } else if info["provider"] as? String == "heroku" {
                self.model.login(.heroku)
            } else {
                self.model.login(.gcloud(updateADC: false))
            }
        }
        completionHandler()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

struct MenuContent: View {
    @ObservedObject var model: AuthModel

    var body: some View {
        if let message = model.loginMessage {
            Text(message)
            if model.loginInProgress {
                Button("Cancelar login") { model.cancelLogin() }
            }
            Divider()
        }

        if model.enabledProviders.isEmpty {
            Text("No hay nubes seleccionadas")
            Text("Elige cuáles monitorear en el menú Monitorear")
        }

        if model.isEnabled(.gcloud) {
            Section("Google Cloud") {
                Text(gcloudTitle)
                if let account = model.account {
                    Text("Cuenta: \(account)")
                }
                if let project = model.project {
                    Text("Proyecto: \(project)")
                }
                Text("ADC: \(adcTitle)")
                if model.state == .valid, let account = model.account {
                    if let expiry = model.gcloudExpiry {
                        Text(expiryText(expiry))
                    } else if model.gcloudSessionHours[account] != nil {
                        Text("Vence: inicia sesión de nuevo para calcularlo")
                    }
                    Menu("Duración de sesión: \(model.gcloudSessionHours[account].map { "\($0) h" } ?? "no sé")") {
                        ForEach([nil, 1, 4, 8, 12, 16, 24] as [Int?], id: \.self) { hours in
                            Button {
                                model.setGCloudSessionHours(hours, for: account)
                            } label: {
                                let title = hours.map { "\($0) horas" } ?? "No sé (no estimar)"
                                if model.gcloudSessionHours[account] == hours {
                                    Label(title, systemImage: "checkmark")
                                } else {
                                    Text(title)
                                }
                            }
                        }
                    }
                }
                if let detail = detail(for: model.state, missingHint: "Instala con: brew install --cask google-cloud-sdk") {
                    Text(detail)
                }
                if !model.loginInProgress {
                    Button(needsLogin(model.state) ? "Iniciar sesión (gcloud auth login)" : "Volver a iniciar sesión en gcloud") {
                        model.login(.gcloud(updateADC: false))
                    }
                    .keyboardShortcut("l")
                    Button("Iniciar sesión + actualizar ADC") { model.login(.gcloud(updateADC: true)) }
                    Button("Solo ADC (application-default login)") { model.login(.gcloudADC) }
                }
                if model.accounts.count > 1 {
                    Menu("Cambiar cuenta") {
                        ForEach(model.accounts, id: \.self) { acct in
                            Button {
                                model.switchAccount(acct)
                            } label: {
                                if acct == model.account {
                                    Label(acct, systemImage: "checkmark")
                                } else {
                                    Text(acct)
                                }
                            }
                        }
                    }
                }
            }
        }

        if model.isEnabled(.aws) && model.awsAvailable {
            if model.isEnabled(.gcloud) { Divider() }
            Section("AWS") {
                if model.awsProfiles.isEmpty {
                    Text("Sin perfiles en ~/.aws/config")
                }
                ForEach(model.awsProfiles) { profile in
                    if model.awsProfiles.count == 1 {
                        awsProfileItems(profile)
                    } else {
                        Menu("\(emoji(for: profile.state)) \(profile.name)") {
                            awsProfileItems(profile)
                        }
                    }
                }
            }
        }

        if model.isEnabled(.heroku) && model.herokuAvailable {
            if model.isEnabled(.gcloud) || (model.isEnabled(.aws) && model.awsAvailable) { Divider() }
            Section("Heroku") {
                Text(herokuTitle)
                if let account = model.herokuAccount {
                    Text("Cuenta: \(account)")
                }
                if let expiry = model.herokuExpiry {
                    Text(expiryText(expiry))
                }
                if let detail = detail(for: model.herokuState, missingHint: nil) {
                    Text(detail)
                }
                if !model.loginInProgress {
                    Button(needsLogin(model.herokuState) ? "Iniciar sesión (heroku login)" : "Volver a iniciar sesión en Heroku") {
                        model.login(.heroku)
                    }
                    .keyboardShortcut("l", modifiers: [.command, .option])
                }
            }
        }

        Divider()

        Button("Verificar ahora") { Task { await model.refresh() } }
            .keyboardShortcut("r")
            .disabled(model.isRefreshing || model.loginInProgress)
        if let last = model.lastChecked {
            Text("Última verificación: \(last.formatted(date: .omitted, time: .shortened))")
        }
        Menu("Monitorear") {
            ForEach(Provider.allCases) { provider in
                Toggle(provider.displayName, isOn: Binding(
                    get: { model.isEnabled(provider) },
                    set: { model.setProvider(provider, enabled: $0) }
                ))
            }
        }
        Toggle("Abrir al iniciar sesión en la Mac", isOn: Binding(
            get: { model.launchAtLogin },
            set: { model.setLaunchAtLogin($0) }
        ))
        Button("Salir") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    @ViewBuilder
    private func awsProfileItems(_ profile: AWSProfile) -> some View {
        Text("\(emoji(for: profile.state)) Perfil \(profile.name): \(awsTitle(profile.state))")
        if let identity = profile.identity {
            Text(identity)
        }
        if let expiry = profile.expiry {
            Text(expiryText(expiry))
        }
        if let detail = detail(for: profile.state, missingHint: nil) {
            Text(detail)
        }
        if !model.loginInProgress {
            let command = profile.usesSSO ? "aws sso login" : "aws login"
            Button(needsLogin(profile.state) ? "Iniciar sesión (\(command))" : "Volver a iniciar sesión en AWS") {
                model.login(.aws(profile: profile.name))
            }
            .keyboardShortcut(profile.name == "default" || model.awsProfiles.count == 1 ? KeyboardShortcut("l", modifiers: [.command, .shift]) : nil)
        }
    }

    private func needsLogin(_ state: AuthState) -> Bool {
        switch state {
        case .valid, .checking: return false
        default: return true
        }
    }

    private func emoji(for state: AuthState) -> String {
        switch state {
        case .valid: return "✅"
        case .checking: return "…"
        case .expired, .notLoggedIn: return "⛔️"
        case .cliMissing, .error: return "⚠️"
        }
    }

    private var gcloudTitle: String {
        switch model.state {
        case .checking: return "Verificando gcloud…"
        case .valid: return "✅ Sesión de gcloud activa"
        case .expired: return "⛔️ Sesión de gcloud expirada"
        case .notLoggedIn: return "⛔️ Sin sesión de gcloud"
        case .cliMissing: return "⚠️ No se encontró gcloud"
        case .error: return "⚠️ No se pudo verificar gcloud"
        }
    }

    private var herokuTitle: String {
        switch model.herokuState {
        case .checking: return "Verificando Heroku…"
        case .valid: return "✅ Sesión de Heroku activa"
        case .expired: return "⛔️ Sesión de Heroku expirada"
        case .notLoggedIn: return "⛔️ Sin sesión de Heroku"
        case .cliMissing: return "⚠️ No se encontró heroku"
        case .error: return "⚠️ No se pudo verificar Heroku"
        }
    }

    private func awsTitle(_ state: AuthState) -> String {
        switch state {
        case .checking: return "verificando…"
        case .valid: return "sesión activa"
        case .expired: return "sesión expirada"
        case .notLoggedIn: return "sin credenciales"
        case .cliMissing: return "aws no encontrado"
        case .error: return "no se pudo verificar"
        }
    }

    private func detail(for state: AuthState, missingHint: String?) -> String? {
        switch state {
        case .expired(let msg), .error(let msg):
            return msg.count > 90 ? String(msg.prefix(90)) + "…" : msg
        case .cliMissing:
            return missingHint
        default:
            return nil
        }
    }

    private var adcTitle: String {
        switch model.adc {
        case .unknown: return "—"
        case .valid: return "activo"
        case .notConfigured: return "no configurado"
        case .expired: return "expirado"
        }
    }
}


/// "Vence: hoy 18:30 (en 3 horas)", "Vence a más tardar: …", "Vence aprox.: …".
@MainActor
func expiryText(_ expiry: Expiry) -> String {
    let label: String
    switch expiry.kind {
    case .exact: label = "Vence"
    case .atMost: label = "Vence a más tardar"
    case .approx: label = "Vence aprox."
    }
    let date = expiry.date
    if date < Date() {
        return "\(label): ya pasó (\(date.formatted(date: .abbreviated, time: expiry.hasTime ? .shortened : .omitted)))"
    }
    let absolute: String
    if !expiry.hasTime {
        absolute = date.formatted(date: .abbreviated, time: .omitted)
    } else if Calendar.current.isDateInToday(date) {
        absolute = "hoy \(date.formatted(date: .omitted, time: .shortened))"
    } else if Calendar.current.isDateInTomorrow(date) {
        absolute = "mañana \(date.formatted(date: .omitted, time: .shortened))"
    } else {
        absolute = date.formatted(date: .abbreviated, time: .shortened)
    }
    let relative = date.formatted(.relative(presentation: .named))
    return "\(label): \(absolute) (\(relative))"
}
