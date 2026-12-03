import Foundation

enum MemoryArea: String, Codable, CaseIterable {
    case personal, work, side

    private static let workProject = #"(?:(?<![A-Za-z0-9])(?:justai|justal|cosein)(?![A-Za-z0-9])|小加同学)"#

    static func workTitle(_ value: String) -> Bool {
        value.precomposedStringWithCompatibilityMapping.range(of: workProject, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func automatic(for source: Source) -> Self {
        if workTitle(source.conversation) { return .work }
        guard source.sender == "我" else { return .personal }
        let text = source.text.split(whereSeparator: \.isWhitespace).joined()
        if workTitle(source.text), containsAny(text, ["联调","提交","修复","交付","实现","上线","部署","负责人","团队"]) {
            return .work
        }
        let owner = ["我自己的","我做的","我开发的","我运营的","我经营的","我上线的","我的产品","我的网站","我的站","我的项目","我的工具","我的应用"]
        let product = ["网站","产品","工具","项目","应用","插件","游戏","我的站","app","saas"]
        let commercial = ["计划收费","打算收费","对外收费","上线收费","开始收费","已经收费","收费版","付费版","付费用户","付费转化","订阅价",
                          "广告变现","广告收入","接广告","挂广告","广告位","adsense","收费模式","赚广告费"]
        let negative = ["不打算","不收费","不赚钱","不做","不接","不挂","不开","不靠","不会","没有","没打算","不会变现","免广告","无广告"]
        let clauses = text.split { "，。；！？,.!?;、".contains($0) }
        let otherOwner = ["朋友","同事","别人","群友","对方","他","她","隔壁","哥飞"]
        var aboutOwnProduct = false
        for fragment in clauses {
            let clause = String(fragment)
            if containsAny(clause, owner) && containsAny(clause, product) { aboutOwnProduct = true }
            else if otherOwner.contains(where: { clause.hasPrefix($0) }) { aboutOwnProduct = false }
            if aboutOwnProduct && containsAny(clause, commercial) && !containsAny(clause, negative) { return .side }
        }
        return .personal
    }

    private static func containsAny(_ text: String, _ values: [String]) -> Bool {
        values.contains { text.localizedCaseInsensitiveContains($0) }
    }
}
