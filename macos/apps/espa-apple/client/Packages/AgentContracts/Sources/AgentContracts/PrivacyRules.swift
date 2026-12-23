// SPDX-License-Identifier: MIT

import Foundation

enum PrivacyRules {
    private static let queryField = try! NSRegularExpression(pattern: #"[?&]([^?&=\s#]{1,96})=([^&#\s,;。！？<>"')\]}]+)"#)

    static func matches(in input: String, recipient: Bool) -> [PrivacyHit] {
        let scope = NSRange(location: 0, length: input.utf16.count)
        var results = [PrivacyHit]()
        for rule in rules + (recipient ? [recipientRule] : []) {
            rule.pattern.enumerateMatches(in: input, range: scope) { match, _, _ in
                guard let range = match?.range(at: 1) else { return }
                results.append(PrivacyHit(start: range.location, end: NSMaxRange(range), categories: [rule.category]))
            }
        }
        // Decode only at the public-tool boundary. Here every hit must use the original UTF-16 offsets.
        if input.contains("?") || input.contains("&") {
            let text = input as NSString
            for match in queryField.matches(in: input, range: scope) {
                let name = text.substring(with: match.range(at: 1))
                guard let category = PrivacyDetector.category(forField: name)
                    ?? (PrivacyDetector.isRecipient(name) ? .privateInfo : nil) else { continue }
                let range = match.range(at: 2)
                results.append(PrivacyHit(start: range.location, end: NSMaxRange(range), categories: [category]))
            }
        }
        return results
    }

    private struct Rule: Sendable {
        let category: PrivacyCategory
        let pattern: NSRegularExpression

        init(_ category: PrivacyCategory, _ regex: String) {
            self.category = category
            self.pattern = try! NSRegularExpression(pattern: regex)
        }
    }

    private static let recipientRule = Rule(.privateInfo, #"([^,;\s](?:[^,;\n]*[^,;\s])?)"#)

    private static let separator = #"["']?(?:[ \t]{0,16}(?:是|为|is(?![a-z]))[ \t]{0,16}[:=]?|[ \t]{0,16}[:=]|[ \t]{1,16})"#
    private static let identifier = #"(?![0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}(?![0-9]))(?=[a-z_/-]{0,64}[0-9])[a-z0-9][a-z0-9_/-]+[a-z0-9]"#
    private static let credential = #"密码|口令|密钥|令牌|授权码|passcode|password|passwd|pwd|(?:api|private|secret)[ _-]?key|(?:access[ _-]?|refresh[ _-]?|auth[ _-]?)?token|client[ _-]?secret|bearer"#
    private static let privateLabel = #"隐私内容|保密内容|私密内容|私人内容|私密信息|家庭住址|住址|地址|健康信息|健康状况|病史|病情|诊断(?:结果)?|疾病|病历|姓名|昵称|收件人|收货人|private note|confidential information|mailing address|home address|street address|diagnosis|medical history|health(?: information)?|full name"#
    private static let northAmericanPhone = #"(?:(?:\+?1)[ .-]?)?(?:\([2-9][0-9]{2}\)|[2-9][0-9]{2})[ .-]?[2-9][0-9]{2}[ .-]?[0-9]{4}(?![0-9])"#
    private static let handle = #"(?!(?:the|and|a|an|or|with|to|for|is|in|on|settings?|name|of|has|was|you|that|from|if|can)\b)[a-z0-9_.@+\-\u3400-\u9fff]+(?<!\.)"#

    // Group one holds the value only. Identifier labels allow an attached number.
    private static func tagged(_ category: PrivacyCategory, _ label: String, _ value: String,
                               required: Bool = false) -> Rule {
        let join = required ? separator : "(?:" + separator + ")?"
        return Rule(category, #"(?<![a-z])(?:\#(label))\#(join)[ \t]{0,16}["'“‘]?(\#(value))"#)
    }

    private static func id(_ category: PrivacyCategory, _ label: String, _ value: String = identifier) -> Rule {
        tagged(category, #"(?:\#(label))(?:[ _-]?(?:id|no\.?|number)|编号|号码|号)?"#, value)
    }

    private static let quotedCredentials: [Rule] = [("\"", "\""), ("'", "'"), ("“", "”"), ("‘", "’"), ("`", "`")].map { open, close in
        Rule(.credential, #"(?<![a-z])(?:\#(credential))\#(separator)[ \t]{0,16}\#(open)([^\#(close)\n\r]+)\#(close)"#)
    }

    private static let rules: [Rule] = quotedCredentials + [
        Rule(.credential, #"(?:密码|口令|密钥|令牌)(?:是|为)[ \t]{0,16}(?!至少|必须|建议|需要|请)((?=[\u3400-\u9fff]{1,64}[a-z0-9])[\u3400-\u9fffa-z0-9!@#$%^&*+_./~=?-]+(?<!\.))"#),
        Rule(.credential, #"(?<![a-z])(?:\#(credential))["']?[ \t]{0,16}(?:(?:是|为|is)[ \t]{0,16})?[:=][ \t]{0,16}(?!请(?:勿|设置|输入|验证)|至少|必须|需要|应当|建议|[0-9]{1,2}位)([^\s,;“”‘’"'\x60。、「」)\]}]+(?<!\.))"#),
        tagged(.credential, "pin(?:码)?", #"(?![0-9]{4}[-/.][0-9])[0-9]{4,10}(?![0-9]|位)"#),
        tagged(.credential, credential,
               #"(?![:=])(?!(?:not|budget|fields?|missing|invalid|optional|safety|storage|generator|again|weak|strong|secure|safe|policy|reset|must|should|security|is|requirements?|manager|count|limit|rules?|length|strength|settings?|required|incorrect|wrong|protected|updated|changed|never|to|and|for|with|file|instead|of|the|a|you|that|when|or|in|on|from|can|can\x27t|if|has|was)\b)[a-z0-9!@#$%^&*+_./~=?-]+(?<!\.)"#,
               required: true),
        Rule(.credential, #"(?:密码|口令|密钥|令牌)([a-z0-9!@#$%^&*+_./~=?-]{4,})(?![a-z0-9!@#$%^&*+_./~=?-]|位)"#),
        Rule(.credential, #"(?<![a-z0-9])((?:sk-|(?:sk|rk)_(?:live|test)_|glpat-|gh[pousr]_|github_pat_|xox[baprs]-)[a-z0-9_-]{10,}|eyj[a-z0-9_-]{8,}\.[a-z0-9_-]{8,}\.[a-z0-9_-]{8,}|-----begin [a-z0-9 ]{0,64}private key-----(?:(?!-----begin )[\s\S])*?-----end [a-z0-9 ]{0,64}private key-----)"#),
        Rule(.credential, #"(?<![a-z0-9])((?:akia|asia)[a-z0-9]{16})(?![a-z0-9])"#),
        tagged(.verificationCode, "验证码|校验码|动态码|动态密码|短信码|otp|one[ -]?time (?:code|password)|verification code|security code",
               #"(?![0-9]{4}[-/.][0-9])(?=[a-z]{0,7}[0-9])[a-z0-9]{4,8}(?![a-z0-9]|位)"#),
        tagged(.cardSecurityCode, "cvv2?|cvc2?|csc|银行卡安全码|信用卡安全码|卡安全码|安全码|card security code", #"[0-9]{3,4}(?![0-9])"#),
        Rule(.nationalID, #"(?<![a-z0-9])([1-9][0-9]{5}(?:18|19|20)[0-9]{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12][0-9]|3[01])[0-9]{3}[0-9x])(?![a-z0-9])"#),
        id(.nationalID, "身份证|national id|identity card", #"[0-9]{14,17}[0-9x](?![0-9])"#),
        id(.passport, "护照|passport", #"(?=[a-z]{0,3}[0-9])[a-z0-9]{6,12}(?![a-z0-9])"#),
        id(.travelPermit, "通行证|台胞证|回乡证|签证|travel permit|visa"),
        id(.driverLicense, "驾驶证|驾驶执照|驾照|driver(?:'s)? licen[cs]e"),
        id(.bankCard, "银行卡|信用卡|借记卡|bank card|credit card|debit card", #"[0-9](?:[ -]?[0-9]){11,18}(?![0-9])"#),
        Rule(.bankCard, #"(?<![a-z0-9])([3-6][0-9]{3}(?:[ -]?[0-9]{4}){3})(?![a-z0-9])"#),
        id(.bankAccount, "银行账户|银行账号|银行帐号|银行户|bank account|iban", #"(?:[a-z]{2})?[0-9](?:[ -]?[0-9]){5,33}(?![0-9])"#),
        id(.socialSecurity, "社保卡?|社会保障卡?|ssn|social security", #"(?:[a-z]{1,3}-?)?[0-9](?:-?[0-9]){5,17}"#),
        Rule(.socialSecurity, #"(?<![0-9])([0-9]{3}-[0-9]{2}-[0-9]{4})(?![0-9])"#),
        Rule(.email, #"(?<![a-z0-9._%+-])([a-z0-9._%+-]+(?:@|%40)[a-z0-9-]+(?:\.[a-z0-9-]+)*\.[a-z]{2,63})(?![a-z0-9-])"#),
        Rule(.mobile, #"(?<![0-9])((?:(?:\+?86|0086)[ -]?)?1[3-9][0-9][ -]?[0-9]{4}[ -]?[0-9]{4}|\+(?!86)[1-9][0-9]{0,2}(?:[ -]?[0-9]){7,12})(?![0-9])"#),
        Rule(.landline, #"(?<![0-9])((?:\(?0[1-9][0-9]{1,2}\)?[ -]?[0-9]{7,8})(?:[ ]*(?:转|ext\.?|#)[ ]*[0-9]{1,6})?)(?![0-9])"#),
        tagged(.landline, "座机|固定电话|landline", #"[0-9]{7,8}(?![0-9])"#),
        tagged(.landline, #"(?<!mobile )(?<!cell )phone|telephone|landline|tel|电话"#, northAmericanPhone),
        tagged(.mobile, "mobile(?: phone)?|cell(?: phone)?|手机号?", northAmericanPhone),
        tagged(.account, #"(?<!银行)(?:账号|帐号|账户)|(?<!bank )account|微信号|qq号"#, handle, required: true),
        tagged(.username, "用户名|用户名称|登录名|user[ _-]?name|login[ _-]?(?:name|id)", handle, required: true),
        tagged(.privateInfo, "私人备注|私密备注|内部代号|个人备注|internal codename", #"[^,;\s。！？!"'”’]+(?<!\.)"#, required: true),
        tagged(.privateInfo, privateLabel, #"[^,;\n\r。！？!"'”’]+(?<![ \t.])"#, required: true),
        Rule(.privateInfo, #"(?:患有|确诊为?|诊断为)([\u3400-\u9fffa-z0-9]{2,})"#),
        Rule(.privateInfo, #"(?<![\u3400-\u9fff])([\u3400-\u9fff]{2,35}[市区县镇村路街道巷][0-9]+号(?:[0-9]+[室栋楼单元]*)?)"#),
        Rule(.privateInfo, #"(https?://(?:[a-z0-9.-]*(?:zoom\.us|teams\.microsoft\.com|meeting\.tencent\.com|meet\.google\.com)/|[a-z0-9.-]+(?::[0-9]+)?/(?:[^\s"'<>()]{0,512}/)?(?:invite|join|invitation|meeting|dm)/|[a-z0-9.-]+(?::[0-9]{1,5})?(?:[/?](?:(?!https?://)[^\s"'<>()])*)?[?&](?:token|access_token|password|pwd|invite|key|signature|sig)=)[^\s"'<>()。！？,;]+)"#),
        Rule(.privateInfo, #"(?<![a-z0-9./:-])((?:/users/|/home/|/private/|/tmp/|~/|file:///|[a-z]:\\users\\)[^\s"'<>),;。]+)"#),
        id(.medicalID, "医疗识别|医疗|医保卡|医保|病历|就诊卡|就诊|患者|medical(?: record)?|patient|mrn"),
        id(.taxID, "税号|纳税人识别|税务登记|tax|tin"),
        id(.creditCode, "统一社会信用代码|社会信用代码|unified social credit code", #"[a-z0-9]{18}(?![a-z0-9])"#),
        id(.creditCode, "工商注册|企业注册|business registration"),
        id(.employeeID, "工号|员工|职工|雇员|employee|staff"),
        id(.studentID, "学号|学籍|学生|student"),
        id(.memberID, "会员卡|会员|member(?:ship)?"),
        id(.customerID, "客户|顾客|customer|client"),
        id(.orderID, "订单|订单流水|order"),
        id(.trackingID, "运单|快递单|物流单|物流|tracking|waybill"),
        id(.invoiceID, "发票(?:代码)?|invoice(?: code)?"),
        id(.contractID, "合同|contract"),
        id(.policyID, "保单|保险单|policy"),
        id(.meetingID, "会议|会议信息|meeting", #"(?:[0-9]{3}[ -]?){2}[0-9]{3,5}(?![0-9])"#),
        Rule(.licensePlate, #"([京津沪渝冀豫云辽黑湘皖鲁新苏浙赣鄂桂甘晋蒙陕吉闽贵粤青藏川宁琼港澳][a-z][a-hj-np-z0-9]{4,5}[a-hj-np-z0-9挂学警港澳])(?![a-z0-9])"#),
        id(.licensePlate, "车牌|号牌|牌照|license plate"),
        Rule(.vin, #"(?<![a-z0-9])((?=[0-9]{0,12}[a-hj-npr-z])[a-hj-npr-z0-9]{13}[0-9]{4})(?![a-z0-9])"#),
    ]
}
