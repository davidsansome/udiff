import XCTest
@testable import UDiffCore

final class UDiffCoreTests: XCTestCase {

    // MARK: - Unified Diff Parser

    func testParseGitDiffAndSideBySideAlignment() {
        let patchText = """
        diff --git a/Sources/App.swift b/Sources/App.swift
        index 1111111..2222222 100644
        --- a/Sources/App.swift
        +++ b/Sources/App.swift
        @@ -1,5 +1,6 @@
         import Foundation
        -let greeting = "Hello"
        +let greeting = "Hello, udiff!"
        +let version = 1
         print(greeting)
        """
        let patches = UnifiedDiffParser.parse(patchText)
        XCTAssertEqual(patches.count, 1)
        XCTAssertEqual(patches[0].oldPath, "Sources/App.swift")
        XCTAssertEqual(patches[0].newPath, "Sources/App.swift")
        XCTAssertEqual(patches[0].status, .modified)
        XCTAssertEqual(patches[0].hunks.count, 1)

        let oldLines = ["import Foundation", "let greeting = \"Hello\"", "print(greeting)"]
        let newLines = ["import Foundation", "let greeting = \"Hello, udiff!\"", "let version = 1", "print(greeting)"]
        let file = SideBySideBuilder.buildFileDiff(from: patches[0], oldLines: oldLines, newLines: newLines)

        XCTAssertEqual(file.language, .swift)
        XCTAssertEqual(file.addedCount, 2)
        XCTAssertEqual(file.deletedCount, 1)
        XCTAssertEqual(file.rows.count, 4)
        XCTAssertEqual(file.rows[0].kind, .unchanged)
        XCTAssertEqual(file.rows[1].kind, .modified)
        XCTAssertFalse(file.rows[1].newHighlights.isEmpty)
        XCTAssertEqual(file.rows[2].kind, .added)
        XCTAssertEqual(file.rows[3].kind, .unchanged)
    }

    // MARK: - Collapsible Sections (+10, +all, default 6 context lines)

    func testCollapsedSectionsDefault6ContextAndExpansions() {
        // 50 unchanged lines, 1 changed line at index 25 (line 26)
        let oldLines = (1...50).map { "let line\($0) = \($0)" }
        var newLines = oldLines
        newLines[25] = "let line26 = 999"

        let patch = ParsedFilePatch(
            oldPath: "sample.swift",
            newPath: "sample.swift",
            status: .modified,
            hunks: [
                ParsedHunk(
                    oldStart: 25, oldCount: 3,
                    newStart: 25, newCount: 3,
                    headerContext: "",
                    lines: [
                        ParsedPatchLine(kind: .context, text: oldLines[24]),
                        ParsedPatchLine(kind: .deleted, text: oldLines[25]),
                        ParsedPatchLine(kind: .added, text: newLines[25]),
                        ParsedPatchLine(kind: .context, text: oldLines[26])
                    ]
                )
            ]
        )

        let file = SideBySideBuilder.buildFileDiff(from: patch, oldLines: oldLines, newLines: newLines)
        XCTAssertEqual(file.rows.count, 50)

        // Default context = 6: visible rows should be 19...31 (13 rows) + 2 collapsed dividers (top & bottom)
        let items = SideBySideBuilder.buildDisplayItems(for: file, contextLines: 6)
        let dividers = items.compactMap { item -> CollapsedDivider? in
            if case .divider(let d) = item { return d }
            return nil
        }
        XCTAssertEqual(dividers.count, 2)
        XCTAssertEqual(dividers[0].hiddenLineCount, 19) // rows 0..<19
        XCTAssertFalse(dividers[0].canExpandDown)       // top of file has no hunk above
        XCTAssertTrue(dividers[0].canExpandUp)          // can expand upward from hunk below

        XCTAssertEqual(dividers[1].hiddenLineCount, 18) // rows 32..<50
        XCTAssertTrue(dividers[1].canExpandDown)        // can expand downward from hunk above
        XCTAssertFalse(dividers[1].canExpandUp)         // bottom of file has no hunk below

        // Expand +10 upward on top divider
        let expanded10 = SideBySideBuilder.buildDisplayItems(
            for: file,
            contextLines: 6,
            expansions: [0: GapExpansion(fromTop: 0, fromBottom: 10)]
        )
        let topDivAfter = expanded10.compactMap { item -> CollapsedDivider? in
            if case .divider(let d) = item, d.gapIndex == 0 { return d }
            return nil
        }.first
        XCTAssertEqual(topDivAfter?.hiddenLineCount, 9)

        // Expand +all on both dividers
        let expandedAll = SideBySideBuilder.buildDisplayItems(
            for: file,
            contextLines: 6,
            expansions: [
                0: GapExpansion(expandAll: true),
                1: GapExpansion(expandAll: true)
            ]
        )
        XCTAssertEqual(expandedAll.count, 50)
    }

