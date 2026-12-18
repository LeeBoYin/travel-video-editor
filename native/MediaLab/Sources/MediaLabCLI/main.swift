import Foundation
import MediaLabCore

let args = CommandLine.arguments
do {
  guard args.count == 3,
    [
      "metal-verify", "metal-baseline", "metal-speed", "metal-stress", "metal-soak",
      "metal-pair", "metal-cut", "metal-cut300", "metal-cut500", "metal-cut800", "index", "loop",
      "single", "dual", "stress",
    ].contains(args[1])
  else {
    FileHandle.standardError.write(
      Data("Use scripts/check-0c-1d.py or scripts/check-0c-1e.py\n".utf8))
    exit(2)
  }
  if args[1] == "loop" {
    try await soak(args[2])
  } else {
    try await suite(args[1], args[2], FileHandle.standardInput.readDataToEndOfFile())
  }
} catch {
  FileHandle.standardError.write(Data("\(error)\n".utf8))
  exit(1)
}
