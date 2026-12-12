import ClipCore
import CoreGraphics
import Foundation
import ImageIO
import Vision

public final class VisionOCRWorker: OCRServiceProtocol, @unchecked Sendable {
    private let storage: any ClipStorageProtocol
    private let settingsStore: SettingsStore
    private let queue = DispatchQueue(label: "com.clio.enrichment.ocr", qos: .utility, autoreleaseFrequency: .workItem)
    public var onOCRCompleted: (@Sendable (String, String) -> Void)?

    public init(storage: any ClipStorageProtocol, settingsStore: SettingsStore = SettingsStore()) {
        self.storage = storage
        self.settingsStore = settingsStore
    }

    public func enqueueOCR(forItemID itemID: String) {
        guard settingsStore.current.enableOCR else { return }
        // 串行队列仅保留 ID，排队期间关闭 OCR 或删除记录时，跳过原图读取。
        queue.async { [weak self] in
            guard let self, self.settingsStore.current.enableOCR,
                  let reps = try? self.storage.fetchRepresentations(forItemID: itemID),
                  let image = reps.first(where: { ["public.png", "public.tiff", "public.jpeg"].contains($0.uti) }),
                  let imageData = try? self.storage.loadRepresentationData(image),
                  let recognized = Self.recognizeText(from: imageData),
                  !recognized.isEmpty, self.settingsStore.current.enableOCR else {
                return
            }
            do {
                try self.storage.updateOCRText(itemID: itemID, ocrText: recognized)
                self.onOCRCompleted?(itemID, recognized)
            } catch {
                // Ignore transient DB errors for background OCR
            }
        }
    }

    public static func recognizeText(from imageData: Data) -> String? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(imageData as CFData, options),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        guard let observations = request.results, !observations.isEmpty else {
            return nil
        }

        let lines = observations.compactMap { $0.topCandidates(1).first?.string }
        let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }
}
