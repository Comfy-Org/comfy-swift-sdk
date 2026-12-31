import Foundation

/// How much to trust a ``RouterCostEstimate``, and which of its figures to read.
///
/// The server may add values later. Any it adds decode as ``unknown(_:)``, which carries no
/// figure, rather than being guessed at.
public enum RouterCostEstimateSource: Sendable, Equatable, Hashable {

    /// Exact **at list price**: ``RouterCostEstimate/amount`` is set. Still not the final charge.
    case exact

    /// A range: ``RouterCostEstimate/minAmount`` and ``RouterCostEstimate/maxAmount`` are set and
    /// ``RouterCostEstimate/amount`` is not.
    case estimated

    /// The rate card prices this request at zero: ``RouterCostEstimate/amount`` is zero.
    case free

    /// Router has no figure for this request; ``RouterCostEstimate/reason`` may say why. Carries
    /// the wire value: `"unknown"`, or one this SDK version does not know, made safe to log and
    /// cut at 128 characters.
    case unknown(String)

    /// Decode a wire value, case-sensitively. Anything unrecognised becomes ``unknown(_:)``.
    public init(rawValue: String) {
        switch rawValue {
        case "exact": self = .exact
        case "estimated": self = .estimated
        case "free": self = .free
        default: self = .unknown(rawValue)
        }
    }

    /// The wire value this source is sent as.
    public var rawValue: String {
        switch self {
        case .exact: return "exact"
        case .estimated: return "estimated"
        case .free: return "free"
        case .unknown(let raw): return raw
        }
    }
}

/// A non-blocking note about a request Router accepted, e.g. two settings that conflict.
///
/// It never means the request failed. The strings are safe to print or log, as
/// ``RouterCostEstimate``'s are; ``message`` is cut at 512 UTF-8 bytes and the others at 256.
public struct RouterWarning: Sendable, Equatable, Hashable {

    /// A stable reason code, e.g. `setting_conflict`, `inputs_conflict` or `too_few_items`. An
    /// open set: treat a code you do not recognise as a generic warning.
    public let code: String

    /// The request field the note is about, as a path such as `body.duration`.
    public let field: String

    /// A human-readable explanation. Do not parse it.
    public let message: String
}

/// Router's quote for a model call, priced before it is dispatched.
///
/// Returned directly by ``RouterModels/estimate(_:input:modelProvider:timeout:)`` for a pre-run
/// quote, and read from ``RouterRequestHandle/estimate`` for the quote a fresh queued submit
/// sends alongside its acceptance — the two share this type so a quote reads the same either
/// way. It is a **list-price estimate, not the final charge**: it ignores any contract or
/// customer-specific rate, and it is not a price lock. The settled charge in your workspace's
/// usage and billing records is what you pay.
///
/// Branch on ``source`` before reading a figure. An absent ``amount`` never means "free"; only
/// ``RouterCostEstimateSource/free`` does.
///
/// Dollar figures are decimal **strings**, exactly as the server wrote them. Hand them to
/// `Decimal(string:locale:)` with a fixed locale for arithmetic. They always hold plain digits
/// with an optional fraction: no sign, no exponent, and at most 38 digits, so `Decimal` holds
/// them exactly.
///
/// The other strings are safe to print or log: control characters and line breaks are replaced,
/// and each is cut at 256 UTF-8 bytes.
public struct RouterCostEstimate: Sendable, Equatable {

    /// How much to trust the quote, and which figures it carries.
    public let source: RouterCostEstimateSource

    /// The currency of the dollar figures. Always `USD`: a quote in anything else is not read.
    public let currency: String

    /// The estimated cost as a decimal string, e.g. `"0.04"`. Set only for
    /// ``RouterCostEstimateSource/exact`` and ``RouterCostEstimateSource/free``.
    public let amount: String?

    /// The low end of the range as a decimal string. An estimate, not a guaranteed floor. Set
    /// only for ``RouterCostEstimateSource/estimated``.
    public let minAmount: String?

    /// The high end of the range as a decimal string. An estimate, not a guaranteed cap. Set
    /// only for ``RouterCostEstimateSource/estimated``.
    public let maxAmount: String?

    /// ``amount`` in US cents, when the server sent a usable figure.
    public let amountCents: Double?

    /// ``minAmount`` in US cents, when the server sent a usable figure.
    public let minAmountCents: Double?

    /// ``maxAmount`` in US cents, when the server sent a usable figure.
    public let maxAmountCents: Double?

    /// ``amount`` in Comfy credits, when the server sent a usable figure.
    public let credits: Double?

    /// The provider leg the quote is for. May be `comfy`, meaning Router chose the leg.
    public let provider: String

    /// The canonical `{provider}/{model}` ID the quote is for.
    public let model: String

    /// When the prices behind the quote were read, as the server's own timestamp string.
    public let pricingAsOf: String

    /// Why there is no figure, e.g. `not_quotable`, `unpriced_model`, `byok` or
    /// `pricing_unavailable`. Set only for ``RouterCostEstimateSource/unknown(_:)``, and an open
    /// set: read a value you do not recognise as `not_quotable`.
    public let reason: String?

    /// Notes about how the request's inputs combine, when the quote itself carries them.
    ///
    /// **Empty does not mean Router had none.** The contract sets this array only on
    /// ``RouterModels/estimate(_:input:modelProvider:timeout:)``'s own response. A queued submit
    /// returns its warnings *beside* the quote rather than inside it, and those are not read, so
    /// expect this to be empty on ``RouterRequestHandle/estimate``.
    public let warnings: [RouterWarning]
}

// MARK: - Parsing

extension RouterCostEstimate {

