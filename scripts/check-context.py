"""Check frozen context, bounded excerpts and specialist routing without provider calls."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parent.parent
binary = str(Path(sys.argv[1]).resolve())
source = ''.join(file.read_text() for file in sorted((root / 'Sources/AIReviewerWatcher').glob('*.swift')))

with tempfile.TemporaryDirectory(prefix='ai-reviewer-context-') as temporary:
    home = Path(temporary)
    repo = home / 'repo'
    repo.mkdir()
    def git(*args):
        return subprocess.check_output(['git', '-C', str(repo), *args], text=True).strip()
    git('init', '-q')
    git('config', 'user.name', 'Context test')
    git('config', 'user.email', 'context@example.invalid')
    def put(path, text):
        file = repo / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)
    put('AGENTS.md', 'FROZEN instruction\n')
    put('ledger.md', '# Ledger\nIntro\n## Shell\nSHELL\n## Links\nLINKS\n## Other\nSECRET-OTHER\n')
    put('large.md', 'x' * 80000)
    for number in range(4):
        put(f'budget{number}.md', 'y' * 80000)
    put('src/helper.ts', 'export const value = "FROZEN dependency";\n')
    put('src/excluded.ts', 'EXCLUDED dependency\n')
    put('app/main.ts', 'export {};\n')
    git('add', '.')
    git('commit', '-qm', 'foundation')
    put('app/main.ts', 'import {value} from "../src/helper.js";\nimport "../src/excluded.js";\nconsole.log(value);\n')
    git('add', '.')
    git('commit', '-qm', 'UI change')
    commit = git('rev-parse', 'HEAD')
    # Dirty working files must never become review evidence.
    put('AGENTS.md', 'DIRTY instructions\n')
    put('src/helper.ts', 'DIRTY dependency\n')
    profile = dict(schemaVersion=1, name='test', ignorePaths=['src/excluded.ts'], globalInstructions='test',
                   agents=[dict(id='ui',title='UI',category='ui',instructions='test',alwaysRun=False,runIfPathPrefixes=['app/'])],
                   contextRules=[dict(paths=['AGENTS.md','missing.md']),
                                 dict(paths=['ledger.md'],headings=['## Shell'],whenPathPrefixes=['app/']),
                                 dict(paths=['ledger.md'],headings=['## Links'],whenPathPrefixes=['app/']),
                                 dict(paths=['large.md']),
                                 dict(paths=['inactive.md'],whenPathPrefixes=['backend/'])])
    profile_path = home / 'profile.json'
    profile_path.write_text(json.dumps(profile))
    config = json.loads((root / 'config/local.example.json').read_text())
    config.update(repoPath=str(repo), reportsPath=str(home/'reports'), reviewCachePath=str(home/'cache'),
                  reviewProfilePath=str(profile_path), instructionSet=None)
    config_path = home / 'config.json'
    config_path.write_text(json.dumps(config))
    def materialize():
        result = subprocess.run([binary, 'materialize-head', '--config', str(config_path)], capture_output=True,text=True)
        assert result.returncode == 0, result.stdout + result.stderr
        return Path(next(line.removeprefix('materialized: ') for line in result.stdout.splitlines() if line.startswith('materialized: ')))
    bundle = materialize()
    text = (bundle/'context.txt').read_text()
    inventory = {item['path']:item for item in json.loads((bundle/'context-files.json').read_text())}
    assert json.loads((bundle/'bundle.json').read_text())['commit'] == commit
    assert 'FROZEN instruction' in text and 'FROZEN dependency' in text and 'DIRTY' not in text, (inventory, text[:1000], text[-1000:])
    assert 'SHELL' in text and 'LINKS' in text and 'SECRET-OTHER' not in text
    assert 'ledger.md:5 (selected section)' in text
    assert 'EXCLUDED' not in text and 'src/excluded.ts' not in inventory
    assert inventory['missing.md']['status'] == 'missing-at-commit'
    assert inventory['large.md']['status'] == 'capped' and inventory['large.md']['bytes'] == 65536
    assert 'inactive.md' not in inventory
    assert 'src/helper.ts' in inventory
    # Whole-file context overrides section rules regardless of declaration order.
    profile['contextRules'].append(dict(paths=['ledger.md']))
    profile_path.write_text(json.dumps(profile))
    assert 'SECRET-OTHER' in (materialize()/'context.txt').read_text()
    # Aggregate budget exhaustion is explicit and cannot grow prompt content indefinitely.
    profile['contextRules'] = [dict(paths=[f'budget{number}.md' for number in range(4)])]
    profile_path.write_text(json.dumps(profile))
    budget = json.loads((materialize()/'context-files.json').read_text())
    assert sum(item['bytes'] for item in budget) <= 196608
    assert len((materialize()/'context.txt').read_bytes()) <= 196608
    assert next(item for item in budget if item['path']=='budget3.md')['status'] == 'omitted-budget'
    # Git quotes names that are not plain ASCII. The agents of their folder still get them, with their contents.
    names = ['app/café "new".ts', 'app/über tab\t.ts']
    put('app/plain.ts', 'export const same = "the same text, long enough to be seen as moved";\n' * 5)
    git('add', '.')
    git('commit', '-qm', 'before')
    put(names[0], 'export const changed = 1;\n')
    git('mv', 'app/plain.ts', names[1])
    git('add', '.')
    git('commit', '-qm', 'names')
    profile['contextRules'] = [dict(paths=[names[0]], whenPathPrefixes=['app/'])]
    profile_path.write_text(json.dumps(profile))
    named = materialize()
    changed = {item['path']: item for item in json.loads((named/'changed-files.json').read_text())}
    assert set(changed) == set(names), changed
    assert changed[names[1]]['status'].startswith('R') and changed[names[1]]['oldPath'] == 'app/plain.ts', changed
    assert (named/changed[names[0]]['snapshotPath']).read_text() == 'export const changed = 1;\n', changed
    assert 'café' in (named/'diff.patch').read_text() and 'export const changed' in (named/'context.txt').read_text()
    # A context path cannot escape the bundle/source boundary.
    profile['contextRules'] = [dict(paths=['../escape'])]
    profile_path.write_text(json.dumps(profile))
    result = subprocess.run([binary,'materialize-head','--config',str(config_path)],capture_output=True,text=True)
    assert result.returncode != 0

    def declaration(start):
        at = source.index('\n' + start) + 1
        return source[at:source.index('\n}\n', at) + 3]
    harness = home/'routing.swift'
    harness.write_text('import Foundation\n'
        + 'enum AIProvider: String { case codex }\n'
        + ''.join(declaration(start) for start in (
            'struct ChangedFile:', 'struct ReviewAgentProfile:', 'struct ReviewProfile:', 'struct ReviewContextRule:',
            'enum AIReviewerError:', 'struct OpenRouterChatMessage:', 'struct OpenRouterChatResponse:', 'struct OpenRouterChatChoice:',
            'struct OpenRouterAPIError:', 'func removing(', 'func openRouterAnswer(', 'func openRouterFailure(', 'func openRouterPreview(',
            'func runnableAgents(', 'func parsedFinding(', 'func requiredFindings(', 'struct RaisedFinding ',
            'func mergingRepeatedFindings(', 'func findingsDescribeTheSameThing(', 'enum ReviewScore ', 'func findingScore(', 'func reviewVerdict(',
        )) + '''
let decoder = JSONDecoder()
let profile = try decoder.decode(ReviewProfile.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
func ids(_ path: String, old: String? = nil, diff: String = "") -> Set<String> {
    Set(runnableAgents(profile: profile, changedFiles: [ChangedFile(status: "M", path: path, oldPath: old, snapshotPath: nil, snapshotBytes: nil, snapshotCapped: false)], diffText: diff).map(\\.id))
}
let ui = ids("app/components/links/link-settings.tsx", diff: "variantLink Shopify fulfilment cancellation")
precondition(ui.contains("ui") && !ui.contains("integrator") && !ui.contains("workflow"))
precondition(ids("src/modules/channels/internal/adapter.ts").contains("integrator"))
precondition(ids("src/modules/orders/public.ts").contains("workflow"))
precondition(!ids("docs/architecture/example.md").contains("ui"))
precondition(ids("other.ts", old: "app/routes/links.tsx").contains("ui"))
print("Specialist routing passed")

// An answer that was cut short is not one, however good its beginning looks. Nor is half a key left in the log.
func response(_ reason: String) -> Data { Data("{\\"choices\\":[{\\"message\\":{\\"role\\":\\"assistant\\",\\"content\\":\\"[20|bug] a.ts:3 - small\\"}\\(reason)}]}".utf8) }
for reason in ["", ",\\"finish_reason\\":\\"stop\\"", ",\\"finish_reason\\":null"] {
    precondition((try? openRouterAnswer(in: response(reason))) == "[20|bug] a.ts:3 - small", reason)
}
for reason in ["length", "content_filter", "error"] {
    precondition((try? openRouterAnswer(in: response(",\\"finish_reason\\":\\"\\(reason)\\""))) == nil, reason)
}
// OpenRouter sends its error codes as numbers, also inside an answer that says 200.
for (code, words) in [(401, "not authenticated"), (402, "usage limit"), (429, "rate limit"), (500, "HTTP 500")] {
    do {
        _ = try openRouterAnswer(in: Data("{\\"error\\":{\\"code\\":\\(code),\\"message\\":\\"In its own words\\"}}".utf8))
        preconditionFailure("\\(code) is not an answer")
    } catch {
        precondition("\\(error)".contains(words) && "\\(error)".contains("In its own words"), "\\(error)")
    }
}
let shown = openRouterPreview(of: Data((String(repeating: "x", count: 3_990) + "sk-or-throwaway-key").utf8), without: "sk-or-throwaway-key")
precondition(shown.count <= 4_000 && !shown.contains("sk-or"), String(shown.suffix(30)))
print("Cut answers passed")

// Findings: the whole 10-100 scale is kept, labelled by specialist, ordered by score; only 80 and up moves the verdict.
func agent(_ id: String, _ category: String) -> ReviewAgentProfile {
    try! decoder.decode(ReviewAgentProfile.self, from: Data("{\\"id\\":\\"\\(id)\\",\\"title\\":\\"\\(id)\\",\\"category\\":\\"\\(category)\\",\\"instructions\\":\\"x\\"}".utf8))
}
let minor = requiredFindings(from: [
    (agent("quality", "quality"), "[20|naming nit] a.ts:3 - currency name differs from its sibling helper\\n[55|Duplication] b.ts:9 - third copy of the digest\\nNO_ISSUES"),
    (agent("bug", "correctness"), "[5|x] c.ts:1 - below the scale\\n[40|whatever] a.ts:3 - sibling helper uses another currency name\\n[30|x] a.ts:3 - drops the currency when saving"),
])
// The same point about a line is one finding, a different point about it is another.
precondition(minor == ["[55|quality] b.ts:9 - third copy of the digest", "[40|correctness, quality] a.ts:3 - sibling helper uses another currency name", "[30|correctness] a.ts:3 - drops the currency when saving", "[10|correctness] c.ts:1 - below the scale"], "\\(minor)")
let own = requiredFindings(from: [(agent("bug", "bug"), "[80|bug] a.ts:3 - total ignores refunds\\n[40|bug] a.ts:3 - total ignores refunds twice\\n[80|bug] a.ts:3 - total ignores refunds")])
precondition(own.count == 2, "\\(own)")
// A name with spaces is a file too: the same point is brought together, and another file is another file.
let spaced = requiredFindings(from: [
    (agent("bug", "bug"), "[90|b] src/Order History.swift:42 - refunds are counted twice when the page is loaded again"),
    (agent("sec", "sec"), "[80|s] src/Order History.swift:42 - refunds are counted twice whenever the page is loaded"),
    (agent("quality", "quality"), "[80|q] src/Order Details.swift:42 - refunds are counted twice whenever the page is loaded"),
])
precondition(spaced.count == 2 && spaced[0].hasPrefix("[90|bug, sec]"), "\\(spaced)")
precondition(reviewVerdict(findings: minor) == "PASS")
// A word or two in common is chance. Losing the second of these would hide a serious problem.
for (first, second) in [
    ("missing null check", "missing authorization check on the delete route lets any user delete another tenant's order"),
    ("SQL bug", "the supplier total is rounded before tax"),
] {
    let both = requiredFindings(from: [(agent("bug", "bug"), "[90|b] a.ts:3 - \\(first)"), (agent("sec", "sec"), "[80|s] a.ts:3 - \\(second)")])
    precondition(both.count == 2, "\\(both)")
}
let mixed = requiredFindings(from: [
    (agent("quality", "quality"), "[30|q] a.ts:3 - small\\n[80|q] d.ts:4 - real risk"),
    (agent("security", "security"), "[120|sec] e.ts:7 - leaks a token\\n[80|sec] f.ts:2 - second at eighty"),
])
precondition(mixed.map { findingScore($0) ?? 0 } == [100, 80, 80, 30] && mixed[1].contains("d.ts:4") && mixed[0].hasPrefix("[100|security] "), "\\(mixed)")
precondition(reviewVerdict(findings: mixed) == "FAIL" && reviewVerdict(findings: Array(mixed.dropFirst())) == "WARN" && reviewVerdict(findings: []) == "PASS")
// One problem that several specialists worded differently is one finding, in the words of the highest score.
func raised(_ score: Int, _ category: String, _ text: String) -> RaisedFinding { RaisedFinding(score: score, categories: [category], text: text) }
let refund = "a.ts:40 - Refund totals skip cancelled orders. What goes wrong: cancelled orders never reach the refund total, so the supplier is overpaid."
let sameRefund = "a.ts:47 - Cancelled orders are missing from refund totals. What goes wrong: the refund total leaves out cancelled orders and the supplier is overpaid."
let merged = mergingRepeatedFindings([raised(70, "workflow", refund), raised(90, "impact", sameRefund), raised(30, "bug", "b.ts:40 - " + refund.dropFirst(10))])
precondition(merged.map(\\.line) == ["[90|impact, workflow] " + sameRefund, "[30|bug] b.ts:40 - " + refund.dropFirst(10)], "\\(merged)")
precondition(mergingRepeatedFindings([raised(70, "bug", refund), raised(90, "bug", sameRefund)]).count == 2)
print("Finding scale passed")

// Shapes that real models have used. Each one is a finding; none may be dropped.
let drifted: [(String, Int, String)] = [
    ("[40] a/b.ts:7 - plain number", 40, "a/b.ts:7 - plain number"),
    ("[score] 15 a/b.ts:7 - after the tag", 15, "a/b.ts:7 - after the tag"),
    ("[score|quality] 15 a/b.ts:7 - after the tag", 15, "a/b.ts:7 - after the tag"),
    ("[quality] a/b.ts:7 - Score 25. in words", 25, "a/b.ts:7 - in words"),
    ("[score|quality] a/b.ts:7 - Score: 35 in words", 35, "a/b.ts:7 - in words"),
    ("[quality] a/b.ts:7 - [65] bracketed", 65, "a/b.ts:7 - bracketed"),
    ("[quality] a/b.ts:7 - [score 20] bracketed", 20, "a/b.ts:7 - bracketed"),
    ("[quality] a/b.ts:7 - 40: colon", 40, "a/b.ts:7 - colon"),
    ("[quality] a/b.ts:7 - 55 - dash", 55, "a/b.ts:7 - dash"),
    ("[score 30] a/b.ts:7 - in the tag", 30, "a/b.ts:7 - in the tag"),
    ("- **[90|security]** a/b.ts:7 - bulleted and bold", 90, "a/b.ts:7 - bulleted and bold"),
    ("2. [90|security] a/b.ts:7 - numbered", 90, "a/b.ts:7 - numbered"),
    ("[90|security] snapshots/a/b.ts:7 - bundle path", 90, "a/b.ts:7 - bundle path"),
    ("[95] Makefile:12 - a name without a dot", 95, "Makefile:12 - a name without a dot"),
    ("[95] Missing auth check on the route", 95, "Missing auth check on the route"),
    ("### [95|sec] a/b.ts:3 - heading", 95, "a/b.ts:3 - heading"),
    ("> – [95|sec] a/b.ts:3 - quoted, en dash", 95, "a/b.ts:3 - quoted, en dash"),
    ("| [95|sec] | a/b.ts:3 - table row |", 95, "a/b.ts:3 - table row"),
    ("[95][sec] a/b.ts:3 - two tags", 95, "a/b.ts:3 - two tags"),
    ("[95/100|sec] a/b.ts:3 - out of a hundred", 95, "a/b.ts:3 - out of a hundred"),
    ("[95%|sec] a/b.ts:3 - per cent", 95, "a/b.ts:3 - per cent"),
    ("[95.0|sec] a/b.ts:3 - decimal", 95, "a/b.ts:3 - decimal"),
    ("[sec] a/b.ts:3 - score 95 is written to the log", 80, "a/b.ts:3 - score 95 is written to the log (the reviewer gave no score)"),
    ("[quality] a/b.ts:7 - 2 callers differ. Score 45.", 45, "a/b.ts:7 - 2 callers differ. Score 45."),
    ("[quality] a/b.ts:7 - no score anywhere", 80, "a/b.ts:7 - no score anywhere (the reviewer gave no score)"),
]
for (line, score, text) in drifted {
    let found = requiredFindings(from: [(agent("quality", "quality"), line)])
    precondition(found == ["[\\(score)|quality] \\(text)"], "\\(line) -> \\(found)")
}
for line in ["NO_ISSUES", "- none", "[x] done", "- [x] src/a.ts checked, no problems", "- [ ] src/a.ts", "[a.ts](src/a.ts) looks fine to me.", "[1] footnote", "See [the guide] for more", "I checked [3] items."] {
    precondition(parsedFinding(line) == nil, line)
}
print("Drifted finding formats passed")
''')
    executable = home/'routing'
    subprocess.run(['swiftc',str(harness),'-o',str(executable)],check=True)
    subprocess.run([str(executable),str(root/'scripts/fixtures/routed-review.json')],check=True)
print('Context checks passed (frozen evidence, sections, imports, omissions, caps, traversal and routing).')
