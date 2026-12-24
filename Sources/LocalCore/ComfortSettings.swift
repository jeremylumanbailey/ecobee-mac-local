import Foundation

public struct ComfortField: Codable, Equatable {
    public var value: Double?
    public let metadata: ControlMetadata?
    public let reason: String?
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.value == rhs.value && lhs.reason == rhs.reason && lhs.metadata == rhs.metadata
    }
    public var editable: Bool {
        guard let value, value.isFinite, let m = metadata, m.format == "float",
              let low = m.minimum, let high = m.maximum, let step = m.step else { return false }
        return low.isFinite && high.isFinite && step.isFinite && low < high && step > 0 && step <= high - low && (low...high).contains(value)
    }
}
public struct ComfortProfile: Codable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public var heat: ComfortField
    public var cool: ComfortField
    public var readable: Bool { heat.value?.isFinite == true && cool.value?.isFinite == true }
}
public struct ComfortSettings: Codable, Equatable {
    public let thermostatID: String
    public var profiles: [ComfortProfile]
    public let activeProfile: String?
    public static var preview: Self {
        let field: (Double, Double, Double) -> [String: Any] = { value, low, high in
            ["value":value, "metadata":["aid":1, "iid":1, "format":"float", "minimum":low, "maximum":high, "step":0.1]]
        }
        let profiles = [("home", "Home", 20.0, 24.0), ("away", "Away", 16.0, 28.0), ("sleep", "Sleep", 18.0, 23.0)].map {
            ["id":$0.0, "name":$0.1, "heat":field($0.2, 7.2, 26.1), "cool":field($0.3, 18.3, 33.3)] as [String: Any]
        }
        return try! JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: ["thermostatID":"1.10", "profiles":profiles, "activeProfile":"home"]))
    }
}

/// Draft and baseline remain in memory, separate from cached main-screen readings.
public struct ComfortDraft: Equatable {
    public let baselineHeat: Double?
    public let baselineCool: Double?
    public var heat: Double?
    public var cool: Double?
    public init(profile: ComfortProfile) {
        baselineHeat = profile.heat.value; baselineCool = profile.cool.value
        heat = profile.heat.value; cool = profile.cool.value
    }
    public static func same(_ lhs: Double?, _ rhs: Double?) -> Bool {
        if lhs == nil && rhs == nil { return true }
        guard let lhs, let rhs, lhs.isFinite, rhs.isFinite else { return false }
        return abs(lhs - rhs) <= 0.00001
    }
    public var dirty: Bool { !Self.same(heat, baselineHeat) || !Self.same(cool, baselineCool) }
    public func stale(comparedTo profile: ComfortProfile) -> Bool {
        !Self.same(baselineHeat, profile.heat.value) || !Self.same(baselineCool, profile.cool.value)
    }
    public func validationMessage(for profile: ComfortProfile) -> String? {
        guard let heat, let cool, heat.isFinite, cool.isFinite,
              baselineHeat?.isFinite == true, baselineCool?.isFinite == true, profile.readable else {
            return "Both temperatures must be readable before editing this profile."
        }
        if stale(comparedTo: profile) { return "This profile changed. Discard to load the latest readings, then re-enter your edits." }
        if heat >= cool { return "The heating temperature must be below the cooling temperature." }
        for (value, baseline, field) in [(heat, baselineHeat, profile.heat), (cool, baselineCool, profile.cool)] where !Self.same(value, baseline) {
            guard field.editable, let m = field.metadata, let low = m.minimum, let high = m.maximum, let step = m.step else {
                return "This temperature is not locally editable."
            }
            if !(low...high).contains(value) { return "A temperature is outside the supported range." }
            let steps = (value - low) / step
            if abs(steps - steps.rounded()) > 0.00001 { return "A temperature does not match the supported increments." }
        }
        return nil
    }
    public var changes: [String: Double] {
        var result: [String: Double] = [:]
        if let heat, !Self.same(heat, baselineHeat) { result["heat"] = heat }
        if let cool, !Self.same(cool, baselineCool) { result["cool"] = cool }
        return result
    }
    public var baseline: [String: Double]? {
        guard let baselineHeat, let baselineCool, baselineHeat.isFinite, baselineCool.isFinite else { return nil }
        return ["heat":baselineHeat, "cool":baselineCool]
    }
    public static func adjusted(_ value: Double, direction: Double, unit: DisplayUnit, field: ComfortField) -> Double {
        guard field.editable, let m = field.metadata, let low = m.minimum, let high = m.maximum else { return value }
        return ThermostatCommands.adjusted(value, direction: direction, unit: unit, metadata: m,
                                           original: field.value, limits: low...high)
    }
}
