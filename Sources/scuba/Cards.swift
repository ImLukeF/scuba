// Blurs bank card numbers in the camera's picture, on screen and in the photo the engine gets.
import AppKit
import Vision

struct Digits { let groups: [String]; let box: CGRect }

/// The check every bank card number passes.
func passesCardCheck(_ number: String) -> Bool {
  let sum = number.reversed().compactMap(\.wholeNumberValue).enumerated().reduce(0) { sum, next in
    let value = next.offset.isMultiple(of: 2) ? next.element : next.element * 2
    return sum + (value > 9 ? value - 9 : value)
  }
  return sum > 0 && sum.isMultiple(of: 10)
}

/// Where the card numbers are, among all the digits in a picture.
func cardNumbers(among digits: [Digits]) -> [CGRect] {
  // Spaced like a card it's hidden even when a digit was misread; any other long number has to pass the check.
  let whole = digits.filter {
    let number = $0.groups.joined()
    return [[4, 4, 4, 4], [4, 6, 5]].contains($0.groups.map(\.count)) || (13...19).contains(number.count) && passesCardCheck(number)
  }
  // Some cards stack the number over a few lines, and sometimes its groups are read one by one.
  let parts = digits.filter { $0.groups.allSatisfy { (4...6).contains($0.count) } && $0.groups.joined().count < 13 }
  var boxes = whole.map(\.box)
  for start in parts.indices {
    var number = "", box = CGRect.null
    for part in parts[start...].prefix(4) {
      guard box.isNull || box.insetBy(dx: -2 * part.box.height, dy: -1.5 * part.box.height).intersects(part.box) else { break }
      number += part.groups.joined()
      box = box.union(part.box)
      if (15...16).contains(number.count), passesCardCheck(number) { boxes.append(box) }
    }
  }
  return boxes
}

/// The card numbers in a picture, as parts of its width and height from the bottom left.
func cardNumbers(in picture: CIImage, carefully: Bool) -> [CGRect] {
  let request = VNRecognizeTextRequest()
  request.recognitionLevel = carefully ? .accurate : .fast
  request.usesLanguageCorrection = false
  try? VNImageRequestHandler(ciImage: picture).perform([request])
  let size = picture.extent.size
  let digits = (request.results ?? []).compactMap { $0.topCandidates(1).first }.flatMap { text in
    text.string.matches(of: #/[0-9](?:[ \-]*[0-9])+/#).compactMap { match -> Digits? in
      guard let box = try? text.boundingBox(for: match.range)?.boundingBox else { return nil }
      return Digits(groups: match.output.split { !$0.isNumber }.map(String.init), box: VNImageRectForNormalizedRect(box, Int(size.width), Int(size.height)))
    }
  }
  // Top to bottom, and left to right along a line.
  let inOrder = digits.sorted { abs($0.box.midY - $1.box.midY) < $0.box.height / 2 ? $0.box.minX < $1.box.minX : $0.box.midY > $1.box.midY }
  return cardNumbers(among: inOrder)
}

/// macOS takes about 30 seconds to get careful reading ready the first time an app uses it, so that happens before the
/// camera is needed.
func readyCardReading() {
  DispatchQueue.global(qos: .utility).async { _ = cardNumbers(in: CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64)), carefully: true) }
}

extension CIImage {
  func blurring(_ boxes: [CGRect]) -> CIImage {
    boxes.reduce(self) { picture, box in
      let area = box.insetBy(dx: -box.height / 2, dy: -box.height / 3).intersection(extent)
      return picture.clampedToExtent().applyingGaussianBlur(sigma: max(12, min(box.height, 60))).cropped(to: area).composited(over: picture)
    }
  }
}
