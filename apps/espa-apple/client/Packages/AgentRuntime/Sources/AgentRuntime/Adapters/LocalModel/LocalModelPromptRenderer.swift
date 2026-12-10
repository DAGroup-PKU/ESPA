// SPDX-License-Identifier: MIT

import AgentContracts
import Foundation
import LLMCore

struct LocalModelToolBinding: Sendable {
    let wireName: String
    let descriptor: AgentToolDescriptor
}

public enum LocalModelPromptRenderer {
    public typealias Function = (name: String, description: String, parameters: JSONValue)

    static func bindings(for descriptors: [AgentToolDescriptor]) -> [LocalModelToolBinding] {
        ModelToolNames.bindings(for: descriptors)
    }

    static func toolBlock(
        bindings: [LocalModelToolBinding],
        dialect: ToolDialect
    ) throws -> String {
        try toolBlock(functions: bindings.map {
            ($0.wireName, $0.descriptor.summary, $0.descriptor.inputSchema.root)
        }, dialect: dialect)
    }

    public static func toolBlock(functions: [Function], dialect: ToolDialect, qwenXML: Bool = false) throws -> String {
        guard !functions.isEmpty else { return "" }
        switch dialect {
        case .qwen:
            return try jsonDeclarations(
                functions,
                preamble: qwenXML
                    ? "You may call one or more tools. Encode non-string parameter values as JSON. Available function schemas:"
                    : "You may call one or more tools. Available function schemas:",
                callShape: qwenXML ? """
                <tool_call>
                <function=example_function>
                <parameter=example_parameter>
                The value, which may span multiple lines for a string
                </parameter>
                </function>
                </tool_call>
                """ : #"<tool_call>{"name":"<tool>","arguments":{<args>}}</tool_call>"#
            )
        case .deepSeek:
            return try jsonDeclarations(
                functions,
                preamble: "You may call one or more tools. Available function schemas:",
                callShape: """
                <｜tool▁calls▁begin｜><｜tool▁call▁begin｜>function<｜tool▁sep｜><tool>
                ```json
                {<args>}
                ```<｜tool▁call▁end｜><｜tool▁calls▁end｜>
                """
            )
        case .hunyuan:
            let declarations = try functions.map(functionDeclarationJSON).joined(separator: "\n")
            return """
            # Tools

            You may call one or more functions to assist with the user query.
            The complete Draft 2020-12 function schemas are inside <tools></tools>:
            <tools>
            \(declarations)
            </tools>

            For calls, first print <tool_calls>. For each call print:
            <tool_call>function_name
            ```json
            {<args>}
            ```</tool_call>
            Then print </tool_calls> and stop. If no tool is needed, answer normally.
            """
        case .gemma:
            return try functions.map { function in
                "<|tool>\(function.name){description:\(try gemmaValue(.string(function.description))),parameters:\(try gemmaValue(function.parameters))}<tool|>"
            }.joined()
        }
    }

    public static func frameCall(name: String, arguments: JSONValue, dialect: ToolDialect) throws -> String {
        switch dialect {
        case .gemma:
            return "<|tool_call>call:\(name)\(try gemmaValue(arguments))<tool_call|>"
        case .qwen, .deepSeek:
            let call = try CanonicalJSON(.object(["name": .string(name), "arguments": arguments]))
            return "<tool_call>\(call.string)</tool_call>"
        case .hunyuan:
            return "<tool_call>\(name)\n```json\n\(try CanonicalJSON(arguments).string)\n```</tool_call>"
        }
    }

    static func frameUntrusted(_ content: String, dialect: ToolDialect) -> String {
        dialect.frameResult(content, name: "external_data")
    }

    private static func jsonDeclarations(
        _ functions: [Function],
        preamble: String,
        callShape: String
    ) throws -> String {
        let declarations = try functions.map(functionDeclarationJSON).joined(separator: "\n")
        return """
        \(preamble)
        <tools>
        \(declarations)
        </tools>

        To call tools, emit one call block per function in execution order, then stop. Emit no
        acknowledgement or result yourself. Use this exact family-specific shape:
        \(callShape)
        If no tool fits, answer the user normally.
        """
    }

    private static func functionDeclarationJSON(
        _ function: Function
    ) throws -> String {
        try CanonicalJSON(.object([
            "function": .object([
                "description": .string(function.description),
                "name": .string(function.name),
                "parameters": function.parameters,
            ]),
            "type": .string("function"),
        ])).string
    }

    /// Gemma's template uses `<|"|>` strings and recursively formats schema dictionaries. This keeps
    /// every nested Draft-2020-12 keyword/value rather than flattening parameters to three primitive kinds.
    private static func gemmaValue(_ value: JSONValue) throws -> String {
        switch value {
        case .null:
            return "null"
        case .bool(let value):
            return value ? "true" : "false"
        case .integer(let value):
            return String(value)
        case .unsignedInteger(let value):
            return String(value)
        case .number:
            return try CanonicalJSON(value).string
        case .string(let value):
            let quoted = try CanonicalJSON(.string(value)).string
            let escaped = String(quoted.dropFirst().dropLast())
                .replacingOccurrences(of: "<|\"|>", with: "\\u003c|\\\"|\\u003e")
            return "<|\"|>\(escaped)<|\"|>"
        case .array(let values):
            return "[" + (try values.map(gemmaValue).joined(separator: ",")) + "]"
        case .object(let object):
            let keys = object.keys.sorted { lhs, rhs in
                lhs.utf16.lexicographicallyPrecedes(rhs.utf16)
            }
            let members = try keys.map { key in
                let renderedKey = isSafeGemmaKey(key)
                    ? key
                    : try gemmaValue(.string(key))
                return "\(renderedKey):\(try gemmaValue(object[key]!))"
            }
            return "{" + members.joined(separator: ",") + "}"
        }
    }

    private static func isSafeGemmaKey(_ key: String) -> Bool {
        !key.isEmpty && key.unicodeScalars.allSatisfy {
            isASCIIAlpha($0) || (0x30 ... 0x39).contains($0.value)
                || $0 == "_" || $0 == "$" || $0 == "-"
        }
    }

    private static func isASCIIAlpha(_ scalar: Unicode.Scalar) -> Bool {
        (0x41 ... 0x5A).contains(scalar.value) || (0x61 ... 0x7A).contains(scalar.value)
    }
}