    // MARK: - Tree-sitter Syntax Highlighting (All 5+ Languages)

    func testTreeSitterHighlightingAllRequiredLanguages() {
        let samples: [(DiffLanguage, [String])] = [
            (.swift, [
                "// Swift sample",
                "struct Counter { var value: Int = 42 }",
                "func greet(_ name: String) -> String { return \"Hi \\(name)\" }"
            ]),
            (.rust, [
                "// Rust sample",
                "pub struct Point { pub x: f64, pub y: f64 }",
                "fn main() { let msg = \"hello\"; println!(\"{}\", msg); }"
            ]),
            (.cpp, [
                "// C++ sample",
                "#include <vector>",
                "int add(int a, int b) { return a + b; }"
            ]),
            (.javascript, [
                "// JS sample",
                "const greet = (name) => `Hello ${name}`;",
                "export function sum(a, b) { return a + b; }"
            ]),
            (.typescript, [
                "// TS sample",
                "interface User { id: number; name: string; }",
                "export function format(u: User): string { return u.name; }"
            ]),
            (.tsx, [
                "export const Badge = ({ label }: { label: string }) => <span>{label}</span>;"
            ])
        ]

        for (lang, lines) in samples {
            let tokens = TreeSitterEngine.shared.highlightLines(lines, language: lang)
            XCTAssertEqual(tokens.count, lines.count, "Line count mismatch for \(lang)")
            let totalTokens = tokens.reduce(0) { $0 + $1.count }
            XCTAssertGreaterThan(totalTokens, 3, "Expected syntax tokens for \(lang)")
        }

        // Verify exact UTF-16 token column alignment (not doubled by UTF-16 byte width)
        let swiftTokens = TreeSitterEngine.shared.highlightLines(
            ["struct Counter { var value: Int = 42 }"],
            language: .swift
        )[0]
        XCTAssertTrue(
            swiftTokens.contains(SyntaxToken(range: CharacterRange(location: 0, length: 6), capture: .keyword)),
            "Expected 'struct' keyword at 0..<6, got \(swiftTokens)"
        )
        XCTAssertTrue(
            swiftTokens.contains(SyntaxToken(range: CharacterRange(location: 7, length: 7), capture: .type)),
            "Expected 'Counter' type at 7..<14, got \(swiftTokens)"
        )
    }

    // MARK: - Tree-sitter AST +block Expansion

    func testASTBlockExpansionUpAndDown() {
        let swiftLines = [
            "import Foundation",       // 0
            "",                        // 1
            "func compute() -> Int {", // 2
            "    let a = 1",           // 3
            "    let b = 2",           // 4
            "    let c = 3",           // 5
            "    let d = 4",           // 6
            "    return a + b + c + d",// 7
            "}",                       // 8
            "",                        // 9
            "func helper() {",         // 10
            "    print(\"hi\")",       // 11
            "}"                        // 12
        ]

        // Suppose lines 0..5 are hidden and line 6 is visible.
        // Clicking +block upward should expand up to line 2 (`func compute() -> Int {`), which is 4 lines (2,3,4,5).
        let upCount = TreeSitterEngine.shared.computeBlockExpansion(
            lines: swiftLines,
            language: .swift,
            hiddenStartLine: 0,
            hiddenEndLine: 5,
            direction: .up
        )
        XCTAssertEqual(upCount, 4)

        // Suppose line 3 is visible and lines 4..12 are hidden.
        // Clicking +block downward should expand down to line 8 (`}`), which is 5 lines (4,5,6,7,8).
        let downCount = TreeSitterEngine.shared.computeBlockExpansion(
            lines: swiftLines,
            language: .swift,
            hiddenStartLine: 4,
            hiddenEndLine: 12,
            direction: .down
        )
        XCTAssertEqual(downCount, 5)
    }

    // MARK: - Word Hover Matching

