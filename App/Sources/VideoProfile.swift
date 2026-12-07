import Foundation

struct VideoProfile {
  enum Codec: String, CaseIterable {
    case raw, proresProxy, proresLT, prores422, proresHQ, prores4444, prores4444XQ
    var title: String {
      switch self {
      case .raw: return "Raw"
      case .proresProxy: return "ProRes Proxy"
      case .proresLT: return "ProRes LT"
      case .prores422: return "ProRes 422"
      case .proresHQ: return "ProRes HQ"
      case .prores4444: return "ProRes 4444"
      case .prores4444XQ: return "ProRes 4444 XQ"
      }
    }
  }
  let codec: Codec
  let bits: Int
  var id: String { "\(codec.rawValue)-\(bits)" }
  var label: String { "\(codec.title) · \(bits)-bit" }
  static let all = Codec.allCases.flatMap { codec in [8,10].map { VideoProfile(codec: codec, bits: $0) } }
}
