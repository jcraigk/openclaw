import OpenClawKit
import Darwin
import Foundation
import Network
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class GatewayConnectionController {
    private(set) var gateways: [GatewayDiscoveryModel.DiscoveredGateway] = []
    private(set) var discoveryStatusText: String = "Idle"
    private(set) var discoveryDebugLog: [GatewayDiscoveryModel.DebugLogEntry] = []

    private let discovery = GatewayDiscoveryModel()
    private weak var appModel: NodeAppModel?
    private var didAutoConnect = false

    init(appModel: NodeAppModel, startDiscovery: Bool = true) {
        self.appModel = appModel

        GatewaySettingsStore.bootstrapPersistence()
        let defaults = UserDefaults.standard
        self.discovery.setDebugLoggingEnabled(defaults.bool(forKey: "gateway.discovery.debugLogs"))

        self.updateFromDiscovery()
        self.observeDiscovery()

        if startDiscovery {
            self.discovery.start()
        }
    }

    func setDiscoveryDebugLoggingEnabled(_ enabled: Bool) {
        self.discovery.setDebugLoggingEnabled(enabled)
    }

    func setScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background:
            self.discovery.stop()
        case .active, .inactive:
            self.discovery.start()
        @unknown default:
            self.discovery.start()
        }
    }

    func connect(_ gateway: GatewayDiscoveryModel.DiscoveredGateway) async {
        self.debugLastAction = """
            connect() FULL DUMP:
            gateway.name=\(gateway.name)
            gateway.lanHost=\(gateway.lanHost ?? "nil")
            gateway.tailnetDns=\(gateway.tailnetDns ?? "nil")
            gateway.gatewayPort=\(gateway.gatewayPort.map(String.init) ?? "nil")
            gateway.stableID=\(gateway.stableID)
            gateway.debugID=\(gateway.debugID)
            gateway.endpoint=\(gateway.endpoint)
            gateway.tlsEnabled=\(gateway.tlsEnabled)
            """

        // If TXT data is missing, resolve the service to get it (iOS NWBrowser bug workaround)
        var effectiveGateway = gateway
        if gateway.lanHost == nil && gateway.tailnetDns == nil {
            self.debugLastAction += "\n--- TXT missing, resolving service ---"
            let resolver = BonjourServiceResolver()
            if let resolved = await resolver.resolve(endpoint: gateway.endpoint) {
                self.debugLastAction += "\nResolved: hostname=\(resolved.hostname ?? "nil") port=\(resolved.port)"
                self.debugLastAction += "\nResolved TXT: \(resolved.txt)"

                // Update gateway with resolved values
                if let lanHost = resolved.txt["lanHost"]?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines),
                   !lanHost.isEmpty {
                    effectiveGateway = GatewayDiscoveryModel.DiscoveredGateway(
                        name: gateway.name,
                        endpoint: gateway.endpoint,
                        stableID: gateway.stableID,
                        debugID: gateway.debugID,
                        lanHost: lanHost,
                        tailnetDns: resolved.txt["tailnetDns"],
                        gatewayPort: resolved.txt["gatewayPort"].flatMap { Int($0) } ?? gateway.gatewayPort,
                        canvasPort: resolved.txt["canvasPort"].flatMap { Int($0) } ?? gateway.canvasPort,
                        tlsEnabled: gateway.tlsEnabled,
                        tlsFingerprintSha256: gateway.tlsFingerprintSha256,
                        cliPath: gateway.cliPath)
                    self.debugLastAction += "\nUpdated lanHost from TXT: \(lanHost)"
                } else if let hostname = resolved.hostname?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines),
                          !hostname.isEmpty {
                    // Fallback: use resolved hostname directly
                    effectiveGateway = GatewayDiscoveryModel.DiscoveredGateway(
                        name: gateway.name,
                        endpoint: gateway.endpoint,
                        stableID: gateway.stableID,
                        debugID: gateway.debugID,
                        lanHost: hostname,
                        tailnetDns: gateway.tailnetDns,
                        gatewayPort: resolved.port > 0 ? resolved.port : gateway.gatewayPort,
                        canvasPort: gateway.canvasPort,
                        tlsEnabled: gateway.tlsEnabled,
                        tlsFingerprintSha256: gateway.tlsFingerprintSha256,
                        cliPath: gateway.cliPath)
                    self.debugLastAction += "\nUsing resolved hostname: \(hostname)"
                }
            } else {
                self.debugLastAction += "\nService resolution FAILED"
            }
        }

        let instanceId = GatewaySettingsStore.stableInstanceID()
        let token = GatewaySettingsStore.loadGatewayToken(instanceId: instanceId)
        let password = GatewaySettingsStore.loadGatewayPassword(instanceId: instanceId)
        self.debugLastAction += "\ninstanceId=\(instanceId.isEmpty ? "(empty)" : String(instanceId.prefix(8)))"
        self.debugLastAction += "\nhasToken=\(token != nil)"
        self.debugLastAction += "\nhasPassword=\(password != nil)"

        guard let host = self.resolveGatewayHost(effectiveGateway) else {
            let lanHost = effectiveGateway.lanHost ?? "nil"
            let tailnet = effectiveGateway.tailnetDns ?? "nil"
            let name = effectiveGateway.name
            self.debugLastAction += "\nFAIL resolveGatewayHost: lanHost=\(lanHost) tailnet=\(tailnet) name=\(name)"
            return
        }
        self.debugLastAction += "\nresolvedHost=\(host)"

        let port = effectiveGateway.gatewayPort ?? 18789
        self.debugLastAction += "\nport=\(port)"

        let tlsParams = self.resolveDiscoveredTLSParams(gateway: effectiveGateway)
        let useTLS = tlsParams?.required == true
        self.debugLastAction += "\nuseTLS=\(useTLS)"

        guard let url = self.buildGatewayURL(
            host: host,
            port: port,
            useTLS: useTLS)
        else {
            self.debugLastAction += "\nFAIL buildGatewayURL: host=\(host) port=\(port) tls=\(useTLS)"
            return
        }
        self.debugLastAction += "\nurl=\(url.absoluteString)"
        self.didAutoConnect = true
        self.startAutoConnect(
            url: url,
            gatewayStableID: effectiveGateway.stableID,
            tls: tlsParams,
            token: token,
            password: password)
    }

    func connectManual(host: String, port: Int, useTLS: Bool) async {
        self.debugLastAction = "connectManual start"
        let instanceId = GatewaySettingsStore.stableInstanceID()
        let token = GatewaySettingsStore.loadGatewayToken(instanceId: instanceId)
        let password = GatewaySettingsStore.loadGatewayPassword(instanceId: instanceId)
        self.debugLastAction = "id=\(instanceId.isEmpty ? "EMPTY" : String(instanceId.prefix(8))) tok=\(token != nil)"

        let stableID = self.manualStableID(host: host, port: port)
        let tlsParams = self.resolveManualTLSParams(stableID: stableID, tlsEnabled: useTLS)
        guard let url = self.buildGatewayURL(
            host: host,
            port: port,
            useTLS: tlsParams?.required == true)
        else {
            self.debugLastAction = "FAIL: buildGatewayURL nil"
            return
        }
        self.debugLastAction = "url=\(url.absoluteString) tok=\(token != nil)"
        self.didAutoConnect = true
        self.startAutoConnect(
            url: url,
            gatewayStableID: stableID,
            tls: tlsParams,
            token: token,
            password: password)
    }

    private func updateFromDiscovery() {
        let newGateways = self.discovery.gateways
        self.gateways = newGateways
        self.discoveryStatusText = self.discovery.statusText
        self.discoveryDebugLog = self.discovery.debugLog
        self.updateLastDiscoveredGateway(from: newGateways)
        self.maybeAutoConnect()
    }

    private func observeDiscovery() {
        withObservationTracking {
            _ = self.discovery.gateways
            _ = self.discovery.statusText
            _ = self.discovery.debugLog
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.updateFromDiscovery()
                self.observeDiscovery()
            }
        }
    }

    private func maybeAutoConnect() {
        guard !self.didAutoConnect else { return }
        guard let appModel = self.appModel else { return }
        guard appModel.gatewayServerName == nil else { return }

        let defaults = UserDefaults.standard
        let manualEnabled = defaults.bool(forKey: "gateway.manual.enabled")

        let instanceId = GatewaySettingsStore.stableInstanceID()
        guard !instanceId.isEmpty else { return }

        let token = GatewaySettingsStore.loadGatewayToken(instanceId: instanceId)
        let password = GatewaySettingsStore.loadGatewayPassword(instanceId: instanceId)

        if manualEnabled {
            let manualHost = defaults.string(forKey: "gateway.manual.host")?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !manualHost.isEmpty else { return }

            let manualPort = defaults.integer(forKey: "gateway.manual.port")
            let resolvedPort = manualPort > 0 ? manualPort : 18789
            let manualTLS = defaults.bool(forKey: "gateway.manual.tls")

            let stableID = self.manualStableID(host: manualHost, port: resolvedPort)
            let tlsParams = self.resolveManualTLSParams(stableID: stableID, tlsEnabled: manualTLS)

            guard let url = self.buildGatewayURL(
                host: manualHost,
                port: resolvedPort,
                useTLS: tlsParams?.required == true)
            else { return }

            self.didAutoConnect = true
            self.startAutoConnect(
                url: url,
                gatewayStableID: stableID,
                tls: tlsParams,
                token: token,
                password: password)
            return
        }

        let preferredStableID = defaults.string(forKey: "gateway.preferredStableID")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lastDiscoveredStableID = defaults.string(forKey: "gateway.lastDiscoveredStableID")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let candidates = [preferredStableID, lastDiscoveredStableID].filter { !$0.isEmpty }
        guard let targetStableID = candidates.first(where: { id in
            self.gateways.contains(where: { $0.stableID == id })
        }) else { return }

        guard let target = self.gateways.first(where: { $0.stableID == targetStableID }) else { return }
        guard let host = self.resolveGatewayHost(target) else { return }
        let port = target.gatewayPort ?? 18789
        let tlsParams = self.resolveDiscoveredTLSParams(gateway: target)
        guard let url = self.buildGatewayURL(host: host, port: port, useTLS: tlsParams?.required == true)
        else { return }

        self.didAutoConnect = true
        self.startAutoConnect(
            url: url,
            gatewayStableID: target.stableID,
            tls: tlsParams,
            token: token,
            password: password)
    }

    private func updateLastDiscoveredGateway(from gateways: [GatewayDiscoveryModel.DiscoveredGateway]) {
        let defaults = UserDefaults.standard
        let preferred = defaults.string(forKey: "gateway.preferredStableID")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let existingLast = defaults.string(forKey: "gateway.lastDiscoveredStableID")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // Avoid overriding user intent (preferred/lastDiscovered are also set on manual Connect).
        guard preferred.isEmpty, existingLast.isEmpty else { return }
        guard let first = gateways.first else { return }

        defaults.set(first.stableID, forKey: "gateway.lastDiscoveredStableID")
        GatewaySettingsStore.saveLastDiscoveredGatewayStableID(first.stableID)
    }

    /// Debug: track if appModel is alive
    var appModelIsNil: Bool { self.appModel == nil }

    /// Debug: get appModel instance ID for comparison
    var appModelInstanceId: String {
        guard let appModel else { return "nil" }
        return String(appModel.instanceId.uuidString.prefix(4))
    }

    /// Debug: set to track if startAutoConnect was called
    var debugLastAction: String = "none"

    private func startAutoConnect(
        url: URL,
        gatewayStableID: String,
        tls: GatewayTLSParams?,
        token: String?,
        password: String?)
    {
        self.debugLastAction = "startAutoConnect called"
        guard let appModel else {
            self.debugLastAction = "appModel is nil!"
            print("⚠️ GatewayConnectionController.appModel is nil!")
            return
        }
        self.debugLastAction = "appModel ok, creating task"
        let connectOptions = self.makeConnectOptions()

        Task { [weak self, appModel] in
            guard let self else {
                print("⚠️ self is nil in Task")
                return
            }
            print("✓ Task running, setting status to Connecting…")
            await MainActor.run {
                print("✓ MainActor.run executing")
                appModel.gatewayStatusText = "Connecting…"
                print("✓ Status set to: \(appModel.gatewayStatusText)")
            }
            print("✓ Calling connectToGateway")
            appModel.connectToGateway(
                url: url,
                gatewayStableID: gatewayStableID,
                tls: tls,
                token: token,
                password: password,
                connectOptions: connectOptions)
        }
    }

    private func resolveDiscoveredTLSParams(gateway: GatewayDiscoveryModel.DiscoveredGateway) -> GatewayTLSParams? {
        let stableID = gateway.stableID
        let stored = GatewayTLSStore.loadFingerprint(stableID: stableID)

        if gateway.tlsEnabled || gateway.tlsFingerprintSha256 != nil || stored != nil {
            return GatewayTLSParams(
                required: true,
                expectedFingerprint: gateway.tlsFingerprintSha256 ?? stored,
                allowTOFU: stored == nil,
                storeKey: stableID)
        }

        return nil
    }

    private func resolveManualTLSParams(stableID: String, tlsEnabled: Bool) -> GatewayTLSParams? {
        let stored = GatewayTLSStore.loadFingerprint(stableID: stableID)
        if tlsEnabled || stored != nil {
            return GatewayTLSParams(
                required: true,
                expectedFingerprint: stored,
                allowTOFU: stored == nil,
                storeKey: stableID)
        }

        return nil
    }

    private func resolveGatewayHost(_ gateway: GatewayDiscoveryModel.DiscoveredGateway) -> String? {
        self.debugLastAction += "\n--- resolveGatewayHost ---"
        self.debugLastAction += "\ngateway.lanHost raw: \(gateway.lanHost ?? "nil")"
        
        if let lanHost = gateway.lanHost?.trimmingCharacters(in: .whitespacesAndNewlines), !lanHost.isEmpty {
            self.debugLastAction += "\nUSING lanHost: \(lanHost)"
            return lanHost
        }
        self.debugLastAction += "\nlanHost empty/nil, trying tailnet"
        
        if let tailnet = gateway.tailnetDns?.trimmingCharacters(in: .whitespacesAndNewlines), !tailnet.isEmpty {
            self.debugLastAction += "\nUSING tailnet: \(tailnet)"
            return tailnet
        }
        self.debugLastAction += "\ntailnet empty/nil, trying endpoint.hostPort"
        
        // Fallback: try to extract host from NWEndpoint
        if case let .hostPort(host, _) = gateway.endpoint {
            let hostStr = "\(host)"
            self.debugLastAction += "\nendpoint is .hostPort, host=\(hostStr)"
            if !hostStr.isEmpty && hostStr != "nil" {
                self.debugLastAction += "\nUSING hostPort: \(hostStr)"
                return hostStr
            }
        }
        self.debugLastAction += "\nnot .hostPort, trying .service fallback"
        
        // Last resort: use the service name directly (mDNS will resolve it)
        if case let .service(name, type, domain, _) = gateway.endpoint {
            let serviceName = "\(name).\(type)\(domain)"
            self.debugLastAction += "\nendpoint is .service: name=\(name) type=\(type) domain=\(domain)"
            self.debugLastAction += "\nserviceName=\(serviceName)"
            if !serviceName.isEmpty {
                self.debugLastAction += "\nUSING service fallback (BAD): \(serviceName)"
                return serviceName
            }
        }
        self.debugLastAction += "\nFAILED to resolve any host"
        return nil
    }

    private func buildGatewayURL(host: String, port: Int, useTLS: Bool) -> URL? {
        let scheme = useTLS ? "wss" : "ws"
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port
        return components.url
    }

    private func manualStableID(host: String, port: Int) -> String {
        "manual|\(host.lowercased())|\(port)"
    }

    private func makeConnectOptions() -> GatewayConnectOptions {
        let defaults = UserDefaults.standard
        let displayName = self.resolvedDisplayName(defaults: defaults)

        return GatewayConnectOptions(
            role: "operator",
            scopes: ["operator.admin"],
            caps: self.currentCaps(),
            commands: self.currentCommands(),
            permissions: [:],
            clientId: "openclaw-ios",
            clientMode: "node",
            clientDisplayName: displayName)
    }

    private func resolvedDisplayName(defaults: UserDefaults) -> String {
        let key = "node.displayName"
        let existing = defaults.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !existing.isEmpty, existing != "iOS Node" { return existing }

        let deviceName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = deviceName.isEmpty ? "iOS Node" : deviceName

        if existing.isEmpty || existing == "iOS Node" {
            defaults.set(candidate, forKey: key)
        }

        return candidate
    }

    private func currentCaps() -> [String] {
        var caps = [OpenClawCapability.canvas.rawValue, OpenClawCapability.screen.rawValue]

        // Default-on: if the key doesn't exist yet, treat it as enabled.
        let cameraEnabled =
            UserDefaults.standard.object(forKey: "camera.enabled") == nil
                ? true
                : UserDefaults.standard.bool(forKey: "camera.enabled")
        if cameraEnabled { caps.append(OpenClawCapability.camera.rawValue) }

        let voiceWakeEnabled = UserDefaults.standard.bool(forKey: VoiceWakePreferences.enabledKey)
        if voiceWakeEnabled { caps.append(OpenClawCapability.voiceWake.rawValue) }

        let locationModeRaw = UserDefaults.standard.string(forKey: "location.enabledMode") ?? "off"
        let locationMode = OpenClawLocationMode(rawValue: locationModeRaw) ?? .off
        if locationMode != .off { caps.append(OpenClawCapability.location.rawValue) }

        return caps
    }

    private func currentCommands() -> [String] {
        var commands: [String] = [
            OpenClawCanvasCommand.present.rawValue,
            OpenClawCanvasCommand.hide.rawValue,
            OpenClawCanvasCommand.navigate.rawValue,
            OpenClawCanvasCommand.evalJS.rawValue,
            OpenClawCanvasCommand.snapshot.rawValue,
            OpenClawCanvasA2UICommand.push.rawValue,
            OpenClawCanvasA2UICommand.pushJSONL.rawValue,
            OpenClawCanvasA2UICommand.reset.rawValue,
            OpenClawScreenCommand.record.rawValue,
            OpenClawSystemCommand.notify.rawValue,
            OpenClawSystemCommand.which.rawValue,
            OpenClawSystemCommand.run.rawValue,
            OpenClawSystemCommand.execApprovalsGet.rawValue,
            OpenClawSystemCommand.execApprovalsSet.rawValue,
        ]

        let caps = Set(self.currentCaps())
        if caps.contains(OpenClawCapability.camera.rawValue) {
            commands.append(OpenClawCameraCommand.list.rawValue)
            commands.append(OpenClawCameraCommand.snap.rawValue)
            commands.append(OpenClawCameraCommand.clip.rawValue)
        }
        if caps.contains(OpenClawCapability.location.rawValue) {
            commands.append(OpenClawLocationCommand.get.rawValue)
        }

        return commands
    }

    private func platformString() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let name = switch UIDevice.current.userInterfaceIdiom {
        case .pad:
            "iPadOS"
        case .phone:
            "iOS"
        default:
            "iOS"
        }
        return "\(name) \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    private func deviceFamily() -> String {
        switch UIDevice.current.userInterfaceIdiom {
        case .pad:
            "iPad"
        case .phone:
            "iPhone"
        default:
            "iOS"
        }
    }

    private func modelIdentifier() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafeBytes(of: &systemInfo.machine) { ptr in
            String(bytes: ptr.prefix { $0 != 0 }, encoding: .utf8)
        }
        let trimmed = machine?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "unknown" : trimmed
    }

    private func appVersion() -> String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }
}

