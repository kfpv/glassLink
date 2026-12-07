import Foundation
import simd

enum NativeWarmth {
  static let identity: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]

  // Night Shift targets measured on the MacBook in linear sRGB with True Tone
  // off. Interpolation is only needed when the OS target contains both effects.
  private static let nightShiftTargets: [(kelvin: Double, matrix: [Double])] = [
    (2700, [0.676074, 0.287171, 0.036755, -0.013807, 0.428612, 0.003299, -0.017840, -0.057355, 0.170327]),
    (2980, [0.707018, 0.257921, 0.035061, -0.012375, 0.485799, 0.003461, -0.017459, -0.057871, 0.217159]),
    (3260, [0.738245, 0.228639, 0.033116, -0.010944, 0.543173, 0.003562, -0.016902, -0.057610, 0.268651]),
    (3540, [0.767548, 0.201462, 0.030991, -0.009621, 0.596579, 0.003579, -0.016161, -0.056379, 0.322299]),
    (3820, [0.796993, 0.174492, 0.028516, -0.008312, 0.649759, 0.003507, -0.015170, -0.054021, 0.382272]),
    (4100, [0.824003, 0.150121, 0.025876, -0.007134, 0.698014, 0.003343, -0.013992, -0.050641, 0.443870]),
    (4480, [0.858302, 0.119708, 0.021990, -0.005672, 0.758523, 0.002995, -0.012107, -0.044586, 0.531616]),
    (4860, [0.890587, 0.091602, 0.017811, -0.004328, 0.814732, 0.002531, -0.009953, -0.037170, 0.623502]),
    (5240, [0.919150, 0.067217, 0.013633, -0.003169, 0.863774, 0.001994, -0.007698, -0.029022, 0.713372]),
    (5620, [0.945596, 0.044956, 0.009448, -0.002115, 0.908726, 0.001414, -0.005380, -0.020435, 0.802222]),
    (6000, [0.969402, 0.025193, 0.005405, -0.001183, 0.948797, 0.000819, -0.003092, -0.011795, 0.887128]),
    (6500, identity),
  ]

  static func matrix(from report: [String: Any], nightShift: Bool, trueTone: Bool) -> [Double] {
    guard let native = report["matrix"] as? [Double], native.count == 9,
      native.allSatisfy({ $0.isFinite && abs($0) <= 4 }) else { return identity }
    let activeTrueTone = report["ColorAdaptationActive"] as? Bool == true
    let factor = report["BlueLightReductionFactor"] as? Double ?? 0
    let activeNightShift = factor.isFinite && factor > 0
    let includeNightShift = nightShift && activeNightShift
    let includeTrueTone = trueTone && activeTrueTone

    guard includeNightShift || includeTrueTone else { return identity }
    if includeNightShift == activeNightShift && includeTrueTone == activeTrueTone { return native }

    guard let temperature = report["BlueLightReductionCCTTargetKey"] as? Double,
      temperature.isFinite, temperature > 0 else { return identity }
    let separatedNightShift = nightShiftMatrix(at: temperature, factor: min(1, factor))
    if includeNightShift { return separatedNightShift }

    // macOS reports a combined target while both effects are active. Remove
    // the estimated Night Shift component and restore the target white level.
    let trueToneMatrix = unpack(separatedNightShift).inverse * unpack(native)
    let white = trueToneMatrix * SIMD3<Double>(repeating: 1)
    let peak = max(white.x, white.y, white.z)
    guard peak.isFinite, peak > 0 else { return identity }
    let values = (0..<3).flatMap { row in (0..<3).map { column in trueToneMatrix[column][row] / peak } }
    return values.allSatisfy { $0.isFinite && abs($0) <= 4 } ? values : identity
  }

  private static func nightShiftMatrix(at temperature: Double, factor: Double) -> [Double] {
    let kelvin = min(6500, max(2700, temperature))
    let upperIndex = nightShiftTargets.firstIndex { $0.kelvin >= kelvin } ?? nightShiftTargets.count - 1
    let lower = nightShiftTargets[max(0, upperIndex - 1)]
    let upper = nightShiftTargets[upperIndex]
    let fraction = upper.kelvin == lower.kelvin ? 0 : (kelvin - lower.kelvin) / (upper.kelvin - lower.kelvin)
    return identity.indices.map { index in
      let full = lower.matrix[index] + (upper.matrix[index] - lower.matrix[index]) * fraction
      return identity[index] + (full - identity[index]) * factor
    }
  }

  private static func unpack(_ values: [Double]) -> simd_double3x3 {
    simd_double3x3(rows: [
      SIMD3(values[0], values[1], values[2]),
      SIMD3(values[3], values[4], values[5]),
      SIMD3(values[6], values[7], values[8]),
    ])
  }
}