    func testWordHoverDetectionAndOccurrences() {
        let line = "let totalCount = count + totalCount_2 + totalCount"
        // Offset 5 is inside "totalCount"
        let hovered = WordMatcher.word(atUTF16Offset: 5, in: line)
        XCTAssertEqual(hovered, "totalCount")

        let occurrences = WordMatcher.occurrences(of: "totalCount", in: line)
        // Should match index 4 and index 40, NOT "totalCount_2"
        XCTAssertEqual(occurrences.count, 2)
        XCTAssertEqual(occurrences[0], CharacterRange(location: 4, length: 10))
        XCTAssertEqual(occurrences[1], CharacterRange(location: 40, length: 10))
    }

    // MARK: - Local Git Repo Loading

    func testLoadLocalGitCommitAndRange() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("udiff-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        _ = try DiffLoader.runGit(["init"], cwd: tempDir.path)
        _ = try DiffLoader.runGit(["config", "user.email", "test@udiff.local"], cwd: tempDir.path)
        _ = try DiffLoader.runGit(["config", "user.name", "UDiff Test"], cwd: tempDir.path)

        let fileURL = tempDir.appendingPathComponent("main.rs")
        try "fn main() {\n    println!(\"v1\");\n}\n".write(to: fileURL, atomically: true, encoding: .utf8)
        _ = try DiffLoader.runGit(["add", "."], cwd: tempDir.path)
        _ = try DiffLoader.runGit(["commit", "-m", "Initial commit"], cwd: tempDir.path)

        try "fn main() {\n    println!(\"v2\");\n    println!(\"extra\");\n}\n".write(to: fileURL, atomically: true, encoding: .utf8)
        _ = try DiffLoader.runGit(["add", "."], cwd: tempDir.path)
        let v2Message = """
        Update to v2

        Refactored main output to include extra diagnostics.

          - Prints v2 banner
          - Prints extra line
        """
        _ = try DiffLoader.runGit(["commit", "-m", v2Message], cwd: tempDir.path)

        let secondFile = tempDir.appendingPathComponent("helper.rs")
        try "pub fn help() {}\n".write(to: secondFile, atomically: true, encoding: .utf8)
        _ = try DiffLoader.runGit(["add", "."], cwd: tempDir.path)
        let helperMessage = """
        Add helper

        Introduces helper module for shared utilities.
        """
        _ = try DiffLoader.runGit(["commit", "-m", helperMessage], cwd: tempDir.path)

        // Commit range should list each commit individually and display the newest commit's diff (not merged)
        let doc = try DiffLoader.load(source: .gitLocal(repoPath: tempDir.path, revSpec: "HEAD~2..HEAD"))
        XCTAssertEqual(doc.files.count, 1)
        XCTAssertEqual(doc.files[0].newPath, "helper.rs")
        XCTAssertEqual(doc.files[0].language, .rust)
        XCTAssertTrue(doc.files[0].hasFullSource)
        let rangeBranch = try XCTUnwrap(doc.branchContext)
        XCTAssertEqual(rangeBranch.branchName, "HEAD~2..HEAD")
        XCTAssertEqual(rangeBranch.commits.map(\.subject), ["Add helper", "Update to v2"])
        XCTAssertEqual(rangeBranch.activeCommitSHA, rangeBranch.commits[0].id)
        XCTAssertEqual(rangeBranch.commits[0].body, "Introduces helper module for shared utilities.")
        XCTAssertEqual(
            rangeBranch.commits[1].body,
            "Refactored main output to include extra diagnostics.\n\n  - Prints v2 banner\n  - Prints extra line"
        )
        XCTAssertFalse(rangeBranch.commits[0].date.isEmpty)
        XCTAssertEqual(doc.activeCommit?.id, rangeBranch.commits[0].id)
        XCTAssertEqual(doc.activeCommit?.fullDescription, "Add helper\n\nIntroduces helper module for shared utilities.")

        // Single commit load should populate linear branch commit list with active commit in place
        let singleDoc = try DiffLoader.load(source: .gitLocal(repoPath: tempDir.path, revSpec: "HEAD~1"))
        let branch = try XCTUnwrap(singleDoc.branchContext)
        XCTAssertEqual(branch.commits.count, 3)
        XCTAssertEqual(branch.commits[0].subject, "Add helper")
        XCTAssertEqual(branch.commits[1].subject, "Update to v2")
        XCTAssertEqual(branch.commits[2].subject, "Initial commit")
        XCTAssertEqual(branch.activeCommitSHA, branch.commits[1].id)
        XCTAssertFalse(branch.commits[1].shortHash.isEmpty)
        XCTAssertEqual(branch.commits[1].author, "UDiff Test")
        XCTAssertEqual(
            branch.commits[1].body,
            "Refactored main output to include extra diagnostics.\n\n  - Prints v2 banner\n  - Prints extra line"
        )
        XCTAssertEqual(branch.commits[2].body, "")
        XCTAssertEqual(branch.commits[2].fullDescription, "Initial commit")
        XCTAssertEqual(singleDoc.activeCommit?.body, branch.commits[1].body)

        // Single commit without branchContext still populates commitInfo / activeCommit
        let noBranchDoc = try DiffLoader.load(
            source: .gitLocal(repoPath: tempDir.path, revSpec: "HEAD~1"),
            includeBranchContext: false
        )
        XCTAssertNil(noBranchDoc.branchContext)
        XCTAssertEqual(noBranchDoc.activeCommit?.subject, "Update to v2")
        XCTAssertEqual(
            noBranchDoc.activeCommit?.body,
            "Refactored main output to include extra diagnostics.\n\n  - Prints v2 banner\n  - Prints extra line"
        )
    }