#if DEBUG
extension GatewayConnectionController {
    func _test_resolvedDisplayName(defaults: UserDefaults) -> String {
        self.resolvedDisplayName(defaults: defaults)
    }

    func _test_currentCaps() -> [String] {
        self.currentCaps()
    }

    func _test_currentCommands() -> [String] {
        self.currentCommands()
    }

    func _test_platformString() -> String {
        self.platformString()
    }

    func _test_deviceFamily() -> String {
        self.deviceFamily()
    }

    func _test_modelIdentifier() -> String {
        self.modelIdentifier()
    }

    func _test_appVersion() -> String {
        self.appVersion()
    }

    func _test_setGateways(_ gateways: [GatewayDiscoveryModel.DiscoveredGateway]) {
        self.gateways = gateways
    }

    func _test_triggerAutoConnect() {
        self.maybeAutoConnect()
    }
}
#endif

// MARK: - Bonjour Service Resolver

/// Resolves Bonjour service endpoints to get TXT records and resolved hostnames.
/// iOS NWBrowser doesn't provide TXT records in metadata, so we need explicit resolution.
@MainActor
final class BonjourServiceResolver: NSObject, NetServiceDelegate {
    private var service: NetService?
    private var continuation: CheckedContinuation<ResolvedService?, Never>?

