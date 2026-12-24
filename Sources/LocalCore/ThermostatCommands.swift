import Foundation

public extension LocalThermostat {
    func adjustedTemperature(_ value: Double, field: String, direction: Double, unit: DisplayUnit) -> Double {
        guard let metadata = fields[field] else { return value }
        let original: Double?
        switch field {
        case "heat": original = heat
        case "cool": original = cool
        case "target": original = target
        default: return value
        }
        return ThermostatCommands.adjusted(value, direction: direction, unit: unit,
                                           metadata: metadata, original: original)
    }
}

public enum ThermostatCommandError: LocalizedError {
    case crossedThresholds
    public var errorDescription: String? { "The heating target must be below the cooling target." }
}

/// Values for the UI's draft controls. The helper independently validates every write against fresh metadata.
public enum ThermostatCommands {
    public static func adjusted(_ value: Double, direction: Double, unit: DisplayUnit,
                                metadata: ControlMetadata, original: Double? = nil,
                                limits: ClosedRange<Double> = 4...35) -> Double {
        guard value.isFinite, direction == 1 || direction == -1 else { return value }
        let current = unit.wholeDegrees(value)
        let requested = current + direction
        // Returning to the original label must undo the edit, even for fractional setpoints.
        if let original, unit.wholeDegrees(original) == requested { return original }

        let low = max(metadata.minimum ?? limits.lowerBound, limits.lowerBound)
        let high = min(metadata.maximum ?? limits.upperBound, limits.upperBound)
        let step = metadata.step ?? 0.1
        guard low <= high, step.isFinite, step > 0 else { return value }
        let desired = unit.toCelsius(requested)
        if let allowed = metadata.validValues {
            return allowed.filter {
                (low...high).contains($0) && (unit.wholeDegrees($0) - current) * direction > 0
            }.min { abs($0 - desired) < abs($1 - desired) } ?? value
        }

        // Snap once on the device's Celsius grid, including limits between ticks.
        let base = metadata.minimum ?? 0
        let first = ceil((low - base) / step - 1e-6)
        let last = floor((high - base) / step + 1e-6)
        guard first <= last else { return value }
        let tick = ((desired - base) / step).rounded()
        func temperature(at index: Double) -> Double {
            metadata.quantized(base + min(last, max(first, index)) * step)
        }
        var result = temperature(at: tick)
        if unit.wholeDegrees(result) == current {
            // A coarse increment may skip a displayed degree.
            result = temperature(at: tick + direction)
        }
        guard (low...high).contains(result), (unit.wholeDegrees(result) - current) * direction > 0 else { return value }
        return result
    }
    public static func changes(for thermostat: LocalThermostat, mode: Int, target: Double, heat: Double, cool: Double) throws -> [String: Double] {
        var changes: [String: Double] = [:]
        if Double(mode) != thermostat.mode { changes["mode"] = Double(mode) }
        if mode == 3 {
            if let meta = thermostat.fields["heat"], heat != thermostat.heat { changes["heat"] = meta.quantized(heat) }
            if let meta = thermostat.fields["cool"], cool != thermostat.cool { changes["cool"] = meta.quantized(cool) }
        } else if mode != 0, let meta = thermostat.fields["target"], target != thermostat.target {
            changes["target"] = meta.quantized(target)
        }
        if !changes.isEmpty, mode == 3, heat >= cool { throw ThermostatCommandError.crossedThresholds }
        return changes
    }
}