    // MARK: - Remote URL Parsing

    func testParseRemoteGitHubURLs() {
        let (clone1, rev1) = DiffLoader.parseRemoteURL(
            "https://github.com/apple/swift/commit/abc1234",
            explicitRevSpec: nil
        )
        XCTAssertEqual(clone1, "https://github.com/apple/swift.git")
        XCTAssertEqual(rev1, "abc1234")

        let (clone2, rev2) = DiffLoader.parseRemoteURL(
            "https://github.com/apple/swift/compare/main...release/6.0",
            explicitRevSpec: nil
        )
        XCTAssertEqual(clone2, "https://github.com/apple/swift.git")
        XCTAssertEqual(rev2, "main...release/6.0")

        let (clone3, rev3) = DiffLoader.parseRemoteURL(
            "https://gitlab.com/org/sub/repo/-/commit/deadbeef",
            explicitRevSpec: nil
        )
        XCTAssertEqual(clone3, "https://gitlab.com/org/sub/repo.git")
        XCTAssertEqual(rev3, "deadbeef")
    }

    func testRejectGitArgumentInjection() {
        XCTAssertThrowsError(try DiffLoader.validateRevSpec("--output=/tmp/pwned"))
        XCTAssertThrowsError(try DiffLoader.validateRevSpec("HEAD..--output=/tmp/pwned"))
        XCTAssertThrowsError(try DiffLoader.validateRefToken("-f"))
        XCTAssertNoThrow(try DiffLoader.validateRevSpec("main..feature/foo-bar"))
    }

    // MARK: - IPC & MCP Server

    func testIPCRoundTripWithReviewComments() throws {
        let sockPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("udiff-ipc-\(UUID().uuidString.prefix(8)).sock").path
        defer { unlink(sockPath) }

        let server = IPCServer(socketPath: sockPath) { req, reply in
            let comment = ReviewComment(
                filePath: "main.swift",
                side: .new,
                lineNumber: 12,
                codeSnippet: "let x = 1",
                body: "Consider renaming x"
            )
            let result = ReviewSessionResult(
                title: req.title ?? "Test",
                source: "test",
                status: "submitted",
                comments: [comment]
            )
            reply(IPCResponse(ok: true, review: result))
        }
        try server.start()
        defer { server.stop() }

        let response = try IPCClient.send(
            IPCRequest(source: .rawDiff(text: "", title: "Test"), title: "PR Review", waitForReview: true),
            socketPath: sockPath
        )
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.review?.comments.count, 1)
        XCTAssertEqual(response.review?.comments.first?.body, "Consider renaming x")
    }

    func testMCPServerInitializeListAndCall() throws {
        let server = MCPServer { req in
            let review = ReviewSessionResult(
                title: req.title ?? "Review",
                source: "repo",
                status: "submitted",
                comments: [
                    ReviewComment(filePath: "app.ts", side: .new, lineNumber: 4, codeSnippet: "const a = 1;", body: "Looks good")
                ]
            )
            return IPCResponse(ok: true, review: req.waitForReview ? review : nil)
        }

        let initReply = server.handleMessageLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#)
        XCTAssertTrue(initReply?.contains("protocolVersion") == true)

        let listReply = server.handleMessageLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#)
        XCTAssertTrue(listReply?.contains("review_diff") == true)
        XCTAssertTrue(listReply?.contains("open_diff") == true)
        XCTAssertTrue(listReply?.contains("open_patch") == true)

        let callReply = server.handleMessageLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"review_diff","arguments":{"repo":"/tmp","title":"My Review"}}}"#)
        XCTAssertTrue(callReply?.contains("Looks good") == true)
    }
}