    struct ResolvedService: Sendable {
        var hostname: String?
        var port: Int
        var txt: [String: String]
    }

    /// Resolve a Bonjour service endpoint to get TXT records and hostname.
    func resolve(endpoint: NWEndpoint, timeout: TimeInterval = 5.0) async -> ResolvedService? {
        guard case let .service(name, type, domain, _) = endpoint else {
            return nil
        }

        // NetService expects type without trailing dot, domain with or without
        let cleanType = type.hasSuffix(".") ? String(type.dropLast()) : type
        let cleanDomain = domain.hasSuffix(".") ? String(domain.dropLast()) : domain

        let netService = NetService(domain: cleanDomain, type: cleanType, name: name)
        netService.delegate = self
        self.service = netService

        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            netService.resolve(withTimeout: timeout)
        }
    }

    private func completeResolution(_ result: ResolvedService?) {
        self.service?.stop()
        self.service = nil

        if let continuation = self.continuation {
            self.continuation = nil
            continuation.resume(returning: result)
        }
    }

    // MARK: - NetServiceDelegate

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let hostname = sender.hostName
        let port = sender.port

        var txt: [String: String] = [:]
        if let txtData = sender.txtRecordData() {
            let dict = NetService.dictionary(fromTXTRecord: txtData)
            for (key, data) in dict {
                if let value = String(data: data, encoding: .utf8) {
                    txt[key] = value
                }
            }
        }

        let result = ResolvedService(hostname: hostname, port: port, txt: txt)
        Task { @MainActor in
            self.completeResolution(result)
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        Task { @MainActor in
            self.completeResolution(nil)
        }
    }

    nonisolated func netServiceDidStop(_ sender: NetService) {
        Task { @MainActor in
            self.completeResolution(nil)
        }
    }
}
