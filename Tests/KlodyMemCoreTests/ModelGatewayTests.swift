import XCTest
@testable import KlodyMemCore

/// Vidage du cache de modèles (`klodymem flush`).
final class ModelGatewayTests: XCTestCase {

    private func worker(_ key: String, running: Bool = true, inflight: Int = 0,
                        gb: Double = 10) -> GatewayWorker {
        GatewayWorker(key: key, running: running, inflight: inflight, estRAMGB: gb)
    }

    func testPlanUnloadsIdleRunningWorkersBiggestFirst() {
        let plan = FlushPlan.make(workers: [
            worker("vision", gb: 9),
            worker("brain", gb: 52),
            worker("coder", running: false, gb: 40),
        ])
        XCTAssertEqual(plan.unload.map(\.key), ["brain", "vision"])
        XCTAssertEqual(plan.estimatedBytes, 61 << 30)
        // Un worker déjà arrêté n'encombre pas la sortie en mode « tous ».
        XCTAssertTrue(plan.skipped.isEmpty)
    }

    /// Décharger un worker qui sert une requête casserait la réponse en cours.
    func testPlanSkipsBusyWorker() {
        let plan = FlushPlan.make(workers: [worker("brain", inflight: 2), worker("vision")])
        XCTAssertEqual(plan.unload.map(\.key), ["vision"])
        XCTAssertEqual(plan.skipped.map(\.key), ["brain"])
        XCTAssertTrue(plan.skipped[0].reason.contains("occupé"))
    }

    func testPlanHonoursExplicitSelectionAndReportsUnknown() {
        let plan = FlushPlan.make(
            workers: [worker("brain"), worker("coder", running: false), worker("vision")],
            only: ["Brain", "coder", "bran"]
        )
        XCTAssertEqual(plan.unload.map(\.key), ["brain"])
        XCTAssertEqual(Set(plan.skipped.map(\.key)), ["coder", "bran"])
        XCTAssertTrue(plan.skipped.contains { $0.key == "bran" && $0.reason.contains("inconnu") })
    }

    /// La passerelle n'a aucune authentification : jamais hors de la machine.
    func testClientRefusesNonLoopbackAndEmpty() {
        XCTAssertNoThrow(try GatewayClient(urlString: "http://127.0.0.1:8090"))
        XCTAssertNoThrow(try GatewayClient(urlString: "http://localhost:8090"))
        XCTAssertNoThrow(try GatewayClient(urlString: "http://[::1]:8090"))
        for bad in ["http://192.168.1.10:8090", "http://127.0.0.1.evil.com:8090",
                    "file:///tmp/x", "ftp://localhost/"] {
            XCTAssertThrowsError(try GatewayClient(urlString: bad), bad)
        }
        XCTAssertThrowsError(try GatewayClient(urlString: "  ")) { error in
            guard case GatewayError.disabled = error else { return XCTFail("\(error)") }
        }
    }

    /// Extrait réel de `GET /admin/status` (klody-core, 2026-12-06).
    func testDecodeRealStatus() throws {
        let json = """
        {"budget_gb": 95.0, "resident_gb": 52.0, "free_gb": 43.0, "workers": {
          "brain": {"model_id": "unsloth/Qwen3.6-35B-A3B-MLX-8bit", "port": 8080,
                    "running": true, "adopted": false, "pinned": false, "canary": false,
                    "inflight": 0, "est_ram_gb": 52.0, "admission_gb": 40.0,
                    "last_used": 1796588253.2},
          "coder": {"model_id": "unsloth/Qwen3.6-35B-A3B-UD-MLX-4bit", "port": 8083,
                    "running": false, "inflight": 0, "est_ram_gb": 40, "last_used": 0.0}
        }}
        """
        let workers = try GatewayClient.decodeStatus(Data(json.utf8))
        XCTAssertEqual(workers.map(\.key), ["brain", "coder"])
        XCTAssertEqual(workers[0].modelID, "unsloth/Qwen3.6-35B-A3B-MLX-8bit")
        XCTAssertTrue(workers[0].running)
        XCTAssertEqual(workers[0].estRAMGB, 52)
        XCTAssertEqual(workers[1].estRAMGB, 40) // entier JSON accepté
        XCTAssertThrowsError(try GatewayClient.decodeStatus(Data("{}".utf8)))
    }

    /// Piège Codable : une config écrite avant ce réglage doit rester lisible.
    func testOldConfigWithoutGatewayURLStillDecodes() throws {
        let old = #"{"pollSeconds": 5, "manageable": ["Google Chrome"]}"#
        let config = try JSONDecoder().decode(Config.self, from: Data(old.utf8))
        XCTAssertEqual(config.gatewayURL, "http://127.0.0.1:8090")
        XCTAssertEqual(config.manageable.map(\.name), ["Google Chrome"])
    }
}
