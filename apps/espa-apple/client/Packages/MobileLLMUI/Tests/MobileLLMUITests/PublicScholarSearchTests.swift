// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import XCTest
@testable import MobileLLMUI

final class PublicScholarSearchTests: XCTestCase {
    func testResearcherQuestionsYieldANameAndAffiliation() {
        XCTAssertEqual(PhoneWebSearch.scholarQuery("北京大学guodong lv的成果有哪些"),
                       .init(names: ["guodong lv"], affiliation: "Peking University"))
        XCTAssertEqual(PhoneWebSearch.scholarQuery("What are Guodong Lv's papers at Peking University?"),
                       .init(names: ["Guodong Lv"], affiliation: "Peking University"))
        XCTAssertEqual(PhoneWebSearch.scholarQuery("北京大学吕国栋老师的研究成果"),
                       .init(names: ["Guodong Lv", "Guodong Lu"], affiliation: "Peking University"))
        XCTAssertEqual(PhoneWebSearch.scholarQuery("清华大学唐杰教授的研究方向"),
                       .init(names: ["Jie Tang"], affiliation: "Tsinghua University"))
        // No person, or no scholarly cue: not a researcher lookup.
        XCTAssertNil(PhoneWebSearch.scholarQuery("北京大学的成果有哪些"))
        XCTAssertNil(PhoneWebSearch.scholarQuery("guodong lv 是谁的朋友"))
        XCTAssertNil(PhoneWebSearch.scholarQuery("今天有什么科技新闻"))
    }

    func testChineseNamesAreRomanizedAsPapersPrintThem() {
        XCTAssertEqual(PhoneWebSearch.romanized("吕国栋"), ["Guodong Lv", "Guodong Lu"])
        XCTAssertEqual(PhoneWebSearch.romanized("唐杰"), ["Jie Tang"])
    }

    func testProjectNamesComeFromLinksIdentifiersAndProjectWords() {
        XCTAssertEqual(PhoneWebSearch.projectName("说一下PyRUA-DataFarm做了什么"), "PyRUA-DataFarm")
        XCTAssertEqual(PhoneWebSearch.projectName("https://github.com/ggml-org/llama.cpp 是什么"), "ggml-org/llama.cpp")
        XCTAssertEqual(PhoneWebSearch.projectName("ggml-org/llama.cpp 有什么更新"), "ggml-org/llama.cpp")
        XCTAssertEqual(PhoneWebSearch.projectName("llama.cpp 这个项目是做什么的"), "llama.cpp")
        XCTAssertEqual(PhoneWebSearch.projectName("what does the vllm library do"), "vllm")
        XCTAssertNil(PhoneWebSearch.projectName("今天有什么科技新闻"))
        XCTAssertNil(PhoneWebSearch.projectName("清华大学唐杰教授的研究方向"))
    }
}
