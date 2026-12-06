import Foundation

/// Vidage du cache de modèles : demande à la passerelle MLX locale
/// (klody-core, `:8090`) de décharger ses workers inactifs.
///
/// Pourquoi pas `purge` : la marge de KlodyMem compte déjà les fichiers en
/// cache comme récupérables (`cachedFilesBytes`), vider ce cache ne la change
/// pas — et `purge` exige root, que KlodyMem n'a pas. Les vrais occupants
/// récupérables sont les modèles chargés et inactifs (brain ~50 Gio, coder
/// ~40 Gio) : la passerelle les recharge d'elle-même au prochain appel.
///
/// Différence avec `suspend` : décharger rend la RAM pour de bon et ne fige
/// rien — l'UI qui attend la passerelle reçoit au pire un rechargement, jamais
/// un process gelé (incident 2026-09-04).
public struct GatewayWorker: Codable, Sendable, Equatable {
    public var key: String
    public var modelID: String
    public var running: Bool
    public var inflight: Int
    public var pinned: Bool
    public var estRAMGB: Double
    /// Horodatage Unix du dernier usage ; 0 = jamais servi.
    public var lastUsed: Double

    public init(key: String, modelID: String = "", running: Bool, inflight: Int = 0,
                pinned: Bool = false, estRAMGB: Double = 0, lastUsed: Double = 0) {
        self.key = key
        self.modelID = modelID
        self.running = running
        self.inflight = inflight
        self.pinned = pinned
        self.estRAMGB = estRAMGB
        self.lastUsed = lastUsed
    }

    public var estBytes: UInt64 { UInt64(max(0, estRAMGB) * Double(1 << 30)) }
}

/// Ce que `flush` fera, calculé sans rien toucher.
public struct FlushPlan: Sendable, Equatable {
    public struct Skip: Sendable, Equatable {
        public var key: String
        public var reason: String
    }

    public var unload: [GatewayWorker]
    public var skipped: [Skip]

    public var estimatedBytes: UInt64 { unload.reduce(0) { $0 &+ $1.estBytes } }

    /// - Parameter only: clés demandées explicitement ; vide = tous les workers.
    ///   Une clé inconnue est signalée plutôt qu'ignorée, sinon une faute de
    ///   frappe passerait pour « rien à décharger ».
    public static func make(workers: [GatewayWorker], only: [String] = []) -> FlushPlan {
        var plan = FlushPlan(unload: [], skipped: [])
        let wanted = Set(only.map { $0.lowercased() })
        for key in wanted where !workers.contains(where: { $0.key.lowercased() == key }) {
            plan.skipped.append(Skip(key: key, reason: "inconnu de la passerelle"))
        }
        for w in workers where wanted.isEmpty || wanted.contains(w.key.lowercased()) {
            if !w.running {
                // Sans intérêt en mode « tous » : ne pas noyer la sortie.
                if !wanted.isEmpty { plan.skipped.append(Skip(key: w.key, reason: "déjà déchargé")) }
            } else if w.inflight > 0 {
                // La passerelle refuserait de toute façon ; le dire d'avance.
                plan.skipped.append(Skip(key: w.key, reason: "occupé (\(w.inflight) requête(s))"))
            } else {
                plan.unload.append(w)
            }
        }
        // Plus gros d'abord : si l'utilisateur interrompt, l'essentiel est fait.
        plan.unload.sort { $0.estRAMGB > $1.estRAMGB }
        return plan
    }
}

public enum GatewayError: Error, CustomStringConvertible {
    case disabled
    case notLoopback(String)
    case unreachable(String)
    case badResponse(String)
    case refused(String)

    public var description: String {
        switch self {
        case .disabled:
            return "passerelle désactivée (`gatewayURL` vide dans la config)"
        case let .notLoopback(url):
            return "« \(url) » n'est pas une adresse locale : la passerelle n'a pas "
                + "d'authentification, KlodyMem ne lui parle qu'en loopback"
        case let .unreachable(detail):
            return "passerelle injoignable — \(detail)"
        case let .badResponse(detail):
            return "réponse inattendue de la passerelle — \(detail)"
        case let .refused(detail):
            return detail
        }
    }
}

/// Client HTTP minimal et synchrone — CLI et barre de menus l'appellent hors
/// du thread principal ou acceptent d'attendre.
public struct GatewayClient: Sendable {
    public let baseURL: URL

    public init(urlString: String) throws {
        let trimmed = urlString.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw GatewayError.disabled }
        guard let url = URL(string: trimmed), GatewayClient.isLoopback(url) else {
            throw GatewayError.notLoopback(trimmed)
        }
        baseURL = url
    }

    /// `/admin/unload` décharge sans authentification : n'accepter qu'une
    /// cible sur cette machine, même si la config est éditée à la main.
    public static func isLoopback(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased()
        else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    // MARK: - Points d'entrée

    public func workers(timeout: TimeInterval = 2) throws -> [GatewayWorker] {
        let data = try request("admin/status", method: "GET", body: nil, timeout: timeout)
        return try GatewayClient.decodeStatus(data)
    }

    /// Décharge un worker. La passerelle refuse (409) s'il sert une requête.
    public func unload(_ key: String, timeout: TimeInterval = 90) throws {
        let body = try JSONSerialization.data(withJSONObject: ["model": key])
        let data = try request("admin/unload", method: "POST", body: body, timeout: timeout)
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = obj["error"] as? String {
            throw GatewayError.refused(message)
        }
    }

    /// Décodage isolé du transport, pour être testé sur un vrai `/admin/status`.
    public static func decodeStatus(_ data: Data) throws -> [GatewayWorker] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let table = root["workers"] as? [String: Any]
        else { throw GatewayError.badResponse("champ `workers` absent") }
        return table.keys.sorted().compactMap { key in
            guard let w = table[key] as? [String: Any] else { return nil }
            return GatewayWorker(
                key: key,
                modelID: w["model_id"] as? String ?? "",
                running: w["running"] as? Bool ?? false,
                inflight: (w["inflight"] as? NSNumber)?.intValue ?? 0,
                pinned: w["pinned"] as? Bool ?? false,
                estRAMGB: (w["est_ram_gb"] as? NSNumber)?.doubleValue ?? 0,
                lastUsed: (w["last_used"] as? NSNumber)?.doubleValue ?? 0
            )
        }
    }

    // MARK: - Transport

    private func request(_ path: String, method: String, body: Data?,
                         timeout: TimeInterval) throws -> Data {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("klodymem", forHTTPHeaderField: "X-Klody-App")
        req.setValue("user", forHTTPHeaderField: "X-Klody-Source")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.connectionProxyDictionary = [:] // jamais de proxy pour du loopback
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let done = DispatchSemaphore(value: 0)
        var outData: Data?
        var outResponse: URLResponse?
        var outError: Error?
        session.dataTask(with: req) { data, response, error in
            outData = data
            outResponse = response
            outError = error
            done.signal()
        }.resume()
        done.wait()

        if let outError { throw GatewayError.unreachable(outError.localizedDescription) }
        guard let http = outResponse as? HTTPURLResponse, let data = outData else {
            throw GatewayError.badResponse("pas de réponse HTTP")
        }
        // 409 porte un `error` lisible (worker occupé) : le remonter tel quel.
        if http.statusCode == 409 { return data }
        guard (200..<300).contains(http.statusCode) else {
            throw GatewayError.badResponse("HTTP \(http.statusCode)")
        }
        return data
    }
}
