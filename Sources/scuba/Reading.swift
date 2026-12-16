// Reading words off a picture, for apps that draw their own controls and for what the camera sees.
import AppKit
import Vision

/// The lines of text in a picture, top to bottom. A careful read takes about a tenth of a second, a quick one far less.
func readText(in picture: CIImage, carefully: Bool) -> [VNRecognizedText] {
  let request = VNRecognizeTextRequest()
  request.recognitionLevel = carefully ? .accurate : .fast
  request.usesLanguageCorrection = false
  try? VNImageRequestHandler(ciImage: picture).perform([request])
  return (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }.compactMap { $0.topCandidates(1).first }
}

/// macOS takes about 30 seconds to get careful reading ready the first time an app uses it, so that happens before it's
/// needed.
func readyReading() {
  DispatchQueue.global(qos: .utility).async {
    _ = readText(in: CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64)), carefully: true)
  }
}

/// Where a line says `wanted`, as whole words.
func place(of wanted: String, in line: String) -> Range<String.Index>? {
  var from = line.startIndex
  while let found = line.range(of: wanted, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], range: from..<line.endIndex) {
    let before = found.lowerBound == line.startIndex ? " " : line[line.index(before: found.lowerBound)]
    let after = found.upperBound == line.endIndex ? " " : line[found.upperBound]
    if !before.isLetter, !before.isNumber, !after.isLetter, !after.isNumber { return found }
    from = line.index(after: found.lowerBound)
  }
  return nil
}

/// Where the front window's picture says `text`: a line that says only that first, else the first that mentions it.
func pictured(_ text: String) -> CGRect? {
  let wanted = text.trimmingCharacters(in: CharacterSet(charactersIn: "….").union(.whitespaces))
  guard !wanted.isEmpty, let frame = frontmost().flatMap({ mainWindow(of: $0.processIdentifier) }).flatMap(axFrame),
    let image = try? captureImage(frame, maxSide: 2600, exclude: Set(overlayWindowIDs().map(CGWindowID.init))) else { return nil }
  let found = readText(in: CIImage(cgImage: image), carefully: true).compactMap { line in place(of: wanted, in: line.string).map { (line, $0) } }
  guard let (line, range) = found.first(where: { plain($0.0.string) == plain(wanted) }) ?? found.first,
    let box = try? line.boundingBox(for: range)?.boundingBox else { return nil }
  return CGRect(x: frame.minX + box.minX * frame.width, y: frame.minY + (1 - box.maxY) * frame.height,
    width: box.width * frame.width, height: box.height * frame.height)
}
