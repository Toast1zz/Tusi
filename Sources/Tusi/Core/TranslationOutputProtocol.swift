import Foundation

/// User-facing compatibility preference. Automatic protocol negotiation is the normal
/// path; plain text is the escape hatch for gateways that only implement the basic
/// OpenAI-compatible content stream.
enum TranslationProtocolPreference: String, Codable, CaseIterable, Hashable, Sendable {
    case automatic
    case plainText
}

/// Internal wire format used to ask a provider for one translation payload. Not exposed as
/// a setting: capability probing chooses between them.
enum TranslationOutputProtocol: String, Codable, Equatable, Sendable {
    case strictJSONSchema
    case plainText

    var statusLabel: String {
        switch self {
        case .strictJSONSchema: return L("结构化输出")
        case .plainText: return L("纯文本兼容")
        }
    }

    var promptSuffix: String {
        switch self {
        case .strictJSONSchema:
            return """
            Place only the final translation in the JSON field "translation". Do not put \
            labels, explanations, notes, or surrounding quotation marks inside that field.
            """
        case .plainText:
            return ""
        }
    }

    /// Top-level Chat Completions fields added for this protocol. Kept separate from the
    /// common request body so tests can prove that plain-text compatibility stays clean.
    var requestAdditions: [String: Any] {
        switch self {
        case .strictJSONSchema:
            return [
                "response_format": [
                    "type": "json_schema",
                    "json_schema": [
                        "name": "translation_result",
                        "strict": true,
                        "schema": Self.translationSchema(),
                    ],
                ],
            ]
        case .plainText:
            return [:]
        }
    }

    private static func translationSchema() -> [String: Any] {
        [
            "type": "object",
            "properties": [
                "translation": [
                    "type": "string",
                    "description": "Only the final translation in the requested target language.",
                ],
            ],
            "required": ["translation"],
            "additionalProperties": false,
        ]
    }
}

enum TranslationStructuredOutputError: LocalizedError, Equatable {
    case invalidEnvelope
    case emptyTranslation
    case outputTooLarge
    case modelRefusal

    var errorDescription: String? {
        switch self {
        case .emptyTranslation:
            return L("模型没有返回内容")
        case .modelRefusal:
            return L("模型拒绝返回译文，请改写原文或切换服务")
        case .invalidEnvelope, .outputTooLarge:
            return L("模型没有返回可用译文，请重试或切换服务")
        }
    }
}

enum TranslationEnvelopeDecoder {
    static let maxRawBytes = 512 * 1024

    static func decode(_ raw: String) throws -> String {
        guard raw.utf8.count <= maxRawBytes else {
            throw TranslationStructuredOutputError.outputTooLarge
        }
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              Set(dictionary.keys) == Set(["translation"]),
              let translation = dictionary["translation"] as? String
        else {
            throw TranslationStructuredOutputError.invalidEnvelope
        }
        guard !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TranslationStructuredOutputError.emptyTranslation
        }
        return translation
    }
}
