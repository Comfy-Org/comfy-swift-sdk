//
//  RouterCostEstimateTests.swift
//  ComfySwiftSDKTests
//
//  `RouterRequestHandle.estimate` — the cost quote on a queued submit — read through the
//  stubbed submit route. The rule under every malformed case is the same: the submit already
//  succeeded, so the caller loses the quote and never the handle.
//

import Testing
import Foundation
@testable import ComfySwiftSDK

@Suite("RouterCostEstimate — the quote on a queued submit", .serialized)
struct RouterCostEstimateTests {

    private static let modelId = "bfl/flux-2-pro"

    /// The five required fields, with `source` and any extra members supplied as raw JSON values.
    private static func quote(
        _ source: String, _ extra: [String: String] = [:], omitting omitted: String? = nil
    ) -> String {
        var fields = [
            "source": "\"\(source)\"",
            "currency": "\"USD\"",
            "provider": "\"bfl\"",
            "model": "\"bfl/flux-2-pro\"",
            "pricing_as_of": "\"2026-01-02T03:04:05Z\""
        ]
        fields.merge(extra) { $1 }
        if let omitted { fields[omitted] = nil }
        return "{" + fields.map { "\"\($0)\":\($1)" }.joined(separator: ",") + "}"
    }

    private func install(estimate: String?) {
        let member = estimate.map { ",\"estimate\":\($0)" } ?? ""
        TestURLProtocol.install { request in
            let path = request.url?.path ?? ""
            let (status, body): (Int, String)
            if path.hasSuffix("/requests") {
                (status, body) = (201, "{\"request_id\":\"req-1\",\"status\":\"IN_QUEUE\"\(member)}")
            } else if path.hasSuffix("/cancel") {
                (status, body) = (202, #"{"status":"CANCELLATION_REQUESTED"}"#)
            } else {
                (status, body) = (200, #"{"request_id":"req-1","status":"IN_PROGRESS"}"#)
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(body.utf8))
        }
    }

    private func makeModels() -> RouterModels {
        let session = TestURLProtocol.makeStubSession()
        let transport = Transport(
            session: session,
            baseURL: URL(string: "https://cloud.comfy.org")!,
            credential: .apiKey("router-estimate-test-api-key")
        )
        let baseURL = RouterModels.defaultBaseURL
        return RouterModels(
            baseURL: baseURL,
            transport: RouterTransport(session: session, baseURL: baseURL, transport: transport)
        )
    }

    /// Submits against a response carrying `estimate`, proves the handle still works, and
    /// returns the quote it carries.
    private func submitted(_ estimate: String?) async throws -> RouterCostEstimate? {
        install(estimate: estimate)
        defer { TestURLProtocol.uninstall() }
        let handle = try await makeModels().submit(Self.modelId, input: ["prompt": "a cat"])
        #expect(handle.requestId == "req-1")
        #expect(try await handle.status().state == .inProgress)
        return handle.estimate
    }

    // MARK: - Each source

    @Test("exact: keeps amount, cents and credits, and drops figures it does not promise")
    func exact() async throws {
        let quote = try #require(try await submitted(Self.quote("exact", [
            "amount": "\"0.04\"", "amount_cents": "4", "credits": "8.44",
            "min_amount": "\"0.01\"", "max_amount": "\"0.09\"",
            "min_amount_cents": "1", "max_amount_cents": "9", "reason": "\"byok\""
        ])))
        #expect(quote.source == .exact)
        #expect(quote.currency == "USD")
        #expect(quote.provider == "bfl")
        #expect(quote.model == "bfl/flux-2-pro")
        #expect(quote.pricingAsOf == "2026-01-02T03:04:05Z")
        #expect(quote.amount == "0.04")
        #expect(quote.amountCents == 4)
        #expect(quote.credits == 8.44)
        #expect(quote.minAmount == nil && quote.maxAmount == nil)
        #expect(quote.minAmountCents == nil && quote.maxAmountCents == nil)
        #expect(quote.reason == nil)
    }

    @Test("estimated: keeps the bounds and their cents, and never an amount")
    func estimated() async throws {
        let quote = try #require(try await submitted(Self.quote("estimated", [
            "min_amount": "\"9.5\"", "max_amount": "\"10.25\"",
            "min_amount_cents": "950", "max_amount_cents": "1025",
            "amount": "\"9.5\"", "amount_cents": "950", "credits": "1"
        ])))
        #expect(quote.source == .estimated)
        #expect(quote.minAmount == "9.5" && quote.maxAmount == "10.25")
        #expect(quote.minAmountCents == 950 && quote.maxAmountCents == 1025)
        #expect(quote.amount == nil && quote.amountCents == nil && quote.credits == nil)
    }

    @Test("estimated: equal bounds are a valid range, however they are written")
    func equalBounds() async throws {
        for high in ["0.1", "0.10"] {
            let quote = try await submitted(Self.quote("estimated", [
                "min_amount": "\"0.1\"", "max_amount": "\"\(high)\""
            ]))
            #expect(quote?.maxAmount == high)
        }
    }

    @Test("estimated: reversed or missing bounds are no quote, including a gap Double cannot see")
    func badBounds() async throws {
        let bad: [[String: String]] = [
            ["min_amount": "\"0.2\"", "max_amount": "\"0.1\""],
            ["min_amount": "\"10000000000.00000002\"", "max_amount": "\"10000000000.00000001\""],
            // 40 digits: past what `Decimal` holds, so both ends would round to the same value.
            ["min_amount": "\"1\(String(repeating: "0", count: 38))2\"",
             "max_amount": "\"1\(String(repeating: "0", count: 38))1\""],
            ["min_amount": "\"0.1\""],
            ["max_amount": "\"0.1\""],
            ["amount": "\"0.1\""]
        ]
        for fields in bad {
            #expect(try await submitted(Self.quote("estimated", fields)) == nil, "\(fields)")
        }
    }

    @Test("free: a zero amount, with cents and credits absent, null or zero")
    func free() async throws {
        let bare = try #require(try await submitted(Self.quote("free", ["amount": "\"0\""])))
        #expect(bare.source == .free)
        #expect(bare.amount == "0")
        #expect(bare.amountCents == nil && bare.credits == nil)

        let zeroed = try await submitted(Self.quote("free", [
            "amount": "\"0.00\"", "amount_cents": "0", "credits": "0.0"
        ]))
        #expect(zeroed?.amountCents == 0 && zeroed?.credits == 0)

        let nulls = try await submitted(Self.quote("free", [
            "amount": "\"0\"", "amount_cents": "null", "credits": "null"
        ]))
        #expect(nulls?.source == .free)
    }

    @Test("free: any figure that is not zero contradicts the quote, which is dropped whole")
    func contradictoryFree() async throws {
        for field in ["amount_cents", "credits"] {
            for value in ["4", "-1", "\"0\"", "false", "[]"] {
                let quote = try await submitted(Self.quote("free", ["amount": "\"0\"", field: value]))
                #expect(quote == nil, "\(field): \(value)")
            }
        }
        let tiny = "\"0." + String(repeating: "0", count: 40) + "1\""
        for amount in ["\"0.01\"", tiny, "0", "null"] {
            #expect(try await submitted(Self.quote("free", ["amount": amount])) == nil, "\(amount)")
        }
    }

    @Test("unknown: no figures, and the reason is kept")
    func unknownWithReason() async throws {
        let quote = try #require(try await submitted(Self.quote("unknown", [
            "reason": "\"byok\"", "amount": "\"0.04\"", "amount_cents": "4", "credits": "8"
        ])))
        #expect(quote.source == .unknown("unknown"))
        #expect(quote.reason == "byok")
        #expect(quote.amount == nil && quote.amountCents == nil && quote.credits == nil)
    }

    @Test("an unrecognised source reads as unknown, verbatim and without figures")
    func unrecognisedSource() async throws {
        for source in ["negotiated", "EXACT"] {
            let quote = try #require(try await submitted(Self.quote(source, [
                "reason": "\"new_reason\"", "amount": "\"0.04\"",
                "min_amount": "\"0.01\"", "max_amount": "\"0.09\""
            ])))
            #expect(quote.source == .unknown(source))
            #expect(quote.source.rawValue == source)
            #expect(quote.reason == "new_reason")
            #expect(quote.amount == nil && quote.minAmount == nil && quote.maxAmount == nil)
        }
    }

    @Test("an unrecognised source is bounded, as the request state is")
    func oversizedSource() async throws {
        let long = String(repeating: "x", count: 5_000)
        let quote = try #require(try await submitted(Self.quote(long)))
        #expect(quote.source.rawValue.unicodeScalars.count <= 129)
    }

    @Test("retained strings are bounded and carry no control characters or line breaks")
    func hostileStrings() async throws {
        let long = String(repeating: "x", count: 5_000)
        let fields: [(String, (RouterCostEstimate) -> String?)] = [
            ("provider", { $0.provider }), ("model", { $0.model }),
            ("pricing_as_of", { $0.pricingAsOf }), ("reason", { $0.reason })
        ]
        for (field, read) in fields {
            let bounded = try await submitted(Self.quote("unknown", [field: "\"\(long)\""]))
            let kept = try #require(bounded.flatMap(read), "\(field)")
            #expect(kept.utf8.count <= 256 && kept.hasPrefix("xxx"), "\(field)")

            let scrubbed = try await submitted(
                Self.quote("unknown", [field: #""a\nb\u001b[31mc\u2028d""#])
            )
            #expect(scrubbed.flatMap(read) == "a.b.[31mc.d", "\(field)")
        }
        let source = try await submitted(Self.quote(#"new\nsource"#))
        #expect(source?.source == .unknown("new.source"))
    }

    @Test("a model ID of the longest length the contract allows is kept whole")
    func longestModelId() async throws {
        let model = String(repeating: "p", count: 64) + "/" + String(repeating: "m", count: 128)
        let quote = try await submitted(Self.quote("unknown", ["model": "\"\(model)\""]))
        #expect(quote?.model == model)
    }

    // MARK: - No quote

    @Test("a currency other than USD is no quote, since every figure is dollars or US cents")
    func otherCurrency() async throws {
        for currency in ["EUR", "usd", "USD "] {
            let quote = Self.quote("exact", ["amount": "\"0.04\"", "currency": "\"\(currency)\""])
            #expect(try await submitted(quote) == nil, "\(currency)")
        }
    }

    @Test("exact: a zero amount is no quote, because only free may read zero")
    func zeroExact() async throws {
        for amount in ["0", "0.00"] {
            #expect(try await submitted(Self.quote("exact", ["amount": "\"\(amount)\""])) == nil)
        }
    }

    @Test("an absent or non-object estimate is no quote")
    func absent() async throws {
        for estimate in [nil, "null", "[]", "\"0.04\"", "4", "{}"] {
            #expect(try await submitted(estimate) == nil, "\(estimate ?? "absent")")
        }
    }

    @Test("each required field missing, blank or mistyped drops the whole quote")
    func requiredFields() async throws {
        for field in ["source", "currency", "provider", "model", "pricing_as_of"] {
            let missing = Self.quote("exact", ["amount": "\"0.04\""], omitting: field)
            #expect(try await submitted(missing) == nil, "\(field) missing")
            for value in ["\"\"", "\"  \"", "7", "null"] {
                let quote = Self.quote("exact", ["amount": "\"0.04\"", field: value])
                #expect(try await submitted(quote) == nil, "\(field): \(value)")
            }
        }
    }

    @Test("a money string is kept at 38 digits and is no figure past that")
    func moneyDigitLimit() async throws {
        let longest = "1." + String(repeating: "2", count: 37)
        #expect(try await submitted(Self.quote("exact", ["amount": "\"\(longest)\""]))?.amount == longest)
        #expect(try await submitted(Self.quote("exact", ["amount": "\"\(longest)2\""])) == nil)
    }

    @Test("estimated: a reversed cents pair is dropped and the dollar bounds are kept")
    func reversedCents() async throws {
        let quote = try #require(try await submitted(Self.quote("estimated", [
            "min_amount": "\"1\"", "max_amount": "\"9\"",
            "min_amount_cents": "900", "max_amount_cents": "100"
        ])))
        #expect(quote.minAmount == "1" && quote.maxAmount == "9")
        #expect(quote.minAmountCents == nil && quote.maxAmountCents == nil)
    }

    @Test("a money string that is not a plain decimal is no figure")
    func malformedMoney() async throws {
        let bad = [
            "\"\"", "\" 0.04\"", "\"0.04abc\"", "\"-0.04\"", "\"+0.04\"", "\"4e-2\"", "\".04\"",
            "\"4.\"", "\"0,04\"", "\"0.0.4\"", "\"NaN\"", "\"٤\"", "\"0.04\\n\"", "0.04", "null"
        ]
        for amount in bad {
            #expect(try await submitted(Self.quote("exact", ["amount": amount])) == nil, "\(amount)")
        }
    }

    @Test("a bad optional figure on a non-free quote is dropped on its own")
    func malformedOptionalFigures() async throws {
        for value in ["\"4\"", "-4", "true", "null", "{}"] {
            let exact = try #require(try await submitted(Self.quote("exact", [
                "amount": "\"0.04\"", "amount_cents": value, "credits": "8.44"
            ])))
            #expect(exact.amountCents == nil, "\(value)")
            #expect(exact.amount == "0.04" && exact.credits == 8.44)

            let range = try #require(try await submitted(Self.quote("estimated", [
                "min_amount": "\"0.01\"", "max_amount": "\"0.09\"",
                "min_amount_cents": "1", "max_amount_cents": value
            ])))
            #expect(range.minAmountCents == 1 && range.maxAmountCents == nil, "\(value)")
        }
    }

    // MARK: - Warnings

    @Test("warnings are kept in order on any source, and absent or mistyped reads as none")
    func warnings() async throws {
        let notes = #"""
        [{"code":"setting_conflict","field":"body.duration","message":"first"},
         {"code":"a_new_code","field":"body.images","message":"second"}]
        """#
        for (source, extra) in [("exact", ["amount": "\"0.04\""]), ("unknown", [:])] {
            var fields = extra
            fields["warnings"] = notes
            let quote = try #require(try await submitted(Self.quote(source, fields)))
            #expect(quote.warnings == [
                RouterWarning(code: "setting_conflict", field: "body.duration", message: "first"),
                RouterWarning(code: "a_new_code", field: "body.images", message: "second")
            ])
        }
        #expect(try await submitted(Self.quote("unknown"))?.warnings == [])
        for value in ["null", "{}", "\"x\"", "7", "[]"] {
            let quote = try await submitted(Self.quote("unknown", ["warnings": value]))
            #expect(quote?.warnings == [], "\(value)")
        }
    }

    @Test("a malformed warning is skipped on its own, and never costs the quote")
    func malformedWarnings() async throws {
        let notes = #"""
        [null, 7, {}, {"code":"c","field":"f"}, {"code":"c","field":"f","message":7},
         {"code":" ","field":"f","message":"m"}, {"code":"ok","field":"f","message":"m"}]
        """#
        let quote = try await submitted(Self.quote("exact", ["amount": "\"0.04\"", "warnings": notes]))
        #expect(quote?.amount == "0.04")
        #expect(quote?.warnings == [RouterWarning(code: "ok", field: "f", message: "m")])
    }

    @Test("warnings are bounded in number and length, and carry no line breaks")
    func hostileWarnings() async throws {
        let long = String(repeating: "x", count: 5_000)
        let note = "{\"code\":\"\(long)\",\"field\":\"a\\nb\",\"message\":\"\(long)\"}"
        let notes = "[" + Array(repeating: note, count: 100).joined(separator: ",") + "]"
        let quote = try #require(try await submitted(Self.quote("unknown", ["warnings": notes])))
        #expect(quote.warnings.count == 32)
        let first = try #require(quote.warnings.first)
        #expect(first.code.utf8.count <= 256 && first.code.hasPrefix("xxx"))
        #expect(first.field == "a.b")
        #expect(first.message.utf8.count <= 512 && first.message.utf8.count > 256)
    }

    // MARK: - Other handles

    @Test("a handle rebuilt from its ids has no quote")
    func rebuiltHandle() throws {
        #expect(try makeModels().handle(Self.modelId, requestId: "req-1").estimate == nil)
    }

    @Test("the handle subscribeDetaching hands back carries the quote")
    func detachedHandle() async throws {
        install(estimate: Self.quote("exact", ["amount": "\"0.04\""]))
        defer { TestURLProtocol.uninstall() }
        let outcome = try await makeModels().subscribeDetaching(
            Self.modelId, input: ["prompt": "a cat"], timeout: 1
        )
        guard case .detached(let handle) = outcome else {
            Issue.record("expected the original request handle")
            return
        }
        #expect(handle.estimate?.amount == "0.04")
    }

    // MARK: - Contract

    /// The property names the vendored spec declares on one schema.
    private static func declaredProperties(of schemaName: String) throws -> [String] {
        let spec = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("spec/router-openapi.yaml")
        let lines = try String(contentsOf: spec, encoding: .utf8).components(separatedBy: "\n")
        let schema = try #require(lines.firstIndex(of: "    \(schemaName):"))
        let body = lines[(schema + 1)...].prefix { $0.hasPrefix("      ") }
        let start = try #require(body.firstIndex(of: "      properties:"))
        return body[(start + 1)...].prefix { $0.hasPrefix("        ") }
            .filter { !$0.hasPrefix("         ") }
            .map { String($0.trimmingCharacters(in: .whitespaces).prefix { $0 != ":" }) }
    }

    /// The stored properties of `value`, spelled as the wire spells them.
    private static func modelledProperties(of value: Any) -> [String] {
        Mirror(reflecting: value).children.compactMap(\.label).map { label in
            label.reduce(into: "") { $0 += $1.isUppercase ? "_" + $1.lowercased() : String($1) }
        }
    }

    @Test("every property the spec declares on RouterCostEstimate is modelled, and no others")
    func modelsEverySpecProperty() async throws {
        let declared = try Self.declaredProperties(of: "RouterCostEstimate")
        let quote = try #require(try await submitted(Self.quote("unknown")))
        let modelled = Self.modelledProperties(of: quote)
        #expect(declared.count >= 5)
        #expect(Set(declared) == Set(modelled))
    }

    @Test("every property the spec declares on RouterWarning is modelled, and no others")
    func modelsEveryWarningProperty() throws {
        let declared = try Self.declaredProperties(of: "RouterWarning")
        let modelled = Self.modelledProperties(of: RouterWarning(code: "c", field: "f", message: "m"))
        #expect(declared.count >= 3)
        #expect(Set(declared) == Set(modelled))
    }
}
