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

    func testWordHighlightStateHoverPinUnpinAndSwitch() {
        var state = WordHighlightState()
        XCTAssertNil(state.activeWord)
        XCTAssertFalse(state.isPinned)

        // Hover highlights when unpinned
        XCTAssertTrue(state.setHoveredWord("totalCount"))
        XCTAssertEqual(state.activeWord, "totalCount")
        XCTAssertFalse(state.isPinned)

        // Moving off clears hover when unpinned
        XCTAssertTrue(state.setHoveredWord(nil))
        XCTAssertNil(state.activeWord)

        // Clicking a word pins it
        XCTAssertTrue(state.clickWord("totalCount"))
        XCTAssertTrue(state.isPinned)
        XCTAssertEqual(state.activeWord, "totalCount")

        // Moving mouse off, hovering a different word, or scrolling keeps pinned word active
        XCTAssertFalse(state.setHoveredWord(nil))
        XCTAssertEqual(state.activeWord, "totalCount")
        XCTAssertFalse(state.setHoveredWord("otherSymbol"))
        XCTAssertEqual(state.activeWord, "totalCount")
        XCTAssertTrue(state.isPinned)

        // Clicking the same word keeps it pinned without redundant change
        XCTAssertFalse(state.clickWord("totalCount"))
        XCTAssertTrue(state.isPinned)
        XCTAssertEqual(state.activeWord, "totalCount")

        // Clicking a different word unpins the first and pins the new one
        XCTAssertTrue(state.clickWord("otherSymbol"))
        XCTAssertTrue(state.isPinned)
        XCTAssertEqual(state.pinnedWord, "otherSymbol")
        XCTAssertEqual(state.activeWord, "otherSymbol")

        // Clicking empty space unpins and clears highlight
        XCTAssertTrue(state.clickWord(nil))
        XCTAssertFalse(state.isPinned)
        XCTAssertNil(state.activeWord)

        // Hovering resumes normally after unpinning
        XCTAssertTrue(state.setHoveredWord("freshWord"))
        XCTAssertEqual(state.activeWord, "freshWord")

        // Unpin with clearHover: false (Escape) reveals underlying hovered word
        XCTAssertFalse(state.clickWord("freshWord"))
        XCTAssertFalse(state.setHoveredWord("underCursor"))
        XCTAssertEqual(state.activeWord, "freshWord")
        XCTAssertTrue(state.unpin(clearHover: false))
        XCTAssertFalse(state.isPinned)
        XCTAssertEqual(state.activeWord, "underCursor")

        // clearAll clears both pin and hover
        XCTAssertFalse(state.clickWord("underCursor"))
        XCTAssertTrue(state.clearAll())
        XCTAssertFalse(state.isPinned)
        XCTAssertNil(state.activeWord)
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

    // MARK: - GitHub Pull Request Mode

    func testParseGitHubPRURLs() {
        let pr1 = GitHubPRLoader.parseURL("https://github.com/apple/swift/pull/1234")
        XCTAssertEqual(pr1, GitHubPRReference(host: "github.com", owner: "apple", repo: "swift", number: 1234))

        let pr2 = GitHubPRLoader.parseURL("https://github.com/apple/swift/pull/1234/files")
        XCTAssertEqual(pr2, GitHubPRReference(host: "github.com", owner: "apple", repo: "swift", number: 1234))

        let pr3 = GitHubPRLoader.parseURL("https://github.com/apple/swift/pull/1234/commits/abcdef1234567890")
        XCTAssertEqual(
            pr3,
            GitHubPRReference(
                host: "github.com",
                owner: "apple",
                repo: "swift",
                number: 1234,
                initialCommitSHA: "abcdef1234567890"
            )
        )

        // Unconfigured host is rejected by default for auto-detection, but parsed when requireAuthorizedHost == false
        XCTAssertNil(GitHubPRLoader.parseURL("https://github.corp.example/org/proj/pull/42/commits"))
        let prEnterprise = GitHubPRLoader.parseURL(
            "https://github.corp.example/org/proj/pull/42/commits",
            requireAuthorizedHost: false
        )
        XCTAssertEqual(
            prEnterprise,
            GitHubPRReference(host: "github.corp.example", owner: "org", repo: "proj", number: 42)
        )

        // Authorized host checking against hosts.yml and GH_HOST
        let sampleHostsYAML = """
        github.com:
            git_protocol: ssh
        github.corp.example:
            git_protocol: https
            user: alice
        """
        XCTAssertTrue(GitHubPRLoader.isAuthorizedGHHost("github.com", hostsYAML: "", ghHostEnv: nil))
        XCTAssertTrue(GitHubPRLoader.isAuthorizedGHHost("github.corp.example", hostsYAML: sampleHostsYAML, ghHostEnv: nil))
        XCTAssertTrue(GitHubPRLoader.isAuthorizedGHHost("ghe.env.example", hostsYAML: "", ghHostEnv: "ghe.env.example"))
        XCTAssertFalse(GitHubPRLoader.isAuthorizedGHHost("attacker.example", hostsYAML: sampleHostsYAML, ghHostEnv: nil))

        XCTAssertNil(GitHubPRLoader.parseURL("https://github.com/apple/swift/commit/abc1234"))
        XCTAssertNil(GitHubPRLoader.parseURL("https://github.com/apple/swift/pull/1234.diff"))
        XCTAssertNil(GitHubPRLoader.parseURL("https://github.com/apple/swift/pull/0"))
        XCTAssertNil(GitHubPRLoader.parseURL("https://github.com/-bad/swift/pull/5"))
    }

    func testParseGitHubPRShorthandAndResolveReference() throws {
        XCTAssertEqual(
            GitHubPRLoader.parseShorthand("owner/repo#99"),
            GitHubPRReference(host: "github.com", owner: "owner", repo: "repo", number: 99)
        )
        XCTAssertEqual(
            GitHubPRLoader.parseShorthand("ghe.example.com/org/app#7"),
            GitHubPRReference(host: "ghe.example.com", owner: "org", repo: "app", number: 7)
        )
        XCTAssertNil(GitHubPRLoader.parseShorthand("not-a-pr#0"))

        XCTAssertEqual(
            try GitHubPRLoader.resolveReference("42", repo: "octocat/hello-world"),
            GitHubPRReference(host: "github.com", owner: "octocat", repo: "hello-world", number: 42)
        )
        XCTAssertEqual(
            try GitHubPRLoader.resolveReference("#42", repo: "git@github.com:octocat/hello-world.git"),
            GitHubPRReference(host: "github.com", owner: "octocat", repo: "hello-world", number: 42)
        )
        XCTAssertEqual(
            try GitHubPRLoader.resolveReference("42", repo: "ssh://git@ghe.example.com/octocat/hello-world.git"),
            GitHubPRReference(host: "ghe.example.com", owner: "octocat", repo: "hello-world", number: 42)
        )

        // Infer repo from local git origin remote when given a bare PR number
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("udiff-pr-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        _ = try DiffLoader.runGit(["init"], cwd: tempDir.path)
        _ = try DiffLoader.runGit(["remote", "add", "origin", "git@github.com:myorg/myrepo.git"], cwd: tempDir.path)

        let inferred = try GitHubPRLoader.resolveReference("17", repo: tempDir.path)
        XCTAssertEqual(inferred, GitHubPRReference(host: "github.com", owner: "myorg", repo: "myrepo", number: 17))
    }

    func testParseGitHubPRCommitsJSONPaginatedSlurp() throws {
        let json = """
        [
          [
            {
              "sha": "1111111111111111111111111111111111111111",
              "commit": {
                "message": "First commit\\n\\nDetailed rationale for first change.",
                "author": { "name": "Alice", "date": "2026-11-28T10:00:00Z" }
              },
              "author": { "login": "alice" }
            }
          ],
          [
            {
              "sha": "2222222222222222222222222222222222222222",
              "commit": {
                "message": "Second commit",
                "author": { "name": "", "date": "2026-11-29T15:30:00Z" }
              },
              "author": { "login": "bob-gh" }
            }
          ]
        ]
        """
        let commits = try GitHubPRLoader.parsePRCommitsJSON(Data(json.utf8))
        XCTAssertEqual(commits.count, 2)
        // Reversed to newest-first to match μdiff's commits pane
        XCTAssertEqual(commits[0].id, "2222222222222222222222222222222222222222")
        XCTAssertEqual(commits[0].shortHash, "22222222")
        XCTAssertEqual(commits[0].subject, "Second commit")
        XCTAssertEqual(commits[0].body, "")
        XCTAssertEqual(commits[0].author, "bob-gh")
        XCTAssertEqual(commits[0].date, "2026-11-29")

        XCTAssertEqual(commits[1].id, "1111111111111111111111111111111111111111")
        XCTAssertEqual(commits[1].subject, "First commit")
        XCTAssertEqual(commits[1].body, "Detailed rationale for first change.")
        XCTAssertEqual(commits[1].author, "Alice")
        XCTAssertEqual(commits[1].date, "2026-11-28")
    }

    func testMCPServerGitHubPRRouting() throws {
        final class RequestBox: @unchecked Sendable {
            let lock = NSLock()
            var items: [IPCRequest] = []
            func append(_ req: IPCRequest) {
                lock.lock()
                items.append(req)
                lock.unlock()
            }
        }
        let captured = RequestBox()
        let server = MCPServer { req in
            captured.append(req)
            return IPCResponse(ok: true)
        }

        _ = server.handleMessageLine(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"open_diff","arguments":{"pr":"123","repo":"owner/repo"}}}"#)
        _ = server.handleMessageLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"open_diff","arguments":{"repo":"https://github.com/owner/repo/pull/456"}}}"#)
        _ = server.handleMessageLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"review_diff","arguments":{"pr":"owner/repo#789"}}}"#)

        let capturedRequests = captured.items
        XCTAssertEqual(capturedRequests.count, 3)
        XCTAssertEqual(capturedRequests[0].source, .githubPR(reference: "123", repo: "owner/repo"))
        XCTAssertFalse(capturedRequests[0].waitForReview)

        XCTAssertEqual(capturedRequests[1].source, .githubPR(reference: "https://github.com/owner/repo/pull/456", repo: nil))

        XCTAssertEqual(capturedRequests[2].source, .githubPR(reference: "owner/repo#789", repo: FileManager.default.currentDirectoryPath))
        XCTAssertTrue(capturedRequests[2].waitForReview)
    }

    func testGitRepoLocationPullRequestWebURL() {
        let githubPR = GitRepoLocation.githubPR(
            remoteURL: "https://github.com/octocat/hello-world.git",
            host: "github.com",
            owner: "octocat",
            repo: "hello-world",
            number: 123,
            title: "Fix bug"
        )
        let expectedRef = GitHubPRReference(host: "github.com", owner: "octocat", repo: "hello-world", number: 123)
        XCTAssertEqual(githubPR.pullRequestWebURL?.absoluteString, expectedRef.webURL)
        XCTAssertEqual(githubPR.pullRequestWebURL?.absoluteString, "https://github.com/octocat/hello-world/pull/123")

        let enterprisePR = GitRepoLocation.githubPR(
            remoteURL: "https://git.corp.example/team/app.git",
            host: "git.corp.example",
            owner: "team",
            repo: "app",
            number: 42,
            title: "Enterprise PR"
        )
        XCTAssertEqual(enterprisePR.pullRequestWebURL?.absoluteString, "https://git.corp.example/team/app/pull/42")

        XCTAssertNil(GitRepoLocation.local(repoRoot: "/tmp/repo").pullRequestWebURL)
        XCTAssertNil(GitRepoLocation.remote(url: "https://github.com/octocat/hello-world.git").pullRequestWebURL)

        let invalidPR = GitRepoLocation.githubPR(
            remoteURL: "https://github.com/octocat/hello-world.git",
            host: "github.com",
            owner: "octocat",
            repo: "hello-world",
            number: 0,
            title: "Invalid"
        )
        XCTAssertNil(invalidPR.pullRequestWebURL)

        let invalidSlugPR = GitRepoLocation.githubPR(
            remoteURL: "https://github.com/octocat/hello-world.git",
            host: "github.com",
            owner: "octo/cat",
            repo: "hello-world",
            number: 123,
            title: "Invalid slug"
        )
        XCTAssertNil(invalidSlugPR.pullRequestWebURL)
    }

    func testGitRepoLocationCommitWebURL() {
        let sha = "abcdef1234567890abcdef1234567890abcdef12"

        let githubPR = GitRepoLocation.githubPR(
            remoteURL: "https://github.com/octocat/hello-world.git",
            host: "github.com",
            owner: "octocat",
            repo: "hello-world",
            number: 123,
            title: "Fix bug"
        )
        XCTAssertEqual(
            githubPR.commitWebURL(forSHA: sha)?.absoluteString,
            "https://github.com/octocat/hello-world/pull/123/commits/\(sha)"
        )
        XCTAssertNil(githubPR.commitWebURL(forSHA: "not-a-sha"))
        XCTAssertNil(githubPR.commitWebURL(forSHA: "abc"))

        let ghePR = GitRepoLocation.githubPR(
            remoteURL: "https://git.corp.example/team/app.git",
            host: "git.corp.example",
            owner: "team",
            repo: "app",
            number: 42,
            title: "Enterprise PR"
        )
        XCTAssertEqual(
            ghePR.commitWebURL(forSHA: sha)?.absoluteString,
            "https://git.corp.example/team/app/pull/42/commits/\(sha)"
        )

        let ghRemote = GitRepoLocation.remote(url: "https://github.com/octocat/hello-world.git")
        XCTAssertEqual(
            ghRemote.commitWebURL(forSHA: sha)?.absoluteString,
            "https://github.com/octocat/hello-world/commit/\(sha)"
        )

        let ghSSH = GitRepoLocation.remote(url: "git@github.com:octocat/hello-world.git")
        XCTAssertEqual(
            ghSSH.commitWebURL(forSHA: sha)?.absoluteString,
            "https://github.com/octocat/hello-world/commit/\(sha)"
        )

        let gitlabNested = GitRepoLocation.remote(url: "https://gitlab.com/group/sub/repo.git")
        XCTAssertEqual(
            gitlabNested.commitWebURL(forSHA: sha)?.absoluteString,
            "https://gitlab.com/group/sub/repo/-/commit/\(sha)"
        )

        XCTAssertNil(GitRepoLocation.local(repoRoot: "/tmp/repo").commitWebURL(forSHA: sha))
    }

    func testCommitMessageLinkification() {
        let githubPR = GitRepoLocation.githubPR(
            remoteURL: "https://github.com/octocat/hello-world.git",
            host: "github.com",
            owner: "octocat",
            repo: "hello-world",
            number: 123,
            title: "Fix"
        )

        let message = """
        Fixes #42 and see other-org/other-repo#99 (docs: https://example.com/guide#section-1).
        Updated Main.swift and index.ts; ignore foo#12, #0, #12abc, &#34;, ##55, a/b/c#7, example.com/page#12.
        """
        let links = CommitMessageLinkifier.detectLinks(in: message, repoLocation: githubPR)
        let nsMessage = message as NSString
        let extracted = links.map { (nsMessage.substring(with: $0.range), $0.url.absoluteString) }

        XCTAssertEqual(extracted.count, 3)
        XCTAssertEqual(extracted[0].0, "#42")
        XCTAssertEqual(extracted[0].1, "https://github.com/octocat/hello-world/issues/42")
        XCTAssertEqual(extracted[1].0, "other-org/other-repo#99")
        XCTAssertEqual(extracted[1].1, "https://github.com/other-org/other-repo/issues/99")
        XCTAssertEqual(extracted[2].0, "https://example.com/guide#section-1")
        XCTAssertEqual(extracted[2].1, "https://example.com/guide#section-1")

        // Local repo: bare #42 should not linkify, but owner/repo#99 and https:// URLs still should
        let localLinks = CommitMessageLinkifier.detectLinks(
            in: "Fixes #42, see octocat/hello-world#99 and http://example.org",
            repoLocation: .local(repoRoot: "/tmp/repo")
        )
        XCTAssertEqual(localLinks.map(\.url.absoluteString), [
            "https://github.com/octocat/hello-world/issues/99",
            "http://example.org"
        ])

        // GitHub Enterprise PR: cross-repo refs resolve on the same GHE host
        let ghePR = GitRepoLocation.githubPR(
            remoteURL: "https://git.corp.example/team/app.git",
            host: "git.corp.example",
            owner: "team",
            repo: "app",
            number: 7,
            title: "GHE"
        )
        let gheLinks = CommitMessageLinkifier.detectLinks(in: "See #10 and core/lib#20", repoLocation: ghePR)
        XCTAssertEqual(gheLinks.map(\.url.absoluteString), [
            "https://git.corp.example/team/app/issues/10",
            "https://git.corp.example/core/lib/issues/20"
        ])

        // GitLab remote: bare #15 and cross-repo group/proj#22 both use /-/issues/<N> on gitlab.com
        let glRemote = GitRepoLocation.remote(url: "https://gitlab.com/group/sub/repo.git")
        let glLinks = CommitMessageLinkifier.detectLinks(in: "Closes #15 and other/proj#22", repoLocation: glRemote)
        XCTAssertEqual(glLinks.map(\.url.absoluteString), [
            "https://gitlab.com/group/sub/repo/-/issues/15",
            "https://gitlab.com/other/proj/-/issues/22"
        ])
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

    func testReviewStorePersistenceFilteringValidationAndPruning() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("udiff-reviews-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ReviewStore(directoryURL: tempDir, maxStoredReviews: 2)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let r1 = ReviewSessionResult(
            id: "review-1",
            title: "First Review",
            source: "/tmp/repo-alpha (HEAD)",
            status: "submitted",
            comments: [
                ReviewComment(filePath: "a.swift", side: .new, lineNumber: 1, codeSnippet: "let a = 1", body: "Comment 1")
            ],
            submittedAt: baseDate
        )
        let r2 = ReviewSessionResult(
            id: "review-2",
            title: "Second Review",
            source: "/tmp/repo-beta (HEAD)",
            status: "submitted",
            comments: [],
            submittedAt: baseDate.addingTimeInterval(60)
        )
        let r3 = ReviewSessionResult(
            id: "review-3",
            title: "Third Review",
            source: "/tmp/repo-alpha (main..feature)",
            status: "submitted",
            comments: [
                ReviewComment(filePath: "b.swift", side: .new, lineNumber: 9, codeSnippet: "let b = 2", body: "Comment 3")
            ],
            submittedAt: baseDate.addingTimeInterval(120)
        )

        try store.save(r1)
        try store.save(r2)
        XCTAssertEqual(store.load(id: "review-1")?.title, "First Review")
        XCTAssertEqual(store.latest()?.id, "review-2")

        // Saving r3 with maxStoredReviews == 2 should prune the oldest (r1)
        try store.save(r3)
        XCTAssertNil(store.load(id: "review-1"))
        XCTAssertEqual(store.list(limit: 10).map(\.id), ["review-3", "review-2"])
        XCTAssertEqual(store.latest(repoFilter: "/tmp/repo-beta")?.id, "review-2")
        XCTAssertEqual(store.latest(repoFilter: "/tmp/repo-alpha")?.id, "review-3")

        // Path traversal / invalid IDs must be rejected
        XCTAssertFalse(ReviewStore.isValidReviewID("../evil"))
        XCTAssertFalse(ReviewStore.isValidReviewID("foo/bar"))
        XCTAssertNil(store.load(id: "../evil"))
    }

    func testMCPServerReviewStoreTools() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("udiff-mcp-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ReviewStore(directoryURL: tempDir)
        let saved = ReviewSessionResult(
            id: "rev_abc123",
            title: "Auth Refactor",
            source: "/Users/dev/project (HEAD)",
            status: "submitted",
            comments: [
                ReviewComment(filePath: "Auth.swift", side: .new, lineNumber: 42, codeSnippet: "verify()", body: "Check nil token")
            ]
        )
        try store.save(saved)

        let server = MCPServer(reviewStore: store) { _ in IPCResponse(ok: true) }

        let listReply = server.handleMessageLine(#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}"#) ?? ""
        XCTAssertTrue(listReply.contains("get_review"))
        XCTAssertTrue(listReply.contains("get_latest_review"))
        XCTAssertTrue(listReply.contains("taskSupport"))
        XCTAssertTrue(listReply.contains("Review diff in μdiff"))

        let getReply = server.handleMessageLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_review","arguments":{"id":"rev_abc123"}}}"#) ?? ""
        XCTAssertTrue(getReply.contains("Check nil token"))
        XCTAssertTrue(getReply.contains("rev_abc123"))

        let latestReply = server.handleMessageLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_latest_review","arguments":{"repo":"/Users/dev/project"}}}"#) ?? ""
        XCTAssertTrue(latestReply.contains("Auth Refactor"))

        // Task-augmented execution is forbidden on get_review
        let forbiddenTaskReply = server.handleMessageLine(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_review","arguments":{"id":"rev_abc123"},"task":{}}}"#) ?? ""
        XCTAssertTrue(forbiddenTaskReply.contains("-32601"))
    }

    func testMCPServerTasksLifecycleAndCancel() throws {
        let gate = DispatchSemaphore(value: 0)
        final class NotificationBox: @unchecked Sendable {
            let lock = NSLock()
            var lines: [String] = []
            func append(_ line: String) {
                lock.lock()
                lines.append(line)
                lock.unlock()
            }
            func snapshot() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return lines
            }
        }
        let notifications = NotificationBox()

        let server = MCPServer(onNotification: { notifications.append($0) }) { req in
            gate.wait()
            let review = ReviewSessionResult(
                id: req.id,
                title: req.title ?? "Async Review",
                source: "repo",
                status: "submitted",
                comments: [
                    ReviewComment(filePath: "main.swift", side: .new, lineNumber: 10, codeSnippet: "run()", body: "Ship it")
                ]
            )
            return IPCResponse(ok: true, review: review)
        }

        // Negotiate 2025-11-25 and verify tasks capability
        let initReply = server.handleMessageLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#) ?? ""
        XCTAssertTrue(initReply.contains("\"protocolVersion\":\"2025-11-25\""))
        XCTAssertTrue(initReply.contains("\"tasks\""))

        // Create a task-augmented review_diff call
        let createReply = try XCTUnwrap(
            server.handleMessageLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"review_diff","arguments":{"repo":"/tmp","title":"Async Review"},"task":{"ttl":60000}}}"#)
        )
        let createData = try XCTUnwrap(createReply.data(using: .utf8))
        let createJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: createData) as? [String: Any])
        let createResult = try XCTUnwrap(createJSON["result"] as? [String: Any])
        let taskObj = try XCTUnwrap(createResult["task"] as? [String: Any])
        let taskID = try XCTUnwrap(taskObj["taskId"] as? String)
        XCTAssertEqual(taskObj["status"] as? String, "working")

        // tasks/get reports working
        let getWorking = server.handleMessageLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tasks/get\",\"params\":{\"taskId\":\"\(taskID)\"}}") ?? ""
        XCTAssertTrue(getWorking.contains("\"status\":\"working\""))

        // tasks/list includes the task
        let listTasks = server.handleMessageLine(#"{"jsonrpc":"2.0","id":4,"method":"tasks/list","params":{}}"#) ?? ""
        XCTAssertTrue(listTasks.contains(taskID))

        // Unblock completion on a background thread while tasks/result waits
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            gate.signal()
        }

        let resultReply = server.handleMessageLine("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tasks/result\",\"params\":{\"taskId\":\"\(taskID)\"}}") ?? ""
        XCTAssertTrue(resultReply.contains("Ship it"))
        XCTAssertTrue(resultReply.contains("io.modelcontextprotocol/related-task"))

        let getDone = server.handleMessageLine("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tasks/get\",\"params\":{\"taskId\":\"\(taskID)\"}}") ?? ""
        XCTAssertTrue(getDone.contains("\"status\":\"completed\""))
        XCTAssertTrue(notifications.snapshot().contains { $0.contains("notifications/tasks/status") && $0.contains("\"status\":\"completed\"") })

        // Test tasks/cancel on a second blocked task
        let create2 = try XCTUnwrap(
            server.handleMessageLine(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"review_diff","arguments":{"repo":"/tmp"},"task":{}}}"#)
        )
        let create2JSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(create2.utf8)) as? [String: Any])
        let taskID2 = try XCTUnwrap(((create2JSON["result"] as? [String: Any])?["task"] as? [String: Any])?["taskId"] as? String)

        let cancelReply = server.handleMessageLine("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tasks/cancel\",\"params\":{\"taskId\":\"\(taskID2)\"}}") ?? ""
        XCTAssertTrue(cancelReply.contains("\"status\":\"cancelled\""))
        gate.signal() // release worker thread cleanly
    }

    func testMCPServerProgressKeepaliveDuringBlockingReview() throws {
        final class NotificationBox: @unchecked Sendable {
            let lock = NSLock()
            var lines: [String] = []
            func append(_ line: String) {
                lock.lock()
                lines.append(line)
                lock.unlock()
            }
            func snapshot() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return lines
            }
        }
        let notifications = NotificationBox()
        let firstProgressSeen = DispatchSemaphore(value: 0)

        let server = MCPServer(
            progressIntervalSeconds: 0.02,
            onNotification: { line in
                notifications.append(line)
                if line.contains("notifications/progress") {
                    firstProgressSeen.signal()
                }
            }
        ) { req in
            _ = firstProgressSeen.wait(timeout: .now() + 2.0)
            return IPCResponse(
                ok: true,
                review: ReviewSessionResult(id: req.id, title: "Slow Review", source: "repo", status: "submitted", comments: [])
            )
        }

        let reply = server.handleMessageLine(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"review_diff","arguments":{"repo":"/tmp"},"_meta":{"progressToken":"tok-42"}}}"#) ?? ""
        XCTAssertTrue(reply.contains("Slow Review"))

        let progressNotes = notifications.snapshot().filter { $0.contains("notifications/progress") && $0.contains("tok-42") }
        XCTAssertGreaterThanOrEqual(progressNotes.count, 1)
    }

    // MARK: - Header-First File Sorting

    func testHeaderFileSortingRuleByBaseName() {
        let inputPaths = [
            "b/gamma.cpp",
            "a/beta.mm",
            "a/alpha.cc",
            "a/alpha.cpp",
            "a/alpha.m",
            "a/alpha.mm",
            "a/alpha.h",
            "a/alpha.json",
            "a/beta.h",
            "b/gamma.h",
            "a/alpha/sub.cc",
            "a/alpha/sub.h",
            "a/alpha_extra.cc",
            "a/alpha_extra.h",
            "a/foo.test.cc",
            "a/foo.test.h",
            "a/Upper.CC",
            "a/Upper.H",
            ".gitignore",
            "Makefile"
        ]

        let files = inputPaths.map { path in
            FileDiff(
                oldPath: path,
                newPath: path,
                status: .modified,
                language: DiffLanguage.detect(from: path),
                oldLines: nil,
                newLines: nil,
                rows: [],
                addedCount: 0,
                deletedCount: 0
            )
        }

        let sortedPaths = DiffFileSorter.sort(files).map(\.newPath)
        XCTAssertEqual(sortedPaths, [
            ".gitignore",
            "Makefile",
            "a/Upper.H",
            "a/Upper.CC",
            "a/alpha.h",
            "a/alpha.cc",
            "a/alpha.cpp",
            "a/alpha.m",
            "a/alpha.mm",
            "a/alpha.json",
            "a/alpha/sub.h",
            "a/alpha/sub.cc",
            "a/alpha_extra.h",
            "a/alpha_extra.cc",
            "a/beta.h",
            "a/beta.mm",
            "a/foo.test.h",
            "a/foo.test.cc",
            "b/gamma.h",
            "b/gamma.cpp"
        ])
    }

    func testHeaderFileSortingAppliedInDiffDocumentAndDeletedFiles() {
        let deletedHeader = FileDiff(
            oldPath: "src/Widget.h",
            newPath: "/dev/null",
            status: .deleted,
            language: .cpp,
            oldLines: nil,
            newLines: nil,
            rows: [],
            addedCount: 0,
            deletedCount: 1
        )
        let modifiedImpl = FileDiff(
            oldPath: "src/Widget.cc",
            newPath: "src/Widget.cc",
            status: .modified,
            language: .cpp,
            oldLines: nil,
            newLines: nil,
            rows: [],
            addedCount: 1,
            deletedCount: 0
        )

        let doc = DiffDocument(
            title: "Deleted header test",
            sourceDescription: "test",
            files: [modifiedImpl, deletedHeader]
        )
        XCTAssertEqual(doc.files.map(\.commentFilePath), ["src/Widget.h", "src/Widget.cc"])

        let rawDiff = """
        diff --git a/src/foo.cc b/src/foo.cc
        index 1111111..2222222 100644
        --- a/src/foo.cc
        +++ b/src/foo.cc
        @@ -1,1 +1,1 @@
        -int x = 1;
        +int x = 2;
        diff --git a/src/foo.h b/src/foo.h
        index 3333333..4444444 100644
        --- a/src/foo.h
        +++ b/src/foo.h
        @@ -1,1 +1,1 @@
        -extern int x;
        +extern const int x;
        diff --git a/src/bar.m b/src/bar.m
        index 5555555..6666666 100644
        --- a/src/bar.m
        +++ b/src/bar.m
        @@ -1,1 +1,1 @@
        -int y = 1;
        +int y = 2;
        diff --git a/src/bar.h b/src/bar.h
        index 7777777..8888888 100644
        --- a/src/bar.h
        +++ b/src/bar.h
        @@ -1,1 +1,1 @@
        -extern int y;
        +extern const int y;
        """

        let parsedDoc = DiffLoader.buildFromRawDiff(text: rawDiff, title: "Raw", sourceDescription: "raw")
        XCTAssertEqual(parsedDoc.files.map(\.newPath), [
            "src/bar.h",
            "src/bar.m",
            "src/foo.h",
            "src/foo.cc"
        ])
    }

    // MARK: - Commit Tooltip Body Formatting

    func testFormatBodyForTooltipUnwrapsAlphanumericSingleNewlines() {
        let raw = "This line wraps in the middle\nof a sentence and also wraps\nacross line 3\nwith a number."
        XCTAssertEqual(
            CommitInfo.formatBodyForTooltip(raw),
            "This line wraps in the middle of a sentence and also wraps across line 3 with a number."
        )
    }

    func testFormatBodyForTooltipPreservesPunctuationBeforeNewline() {
        let raw = "First sentence.\nSecond sentence!\nIs this third?\nItems:\n- alpha,\n- beta;\nDone)"
        XCTAssertEqual(
            CommitInfo.formatBodyForTooltip(raw),
            "First sentence.\nSecond sentence!\nIs this third?\nItems:\n- alpha,\n- beta;\nDone)"
        )
    }

    func testFormatBodyForTooltipPreservesMultipleConsecutiveNewlines() {
        let raw = "First paragraph wraps\nhere\n\nSecond paragraph wraps\ntoo\n\n\nThird paragraph."
        XCTAssertEqual(
            CommitInfo.formatBodyForTooltip(raw),
            "First paragraph wraps here\n\nSecond paragraph wraps too\n\n\nThird paragraph."
        )
    }

    func testFormatBodyForTooltipHandlesIndentedContinuationsAndBlankLines() {
        let raw = "- Bullet wraps onto\n  an indented line.\n\nFirst paragraph\n   \nSecond paragraph\n"
        XCTAssertEqual(
            CommitInfo.formatBodyForTooltip(raw),
            "- Bullet wraps onto an indented line.\n\nFirst paragraph\n   \nSecond paragraph\n"
        )
    }

    func testFormatBodyForTooltipNormalizesCRLFAndCommitInfoProperty() {
        let commit = CommitInfo(
            id: "abc1234",
            shortHash: "abc1234",
            subject: "Fix wrapping",
            body: "Line one\r\nline two.\r\n\r\nNext line\r\ncontinues."
        )
        XCTAssertEqual(
            commit.formattedBody,
            "Line one line two.\n\nNext line continues."
        )
        XCTAssertEqual(CommitInfo.formatBodyForTooltip(""), "")
    }

    func testFormatBodyForTooltipPreservesListsTrailersFencesAndHeadings() {
        // Unpunctuated unordered and ordered lists
        let lists = """
        Summary of changes
        - adds X
        - fixes Y that wraps onto
          a second line
        * star item
        1. first item
        2) second item
        """
        XCTAssertEqual(
            CommitInfo.formatBodyForTooltip(lists),
            """
            Summary of changes
            - adds X
            - fixes Y that wraps onto a second line
            * star item
            1. first item
            2) second item
            """
        )

        // Git trailers
        let trailers = """
        Bug: 12345
        Change-Id: I1a2b3c4d
        Signed-off-by: Alice <alice@example.com>
        """
        XCTAssertEqual(CommitInfo.formatBodyForTooltip(trailers), trailers)

        // Fenced code blocks, blockquotes, headings, and trailing spaces before newline
        let structured = """
        ## Overview
        Line with trailing space \ncontinues here
        > Quote line 1
        > Quote line 2
        ```swift
        let x = 1
        let y = 2
        ```
        After fence
        wraps normally.
        """
        XCTAssertEqual(
            CommitInfo.formatBodyForTooltip(structured),
            """
            ## Overview
            Line with trailing space continues here
            > Quote line 1
            > Quote line 2
            ```swift
            let x = 1
            let y = 2
            ```
            After fence wraps normally.
            """
        )

        // Indented code blocks (4 spaces or tab) are preserved
        let indentedCode = """
        Repro:

            $ swift build
            error in Foo
            make test
        """
        XCTAssertEqual(CommitInfo.formatBodyForTooltip(indentedCode), indentedCode)

        // Inline triple-backticks do not open a fence; tilde fences and shorter closing fences work;
        // lowercase word: and non-list markers (-1, *emphasis*, 1.2.3) still unwrap
        let edgeCases = """
        ```foo``` is deprecated
        and replaced by bar
        ~~~
        line 1
        line 2
        ~~~
        changes the behaviour of the
        parser: it now supports
        -1 offset and
        *emphasis* text in
        1.2.3 release.
        """
        XCTAssertEqual(
            CommitInfo.formatBodyForTooltip(edgeCases),
            """
            ```foo``` is deprecated and replaced by bar
            ~~~
            line 1
            line 2
            ~~~
            changes the behaviour of the parser: it now supports -1 offset and *emphasis* text in 1.2.3 release.
            """
        )
    }

    func testTreeSitterLineRangeHighlightingMatchesFullHighlightingOnRequestedLines() {
        let lines = [
            "import Foundation",
            "struct Sample {",
            "    let a: Int = 1",
            "    let b: String = \"hello\"",
            "    func compute(x: Int) -> Int {",
            "        // comment line",
            "        return x + a",
            "    }",
            "}"
        ]

        let full = TreeSitterEngine.shared.highlightLines(lines, language: .swift)
        let partial = TreeSitterEngine.shared.highlightLines(
            lines,
            language: .swift,
            lineRanges: [2..<4, 5..<7, 3..<4] // includes overlapping range to test merging
        )

        XCTAssertEqual(partial.count, lines.count)
        // Requested lines should match full-file highlighting exactly
        for row in [2, 3, 5, 6] {
            XCTAssertEqual(partial[row], full[row], "Mismatch on requested line \(row)")
            XCTAssertFalse(partial[row].isEmpty, "Expected syntax tokens on line \(row)")
        }
        // Unrequested lines should remain empty
        for row in [0, 1, 4, 7, 8] {
            XCTAssertTrue(partial[row].isEmpty, "Expected empty tokens on unrequested line \(row)")
        }
    }

    func testUnifiedDiffParserHunkHeaderEdgeCases() {
        let diff = """
        diff --git a/a.txt b/a.txt
        --- a/a.txt
        +++ b/a.txt
        @@ -1 +1 @@
        -old
        +new
        @@ -10,2 +10,3 @@ func contextHeader() {
         stay
        -gone
        +added1
        +added2
        """
        let patches = UnifiedDiffParser.parse(diff)
        XCTAssertEqual(patches.count, 1)
        XCTAssertEqual(patches[0].hunks.count, 2)

        let h0 = patches[0].hunks[0]
        XCTAssertEqual(h0.oldStart, 1)
        XCTAssertEqual(h0.oldCount, 1)
        XCTAssertEqual(h0.newStart, 1)
        XCTAssertEqual(h0.newCount, 1)
        XCTAssertEqual(h0.headerContext, "")

        let h1 = patches[0].hunks[1]
        XCTAssertEqual(h1.oldStart, 10)
        XCTAssertEqual(h1.oldCount, 2)
        XCTAssertEqual(h1.newStart, 10)
        XCTAssertEqual(h1.newCount, 3)
        XCTAssertEqual(h1.headerContext, "func contextHeader() {")
    }

    func testAdjacentCommitSHAsInterleavedByDistance() {
        let commits = (0..<10).map { i in
            CommitInfo(id: "sha-\(i)", shortHash: "sha-\(i)", subject: "Commit \(i)")
        }

        // Middle commit: 3 on each side, interleaved +1, -1, +2, -2, +3, -3
        let midCtx = BranchCommitContext(
            repoLocation: .local(repoRoot: "/tmp/repo"),
            branchName: "main",
            activeCommitSHA: "sha-4",
            commits: commits
        )
        XCTAssertEqual(
            midCtx.adjacentCommitSHAs(radius: 3),
            ["sha-5", "sha-3", "sha-6", "sha-2", "sha-7", "sha-1"]
        )

        // First commit: only forward neighbors
        let startCtx = BranchCommitContext(
            repoLocation: .local(repoRoot: "/tmp/repo"),
            branchName: "main",
            activeCommitSHA: "sha-0",
            commits: commits
        )
        XCTAssertEqual(startCtx.adjacentCommitSHAs(radius: 3), ["sha-1", "sha-2", "sha-3"])

        // Near end commit: clamped to bounds
        let endCtx = BranchCommitContext(
            repoLocation: .local(repoRoot: "/tmp/repo"),
            branchName: "main",
            activeCommitSHA: "sha-8",
            commits: commits
        )
        XCTAssertEqual(endCtx.adjacentCommitSHAs(radius: 3), ["sha-9", "sha-7", "sha-6", "sha-5"])

        // Edge cases: radius 0, missing active SHA, and single-commit list
        XCTAssertEqual(midCtx.adjacentCommitSHAs(radius: 0), [])
        let missingCtx = BranchCommitContext(
            repoLocation: .local(repoRoot: "/tmp/repo"),
            branchName: "main",
            activeCommitSHA: "nonexistent",
            commits: commits
        )
        XCTAssertEqual(missingCtx.adjacentCommitSHAs(radius: 3), [])
        let singleCtx = BranchCommitContext(
            repoLocation: .local(repoRoot: "/tmp/repo"),
            branchName: "main",
            activeCommitSHA: "sha-0",
            commits: [commits[0]]
        )
        XCTAssertEqual(singleCtx.adjacentCommitSHAs(radius: 3), [])
    }

    func testShouldExpandCommitsPaneOnLoadThreshold() {
        func makeContext(commitCount: Int) -> BranchCommitContext {
            let commits = (0..<commitCount).map { i in
                CommitInfo(
                    id: "sha-\(i)",
                    shortHash: "s\(i)",
                    subject: "Commit \(i)",
                    author: "Author",
                    date: "2026-01-01"
                )
            }
            return BranchCommitContext(
                repoLocation: .local(repoRoot: "/tmp/repo"),
                branchName: "main",
                activeCommitSHA: commits.first?.id ?? "",
                commits: commits
            )
        }

        XCTAssertEqual(BranchCommitContext.expandedPaneCommitThreshold, 4)
        XCTAssertFalse(makeContext(commitCount: 0).shouldExpandCommitsPaneOnLoad)
        XCTAssertFalse(makeContext(commitCount: 1).shouldExpandCommitsPaneOnLoad)
        XCTAssertFalse(makeContext(commitCount: 4).shouldExpandCommitsPaneOnLoad)
        XCTAssertTrue(makeContext(commitCount: 5).shouldExpandCommitsPaneOnLoad)
        XCTAssertTrue(makeContext(commitCount: 12).shouldExpandCommitsPaneOnLoad)
    }

    // MARK: - Text Selection & Tab Expansion

    func testTabExpansionAndOffsetRoundTrip() {
        let line = "\tlet\tx = 1"
        let expanded = TabExpansion.expand(line)
        XCTAssertEqual(expanded, "    let    x = 1")

        // '\t' at orig 0 -> exp 0..4, "let" at orig 1..4 -> exp 4..7, '\t' at orig 4 -> exp 7..11
        XCTAssertEqual(TabExpansion.expandedOffset(forOriginalOffset: 0, in: line), 0)
        XCTAssertEqual(TabExpansion.expandedOffset(forOriginalOffset: 1, in: line), 4)
        XCTAssertEqual(TabExpansion.expandedOffset(forOriginalOffset: 4, in: line), 7)
        XCTAssertEqual(TabExpansion.expandedOffset(forOriginalOffset: 5, in: line), 11)

        // Slicing preserves original literal tabs
        XCTAssertEqual(
            TabExpansion.sliceOriginal(line, expandedRange: CharacterRange(location: 4, length: 8)),
            "let\tx"
        )
        XCTAssertEqual(
            TabExpansion.sliceOriginal(line, expandedRange: CharacterRange(location: 0, length: 7)),
            "\tlet"
        )
        // Starting inside an expanded tab snaps cleanly to include the tab
        XCTAssertEqual(
            TabExpansion.sliceOriginal(line, expandedRange: CharacterRange(location: 2, length: 5)),
            "\tlet"
        )
    }

    func testDiffTextSelectionSingleLineReversedAndMultiline() {
        let rows: [(rowIndex: Int, fileID: String, oldText: String?, newText: String?)] = [
            (1, "f1", "let alpha = 1", "let alpha = 1"),
            (2, "f1", "let removed = 2", nil), // empty placeholder on .new side
            (3, "f1", "", ""),                 // real empty line on both sides
            (4, "f1", "\treturn alpha", "\treturn alpha + 1"),
            (5, "f2", "other file", "other file")
        ]

        // Single-line reversed drag (head < anchor)
        let singleReversed = DiffTextSelection(
            fileID: "f1",
            side: .new,
            anchor: DiffTextPosition(rowIndex: 1, column: 9),
            head: DiffTextPosition(rowIndex: 1, column: 4)
        )
        XCTAssertTrue(singleReversed.isSingleLine)
        XCTAssertEqual(singleReversed.extractText(from: rows), "alpha")
        XCTAssertEqual(
            singleReversed.slice(forRow: 1, fileID: "f1", side: .new, expandedUTF16Length: 13),
            DiffRowSelectionSlice(range: CharacterRange(location: 4, length: 5), extendsToLineEnd: false)
        )
        // Wrong side returns nil
        XCTAssertNil(singleReversed.slice(forRow: 1, fileID: "f1", side: .old, expandedUTF16Length: 13))

        // Multiline selection across a nil placeholder row (row 2) and a real empty line (row 3)
        let multiline = DiffTextSelection(
            fileID: "f1",
            side: .new,
            anchor: DiffTextPosition(rowIndex: 1, column: 4),
            head: DiffTextPosition(rowIndex: 4, column: 10) // "    return" -> "\treturn"
        )
        XCTAssertFalse(multiline.isSingleLine)
        // Row 2 has newText == nil so it is skipped; row 3 has "" so its newline is preserved
        XCTAssertEqual(multiline.extractText(from: rows), "alpha = 1\n\n\treturn")

        // Verify per-row slices
        XCTAssertEqual(
            multiline.slice(forRow: 1, fileID: "f1", side: .new, expandedUTF16Length: 13),
            DiffRowSelectionSlice(range: CharacterRange(location: 4, length: 9), extendsToLineEnd: true)
        )
        XCTAssertEqual(
            multiline.slice(forRow: 3, fileID: "f1", side: .new, expandedUTF16Length: 0),
            DiffRowSelectionSlice(range: CharacterRange(location: 0, length: 0), extendsToLineEnd: true)
        )
        XCTAssertEqual(
            multiline.slice(forRow: 4, fileID: "f1", side: .new, expandedUTF16Length: 19),
            DiffRowSelectionSlice(range: CharacterRange(location: 0, length: 10), extendsToLineEnd: false)
        )
        // File scoping: row from f2 is excluded
        XCTAssertNil(multiline.slice(forRow: 5, fileID: "f2", side: .new, expandedUTF16Length: 10))
    }

    func testDiffTextSelectionWordRange() {
        let line = "func hello_world(x: Int)   // café 😀"
        XCTAssertEqual(DiffTextSelection.wordRange(atUTF16Offset: 7, in: line), CharacterRange(location: 5, length: 11))
        XCTAssertEqual(DiffTextSelection.wordRange(atUTF16Offset: 16, in: line), CharacterRange(location: 16, length: 1)) // '('
        XCTAssertEqual(DiffTextSelection.wordRange(atUTF16Offset: 25, in: line), CharacterRange(location: 24, length: 3)) // '   '
        // Unicode accented word ("café" at UTF-16 offset 30..34)
        XCTAssertEqual(DiffTextSelection.wordRange(atUTF16Offset: 31, in: line), CharacterRange(location: 30, length: 4))
        // Non-BMP emoji ("😀" is a 2-unit UTF-16 surrogate pair at 35..37) — never split
        XCTAssertEqual(DiffTextSelection.wordRange(atUTF16Offset: 35, in: line), CharacterRange(location: 35, length: 2))
        XCTAssertEqual(DiffTextSelection.wordRange(atUTF16Offset: 36, in: line), CharacterRange(location: 35, length: 2))
        XCTAssertNil(DiffTextSelection.wordRange(atUTF16Offset: 0, in: ""))
    }

    // MARK: - Find in Diff

    func testDiffFindEngineSearchNavigationAndUnchangedDeduplication() {
        let rows: [DiffFindEngine.SearchableRow] = [
            .init(rowIndex: 1, kind: .unchanged, oldText: "let Foo = foo()", newText: "let Foo = foo()"),
            .init(rowIndex: 2, kind: .modified, oldText: "oldFoo()", newText: "newFoo()"),
            .init(rowIndex: 3, kind: .deleted, oldText: "\tfooBar", newText: nil),
            .init(rowIndex: 4, kind: .added, oldText: nil, newText: "FOO")
        ]

        // Case-insensitive search
        let ci = DiffFindEngine.search(query: "foo", caseSensitive: false, in: rows)
        // Row 1 (unchanged): 2 matches on .new (not double-counted), both panes visually highlighted
        // Row 2 (modified): 1 on .old, 1 on .new
        // Row 3 (deleted): 1 on .old (tab expanded: col 4..7)
        // Row 4 (added): 1 on .new
        XCTAssertEqual(ci.matches.count, 6)
        XCTAssertEqual(ci.oldMatchesByRow[1], [CharacterRange(location: 4, length: 3), CharacterRange(location: 10, length: 3)])
        XCTAssertEqual(ci.newMatchesByRow[1], [CharacterRange(location: 4, length: 3), CharacterRange(location: 10, length: 3)])
        XCTAssertEqual(ci.oldMatchesByRow[3], [CharacterRange(location: 4, length: 3)])
        XCTAssertNil(ci.newMatchesByRow[3])

        // On unchanged row 1, active match highlights both old and new panes
        XCTAssertEqual(ci.activeRange(forRow: 1, side: .new, rowKind: .unchanged, activeMatchIndex: 0), CharacterRange(location: 4, length: 3))
        XCTAssertEqual(ci.activeRange(forRow: 1, side: .old, rowKind: .unchanged, activeMatchIndex: 0), CharacterRange(location: 4, length: 3))

        // On modified row 2, active match index 2 is on .old only
        XCTAssertEqual(ci.activeRange(forRow: 2, side: .old, rowKind: .modified, activeMatchIndex: 2), CharacterRange(location: 3, length: 3))
        XCTAssertNil(ci.activeRange(forRow: 2, side: .new, rowKind: .modified, activeMatchIndex: 2))

        // Navigation helpers & wrap-around
        XCTAssertEqual(ci.firstMatchIndex(atOrAfterRow: 3), 4)
        XCTAssertEqual(ci.firstMatchIndex(atOrAfterRow: 99), 0)
        XCTAssertEqual(ci.nextMatchIndex(after: 5), 0)
        XCTAssertEqual(ci.previousMatchIndex(before: 0), 5)

        // Case-sensitive search
        let cs = DiffFindEngine.search(query: "Foo", caseSensitive: true, in: rows)
        // Row 1 ("Foo"), Row 2 old ("oldFoo"), Row 2 new ("newFoo") -> 3 matches
        XCTAssertEqual(cs.matches.count, 3)

        // Empty query
        let empty = DiffFindEngine.search(query: "", caseSensitive: false, in: rows)
        XCTAssertTrue(empty.matches.isEmpty)
    }

    // MARK: - Synchronized Dual-Pane Horizontal Scroll Metrics

    func testHorizontalScrollExpandedLengthAndViewportBounds() {
        XCTAssertEqual(HorizontalScrollMetrics.expandedUTF16Length(of: ""), 0)
        XCTAssertEqual(HorizontalScrollMetrics.expandedUTF16Length(of: "let x = 1"), 9)
        XCTAssertEqual(HorizontalScrollMetrics.expandedUTF16Length(of: "\t\treturn value"), 8 + 12)

        // Container 1020pt, inset 10pt -> card 1000pt -> halfW 500pt
        // Left pane code = 500 - 48 = 452pt; right pane code = (1000 - 500 - 1) - 48 = 451pt -> min = 451pt
        let viewportW = HorizontalScrollMetrics.codeViewportWidth(
            containerWidth: 1020,
            cardHorizontalInset: 10,
            gutterWidth: 48
        )
        XCTAssertEqual(viewportW, 451)

        // Short content fits without scrolling
        XCTAssertEqual(HorizontalScrollMetrics.maxOffset(contentWidth: 300, viewportWidth: viewportW), 0)
        // Long content yields exact scrollable range
        XCTAssertEqual(HorizontalScrollMetrics.maxOffset(contentWidth: 951, viewportWidth: viewportW), 500)
        // Tiny container never produces negative viewport width
        XCTAssertEqual(
            HorizontalScrollMetrics.codeViewportWidth(containerWidth: 40, cardHorizontalInset: 10, gutterWidth: 48),
            0
        )
    }

    func testHorizontalScrollDeltaClampingAndScrollerMapping() {
        // Precise trackpad delta: negative deltaX scrolls content left (increases offset)
        XCTAssertEqual(
            HorizontalScrollMetrics.updatedOffset(current: 0, deltaX: -40, isPrecise: true, stepWidth: 20, maxOffset: 200),
            40
        )
        // Clamps at maxOffset and 0
        XCTAssertEqual(
            HorizontalScrollMetrics.updatedOffset(current: 180, deltaX: -50, isPrecise: true, stepWidth: 20, maxOffset: 200),
            200
        )
        XCTAssertEqual(
            HorizontalScrollMetrics.updatedOffset(current: 20, deltaX: 50, isPrecise: true, stepWidth: 20, maxOffset: 200),
            0
        )
        // Non-precise wheel delta scales by stepWidth
        XCTAssertEqual(
            HorizontalScrollMetrics.updatedOffset(current: 10, deltaX: -3, isPrecise: false, stepWidth: 24, maxOffset: 200),
            82
        )

        // Scroller knob proportion and bidirectional value mapping
        XCTAssertEqual(HorizontalScrollMetrics.knobProportion(viewportWidth: 400, contentWidth: 800), 0.5, accuracy: 0.0001)
        XCTAssertEqual(HorizontalScrollMetrics.knobProportion(viewportWidth: 400, contentWidth: 200), 1.0, accuracy: 0.0001)
        XCTAssertEqual(HorizontalScrollMetrics.knobProportion(viewportWidth: 10, contentWidth: 10_000), 0.05, accuracy: 0.0001)

        XCTAssertEqual(HorizontalScrollMetrics.scrollerValue(offset: 125, maxOffset: 500), 0.25, accuracy: 0.0001)
        XCTAssertEqual(HorizontalScrollMetrics.offset(forScrollerValue: 0.25, maxOffset: 500), 125, accuracy: 0.0001)
        XCTAssertEqual(HorizontalScrollMetrics.scrollerValue(offset: 10, maxOffset: 0), 0, accuracy: 0.0001)
    }

    func testHorizontalScrollHitTestAccountsForOffsetInBothPanes() {
        let cardWidth: CGFloat = 1000 // halfW = 500, center divider at [500, 501)
        let gutterWidth: CGFloat = 48
        let textLeftPadding: CGFloat = 4
        let advance: CGFloat = 8

        // Inside left gutter -> nil
        XCTAssertNil(HorizontalScrollMetrics.hitTestColumn(
            localX: 20,
            cardWidth: cardWidth,
            gutterWidth: gutterWidth,
            textLeftPadding: textLeftPadding,
            horizontalScrollOffset: 80,
            advance: advance
        ))

        // On center 1pt divider -> nil
        XCTAssertNil(HorizontalScrollMetrics.hitTestColumn(
            localX: 500.5,
            cardWidth: cardWidth,
            gutterWidth: gutterWidth,
            textLeftPadding: textLeftPadding,
            horizontalScrollOffset: 80,
            advance: advance
        ))

        // Inside right gutter -> nil
        XCTAssertNil(HorizontalScrollMetrics.hitTestColumn(
            localX: 501 + 20,
            cardWidth: cardWidth,
            gutterWidth: gutterWidth,
            textLeftPadding: textLeftPadding,
            horizontalScrollOffset: 80,
            advance: advance
        ))

        // Left pane scrolled by 80pt (10 columns): pointer at first visible char -> col 10
        let leftHit = HorizontalScrollMetrics.hitTestColumn(
            localX: gutterWidth + textLeftPadding + 1,
            cardWidth: cardWidth,
            gutterWidth: gutterWidth,
            textLeftPadding: textLeftPadding,
            horizontalScrollOffset: 80,
            advance: advance
        )
        XCTAssertEqual(leftHit?.side, .old)
        XCTAssertEqual(leftHit?.column, 10)

        // Right pane scrolled by same 80pt (10 columns): pointer at same relative position -> col 10
        let rightHit = HorizontalScrollMetrics.hitTestColumn(
            localX: 501 + gutterWidth + textLeftPadding + 1,
            cardWidth: cardWidth,
            gutterWidth: gutterWidth,
            textLeftPadding: textLeftPadding,
            horizontalScrollOffset: 80,
            advance: advance
        )
        XCTAssertEqual(rightHit?.side, .new)
        XCTAssertEqual(rightHit?.column, 10)
    }

    func testStickyFileHeaderStateLifecycleAndPushOff() {
        let sections = [
            StickyFileSection(fileID: "file-a", headerMinY: 14, headerHeight: 36, stickyEndY: 250),
            StickyFileSection(fileID: "file-b", headerMinY: 272, headerHeight: 36, stickyEndY: 500),
        ]

        // Above first header (including rubber-band overscroll and exact flush position) -> not pinned
        XCTAssertNil(StickyFileHeaderLayout.state(forScrollTopY: -20, sections: sections))
        XCTAssertNil(StickyFileHeaderLayout.state(forScrollTopY: 0, sections: sections))
        XCTAssertNil(StickyFileHeaderLayout.state(forScrollTopY: 14, sections: sections))

        // Just past header top: pinned at yOffset 0, shadow fading in (4/8 = 0.5)
        let fadingIn = StickyFileHeaderLayout.state(forScrollTopY: 18, sections: sections)
        XCTAssertEqual(fadingIn?.fileID, "file-a")
        XCTAssertEqual(fadingIn?.yOffset ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(fadingIn?.visibleHeight ?? -1, 36, accuracy: 0.0001)
        XCTAssertEqual(fadingIn?.shadowProgress ?? -1, 0.5, accuracy: 0.0001)

        // Deep inside first file: pinned flush with full shadow
        let pinned = StickyFileHeaderLayout.state(forScrollTopY: 100, sections: sections)
        XCTAssertEqual(pinned?.fileID, "file-a")
        XCTAssertEqual(pinned?.yOffset ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(pinned?.shadowProgress ?? -1, 1.0, accuracy: 0.0001)

        // Approaching end of first file (remainingBelowHeader = 250 - (210 + 36) = 4 -> shadow 0.5)
        let fadingOut = StickyFileHeaderLayout.state(forScrollTopY: 210, sections: sections)
        XCTAssertEqual(fadingOut?.fileID, "file-a")
        XCTAssertEqual(fadingOut?.yOffset ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(fadingOut?.shadowProgress ?? -1, 0.5, accuracy: 0.0001)

        // Pushing off at end of first file (stickyEndY - headerHeight = 214; at 224, yOffset = -10)
        let pushingOff = StickyFileHeaderLayout.state(forScrollTopY: 224, sections: sections)
        XCTAssertEqual(pushingOff?.fileID, "file-a")
        XCTAssertEqual(pushingOff?.yOffset ?? 0, -10, accuracy: 0.0001)
        XCTAssertEqual(pushingOff?.visibleHeight ?? -1, 26, accuracy: 0.0001)
        XCTAssertEqual(pushingOff?.shadowProgress ?? -1, 0, accuracy: 0.0001)

        // Completely past first file (in footer/spacer gap before file-b) -> hidden
        XCTAssertNil(StickyFileHeaderLayout.state(forScrollTopY: 250, sections: sections))
        XCTAssertNil(StickyFileHeaderLayout.state(forScrollTopY: 265, sections: sections))
        XCTAssertNil(StickyFileHeaderLayout.state(forScrollTopY: 272, sections: sections))

        // Inside second file -> pins file-b
        let secondPinned = StickyFileHeaderLayout.state(forScrollTopY: 310, sections: sections)
        XCTAssertEqual(secondPinned?.fileID, "file-b")
        XCTAssertEqual(secondPinned?.yOffset ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(secondPinned?.shadowProgress ?? -1, 1.0, accuracy: 0.0001)

        // Past last file -> hidden
        XCTAssertNil(StickyFileHeaderLayout.state(forScrollTopY: 500, sections: sections))
        XCTAssertNil(StickyFileHeaderLayout.state(forScrollTopY: 600, sections: sections))

        // Direct single-section lookup matches array lookup and rejects scrollTopY <= headerMinY
        let sectionA = sections[0]
        XCTAssertNil(StickyFileHeaderLayout.state(forScrollTopY: 14, section: sectionA))
        XCTAssertEqual(
            StickyFileHeaderLayout.state(forScrollTopY: 224, section: sectionA),
            pushingOff
        )
        XCTAssertNil(StickyFileHeaderLayout.state(forScrollTopY: 250, section: sectionA))
    }

    func testStickyFileHeaderCenteredScrollAccountsForPinnedHeader() {
        // Row hidden directly behind the 36pt sticky header MUST trigger a scroll
        let behindHeader = StickyFileHeaderLayout.centeredScrollY(
            forRowMinY: 205,
            rowMaxY: 223,
            visibleMinY: 200,
            visibleHeight: 600,
            stickyHeaderHeight: 36
        )
        XCTAssertNotNil(behindHeader)
        // Row midY = 214; unobstructed center is 36 + (600 - 36)/2 = 318 -> targetY = 214 - 318 = -104
        XCTAssertEqual(behindHeader ?? 0, -104, accuracy: 0.0001)

        // Row comfortably in the middle of the unobstructed viewport -> no scroll needed
        let alreadyComfortable = StickyFileHeaderLayout.centeredScrollY(
            forRowMinY: 450,
            rowMaxY: 468,
            visibleMinY: 200,
            visibleHeight: 600,
            stickyHeaderHeight: 36
        )
        XCTAssertNil(alreadyComfortable)

        // Short viewport (120pt): row placed at top of viewport is behind 36pt header -> centers below header
        let shortViewport = StickyFileHeaderLayout.centeredScrollY(
            forRowMinY: 510,
            rowMaxY: 528,
            visibleMinY: 500,
            visibleHeight: 120,
            stickyHeaderHeight: 36
        )
        XCTAssertNotNil(shortViewport)
        if let targetY = shortViewport {
            // Row midY (519) should land at targetY + 36 + (120 - 36)/2 = targetY + 78
            XCTAssertEqual(519 - targetY, 78, accuracy: 0.0001)
            XCTAssertGreaterThan(510 - targetY, 36)
        }
    }

    // MARK: - BinaryChangeMonitor & MCP Graceful Auto-Exit

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T

        init(_ value: T) {
            self.value = value
        }

        func withLock<R>(_ body: (inout T) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }
    }

    private func readPipeUntil(fd: Int32, contains needle: String, timeout: TimeInterval = 2.0) -> String {
        var collected = ""
        var buf = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline && !collected.contains(needle) {
            let remainingMs = max(1, Int32(deadline.timeIntervalSinceNow * 1000))
            if !waitReadable(fd, timeoutMs: remainingMs) { break }
            let n = readFD(fd, &buf)
            if n <= 0 { break }
            collected += String(decoding: buf[0..<n], as: UTF8.self)
        }
        return collected
    }

    func testBinaryChangeMonitorDetectsAtomicBundleSwap() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("udiff-monitor-swap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let targetApp = tmpRoot.appendingPathComponent("μdiff.app", isDirectory: true)
        let targetBinDir = targetApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let targetBin = targetBinDir.appendingPathComponent("udiff")
        try FileManager.default.createDirectory(at: targetBinDir, withIntermediateDirectories: true)
        try Data("v1".utf8).write(to: targetBin)

        let stageApp = tmpRoot.appendingPathComponent(".μdiff.app.staging", isDirectory: true)
        let stageBinDir = stageApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let stageBin = stageBinDir.appendingPathComponent("udiff")
        try FileManager.default.createDirectory(at: stageBinDir, withIntermediateDirectories: true)
        try Data("v2-updated".utf8).write(to: stageBin)

        let changed = expectation(description: "BinaryChangeMonitor fires on atomic bundle swap")
        let fireCount = LockedBox(0)

        let monitor = BinaryChangeMonitor(path: targetBin.path, pollInterval: 0.1, settleDelay: 0.02) {
            let count = fireCount.withLock { count -> Int in
                count += 1
                return count
            }
            if count == 1 {
                changed.fulfill()
            }
        }
        monitor.start()
        defer { monitor.stop() }

        // Allow monitor startup to register vnode/stat snapshot before swapping
        Thread.sleep(forTimeInterval: 0.05)

        // Atomically swap bundle directories just like scripts/build-app.sh --install
        #if os(Windows)
        // Windows has no directory swap; an installer moves the old folder aside, then the new one in.
        let retiredApp = tmpRoot.appendingPathComponent("retired", isDirectory: true)
        try FileManager.default.moveItem(at: targetApp, to: retiredApp)
        try FileManager.default.moveItem(at: stageApp, to: targetApp)
        #else
        let swapRC = stageApp.path.withCString { src in
            targetApp.path.withCString { dst in
                renamex_np(src, dst, UInt32(RENAME_SWAP))
            }
        }
        XCTAssertEqual(swapRC, 0, "renamex_np(RENAME_SWAP) should succeed on macOS")
        try FileManager.default.removeItem(at: stageApp)
        #endif

        wait(for: [changed], timeout: 15.0)
        XCTAssertEqual(try String(contentsOf: targetBin, encoding: .utf8), "v2-updated")
        XCTAssertEqual(fireCount.withLock { $0 }, 1)
    }

    func testBinaryChangeMonitorDetectsInPlaceWrite() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("udiff-monitor-write-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let bin = tmpRoot.appendingPathComponent("udiff")
        try Data("initial".utf8).write(to: bin)

        let changed = expectation(description: "BinaryChangeMonitor fires on in-place write")
        let monitor = BinaryChangeMonitor(path: bin.path, pollInterval: 1.0, settleDelay: 0.02) {
            changed.fulfill()
        }
        monitor.start()
        defer { monitor.stop() }

        Thread.sleep(forTimeInterval: 0.05)
        try Data("modified-binary".utf8).write(to: bin)

        wait(for: [changed], timeout: 15.0)
    }

    func testMCPServerGracefulExitWhenIdle() {
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        XCTAssertEqual(makeTestPipe(&inPipe), 0)
        XCTAssertEqual(makeTestPipe(&outPipe), 0)
        let inReadFD = inPipe[0]
        let inWriteFD = inPipe[1]
        let outReadFD = outPipe[0]
        let outWriteFD = outPipe[1]
        defer {
            closeFD(inWriteFD); closeFD(inReadFD) // writer first: EOF releases a blocked reader
            closeFD(outReadFD); closeFD(outWriteFD)
        }

        let server = MCPServer { _ in IPCResponse(ok: true) }
        let loopExited = expectation(description: "MCP stdio loop exits cleanly when idle")

        DispatchQueue.global(qos: .userInitiated).async {
            server.runStdioLoop(inputFD: inReadFD, outputFD: outWriteFD)
            loopExited.fulfill()
        }

        let ping = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n"
        writeFD(inWriteFD, ping)

        let response = readPipeUntil(fd: outReadFD, contains: "\"id\":1")
        XCTAssertTrue(response.contains("\"id\":1"))

        // Trigger graceful exit while stdin pipe is still open
        server.requestGracefulExit()
        wait(for: [loopExited], timeout: 2.0)
    }

    func testMCPServerGracefulExitDefersUntilActiveReviewFinishes() {
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        XCTAssertEqual(makeTestPipe(&inPipe), 0)
        XCTAssertEqual(makeTestPipe(&outPipe), 0)
        let inReadFD = inPipe[0]
        let inWriteFD = inPipe[1]
        let outReadFD = outPipe[0]
        let outWriteFD = outPipe[1]
        defer {
            closeFD(inWriteFD); closeFD(inReadFD) // writer first: EOF releases a blocked reader
            closeFD(outReadFD); closeFD(outWriteFD)
        }

        let reviewStarted = DispatchSemaphore(value: 0)
        let releaseReview = DispatchSemaphore(value: 0)
        let server = MCPServer { request in
            reviewStarted.signal()
            releaseReview.wait()
            let result = ReviewSessionResult(
                id: request.id,
                title: "Test Review",
                source: "/tmp/repo",
                status: "submitted",
                comments: []
            )
            return IPCResponse(ok: true, review: result)
        }

        let loopExited = expectation(description: "MCP stdio loop exits after active review completes")
        let didExit = LockedBox(false)

        DispatchQueue.global(qos: .userInitiated).async {
            server.runStdioLoop(inputFD: inReadFD, outputFD: outWriteFD)
            didExit.withLock { $0 = true }
            loopExited.fulfill()
        }

        // Start a blocking review_diff call
        let reviewReq = "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"review_diff\",\"arguments\":{\"repo\":\"/tmp/repo\"}}}\n"
        writeFD(inWriteFD, reviewReq)
        XCTAssertEqual(reviewStarted.wait(timeout: .now() + 2.0), .success)

        // Request graceful exit while review is active — server must NOT exit yet
        server.requestGracefulExit()

        // Verify server stays responsive to ping while waiting for review
        let ping = "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"ping\"}\n"
        writeFD(inWriteFD, ping)
        let pingResp = readPipeUntil(fd: outReadFD, contains: "\"id\":11")
        XCTAssertTrue(pingResp.contains("\"id\":11"))
        XCTAssertFalse(didExit.withLock { $0 }, "MCPServer should not exit while review_diff is in flight")

        // Finish the review and verify both response delivery and clean loop exit
        releaseReview.signal()
        let reviewResp = readPipeUntil(fd: outReadFD, contains: "\"id\":10")
        XCTAssertTrue(reviewResp.contains("\"id\":10"))
        XCTAssertTrue(reviewResp.contains("Test Review"))

        wait(for: [loopExited], timeout: 2.0)
    }

    func testMCPServerGracefulExitDefersUntilBackgroundTaskCompletesAndDeliversResult() throws {
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        XCTAssertEqual(makeTestPipe(&inPipe), 0)
        XCTAssertEqual(makeTestPipe(&outPipe), 0)
        let inReadFD = inPipe[0]
        let inWriteFD = inPipe[1]
        let outReadFD = outPipe[0]
        let outWriteFD = outPipe[1]
        defer {
            closeFD(inWriteFD); closeFD(inReadFD) // writer first: EOF releases a blocked reader
            closeFD(outReadFD); closeFD(outWriteFD)
        }

        let reviewStarted = DispatchSemaphore(value: 0)
        let releaseReview = DispatchSemaphore(value: 0)
        let server = MCPServer(taskResultGraceSeconds: 2.0) { request in
            reviewStarted.signal()
            releaseReview.wait()
            let result = ReviewSessionResult(
                id: request.id,
                title: "Task Review",
                source: "/tmp/repo",
                status: "submitted",
                comments: []
            )
            return IPCResponse(ok: true, review: result)
        }

        let loopExited = expectation(description: "MCP stdio loop exits after background task result is delivered")
        DispatchQueue.global(qos: .userInitiated).async {
            server.runStdioLoop(inputFD: inReadFD, outputFD: outWriteFD)
            loopExited.fulfill()
        }

        // Start a task-augmented review_diff call
        let taskReq = "{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"tools/call\",\"params\":{\"name\":\"review_diff\",\"arguments\":{\"repo\":\"/tmp/repo\"},\"task\":{}}}\n"
        writeFD(inWriteFD, taskReq)

        let createChunk = readPipeUntil(fd: outReadFD, contains: "\n")
        let createLine = createChunk.components(separatedBy: "\n").first ?? ""
        let createJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(createLine.utf8)) as? [String: Any]
        )
        let taskDict = try XCTUnwrap((createJSON["result"] as? [String: Any])?["task"] as? [String: Any])
        let taskID = try XCTUnwrap(taskDict["taskId"] as? String)

        XCTAssertEqual(reviewStarted.wait(timeout: .now() + 2.0), .success)

        // Request graceful exit while background task is working
        server.requestGracefulExit()

        // Complete the review, then fetch tasks/result — server should still be alive to serve it
        releaseReview.signal()

        let resultReq = "{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"tasks/result\",\"params\":{\"taskId\":\"\(taskID)\"}}\n"
        writeFD(inWriteFD, resultReq)

        let collected = readPipeUntil(fd: outReadFD, contains: "\"id\":21")
        XCTAssertTrue(collected.contains("\"id\":21"))
        XCTAssertTrue(collected.contains("Task Review"))

        wait(for: [loopExited], timeout: 2.0)
    }

    // MARK: - Comment Markdown Parser

    func testCommentMarkdownParserInlineStyles() {
        let text = "hello *world* and **strong** and _italic_ and ~~old~~ and `code`"
        let spans = CommentMarkdownParser.parse(text)
        let ns = text as NSString

        XCTAssertEqual(spans.count, 5)

        XCTAssertEqual(spans[0].kind, .bold)
        XCTAssertEqual(ns.substring(with: NSRange(location: spans[0].contentRange.location, length: spans[0].contentRange.length)), "world")
        XCTAssertEqual(ns.substring(with: NSRange(location: spans[0].openDelimiterRange.location, length: spans[0].openDelimiterRange.length)), "*")
        XCTAssertEqual(ns.substring(with: NSRange(location: spans[0].closeDelimiterRange.location, length: spans[0].closeDelimiterRange.length)), "*")

        XCTAssertEqual(spans[1].kind, .bold)
        XCTAssertEqual(ns.substring(with: NSRange(location: spans[1].contentRange.location, length: spans[1].contentRange.length)), "strong")

        XCTAssertEqual(spans[2].kind, .italic)
        XCTAssertEqual(ns.substring(with: NSRange(location: spans[2].contentRange.location, length: spans[2].contentRange.length)), "italic")

        XCTAssertEqual(spans[3].kind, .strikethrough)
        XCTAssertEqual(ns.substring(with: NSRange(location: spans[3].contentRange.location, length: spans[3].contentRange.length)), "old")

        XCTAssertEqual(spans[4].kind, .inlineCode)
        XCTAssertEqual(ns.substring(with: NSRange(location: spans[4].contentRange.location, length: spans[4].contentRange.length)), "code")
    }

    func testCommentMarkdownParserAvoidsFalsePositives() {
        // Math multiplication, snake_case identifiers, *args/**kwargs, intra-word asterisks, unclosed delimiters, and markdown inside inline code
        let text = "2 * 3 * 4, my_var_name, *args, **kwargs, foo*bar*baz, *unclosed, `*not bold* _not italic_`"
        let spans = CommentMarkdownParser.parse(text)
        let ns = text as NSString

        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans[0].kind, .inlineCode)
        XCTAssertEqual(ns.substring(with: NSRange(location: spans[0].contentRange.location, length: spans[0].contentRange.length)), "*not bold* _not italic_")
    }

    func testCommentMarkdownParserFencedCodeBlockAndMixedText() {
        let text = """
        Check *this*:
        ```swift
        let x = a * b
        let my_var = `raw`
        ```
        Then `done`!
        """
        let spans = CommentMarkdownParser.parse(text)
        let ns = text as NSString

        XCTAssertEqual(spans.count, 3)
        XCTAssertEqual(spans[0].kind, .bold)
        XCTAssertEqual(ns.substring(with: NSRange(location: spans[0].contentRange.location, length: spans[0].contentRange.length)), "this")

        XCTAssertEqual(spans[1].kind, .codeBlock(language: "swift"))
        XCTAssertEqual(
            ns.substring(with: NSRange(location: spans[1].contentRange.location, length: spans[1].contentRange.length)),
            "let x = a * b\nlet my_var = `raw`"
        )
        XCTAssertEqual(
            ns.substring(with: NSRange(location: spans[1].openDelimiterRange.location, length: spans[1].openDelimiterRange.length)),
            "```swift"
        )
        XCTAssertEqual(
            ns.substring(with: NSRange(location: spans[1].closeDelimiterRange.location, length: spans[1].closeDelimiterRange.length)),
            "```"
        )

        XCTAssertEqual(spans[2].kind, .inlineCode)
        XCTAssertEqual(ns.substring(with: NSRange(location: spans[2].contentRange.location, length: spans[2].contentRange.length)), "done")
    }

    // MARK: - Added & Deleted Files

    func testDeletedFileElidedByDefaultAndExpandedWithExpandAll() {
        let patchText = """
        diff --git a/Sources/OldFile.swift b/Sources/OldFile.swift
        deleted file mode 100644
        index 1111111..0000000
        --- a/Sources/OldFile.swift
        +++ /dev/null
        @@ -1,5 +0,0 @@
        -import Foundation
        -
        -func legacy() -> Int {
        -    return 42
        -}
        """
        let patches = UnifiedDiffParser.parse(patchText)
        XCTAssertEqual(patches.count, 1)
        XCTAssertEqual(patches[0].status, .deleted)

        let oldLines = ["import Foundation", "", "func legacy() -> Int {", "    return 42", "}"]
        let file = SideBySideBuilder.buildFileDiff(from: patches[0], oldLines: oldLines, newLines: nil)
        XCTAssertEqual(file.status, .deleted)
        XCTAssertEqual(file.deletedCount, 5)
        XCTAssertEqual(file.addedCount, 0)
        XCTAssertEqual(file.rows.count, 5)

        // Default display items: single collapsed divider hiding all rows
        let collapsed = SideBySideBuilder.buildDisplayItems(for: file, contextLines: 6)
        XCTAssertEqual(collapsed.count, 1)
        guard case .divider(let div) = collapsed[0] else {
            return XCTFail("Expected deleted file to be elided behind a collapsed divider")
        }
        XCTAssertEqual(div.gapIndex, 0)
        XCTAssertEqual(div.hiddenLineCount, 5)
        XCTAssertEqual(div.rowRange, 0..<5)
        XCTAssertFalse(div.isUnloaded)
        XCTAssertFalse(div.canExpandDown)
        XCTAssertFalse(div.canExpandUp)

        // Clicking +all reveals the whole deleted file
        let expanded = SideBySideBuilder.buildDisplayItems(
            for: file,
            contextLines: 6,
            expansions: [0: GapExpansion(expandAll: true)]
        )
        XCTAssertEqual(expanded.count, 5)
        for (idx, item) in expanded.enumerated() {
            guard case .row(let row) = item else {
                return XCTFail("Expected row at index \(idx)")
            }
            XCTAssertEqual(row.kind, .deleted)
            XCTAssertEqual(row.oldLineNumber, idx + 1)
            XCTAssertNil(row.newLineNumber)
        }

        // Also works for standalone patches without oldLines
        let standaloneFile = SideBySideBuilder.buildFileDiff(from: patches[0], oldLines: nil, newLines: nil)
        let standaloneCollapsed = SideBySideBuilder.buildDisplayItems(for: standaloneFile, contextLines: 6)
        XCTAssertEqual(standaloneCollapsed.count, 1)
        if case .divider(let sDiv) = standaloneCollapsed[0] {
            XCTAssertFalse(sDiv.isUnloaded)
            XCTAssertEqual(sDiv.hiddenLineCount, 5)
        } else {
            XCTFail("Expected standalone deleted file to be elided behind a divider")
        }
        let standaloneExpanded = SideBySideBuilder.buildDisplayItems(
            for: standaloneFile,
            contextLines: 6,
            expansions: [0: GapExpansion(expandAll: true)]
        )
        XCTAssertEqual(standaloneExpanded.count, 5)
    }

    func testAddedFileShowsFullContentsInDisplayItems() {
        let patchText = """
        diff --git a/Sources/NewFile.swift b/Sources/NewFile.swift
        new file mode 100644
        index 0000000..1111111
        --- /dev/null
        +++ b/Sources/NewFile.swift
        @@ -0,0 +1,3 @@
        +import Foundation
        +
        +let greeting = "hello"
        """
        let patches = UnifiedDiffParser.parse(patchText)
        XCTAssertEqual(patches.count, 1)
        XCTAssertEqual(patches[0].status, .added)

        let newLines = ["import Foundation", "", "let greeting = \"hello\""]
        let file = SideBySideBuilder.buildFileDiff(from: patches[0], oldLines: nil, newLines: newLines)
        XCTAssertEqual(file.status, .added)
        XCTAssertEqual(file.addedCount, 3)
        XCTAssertEqual(file.deletedCount, 0)

        let items = SideBySideBuilder.buildDisplayItems(for: file, contextLines: 6)
        XCTAssertEqual(items.count, 3)
        for (idx, item) in items.enumerated() {
            guard case .row(let row) = item else {
                return XCTFail("Expected all added lines to be visible without dividers")
            }
            XCTAssertEqual(row.kind, .added)
            XCTAssertNil(row.oldLineNumber)
            XCTAssertEqual(row.newLineNumber, idx + 1)
            XCTAssertEqual(row.newText, newLines[idx])
        }
    }

    func testLoadLocalGitWorkingTreeIncludesUntrackedAddedAndDeletedFiles() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("udiff-added-deleted-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let repoPath = tmpDir.path
        _ = try DiffLoader.runGit(["init"], cwd: repoPath)
        _ = try DiffLoader.runGit(["config", "user.email", "test@example.com"], cwd: repoPath)
        _ = try DiffLoader.runGit(["config", "user.name", "Test User"], cwd: repoPath)

        // Initial commit with a tracked file and .gitignore
        try "ignored.log\n".write(to: tmpDir.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "line 1\nline 2\nline 3\n".write(to: tmpDir.appendingPathComponent("obsolete.swift"), atomically: true, encoding: .utf8)
        _ = try DiffLoader.runGit(["add", "."], cwd: repoPath)
        _ = try DiffLoader.runGit(["commit", "-m", "Initial commit"], cwd: repoPath)

        // 1) Only an untracked file (no tracked modifications) -> must load Working Tree, not fall back to HEAD
        let subdir = tmpDir.appendingPathComponent("Sources", isDirectory: true)
        try fm.createDirectory(at: subdir, withIntermediateDirectories: true)
        try "struct BrandNew {\n    let x = 1\n}\n".write(
            to: subdir.appendingPathComponent("BrandNew.swift"),
            atomically: true,
            encoding: .utf8
        )
        try "should be ignored\n".write(to: tmpDir.appendingPathComponent("ignored.log"), atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01]).write(to: tmpDir.appendingPathComponent("icon.bin"))
        let linkPath = tmpDir.appendingPathComponent("link.txt").path
        #if os(Windows)
        // Creating symlinks needs Developer Mode or elevation, so only check them where that's possible.
        // The target is relative because an absolute one gains a drive letter.
        let linkTarget = "Sources/BrandNew.swift"
        let hasSymlink = (try? fm.createSymbolicLink(atPath: linkPath, withDestinationPath: linkTarget)) != nil
        #else
        let linkTarget = "/etc/hosts"
        let hasSymlink = true
        try fm.createSymbolicLink(atPath: linkPath, withDestinationPath: linkTarget)
        #endif

        let docOnlyUntracked = try DiffLoader.loadLocalGit(repoPath: repoPath, revSpec: nil, customTitle: nil)
        XCTAssertEqual(docOnlyUntracked.title, "Working Tree")
        XCTAssertFalse(docOnlyUntracked.files.contains(where: { $0.newPath == "ignored.log" }))

        let addedFile = try XCTUnwrap(docOnlyUntracked.files.first(where: { $0.newPath == "Sources/BrandNew.swift" }))
        XCTAssertEqual(addedFile.status, .added)
        XCTAssertEqual(addedFile.addedCount, 3)
        XCTAssertEqual(addedFile.deletedCount, 0)
        XCTAssertEqual(addedFile.newLines, ["struct BrandNew {", "    let x = 1", "}"])
        XCTAssertEqual(SideBySideBuilder.buildDisplayItems(for: addedFile).count, 3)

        if hasSymlink {
            let symlinkFile = try XCTUnwrap(docOnlyUntracked.files.first(where: { $0.newPath == "link.txt" }))
            XCTAssertEqual(symlinkFile.status, .added)
            XCTAssertEqual(symlinkFile.newLines, [linkTarget])
        }

        let binaryFile = try XCTUnwrap(docOnlyUntracked.files.first(where: { $0.newPath == "icon.bin" }))
        XCTAssertEqual(binaryFile.status, .binary)

        // 2) Now also delete the tracked file -> both added and deleted files should appear
        try fm.removeItem(at: tmpDir.appendingPathComponent("obsolete.swift"))
        let docBoth = try DiffLoader.loadLocalGit(repoPath: repoPath, revSpec: nil, customTitle: nil)
        XCTAssertEqual(docBoth.title, "Working Tree")
        XCTAssertNotNil(docBoth.files.first(where: { $0.newPath == "Sources/BrandNew.swift" && $0.status == .added }))

        let deletedFile = try XCTUnwrap(docBoth.files.first(where: { $0.oldPath == "obsolete.swift" }))
        XCTAssertEqual(deletedFile.status, .deleted)
        XCTAssertEqual(deletedFile.deletedCount, 3)
        let deletedDisplay = SideBySideBuilder.buildDisplayItems(for: deletedFile)
        XCTAssertEqual(deletedDisplay.count, 1)
        if case .divider(let div) = deletedDisplay[0] {
            XCTAssertEqual(div.hiddenLineCount, 3)
            XCTAssertFalse(div.isUnloaded)
        } else {
            XCTFail("Expected deleted file to be elided by default")
        }
        let expandedDeleted = SideBySideBuilder.buildDisplayItems(
            for: deletedFile,
            expansions: [0: GapExpansion(expandAll: true)]
        )
        XCTAssertEqual(expandedDeleted.count, 3)
    }

    func testLoadLocalGitSourceDescriptionDistinguishesWorkingTreeFromHEAD() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("udiff-wt-source-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let repoPath = tmpDir.path
        let standardizedRoot = URL(fileURLWithPath: repoPath).standardizedFileURL.path
        _ = try DiffLoader.runGit(["init"], cwd: repoPath)
        _ = try DiffLoader.runGit(["config", "user.email", "test@example.com"], cwd: repoPath)
        _ = try DiffLoader.runGit(["config", "user.name", "Test User"], cwd: repoPath)

        // Simulate a colocated jj+git repo
        try fm.createDirectory(at: tmpDir.appendingPathComponent(".jj", isDirectory: true), withIntermediateDirectories: true)
        try "hello\n".write(to: tmpDir.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        _ = try DiffLoader.runGit(["add", "file.txt"], cwd: repoPath)
        _ = try DiffLoader.runGit(["commit", "-m", "Initial"], cwd: repoPath)

        // Clean working tree falls back to HEAD
        let cleanDoc = try DiffLoader.loadLocalGit(repoPath: repoPath, revSpec: nil, customTitle: "Custom")
        XCTAssertEqual(cleanDoc.sourceDescription, "\(standardizedRoot) (HEAD)")
        XCTAssertEqual(cleanDoc.title, "Custom")

        // Dirty unstaged working tree reports (working tree), not (HEAD)
        try "hello\nworld\n".write(to: tmpDir.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        let dirtyDoc = try DiffLoader.loadLocalGit(repoPath: repoPath, revSpec: nil, customTitle: "Review: Dirty")
        XCTAssertEqual(dirtyDoc.sourceDescription, "\(standardizedRoot) (working tree)")
        XCTAssertEqual(dirtyDoc.files.count, 1)
        XCTAssertEqual(dirtyDoc.files[0].addedCount, 1)

        // Explicit HEAD still reports (HEAD) even while working tree is dirty
        let explicitHeadDoc = try DiffLoader.loadLocalGit(repoPath: repoPath, revSpec: "HEAD", customTitle: nil)
        XCTAssertEqual(explicitHeadDoc.sourceDescription, "\(standardizedRoot) (HEAD)")
    }

    func testIPCServerRejectsDuplicateStartWithoutUnlinkingActiveSocket() throws {
        let sockPath = NSTemporaryDirectory() + "udiff-lock-test-\(UUID().uuidString.prefix(8)).sock"
        defer {
            unlink(sockPath)
            unlink(sockPath + ".lock")
        }

        let server1 = IPCServer(socketPath: sockPath) { _, reply in
            reply(IPCResponse(ok: true))
        }
        try server1.start()
        defer { server1.stop() }

        let server2 = IPCServer(socketPath: sockPath) { _, reply in
            reply(IPCResponse(ok: false, error: "wrong server"))
        }
        XCTAssertThrowsError(try server2.start()) { error in
            guard case IPCError.alreadyRunning = error else {
                return XCTFail("Expected IPCError.alreadyRunning, got \(error)")
            }
        }

        // Original server's socket must still be intact and responsive
        let req = IPCRequest(source: .rawDiff(text: "", title: "Ping"), waitForReview: false)
        let resp = try IPCClient.send(req, socketPath: sockPath)
        XCTAssertTrue(resp.ok)
    }
}
