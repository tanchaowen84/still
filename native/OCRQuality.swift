import Foundation

enum OCRQuality {
    private static func normalized(_ text:String) -> String {
        text.precomposedStringWithCompatibilityMapping.trimmingCharacters(in:.whitespacesAndNewlines)
    }

    private static let banner = try! NSRegularExpression(pattern:
        #"^(?:[↓↑↧∨⌄v会入个目合]\s*)?(?:\d+\s*new\s*message(?:s|\s*\(\s*s\s*\))?|\d+\s*条新消息)\s*[↓↑]?$"#,options:[.caseInsensitive])
    private static let preview = try! NSRegularExpression(pattern:
        #"(?:\d+\s*(?:new\s*)?message\s*(?:s|\(\s*s\s*\))?\s*$|\(\d+\)\s*\($|[:：].{4,}(?:…|\.{1,3})$)"#,options:[.caseInsensitive])
    static func unread(_ text:String) -> Bool {
        let line = normalized(text)
        return banner.firstMatch(in:line,range:NSRange(line.startIndex...,in:line)) != nil
    }
    static func suspectTitle(_ text:String) -> Bool {
        let title = normalized(text)
        // This exact OCR signature was reported by the user. A name containing
        // Chinese, Latin letters and numbers alone is not evidence of an error.
        if title.filter({ !$0.isWhitespace }) == "(L)C国内4飯金" { return true }
        return title.isEmpty || unread(title) || preview.firstMatch(in:title,range:NSRange(title.startIndex...,in:title)) != nil
    }
    static func reason(_ row:Source) -> String? {
        if suspectTitle(row.conversation) { return "会话标题待核对" }
        if row.text.components(separatedBy:.newlines).contains(where:unread) { return "可能含微信未读提示" }
        return nil
    }
}