    /// Reads the `estimate` object of a submit response, or `nil` when there is no usable quote.
    ///
    /// Never throws: by the time this runs the submit has succeeded, so a malformed quote is
    /// "no quote" rather than a failure that would cost the caller the handle to a queued run.
    /// Each source keeps only the figures the contract promises for it, so a range can never be
    /// read as an exact price.
    internal init?(json: RouterJSON) {
        guard let rawSource = Self.text(json["source"]),
              // Every figure here is documented as dollars or US cents, so a quote in another
              // currency is one this type cannot carry truthfully.
              let currency = Self.text(json["currency"]), currency == "USD",
              let provider = Self.text(json["provider"]),
              let model = Self.text(json["model"]),
              let pricingAsOf = Self.text(json["pricing_as_of"])
        else { return nil }
        // Capped as the request state is: an unrecognised value is kept on a public case a
        // caller is likely to log.
        let source = RouterCostEstimateSource(rawValue: RouterTransport.capped(rawSource))

        var amount: String?
        var minAmount: String?
        var maxAmount: String?
        var amountCents: Double?
        var minAmountCents: Double?
        var maxAmountCents: Double?
        var credits: Double?
        var reason: String?

        switch source {
        case .exact:
            // Only `free` may read zero; the contract never renders a chargeable price as "0".
            guard let quoted = Self.money(json["amount"]), !quoted.isZero else { return nil }
            amount = quoted.text
            amountCents = Self.figure(json["amount_cents"])
            credits = Self.figure(json["credits"])
        case .free:
            // Checked on the values as they arrived: `figure` reads a negative or mistyped one as
            // absent, and an absent figure must not pass for a zero one.
            guard let quoted = Self.money(json["amount"]), quoted.isZero,
                  Self.isAbsentOrZero(json["amount_cents"]),
                  Self.isAbsentOrZero(json["credits"])
            else { return nil }
            amount = quoted.text
            amountCents = Self.figure(json["amount_cents"])
            credits = Self.figure(json["credits"])
        case .estimated:
            guard let low = Self.money(json["min_amount"]),
                  let high = Self.money(json["max_amount"]),
                  low.value <= high.value
            else { return nil }
            minAmount = low.text
            maxAmount = high.text
            minAmountCents = Self.figure(json["min_amount_cents"])
            maxAmountCents = Self.figure(json["max_amount_cents"])
            // The dollar bounds are already known to be in order, so a reversed cents pair is
            // the half that is wrong. Neither end can be trusted.
            if let lowCents = minAmountCents, let highCents = maxAmountCents, lowCents > highCents {
                minAmountCents = nil
                maxAmountCents = nil
            }
        case .unknown:
            reason = Self.text(json["reason"])
        }

        self.source = source
        self.currency = currency
        self.amount = amount
        self.minAmount = minAmount
        self.maxAmount = maxAmount
        self.amountCents = amountCents
        self.minAmountCents = minAmountCents
        self.maxAmountCents = maxAmountCents
        self.credits = credits
        self.provider = provider
        self.model = model
        self.pricingAsOf = pricingAsOf
        self.reason = reason
        self.warnings = Self.warnings(json["warnings"])
    }

    /// Upper bound on the warnings kept from one quote.
    private static let warningsMaxCount = 32

    /// The usable warnings, in order. A note missing any of its three required strings is
    /// skipped on its own: a bad note must not cost the caller the quote.
    private static func warnings(_ json: RouterJSON) -> [RouterWarning] {
        (json.arrayValue ?? []).prefix(warningsMaxCount).compactMap { entry in
            guard let code = text(entry["code"]),
                  let field = text(entry["field"]),
                  let message = text(entry["message"], to: LogSafeText.defaultByteBudget)
            else { return nil }
            return RouterWarning(code: code, field: field, message: message)
        }
    }

    /// Default bound, in UTF-8 bytes, on each retained string. Above the 193 characters the
    /// contract allows a model ID, so no conforming value is cut.
    private static let textByteBudget = 256

    /// A string with something in it, made safe to log because callers print these directly.
    /// Blank and mistyped both read as absent.
    private static func text(_ json: RouterJSON, to budget: Int = textByteBudget) -> String? {
        guard let value = json.stringValue,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return LogSafeText.bounded(value, to: budget)
    }

    /// The most digits `Decimal` always holds exactly. A longer figure is not a price, and
    /// rounding it could make a reversed range compare as equal.
    private static let maxMoneyDigits = 38

    /// A validated money string: ASCII digits with an optional fraction, and nothing else.
    private struct Money {
        let text: String
        let value: Decimal
        /// Read from the digits, not from ``value``, so no rounding can turn a price into zero.
        let isZero: Bool
    }

    /// The whole string is validated first because `Decimal(string:)` accepts signs, exponents
    /// and trailing junk (`"0.04abc"` reads as `0.04`).
    private static func money(_ json: RouterJSON) -> Money? {
        guard let text = json.stringValue else { return nil }
        let digits = UInt8(ascii: "0")...UInt8(ascii: "9")
        let parts = text.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(digits.contains) }),
              parts.reduce(0, { $0 + $1.count }) <= maxMoneyDigits,
              let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")),
              !value.isNaN
        else { return nil }
        let isZero = parts.allSatisfy { $0.allSatisfy { $0 == UInt8(ascii: "0") } }
        return Money(text: text, value: value, isZero: isZero)
    }

    /// An optional numeric figure. A mistyped, negative or non-finite one is dropped on its own;
    /// a JSON boolean is not a number here.
    private static func figure(_ json: RouterJSON) -> Double? {
        guard let value = json.doubleValue, value.isFinite, value >= 0 else { return nil }
        return value
    }

    private static func isAbsentOrZero(_ json: RouterJSON) -> Bool {
        json == .null || json.doubleValue == 0
    }
}
