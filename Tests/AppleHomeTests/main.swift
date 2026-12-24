import Foundation
import LocalCore

var count = 0
func expect(_ value: @autoclosure () -> Bool, _ message: String) { count += 1; if !value() { fatalError(message) } }
func rejects(_ message: String, _ operation: () throws -> Void) {
    count += 1
    do { try operation(); fatalError("Expected rejection: \(message)") } catch {}
}
func thermostat(_ overrides: [String: AppleHomeValue] = [:]) -> LocalThermostat {
    var values: [String: AppleHomeValue] = [
        "current": .init(22.5), "humidity": .init(45), "state": .init(0),
        "mode": .init(3, writable: true, minimum: 0, maximum: 3, validValues: [0, 1, 2, 3]),
        "target": .init(22, writable: true, minimum: 7, maximum: 32, step: 0.5),
        "heat": .init(20, writable: true, minimum: 7, maximum: 32, step: 0.5),
        "cool": .init(24, writable: true, minimum: 7, maximum: 32, step: 0.5)
    ]
    for (key, value) in overrides { values[key] = value }
    return AppleHomeMapping.thermostat(id: "service-fixture", name: "Thermostat fixture", values: values)
}
let standard = thermostat()
expect(standard.current == 22.5 && standard.humidity == 45, "Readings map without temperature conversion")
expect(standard.allowedModes == [0, 1, 2, 3], "Supported HVAC modes mapped")
expect(standard.fan == nil && standard.fields["fan"] == nil, "Do not infer a fan command from HVAC state")
expect(thermostat(["current": .init(.nan)]).current == nil, "Reject nonfinite reading")
expect(thermostat(["target": .init(20)]).fields["target"] == nil, "Read-only target remains read-only")
expect(thermostat(["target": .init(nil, writable: true)]).fields["target"] == nil, "Unknown target cannot authorize write")
expect(thermostat(["target": .init(20, writable: true, minimum: 30, maximum: 20)]).fields["target"] == nil, "Malformed bounds do not expose controls")
expect(thermostat(["target": .init(20, writable: true, step: 0)]).fields["target"] == nil, "Zero increment is not accepted")
expect(thermostat(["target": .init(20, writable: true, minimum: .infinity)]).fields["target"] == nil, "Nonfinite metadata is ignored")
expect(thermostat(["mode": .init(2, writable: true, validValues: [0, 2, 7])]).allowedModes == [0, 2], "Only supported standard modes are offered")
expect(thermostat(["fan": .init(0, writable: true, validValues: [0, 1])]).fan == 100, "Manual fan mapping")
expect(thermostat(["fan": .init(1, writable: true, validValues: [0, 1])]).fan == 0, "Automatic fan mapping")
expect(thermostat(["fan": .init(1, writable: true, validValues: [1])]).fields["fan"] == nil, "Both fan modes must be supported")
expect(thermostat(["fan": .init(2, writable: true)]).fan == nil, "Unknown fan target is not coerced")
expect(thermostat(["fanState": .init(2)]).fanRunning == true, "Actual fan status maps separately")
expect(thermostat(["fan": .init(0), "fanState": .init(0)]).fanRunning == false, "Manual request does not fabricate running status")
let none = try AppleHomeWritePlan.make(current: standard, mode: 3, target: 22, heat: 20, cool: 24)
expect(none.isEmpty, "Unchanged drafts write nothing")
let upward = try AppleHomeWritePlan.make(current: standard, mode: 3, target: 22, heat: 25, cool: 27)
expect(upward.map(\.field) == ["cool", "heat"], "Raise cooling bound before heat crosses its prior value")
let downward = try AppleHomeWritePlan.make(current: standard, mode: 3, target: 22, heat: 16, cool: 18)
expect(downward.map(\.field) == ["heat", "cool"], "Lower heat before cooling crosses its prior value")
let heat = try AppleHomeWritePlan.make(current: standard, mode: 1, target: 23.26, heat: 20, cool: 24)
expect(heat == [.init(field: "target", value: 23.5), .init(field: "mode", value: 1)], "Quantize and apply temperature before mode")
let off = try AppleHomeWritePlan.make(current: standard, mode: 0, target: 30, heat: 20, cool: 24)
expect(off == [.init(field: "mode", value: 0)], "Off changes only mode")
rejects("crossed thresholds") { _ = try AppleHomeWritePlan.make(current: standard, mode: 3, target: 22, heat: 26, cool: 24) }
rejects("threshold collision after quantization") { _ = try AppleHomeWritePlan.make(current: standard, mode: 3, target: 22, heat: 23.8, cool: 24.1) }
rejects("unsupported mode") { _ = try AppleHomeWritePlan.make(current: thermostat(["mode": .init(0, writable: true, validValues: [0, 1])]), mode: 2, target: 22, heat: 20, cool: 24) }
rejects("read-only target") { _ = try AppleHomeWritePlan.make(current: thermostat(["target": .init(22)]), mode: 1, target: 23, heat: 20, cool: 24) }
rejects("above metadata maximum") { _ = try AppleHomeWritePlan.make(current: standard, mode: 1, target: 33, heat: 20, cool: 24) }
rejects("below metadata minimum") { _ = try AppleHomeWritePlan.make(current: standard, mode: 1, target: 6, heat: 20, cool: 24) }
rejects("nonfinite draft") { _ = try AppleHomeWritePlan.make(current: standard, mode: 1, target: .nan, heat: 20, cool: 24) }
rejects("unknown mode") { _ = try AppleHomeWritePlan.make(current: standard, mode: 5, target: 22, heat: 20, cool: 24) }
let snapshot = AppleHomeMapping.snapshot(name: "Home fixture", model: "ecobee", firmware: "test", thermostats: [standard])
let roundtrip = try JSONDecoder().decode(HomeSnapshot.self, from: JSONEncoder().encode(snapshot))
expect(roundtrip.thermostats[0].id == standard.id && roundtrip.sensors.isEmpty, "Snapshot integrates with shared model")
try AppleHomeWritePlan.validateRaw(1, against: .init(0, writable: true, minimum: 0, maximum: 1, step: 1, validValues: [0, 1]))
rejects("fan raw write requires writable metadata") { try AppleHomeWritePlan.validateRaw(1, against: .init(0)) }
rejects("fan raw write respects subset") { try AppleHomeWritePlan.validateRaw(1, against: .init(0, writable: true, validValues: [0])) }
rejects("raw writes require fresh readings") { try AppleHomeWritePlan.validateRaw(1, against: .init(nil, writable: true)) }
rejects("raw writes require valid increments") { try AppleHomeWritePlan.validateRaw(0.5, against: .init(0, writable: true, step: 1)) }
print("Apple Home mapping and write validation: \(count) checks passed")
