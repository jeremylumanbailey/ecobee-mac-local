import Foundation

/// Platform-independent projection of freshly read Apple Home characteristics.
public struct AppleHomeValue {
    public let value: Double?
    public let writable: Bool
    public let minimum: Double?
    public let maximum: Double?
    public let step: Double?
    public let validValues: [Double]?
    public init(_ value: Double?, writable: Bool = false, minimum: Double? = nil,
                maximum: Double? = nil, step: Double? = nil, validValues: [Double]? = nil) {
        self.value = value.flatMap { $0.isFinite ? $0 : nil }
        self.writable = writable; self.minimum = minimum; self.maximum = maximum
        self.step = step; self.validValues = validValues
    }
}
public enum AppleHomeMapping {
    public static func thermostat(id: String, name: String, values: [String: AppleHomeValue]) -> LocalThermostat {
        var fields: [String: ControlMetadata] = [:]
        for (index, key) in ["mode", "target", "heat", "cool"].enumerated() {
            guard let item = values[key], item.writable, item.value != nil else { continue }
            let finite = [item.minimum, item.maximum, item.step].compactMap { $0 }.allSatisfy(\.isFinite)
            guard finite, item.step.map({ $0 > 0 }) ?? true,
                  (item.minimum ?? -.infinity) <= (item.maximum ?? .infinity) else { continue }
            let allowed = key == "mode" ? (item.validValues ?? [0, 1, 2, 3]).filter { $0.isFinite && [0.0, 1, 2, 3].contains($0) } : item.validValues
            fields[key] = ControlMetadata(aid: 1, iid: index + 1, format: key == "mode" ? "uint8" : "float",
                minimum: item.minimum, maximum: item.maximum, step: item.step, validValues: allowed)
        }
        // Standard Target Fan State: 0 manual, 1 auto. Shared model: 100 manual, 0 auto.
        if let fan = values["fan"], fan.writable, [0.0, 1].contains(fan.value ?? -1),
           fan.validValues.map({ $0.contains(0) && $0.contains(1) }) ?? true {
            fields["fan"] = ControlMetadata(aid: 1, iid: 5, format: "uint8", minimum: 0, maximum: 100, step: 100, validValues: [0, 100])
        }
        return LocalThermostat(id: id, name: name, current: values["current"]?.value,
            humidity: values["humidity"]?.value, mode: values["mode"]?.value, state: values["state"]?.value,
            target: values["target"]?.value, heat: values["heat"]?.value, cool: values["cool"]?.value,
            fan: values["fan"]?.value.flatMap { $0 == 0 ? 100 : $0 == 1 ? 0 : nil },
            fanState: values["fanState"]?.value, fields: fields)
    }
    public static func snapshot(name: String, model: String, firmware: String, thermostats: [LocalThermostat]) -> HomeSnapshot {
        HomeSnapshot(name: name, model: model, firmware: firmware, thermostats: thermostats, sensors: [])
    }
}
public struct AppleHomeWrite: Equatable {
    public let field: String
    public let value: Double
    public init(field: String, value: Double) { self.field = field; self.value = value }
}
public struct AppleHomeFailure: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
/// Validates a draft against fresh data and orders threshold changes to preserve a valid range.
public enum AppleHomeWritePlan {
    public static func validateRaw(_ value: Double, against metadata: AppleHomeValue) throws {
        guard metadata.writable, metadata.value != nil, value.isFinite,
              [metadata.minimum, metadata.maximum, metadata.step].compactMap({ $0 }).allSatisfy(\.isFinite),
              value >= (metadata.minimum ?? -.infinity), value <= (metadata.maximum ?? .infinity),
              metadata.validValues.map({ $0.contains(value) }) ?? true else {
            throw AppleHomeFailure("A requested control value is not supported by the thermostat.")
        }
        if let step = metadata.step {
            guard step > 0 else { throw AppleHomeFailure("The control has invalid step metadata.") }
            let ticks = (value - (metadata.minimum ?? 0)) / step
            guard abs(ticks - ticks.rounded()) < 0.00001 else { throw AppleHomeFailure("The control value does not match a supported increment.") }
        }
    }
    public static func make(current: LocalThermostat, mode: Int, target: Double, heat: Double, cool: Double) throws -> [AppleHomeWrite] {
        guard [0, 1, 2, 3].contains(mode), [target, heat, cool].allSatisfy(\.isFinite) else {
            throw AppleHomeFailure("The requested temperature or system mode is invalid.")
        }
        if Double(mode) != current.mode, !current.allowedModes.contains(mode) {
            throw AppleHomeFailure("Apple Home does not expose that system mode as writable.")
        }
        var writes: [AppleHomeWrite] = []
        func append(_ field: String, _ value: Double, _ previous: Double?) throws {
            guard value != previous else { return }
            guard let metadata = current.fields[field] else {
                throw AppleHomeFailure("Apple Home does not expose \(field) as writable.")
            }
            let rounded = metadata.quantized(value)
            guard rounded.isFinite, rounded >= (metadata.minimum ?? -.infinity), rounded <= (metadata.maximum ?? .infinity),
                  metadata.validValues.map({ $0.contains(rounded) }) ?? true else {
                throw AppleHomeFailure("The requested \(field) is outside the thermostat’s supported range.")
            }
            if field != "mode", !(4...35).contains(rounded) {
                throw AppleHomeFailure("Choose a temperature between 4°C and 35°C.")
            }
            if rounded != previous { writes.append(AppleHomeWrite(field: field, value: rounded)) }
        }
        if mode == 3 {
            try append("heat", heat, current.heat); try append("cool", cool, current.cool)
            let roundedHeat = writes.first(where: { $0.field == "heat" })?.value ?? current.heat
            let roundedCool = writes.first(where: { $0.field == "cool" })?.value ?? current.cool
            guard let roundedHeat, let roundedCool, roundedHeat < roundedCool else {
                throw AppleHomeFailure("The heating target must be below the cooling target.")
            }
            if roundedHeat >= (current.cool ?? .infinity) { writes.sort { $0.field == "cool" && $1.field != "cool" } }
        } else if mode != 0 { try append("target", target, current.target) }
        if Double(mode) != current.mode { try append("mode", Double(mode), current.mode) }
        return writes
    }
}
