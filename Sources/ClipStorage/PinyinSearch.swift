import Foundation
import GRDB

enum PinyinSearch {
    // 只有字母和空格参与拼音匹配，原文查询保持不变。
    static func query(_ text: String) -> String? {
        let letters = text.utf8.filter { $0 != 32 }
        guard !letters.isEmpty, letters.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else {
            return nil
        }
        return String(decoding: letters, as: UTF8.self).lowercased()
    }

    // 写入时按连续汉字段生成全拼和首字母，避免搜索时重复转写或跨字段误匹配。
    static let indexFunction = DatabaseFunction("reclip_pinyin", argumentCount: 4, pure: true) { values in
        var runs: [String] = []
        for value in values {
            guard let text = String.fromDatabaseValue(value) else { continue }
            let prefix = text.unicodeScalars.prefix(4096)
            for run in prefix.split(whereSeparator: { !$0.properties.isIdeographic }) {
                runs.append(String(run))
            }
        }
        guard !runs.isEmpty,
              let latin = runs.joined(separator: "|").applyingTransform(.mandarinToLatin, reverse: false)
        else { return "" }

        var keys: [String] = []
        for run in latin.folding(options: .diacriticInsensitive, locale: nil).split(separator: "|") {
            let syllables = run.split(whereSeparator: \.isWhitespace)
            keys.append(syllables.joined())
            keys.append(String(syllables.compactMap(\.first)))
        }
        return keys.joined(separator: "|")
    }
}
