"""Use the real window on a throwaway project: what it shows, and that each change saves that change and nothing else."""
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time

binary = str(Path(sys.argv[1]).resolve())
root = Path(__file__).resolve().parent.parent
now = datetime.now(timezone.utc)

HELPERS = """
const wrong = [];
const check = (name, ok, extra) => { if (!ok) wrong.push(name + (extra === undefined ? '' : ': ' + JSON.stringify(extra))) };
const until = async (test, what) => {
  for (let n = 0; n < 300; n++) { const found = test(); if (found) return found; await new Promise((r) => setTimeout(r, 40)) }
  wrong.push('waited in vain for ' + what);
  throw new Error(wrong.join('; ') + ' | ' + document.getElementById('root').innerText.slice(0, 1500));
};
const $ = (selector) => document.querySelector(selector);
const all = (selector) => [...document.querySelectorAll(selector)];
const button = (text, within = '') => all(within + ' button').find((b) => b.innerText.trim().startsWith(text));
const click = async (what, within) => {
  const found = () => { const b = what.startsWith('[') || what.startsWith('.') ? $(what) : button(what, within); return b && !b.disabled && b; };
  (await until(found, 'the button ' + what)).click();
};
const type = async (selector, text) => { const box = await until(() => $(selector), selector); box.focus(); box.value = text; box.dispatchEvent(new Event('input', { bubbles: true })) };
const text = (selector) => $(selector)?.innerText.trim() ?? '';
// The window shows a choice before it is saved, so a script ends only when everything it asked for is done.
let asked = 0;
const send = ask;
ask = async (request) => { asked++; try { return await send(request) } finally { asked-- } };
document.head.insertAdjacentHTML('beforeend', '<style>* { animation: none !important; transition: none !important }</style>');
await until(() => data.status && data.reviews && all('.row, .blank').length, 'the first reviews');
"""


def stamp(ago):
    return (now - ago).strftime("%Y-%m-%dT%H:%M:%SZ")


with tempfile.TemporaryDirectory(prefix="ai-reviewer-window-") as temporary:
    home = Path(temporary).resolve()
    keychain = home / "check.keychain-db"
    subprocess.run(["security", "create-keychain", "-p", "check", str(keychain)], check=True)
    subprocess.run(["security", "unlock-keychain", "-p", "check", str(keychain)], check=True)
    environment = dict(
        os.environ, CFFIXED_USER_HOME=str(home), HOME=str(home), AI_REVIEWER_DISABLE_APP_COMMANDS="1",
        AI_REVIEWER_KEYCHAIN=str(keychain),
    )
    for name in ("CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "OPENROUTER_API_KEY", "CURSOR_API_KEY"):
        environment.pop(name, None)
    repo = home / "repo"
    repo.mkdir()

    def git(*arguments, date=None, written=None):
        dates = dict(GIT_AUTHOR_DATE=written or date, GIT_COMMITTER_DATE=date) if date else {}
        return subprocess.run(
            ["git", "-C", str(repo), "-c", "user.name=check", "-c", "user.email=check@example.com", *arguments],
            check=True, capture_output=True, text=True, env=dict(environment, **dates),
        ).stdout.strip()

    git("init", "-q", "-b", "main")
    subjects = ["Old commit", "Skipped commit", "Failed commit", "Clean commit", "<img src=x onerror=window.hacked=1> commit", "Newest commit"]
    shas = {}
    for index, subject in enumerate(subjects):
        ago = timedelta(days=5) if index == 0 else timedelta(minutes=10 * (len(subjects) - index))
        (repo / "file.txt").write_text(subject)
        git("add", ".")
        # One was written days ago and rebased since, and one was made in another time zone. When it was committed counts.
        elsewhere = (now - ago).astimezone(timezone(timedelta(hours=-9))).isoformat(timespec="seconds")
        git("commit", "-q", "-m", subject, date=elsewhere if subject == "Clean commit" else stamp(ago),
            written=stamp(timedelta(days=9)) if subject == "Newest commit" else None)
        shas[subject] = git("rev-parse", "HEAD")

    support = home / "Library/Application Support/com.ai-reviewer"
    support.mkdir(parents=True)
    (home / "Library/Logs/com.ai-reviewer").mkdir(parents=True)
    reports = {
        "Newest commit": """VERDICT: FAIL

[95|correctness] file.txt:3 - Refunds are paid twice. What goes wrong: a retry `pays` again. How to fix it: keep the payment key. Evidence: pay() has no key.
[85|security, quality] src/deep/other.ts:9 - Any member can delete an order. What goes wrong: the route has no check. How to fix it: ask for the role.
[30|quality] file.txt:1 - A name is misleading
""",
        subjects[4]: "VERDICT: WARN\n\n[80|security] <script>window.hacked=1</script>:1 - <img src=x onerror=window.hacked=1> is shown. It runs <b>as code</b> for everyone.\n",
        "Clean commit": "VERDICT: PASS\n\nNO_ISSUES\n",
        "Old commit": "VERDICT: WARN\n\n[80|quality] an old file.txt:1 - An old problem. It was there before.\n",
    }

    def reviewed(subject):
        report = home / f"{shas[subject][:9]}.md"
        report.write_text(reports[subject])
        return {
            "sha": shas[subject], "shortSha": shas[subject][:9], "worktreeID": "main", "worktreeBranch": "main",
            "worktreePath": str(repo), "reviewedAt": stamp(timedelta(days=5) if subject == "Old commit" else timedelta(minutes=1)), "bundlePath": "", "localReviewPath": "",
            "copiedReportPath": str(report),
            "execution": {agent: {"provider": "claude", "model": "claude-opus-5-6"} for agent in ("correctness", "security", "quality")},
        }

    state = {
        "schemaVersion": 1,
        "reviewed": {f"main:{shas[s]}": reviewed(s) for s in reports},
        "failed": {f"main:{shas['Failed commit']}": {
            "sha": shas["Failed commit"], "shortSha": shas["Failed commit"][:9], "worktreeID": "main", "worktreeBranch": "main",
            "failedAt": stamp(timedelta(seconds=20)), "engine": "claude", "attempts": 1,
            "error": "Claude usage limit reached; the review will be retried later.\nYou've hit your weekly limit · resets Dec 23 at 4am (Europe/London)",
        }},
        "skipped": {f"main:{shas['Skipped commit']}": {
            "sha": shas["Skipped commit"], "shortSha": shas["Skipped commit"][:9], "worktreeID": "main",
            "skippedAt": stamp(timedelta(minutes=30)), "reason": "The commit message says [skip-review]",
        }},
    }
    (home / "state.json").write_text(json.dumps(state))
    done = support / "done-findings.json"
    (home / "auth.json").write_text(json.dumps({"tokens": {"access_token": "x"}}))
    config = json.loads((root / "config/local.example.json").read_text())
    config.update(
        repoPath=str(repo), statePath=str(home / "state.json"), reviewCachePath=str(home / "cache"), codexHome=str(home),
        aiProvider="claude", reviewProfilePath=str(root / "profiles/default-review.json"), somethingUnknown=None,
    )
    config["instructionSet"] = {"engineModels": {
        "claude": {"defaultModel": "claude-opus-5-6", "defaultReasoningEffort": "medium"},
        "codex": {"defaultModel": "gpt-6.3-astra"},
    }}
    path = support / "config.json"
    path.write_text(json.dumps(config))

    def saved():
        return json.loads(path.read_text())

    failed = []

    def run(name, script, appearances=("light",), size="1290x820"):
        """Runs a script in the window. It lists what it found wrong in `wrong`. The size is always given, because a small
        screen makes the window smaller. The rest still runs after a failure, so one run shows everything that is wrong."""
        file = home / "script.js"
        file.write_text(HELPERS + script + "\nawait until(() => !asked, 'the last save');\nreturn wrong.length ? wrong.join('\\n') : 'ok'")
        for look in appearances:
            result = subprocess.run(
                [binary, "window-check", str(path), str(file), look, size], capture_output=True, text=True, env=environment, timeout=60, cwd=root
            )
            if result.returncode != 0 or result.stdout.strip() != "ok":
                failed.append(f"{name} ({look})")
                print(f"{name} ({look})\n{result.stdout}{result.stderr}", file=sys.stderr, flush=True)

    def difference(before, after, at=""):
        if isinstance(before, dict) and isinstance(after, dict):
            return [d for key in sorted({*before, *after}) for d in difference(before.get(key), after.get(key), f"{at}.{key}" if at else key)]
        return [] if before == after else [at]

    # The first time, everything there is was reviewed before findings could be marked, so none of it is asked about.
    before = path.read_text()
    run("first time", """
check('nothing asked', data.reviews.every((r) => r.must + r.look === 0) && result(data.reviews[0]) === '2 findings', data.reviews.map(result));
""")
    since = json.loads(done.read_text())["since"]
    assert datetime.fromisoformat(since.replace("Z", "+00:00")) >= now.replace(microsecond=0), since
    done.write_text(json.dumps({"since": stamp(timedelta(minutes=2)), "done": []}))

    # Everything the window shows can come from a commit or a model. None of it may become part of the page.
    run("injection", r"""
const evil = `"'><b class=pwn data-a="dropKey:claude" onclick="window.hacked=1">x</b><img class=pwn src=x onerror="window.hacked=1">`;
const keep = new Set(['id','key','state','provider','kind','tone','at','look','action','inUse','checked','failure','since','lastReview','retryAt','version','newer','day']);
const spoil = (v, k) => typeof v === 'string' ? (keep.has(k) ? v : v + evil) : Array.isArray(v) ? v.map((x) => spoil(x, k)) : v && typeof v === 'object' ? Object.fromEntries(Object.entries(v).map(([a, b]) => [a, spoil(b, a)])) : v;
await act('open:' + data.reviews[0].key);
await until(() => all('.f').length === 2, 'findings');
let seen = 0, screens = 0; const errors = [];
const look = (name) => { try { draw() } catch (e) { errors.push(name + ': ' + e) } screens++; if (document.body.innerText.includes('class=pwn')) seen++; const bad = all('.pwn, [onclick], [onerror]'); if (bad.length || window.hacked) wrong.push(name + ' let it in: ' + bad[0]?.parentElement?.outerHTML.slice(0, 200)); };
const clean = structuredClone(data), found = [...details];
Object.assign(data, spoil(clean, ''));
for (const [k, v] of found) details.set(k, spoil(v, ''));
look('review'); ui.open = null; look('list');
for (const tab of Object.keys(TABS)) { ui.tab = tab; look('tab ' + tab); }
for (const r of data.reviews) { ui.open = r.key; look('review of ' + r.state); }
ui.open = null; ui.page = 'agents'; look('agents');
for (const page of ['project', 'providers', 'app']) { ui.over = 'settings'; ui.settings = page; look('settings ' + page); }
ui.over = null;
for (const a of data.agents.list) { try { ACTIONS.edit(a.id) } catch (e) { errors.push('edit ' + e) } look('edit ' + a.id); ui.draft = null; ui.over = null; }
ACTIONS.new('<b class=pwn>'); look('new'); ui.draft = null; ui.over = null;
ACTIONS.editShared(); look('shared'); ui.draft = null; ui.over = null;
for (const p of data.providers) { for (const key of p.keys) { ui.over = 'settings'; ui.settings = 'providers'; ui.connect = { provider: p.id, key }; look('key ' + p.id); } ui.connect = null; }
ui.over = null;
for (const name of ['standard', 'add', 'agent-' + data.agents.list[0].id, ...data.providers.map((p) => 'provider-' + p.id)]) { ui.pop = { name, right: 500, top: 100, bottom: 130, from: '' }; look('menu ' + name); }
ui.pop = null; say(evil); look('toast');
ui.over = 'status'; look('status'); ui.over = null;
check('every screen was drawn with it', !errors.length && screens > 35 && seen > screens / 2, [errors, screens, seen]);
""")

    # What there is to see. Nothing here may change the settings.
    run("reviews", """
check('order', all('.row .t').map((r) => r.innerText).join('|') === data.reviews.map((r) => r.subject).join('|') && data.reviews[0].subject === 'Newest commit', all('.row .t').map((r) => r.innerText));
const results = Object.fromEntries(all('.row').map((r) => [r.querySelector('.t').innerText, r.querySelector(':scope > .res').innerText]));
check('result', results['Newest commit'] === '1 to fix, 1 to check', results);
check('clean', results['Clean commit'] === 'Nothing found', results);
check('old ones are not asked about', results['Old commit'] === '1 finding', results);
check('failed', results['Failed commit'] === 'Did not finish' && results['Skipped commit'] === 'Skipped', results);
check('tabs', all('.tab').map((t) => t.innerText).join() === 'All6,To check2,In progress,Not reviewed2', all('.tab').map((t) => t.innerText));
check('problem', text('.strip b') === 'Claude has reached its limit, so new commits are not being reviewed.' && text('.strip').includes('It resets on Dec 23 at 4am'), text('.strip'));
check('days', all('.day').length === (new Set(data.reviews.map((r) => dayName(r.at)))).size, all('.day').map((d) => d.innerText));
check('nothing has worked since', data.status.lastProblem.over === false, data.status.lastProblem);
check('rail', text('.watch').includes('Reviews have stopped') && text('.watch').includes('Last review'), text('.watch'));

await click('.row');
await until(() => all('.f').length === 2, 'two findings');
check('headline', text('.f h4') === 'Refunds are paid twice.', text('.f h4'));
check('code is marked', $('.f code')?.innerText === 'pays');
check('fix', text('.f .txt').includes('keep the payment key'), text('.f .txt'));
check('parts', all('.sec').map((s) => s.textContent).join() === 'Must fix1,Worth checking1,Minor1', all('.sec').map((s) => s.innerText));
const edge = (s) => Math.round($(s).getBoundingClientRect().right);
check('cards line up', edge('.f') === edge('.one') - 21 && all('.f .end').every((e) => e.offsetTop === e.parentElement.firstElementChild.offsetTop), [edge('.f'), edge('.one')]);
check('several agents', /Found by Security and Authorization and \\w+/.test(all('.f')[1].innerText), all('.f')[1].innerText);
await click('.chip[aria-pressed]');
await until(() => all('.f').length === 1, 'one agent to be shown');
await click('.chip[aria-pressed=true]');
const copied = await bridge.postMessage({ do: 'copy', key: ui.open });
check('copy', copied.includes('Must fix:') && copied.includes('file.txt:3 - Refunds are paid twice') && copied.includes('Minor:'), copied);

await click('Done', '.f');
await until(() => all('.f.gone').length === 1 && data.reviews[0].must === 0, 'the finding to be done');
check('done count', result(data.reviews[0]) === '1 to check', result(data.reviews[0]));
check('done is not copied', !(await bridge.postMessage({ do: 'copy', key: ui.open })).includes('Refunds'));
await click('Undo', '.f');
await until(() => data.reviews[0].must === 1, 'the finding to be back');

const search = $('#search');
await type('#search', 'failed');
await until(() => all('.row').length === 1, 'the search');
check('typing keeps its place', document.activeElement === $('#search') && $('#search') === search && search.value === 'failed');
await click('.row');
await until(() => text('.one').includes('This review did not finish') && text('.one').includes('Claude has reached its limit.'), 'why it failed');
await click('Show what was reported');
check('the error itself', text('pre').includes('weekly limit'), text('pre'));
document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
await until(() => !ui.open, 'Escape to close it');
await act('clearSearch');

// A review that is open keeps showing what was found, also one that was not on the list.
await act('open:' + data.reviews.find((r) => r.subject === 'Old commit').key);
await until(() => all('.f').length === 1, 'the old review');
check('a name with spaces', $('.f .file').textContent === 'an old file.txt, line 1' && text('.f h4').startsWith('An old problem'), text('.f'));
await click('To check');
// One click only asks, and anything else that is clicked is a no.
for (const no of [() => click('Cancel', '.note'), () => click('To check'), () => document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }))]) {
  await click('Mark all as done');
  await until(() => button('Cancel', '.note'), 'the question');
  check('asks first', /^All [0-9]+ findings[?]/.test(text('.note')) && all('.note .link').at(-1).textContent === 'Cancel', text('.note'));
  await no();
  await until(() => text('.note').includes('Mark all as done'), 'the question to go');
}
check('nothing was marked, and the review is still open', all('.row').length === 2 && all('.f').length === 1, text('.list'));
// One that turns up while it is asked is not marked with the others.
const ids = await bridge.postMessage({ do: 'openFindings' }), late = ids[0];
await bridge.postMessage({ do: 'done', ids: [late], done: true });
await click('Mark all as done');
await until(() => text('.note').startsWith(`All ${ids.length - 1} finding`), 'the question about the others');
await bridge.postMessage({ do: 'done', ids: [late], done: false });
await click('Mark as done', '.note');
await until(() => ui.toast, 'the others to be done');
const left = await bridge.postMessage({ do: 'openFindings' });
check('only what was asked about', left.length === 1 && left[0] === late, [ids, left]);
await click('Undo', '.toast');
await until(() => all('.row').length === 2, 'the others to be back');
const link = button('Mark all as done').getBoundingClientRect();
await click('Mark all as done');
await until(() => button('Cancel', '.note'), 'the question');
check('the same key again is a no too', document.activeElement === button('Cancel', '.note'), document.activeElement.textContent);
check('a second click anywhere on it lands on Cancel', [1, link.width / 2, link.width - 1].every((x) => document.elementFromPoint(link.left + x, link.top + link.height / 2)?.textContent === 'Cancel'), [link.left, button('Cancel', '.note').getBoundingClientRect().left]);
await click('Mark as done', '.note');
await until(() => text('.list').includes('Nothing left to check'), 'everything to be done');
await new Promise((r) => setTimeout(r, 200));
check('still there', all('.f').length === 1, text('.one'));
await click('Undo', '.toast');
await until(() => all('.row').length === 2, 'the undo');
await new Promise((r) => setTimeout(r, 200));
check('still there after the undo', all('.f').length === 1, text('.one'));
""")
    assert path.read_text() == before, "looking around changed the settings"

    # Every tab fits beside a review, however many there are, down to where the review takes the whole width.
    for size in ("1290x820", "1121x700", "1120x700", "961x640"):
        run(f"tabs at {size}", """
const one = data.reviews[0], many = (state, n) => Array.from({ length: n }, (_, i) => ({ ...one, key: state + i, state, must: 0, look: 0 }));
show({ reviews: [...many('done', 60).map((r) => ({ ...r, look: 1 })), ...many('waiting', 12), ...many('missed', 28)] });
await act('open:done0');
const tabs = $('.split .tabs'), last = all('.split .tab').at(-1).getBoundingClientRect();
check('fits', tabs.scrollWidth <= tabs.clientWidth && last.right <= $('.list').getBoundingClientRect().right - 4 && text('.tab.on') === 'All' && all('.tab')[1].innerText === 'To check60', [tabs.scrollWidth, tabs.clientWidth, last.right, $('.list').getBoundingClientRect().right, all('.tab').map((t) => t.innerText)]);
""", size=size)

    # Where the text beside it takes two lines as well.
    run("a second click on a small window", """
await click('.row');
await act('tab:check');
const link = button('Mark all as done').getBoundingClientRect();
await click('Mark all as done');
await until(() => button('Cancel', '.note'), 'the question');
const cancel = button('Cancel', '.note').getBoundingClientRect();
check('lands on Cancel', ['left', 'top', 'width', 'height'].every((side) => Math.abs(link[side] - cancel[side]) < 1), [link, cancel]);
""", size="1000x640")

    # The cards line up with what is above them, whether or not there is so much that it scrolls.
    for size in ("1290x1100", "1290x500"):
        run(f"alignment at {size}", """
const right = (s) => Math.round($(s).getBoundingClientRect().right), scrolls = (s) => $(s).scrollHeight > $(s).clientHeight;
await act('open:' + data.reviews.find((r) => r.subject.startsWith('<img')).key);
await until(() => all('.f').length === 1, 'the finding');
check('a review', right('.f') === right('.one') - 21 && right('.facts .btn') === right('.f'), [right('.f'), right('.one'), right('.facts .btn')]);
goTo('agents');
await until(() => $('.at'), 'the agents');
check('the agents', scrolls('.page') === (window.innerHeight < 800) && right('.page .card') === right('.head .btn'), [scrolls('.page'), right('.page .card'), right('.head .btn')]);
""", size=size)
    # A branch that gets another name has it in the list too, without a new commit.
    def rename():
        for _ in range(300):
            if "rename" in done.read_text():
                break
            time.sleep(0.05)
        git("branch", "-m", "main", "renamed")

    renaming = threading.Thread(target=rename, daemon=True)
    renaming.start()
    run("a renamed branch", """
check('before', data.reviews[0].branch === 'main', data.reviews[0].branch);
await bridge.postMessage({ do: 'done', ids: ['rename'], done: true });
for (let n = 0; n < 160 && data.reviews[0].branch === 'main'; n++) { await new Promise((r) => setTimeout(r, 50)); await bridge.postMessage({ do: 'done', ids: [], done: true }) }
check('after', data.reviews[0].branch === 'renamed', data.reviews[0].branch);
""")
    renaming.join(5)
    git("branch", "-m", "renamed", "main")
    done.write_text(json.dumps({"since": stamp(timedelta(minutes=2)), "done": []}))
    # Agents on two providers: the one that keeps failing is the one that is named, and not offered as the way out.
    two = saved()
    two["instructionSet"]["agents"] = {"security": {"provider": "codex"}}
    path.write_text(json.dumps(two))
    ledger = (home / "state.json").read_text()
    failing = json.loads(ledger)
    failing["failed"] = {f"main:{sha}": {
        "sha": sha, "shortSha": sha[:9], "worktreeID": "main", "worktreeBranch": "main", "engine": "codex", "attempts": 1,
        "failedAt": stamp(timedelta(seconds=20 + n)), "error": "codex exited with status 1",
    } for n, sha in enumerate(shas[s] for s in ("Newest commit", "Failed commit", "Clean commit"))}
    failing["reviewed"] = {}
    failing["ignoreCommitsBefore"] = stamp(timedelta(days=2))
    (home / "state.json").write_text(json.dumps(failing))
    run("the provider that fails", """
check('named', text('.strip').includes('Codex may not be working') && !text('.strip').includes('Use Codex'), text('.strip'));
const why = (subject) => data.reviews.find((r) => r.subject === subject).reason;
check('why not', why('Old commit').startsWith('It was already there') && data.reviews.some((r) => r.reason.startsWith('Reviews are paused')), data.reviews.map((r) => [r.subject, r.reason]));
// Each of them runs every agent, so a click only asks, and names how many. Clicking or pressing Return twice is a no.
await click('Not reviewed');
const could = data.reviews.filter((r) => r.state === 'failed' || r.state === 'missed').length;
for (const no of [() => document.activeElement.click(), () => document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }))]) {
  await click('Review them now', '.note');
  await until(() => button('Cancel', '.note'), 'the question');
  check('asks first', could > 1 && text('.note').startsWith(`All ${could} commits?`) && document.activeElement.textContent === 'Cancel' && !ui.toast, [text('.note'), could, ui.toast]);
  await no();
  await until(() => text('.note').includes('Review them now'), 'the question to go');
  check('nothing was asked for', !ui.toast, ui.toast);
}
await click('Review them now', '.note');
await click('Review', '.note');
await until(() => ui.toast?.text === 'They are reviewed as soon as there is room.', 'it to say so');
data.status.watching = true;
data.checked = Date.now() - 3 * 3600 * 1000;
check('hours', lastChecked() === '3 hours ago', lastChecked());
""")
    path.write_text(before)
    (home / "state.json").write_text(ledger)
    # In a small window the review covers the list, so there is a way back, and searching goes back by itself.
    run("small window", """
await click('.row');
await until(() => $('.one') && !$('.list').offsetParent, 'the review to cover the list');
await click('.back');
await until(() => !ui.open && $('.list').offsetParent, 'the list');
await click('.row');
await type('#search', 'clean');
check('search', !ui.open && all('.row').length === 1 && all('.row')[0].offsetParent && document.activeElement.id === 'search', all('.row').length);
""", size="860x640")

    # A report that is gone is not a clean review.
    report = home / f"{shas['Clean commit'][:9]}.md"
    report.rename(home / "aside.md")
    run("missing report", """
const gone = data.reviews.find((r) => r.subject === 'Clean commit');
check('in the list', result(gone) === 'Report missing' && !$(`[data-key="${gone.key}"] .good`), result(gone));
await act('open:' + gone.key);
await until(() => text('.one').includes('The report cannot be shown') && button('Review again', '.one'), 'how to get it back');
""")
    # Neither is one that is empty, or has the verdict and not the findings.
    for damaged in ("", "VERDICT: FAIL\n"):
        report.write_text(damaged)
        run("damaged report", """
const damaged = data.reviews.find((r) => r.subject === 'Clean commit');
check('not clean', result(damaged) === 'Report missing', result(damaged));
""")
    # With a second copy, that one is shown until the first is back.
    copy = home / "second.md"
    copy.write_text(reports["Old commit"])
    whole = (home / "state.json").read_text()
    state["reviewed"][f"main:{shas['Clean commit']}"]["localReviewPath"] = str(copy)
    (home / "state.json").write_text(json.dumps(state))

    def put_back():
        for _ in range(300):
            if "first" in done.read_text():
                break
            time.sleep(0.05)
        (home / "aside.md").replace(report)

    returning = threading.Thread(target=put_back, daemon=True)
    returning.start()
    run("the other copy", """
const clean = () => data.reviews.find((r) => r.subject === 'Clean commit');
await act('open:' + clean().key);
await until(() => text('.one').includes('An old problem'), 'the second copy');
await bridge.postMessage({ do: 'done', ids: ['first'], done: true });
for (let n = 0; n < 40 && text('.one').includes('An old problem'); n++) { await new Promise((r) => setTimeout(r, 50)); await bridge.postMessage({ do: 'done', ids: [], done: true }) }
check('the first copy again', text('.one').includes('Nothing found') && result(clean()) === 'Nothing found', text('.one'));
check('opens the same one', (await bridge.postMessage({ do: 'openReport', key: ui.open })).endsWith(clean().short.slice(0, 9) + '.md'));
""")
    returning.join(5)
    (home / "state.json").write_text(whole)
    done.write_text(json.dumps({"since": stamp(timedelta(minutes=2)), "done": []}))

    # What is still to be reviewed is in the list when no worktree is on its branch any more, and so is what became of it.
    git("checkout", "-q", "-b", "side")
    sides = {}
    for name in ("Waiting aside", "Reviewed aside", "Never watched"):
        (repo / "file.txt").write_text(name)
        git("commit", "-q", "-am", name, date=stamp(timedelta(minutes=5)))
        sides[name] = git("rev-parse", "HEAD")
    # One was replaced, and only a reference that a tool keeps for itself still leads to it.
    (repo / "file.txt").write_text("Replaced")
    git("commit", "-q", "-am", "Replaced", date=stamp(timedelta(minutes=5)))
    sides["Replaced"] = git("rev-parse", "HEAD")
    git("update-ref", "refs/tool/checkpoint", "HEAD")
    git("reset", "-q", "--hard", "HEAD~1")
    git("checkout", "-q", "main")
    aside = json.loads(whole)
    aside["owed"] = [sides["Waiting aside"], sides["Replaced"]]
    aside["reviewed"][f"main:{sides['Reviewed aside']}"] = dict(
        reviewed("Newest commit"), sha=sides["Reviewed aside"], shortSha=sides["Reviewed aside"][:9])
    (home / "state.json").write_text(json.dumps(aside))
    run("on a branch without a worktree", """
const found = Object.fromEntries(data.reviews.map((r) => [r.subject, r]));
check('listed', found['Waiting aside'] && found['Reviewed aside']?.must === 1 && !found['Never watched'] && !found['Replaced'] && data.reviews.length === 8, data.reviews.map((r) => [r.subject, r.state]));
check('its branch', found['Reviewed aside']?.branch === 'side', found['Reviewed aside']);
await until(() => all('.row').length === 8, 'the rows');
""")
    small = json.loads(path.read_text())
    path.write_text(json.dumps(dict(small, sweepDepth=2)))
    run("further back than the newest", "check('kept', data.reviews.some((r) => r.state === 'failed') && data.reviews.some((r) => r.subject === 'Waiting aside'), data.reviews.map((r) => r.subject));")
    path.write_text(before)
    git("branch", "-D", "side")
    (home / "state.json").write_text(whole)

    # Done is about one review. When the commit is reviewed again and it is still there, it is raised again.
    run("done", """
await act('open:' + data.reviews[0].key);
await until(() => all('.f').length === 2, 'the findings');
await click('Done', '.f');
await until(() => data.reviews[0].must === 0, 'it to be done');
""")
    again = json.loads((home / "state.json").read_text())
    again["reviewed"][f"main:{shas['Newest commit']}"]["reviewedAt"] = stamp(timedelta(seconds=30))
    (home / "state.json").write_text(json.dumps(again))
    run("reviewed again", "check('raised again', data.reviews[0].must === 1, data.reviews[0]);")
    (home / "state.json").write_text(whole)
    done.write_text(json.dumps({"since": stamp(timedelta(minutes=2)), "done": []}))

    # Reviewed again without a new report: what was found stays, and the window says what became of the new try.
    kept = json.loads(whole)
    kept["failed"][f"main:{shas['Newest commit']}"] = {
        "sha": shas["Newest commit"], "shortSha": shas["Newest commit"][:9], "worktreeID": "main", "worktreeBranch": "main",
        "failedAt": stamp(timedelta(seconds=5)), "engine": "claude", "attempts": 1, "error": "claude exited with status 1\nIt stumbled",
    }
    kept["failed"].pop(f"main:{shas['Failed commit']}")
    for subject in ("Clean commit", "Old commit"):
        kept["failed"][f"main:{shas[subject]}"] = dict(kept["failed"][f"main:{shas['Newest commit']}"], sha=shas[subject], shortSha=shas[subject][:9])
    (home / "state.json").write_text(json.dumps(kept))
    run("reviewed again without a report", """
check('still to fix', result(data.reviews[0]) === '1 to fix, 1 to check', result(data.reviews[0]));
check('not among the unfinished', data.status.unfinished === 0 && all('.tab')[3].innerText === 'Not reviewed2', [data.status.unfinished, all('.tab')[3].innerText]);
await act('open:' + data.reviews[0].key);
await until(() => all('.f').length === 2, 'the findings');
check('says so', text('.tried').includes('Reviewing it again did not finish. ') && text('.tried').includes('This is the review from before'), text('.tried'));
const ends = (s) => { const box = $(s).getBoundingClientRect(); return [box.left, box.right].map(Math.round).join() };
check('lines up', ends('.tried') === ends('.f'), [ends('.tried'), ends('.f')]);
check('no promise', !text('.tried').includes('by itself'), text('.tried'));
check('no warning about the last ones', !data.status.problem && data.status.lastProblem.kept, [data.status.problem, data.status.lastProblem]);
await act('status');
check('the last problem', text('.side').includes('The review from before is kept.') && !text('.side').includes('has worked since'), text('.side'));
await act('shut');
await click('Show what was reported', '.tried');
check('the error itself', text('.tried pre').includes('It stumbled'), text('.tried'));
""", appearances=("light", "dark"))
    (home / "state.json").write_text(whole)

    # Narrowed down to one agent, then reviewed again: what the others found is never hidden behind "Nothing found".
    run("an agent that finds nothing the next time", """
await act('open:' + data.reviews[0].key);
await until(() => all('.f').length === 2, 'the findings');
await act('agent:security');
await until(() => all('.f').length === 1, 'one agent');
const now = details.get(ui.open);
now.findings = now.findings.filter((f) => !f.agents.includes('security'));
draw();
check('all of it is shown', all('.f').length === 1 && text('.f h4') === 'Refunds are paid twice.' && ui.agent === null && !text('.one').includes('Nothing found'), text('.one'));
""")

    # A limit that was reached just now holds everything up, so it cannot be ignored.
    run("ignoring what stops reviews", """
await bridge.postMessage({ do: 'ignoreFailed' });
check('still stopped', data.status.problem?.stops && text('.watch').includes('Reviews have stopped'), data.status.problem);
""")
    ledger = home / "state.json"
    recent = ledger.read_text()
    long_ago = json.loads(recent)
    for failure in long_ago["failed"].values():
        failure["failedAt"] = stamp(timedelta(minutes=30))
    ledger.write_text(json.dumps(long_ago))
    (support / "activity.json").unlink()
    # Ignoring a failure hides the warning. The review is still tried again, and still says so.
    run("an ignored failure", """
await act('open:' + data.reviews.find((r) => r.state === 'failed').key);
const said = text('.one');
check('tried again', said.includes('It is tried again by itself'), said);
await bridge.postMessage({ do: 'ignoreFailed' });
await until(() => !data.status.problem, 'the warning to go');
check('still says so', text('.one') === said, text('.one'));
""")
    (support / "activity.json").unlink()
    ledger.write_text(recent)

    # A report that is replaced, deleted or put back while it is open is shown as it is, also with as many findings.
    report = home / f"{shas['Newest commit'][:9]}.md"
    original = report.read_text()

    def change_when_asked():
        steps = [lambda: report.write_text(original.replace("Refunds are paid twice", "Refunds are never paid")),
                 report.unlink, lambda: report.write_text(original)]
        for number, step in enumerate(steps, 1):
            for _ in range(300):
                if f"step{number}" in done.read_text():
                    break
                time.sleep(0.05)
            step()

    changing = threading.Thread(target=change_when_asked, daemon=True)
    changing.start()
    run("a report that changes while open", """
await click('.row');
await until(() => text('.f h4') === 'Refunds are paid twice.', 'the report');
const step = async (n, test, what) => {
  await bridge.postMessage({ do: 'done', ids: ['step' + n], done: true });
  for (let tries = 0; tries < 40 && !test(); tries++) { await new Promise((r) => setTimeout(r, 50)); await bridge.postMessage({ do: 'done', ids: [], done: true }) }
  check(what, test(), text('.one').slice(0, 300));
};
await step(1, () => text('.f h4') === 'Refunds are never paid.', 'replaced');
await step(2, () => text('.one').includes('The report cannot be shown') && result(data.reviews[0]) === 'Report missing', 'deleted');
await step(3, () => text('.f h4') === 'Refunds are paid twice.', 'put back');
""")
    changing.join(5)
    done.write_text(json.dumps({"since": stamp(timedelta(minutes=2)), "done": []}))

    # What could not be saved is not left looking as if it was.
    done.chmod(0o400)
    support.chmod(0o500)
    run("nothing can be saved", """
await click('.row');
await click('Done', '.f');
await until(() => ui.toast && all('.f.gone').length === 0 && button('Done', '.f'), 'the finding to be open again');
goTo('agents');
await click('[data-a="switchAgent:security"]');
await until(() => $('[data-a="switchAgent:security"]').getAttribute('aria-checked') === 'true' && data.agents.list.find((a) => a.id === 'security').on, 'the switch to go back');
await click('[data-a="pop:standard"]');
await click('High', '.pop');
await until(() => data.agents.standard.effort === 'medium', 'the effort to go back');
goTo('settings');
await click('Project', '.dlg nav');
await click('[data-a="setting:allWorktrees"]');
await until(() => !data.settings.allWorktrees && $('[data-a="setting:allWorktrees"]').getAttribute('aria-checked') === 'false', 'the setting to go back');
""")
    support.chmod(0o700)
    done.chmod(0o600)
    assert path.read_text() == before

    # What only happens while something is going on, and the same colours in light and dark being readable.
    run("states", """
const base = data.reviews[0], status = { ...data.status, problem: null, watching: true };
const running = { ...base, key: 'r', subject: 'Being reviewed', state: 'running', must: 0, look: 0, serious: 0, agents: ['security', 'quality', 'x'], stages: { security: 'done', quality: 'reading', x: 'waiting' }, version: 'r' };
const waiting = { ...base, key: 'w', subject: 'Next', state: 'waiting', must: 0, look: 0, serious: 0, agents: [], version: 'w' };
show({ status, reviews: [base, waiting, running], checked: Date.now() - 12000 });
check('running first', all('.row .t').map((r) => r.innerText).join() === 'Being reviewed,Next,Newest commit' && text('.day') === 'Now', all('.row').map((r) => r.innerText));
check('progress', all('.row')[0].innerText.includes('1 of 3 agents done') && all('.row')[1].innerText.includes('Waiting its turn'), all('.row').map((r) => r.innerText));
check('rail', text('.watch').startsWith('Reviewing 1 commit') && /1[2-4] seconds ago/.test(text('.watch')), text('.watch'));
await act('open:r');
check('who is reading', text('.one').includes('2 agents still reading this commit') && all('.chip').length === 3, text('.one'));
const spinner = $('.row .spin'), scroller = $('.list .scroll');
show({ reviews: [base, waiting, { ...running, stages: { security: 'done', quality: 'done', x: 'reading' } }] });
check('redrawn in place', $('.row .spin') === spinner && $('.list .scroll') === scroller && text('.one').includes('1 agent still reading'));
show({ reviews: [base], status: { ...status, unfinished: 2 } });
check('closed when gone', !ui.open && text('.watch').startsWith('2 did not finish'), text('.watch'));
show({ status: { ...status, watching: false } });
check('paused', text('.watch').startsWith('Paused'), text('.watch'));
await act('open:' + base.key);
await until(() => all('.f').length === 2, 'the findings');

const canvas = document.createElement('canvas').getContext('2d', { willReadFrequently: true });
const colour = (value, under) => { canvas.fillStyle = under; canvas.fillRect(0, 0, 1, 1); canvas.fillStyle = value; canvas.fillRect(0, 0, 1, 1); const [r, g, b] = canvas.getImageData(0, 0, 1, 1).data; return `rgb(${r}, ${g}, ${b})` };
const light = (value) => { const [r, g, b] = value.match(/\\d+/g).map((v) => (v /= 255) <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4); return 0.2126 * r + 0.7152 * g + 0.0722 * b };
const readable = (where) => {
  for (const element of all('#root *')) {
    if (!element.offsetParent || element.closest('[inert], :disabled, .isoff') || ![...element.childNodes].some((n) => n.nodeType === 3 && n.nodeValue.trim())) continue;
    let under = '#141416';
    const chain = []; for (let e = element; e; e = e.parentElement) chain.unshift(getComputedStyle(e).backgroundColor);
    for (const value of chain) under = colour(value, under);
    const a = light(colour(getComputedStyle(element).color, under)), b = light(under);
    const ratio = (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05);
    if (ratio < 4.5) check(where + ' is hard to read', false, [element.innerText.slice(0, 40), Math.round(ratio * 10) / 10]);
  }
};
const places = [['a review', ''], ['agents', 'page:agents'], ['status', 'status'], ['providers', 'set:providers'], ['project', 'set:project']];
show({ status: { ...status, problem: { title: 'Something stopped', short: 'Reviews have stopped', detail: 'What to do', stops: true, actions: [{ label: 'Fix it', action: 'x', value: '' }] } } });
for (const [name, action] of places) {
  if (action) { if (ui.over) uncover(); act(action); }
  readable(name);
}
""", appearances=("light", "dark"))

    # Text from commits and reports is only ever text, and the page can go nowhere.
    run("untrusted text", """
const row = await until(() => all('.row').find((r) => r.innerText.includes('<img')), 'the commit with markup in it');
row.click();
await until(() => all('.f').length === 1, 'its finding');
check('markup', !$('#root img:not(.m)') && !$('#root script') && !$('.f b') && window.hacked === undefined && text('.f').includes('<b>as code</b>'), text('.f'));
location.href = 'https://example.com/';
const frame = document.createElement('iframe'); frame.src = 'https://example.com/'; document.body.append(frame);
let reached = false;
try { await fetch('https://example.com/'); reached = true } catch {}
await new Promise((r) => setTimeout(r, 300));
check('no way out', !reached && location.protocol === 'file:');
let refused = false;
try { await bridge.postMessage({ do: 'somethingElse' }) } catch { refused = true }
check('unknown requests', refused);
check('no keys', !JSON.stringify(data).includes('access_token'));
""")

    # One agent gets a model of its own; the others stay as they are.
    before = saved()
    run("one agent's model", """
goTo('agents');
await until(() => all('.at .r').length === data.agents.list.length && data.agents.list.length > 5, 'the agents');
check('all the same', text('.model h2') === 'Every agent uses claude-opus-5-6', text('.model h2'));
await click('[data-a="pop:standard"]');
check('effort', text('.pop').includes('Effort'));
await click('[aria-label="Codex"]', '.pop');
await until(() => text('.pop h4') === 'Codex', 'the other provider');
check('no effort for a model of another provider', !text('.pop').includes('Effort'), text('.pop'));
await click('.at .r');
check('a click beside it only closes it', !ui.pop && !ui.over);
await click('[data-a="pop:agent-security"]');
await click('[aria-label="Codex"]', '.pop');
await click('[data-a^="model:codex:"]');
await until(() => data.agents.list.find((a) => a.id === 'security').ownModel, 'its own model');
check('the rest', data.agents.list.filter((a) => a.ownModel).length === 1 && text('.model h2').startsWith(`${data.agents.list.length - 1} of ${data.agents.list.length} agents use claude-opus-5-6`), text('.model h2'));
""")
    after = saved()
    assert after["instructionSet"]["agents"]["security"]["provider"] == "codex", after["instructionSet"]
    assert all(d.startswith(("instructionSet.agents", "instructionSet.engineModels.codex")) for d in difference(before, after)), difference(before, after)

    # It stays its own when the shared one happens to become the same, and the window says so.
    before = path.read_text()
    run("the same by chance", """
goTo('agents');
const security = () => data.agents.list.find((a) => a.id === 'security');
await bridge.postMessage({ do: 'setModel', agent: null, choice: security().model });
await until(() => data.agents.standard.provider === 'codex', 'the shared model');
check('its own', security().ownModel && data.agents.list.filter((a) => a.ownModel).length === 1 && text('.model h2').startsWith('Every agent uses'), [security(), text('.model h2')]);
await click('[data-a="pop:agent-security"]');
await click('Use the same', '.pop');
await until(() => !security().ownModel, 'it to follow the others');
// Chosen on purpose, the same model is its own too, so it stays when the others move on.
await act('shut');
await click('[data-a="edit:security"].name');
await click('Its own', '.side');
await click('Save', '.side footer');
await until(() => !ui.over && security().ownModel, 'its own, though it is the same');
await bridge.postMessage({ do: 'setModel', agent: null, choice: { provider: 'claude', model: 'claude-opus-5-6', effort: 'medium' } });
await until(() => data.agents.standard.provider === 'claude', 'the others to move on');
check('it stays', security().model.provider === 'codex' && security().ownModel, security());
""")
    path.write_text(before)

    # A model that was given to one agent from Terminal is its own just the same.
    terminal = subprocess.run(
        [binary, "models", "--config", str(path), "set", "claude-opus-5-5", "--effort", "high", "--agent", "correctness"],
        capture_output=True, text=True, env=environment,
    )
    assert terminal.returncode == 0, terminal.stdout + terminal.stderr
    run("a model from Terminal", """
goTo('agents');
const own = () => data.agents.list.find((a) => a.id === 'correctness');
const was = JSON.stringify(own().model);
check('its own', own().ownModel && was.includes('claude-opus-5-5') && was.includes('high'), own());
await bridge.postMessage({ do: 'setModel', agent: null, choice: { provider: 'claude', model: 'claude-sonnet-5-6', effort: 'low' } });
await until(() => data.agents.standard.model === 'claude-sonnet-5-6', 'the others to move on');
check('it stays', own().ownModel && JSON.stringify(own().model) === was, own());
""")
    path.write_text(before)

    run("every agent's model", """
goTo('agents');
await click('[data-a="pop:standard"]');
await click('High', '.pop');
await until(() => data.agents.standard.effort === 'high', 'the effort');
await click('[data-a="pop:agent-security"]');
await click('Use the same', '.pop');
await until(() => data.agents.list.every((a) => !a.ownModel), 'the same model again');
""")
    after = saved()
    assert after["instructionSet"]["engineModels"]["claude"]["defaultReasoningEffort"] == "high"
    assert "security" not in after["instructionSet"].get("agents", {}), after["instructionSet"].get("agents")

    # Adding, changing, switching off, removing and bringing back.
    run("agents", """
goTo('agents');
await click('Add agent');
await click('Tests', '.pop');
await until(() => $('#looksFor')?.value.includes('would fail without it'), 'the starting text');
await click('When certain folders change');
await click('Add agent', '.side footer');
await until(() => ui.toast?.text.includes('Add at least one folder'), 'what is missing');
await click('Every commit', '.side');
await type('#name', 'Our tests');
await click('Add agent', '.side footer');
await until(() => data.agents.list.some((a) => a.id === 'our-tests'), 'the new agent');
check('the panel closed', !ui.over);

await click('[data-a="edit:security"].name');
await type('#name', 'Safety');
await type('#looksFor', 'Look for leaks.');
await click('Save', '.side footer');
await until(() => text('.at').includes('Safety'), 'the new name');
await click('[data-a="switchAgent:correctness"]');
await until(() => data.agents.list.find((a) => a.id === 'correctness').on === false, 'it to be off');

// Bringing one back brings back all of it.
await click('[data-a="switchAgent:our-tests"]');
await click('[data-a="pop:agent-our-tests"]');
await click('[aria-label="Codex"]', '.pop');
await click('[data-a^="model:codex:"]');
const ours = () => JSON.stringify(data.agents.list.find((a) => a.id === 'our-tests'));
await until(() => ours().includes('"provider":"codex"') && ours().includes('"on":false') && !ui.busy.size, 'its own model');
await new Promise((r) => setTimeout(r, 300));
const asItWas = ours();
await act('shut');
await click('[data-a="edit:our-tests"].name');
await click('Remove agent');
await until(() => ours() === undefined && ui.toast, 'it to be gone');
await click('Undo', '.toast');
await until(() => ours(), 'it to be back');
check('all of it is back', ours() === asItWas, [ours(), asItWas]);
await click('[data-a="edit:our-tests"].name');
await click('Remove agent');
await until(() => !ours(), 'it to be gone again');
await click('[data-a="edit:data-integrity"].name, [data-a="edit:data"].name');
const gone = ui.draft.id;
await click('Remove agent');
await until(() => data.agents.removed.some((a) => a.id === gone), 'one from the profile to be removed');
await click('Add agent');
await click('[data-a="restoreAgent:' + gone + '"]');
await until(() => data.agents.removed.map((a) => a.id).join() === 'our-tests', 'it to be back');

await click('[data-a="editShared"]');
await click('.rules summary');
check('the rules of the app', $('.rules').open && text('.rules pre').startsWith('What you have:') && text('.rules pre').includes('What is worth reporting:'), text('.rules'));
await type('#shared', 'This is a shop.');
await click('Save', '.side footer');
await until(() => data.agents.shared === 'This is a shop.', 'the shared text');
""")
    instructions = saved()["instructionSet"]
    # Only Save and Cancel end an editor with changes in it.
    run("what was typed is not lost", """
const escape = () => document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
const press = (down, up) => {
  down.dispatchEvent(new MouseEvent('mousedown', { bubbles: true }));
  up.dispatchEvent(new MouseEvent('click', { bubbles: true }));
};
const tries = { 'the ×': () => $('.side [aria-label="Close"]').click(), 'a click outside': () => press($('.scrim'), $('.scrim')), 'Escape': escape, 'a shortcut': () => goTo('agents'), 'another shortcut': () => goTo('settings') };
goTo('agents');
for (const [open, box] of [['edit:bug', '#looksFor'], ['editShared:', '#shared'], ['new:', '#name']]) {
  for (const [name, leaves] of Object.entries(tries)) {
    await act(open);
    // Nothing was changed yet, so it just closes. Selecting text and letting go outside is not a click there.
    press($(box), $('.scrim'));
    check(open + ' selecting', ui.over && ui.over !== 'settings', ui.over);
    leaves();
    check(open + ' closes with ' + name, !ui.over || ui.over === 'settings', ui.over);
    if (ui.over) await act('shut');
    await act(open);
    await type(box, 'Typed just now');
    ui.toast = null;
    leaves();
    check(open + ' stays with ' + name, $(box)?.value === 'Typed just now' && ui.toast?.text === 'Save or cancel your changes first', [ui.over, ui.toast]);
    await click('Cancel', '.scrim');
    check('Cancel ends it', !ui.over && !ui.draft, ui.over);
  }
}
await act('new:');
await type('#name', 'Without instructions');
await act('saveAgent');
check('a plain sentence', ui.toast.text.startsWith('Say what'), ui.toast.text);
await act('shut');
check('no update, no dot', !$('.nav .dot'));
show({ providers: data.providers.map((p) => p.inUse ? { ...p, newer: '99.0' } : p) });
check('an update shows without opening settings', $('.nav .dot') && $('.nav .dot').closest('button').title.includes('A newer version of'), $('.nav[data-a^="set:"]').title);
""")
    # Choosing what was chosen already changes nothing, and neither does going back to it.
    kept = path.read_text()
    run("the same choice again", """
const agent = () => data.agents.list.find((a) => a.id === 'frontend');
const was = JSON.stringify([agent().folders, agent().hasOtherRules, agent().everyCommit, agent().ownModel]);
check('it has rules of its own', agent().hasOtherRules && !agent().everyCommit, agent());
goTo('agents');
for (const [name, choices] of [['once', ['When certain folders change', 'Same as the others']], ['there and back', ['Every commit', 'When certain folders change', 'Its own', 'Same as the others']]]) {
  await act('edit:frontend');
  for (const choice of choices) await click(choice, '.side');
  await act('close');
  check(name + ' is no change', !ui.over, ui.toast);
  await act('edit:frontend');
  for (const choice of choices) await click(choice, '.side');
  await type('#looksFor', 'Look at the buttons, ' + name);
  await click('Save', '.side');
  await until(() => !ui.over && agent().instructions === 'Look at the buttons, ' + name, 'it to be saved ' + name);
  check(name + ' keeps its rules', JSON.stringify([agent().folders, agent().hasOtherRules, agent().everyCommit, agent().ownModel]) === was, [agent(), was]);
}
""")
    path.write_text(kept)
    # The same goes for the model that is ticked, also after a look at another.
    run("the same model again", """
const agent = () => data.agents.list.find((a) => a.id === 'tests');
goTo('agents');
for (const provider of ['claude', 'codex']) {
  const models = data.providers.find((p) => p.id === provider).models.map((m) => m.id);
  await bridge.postMessage({ do: 'setModel', agent: 'tests', choice: { provider, model: models[0] } });
  await until(() => agent().ownModel && agent().model.model === models[0], 'a model of its own');
  for (const others of [[], [models[1]]]) {
    await act('edit:tests');
    await click('[data-a="pop:draft"]');
    for (const model of [...others, models[0]]) {
      // The menu only lists them for a provider that is signed in.
      await act(`model:${provider}:${model}`);
      check('chosen', ui.draft.choice.model === model, ui.draft.choice);
    }
    document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
    await act('close');
    check(provider + ' is no change', !ui.over, [ui.draft?.choice, ui.draft?.before.choice]);
    if (ui.over) await act('shut');
  }
}
""")
    path.write_text(kept)
    # Looking at the providers from a new agent's model comes back to what was typed.
    run("providers from an unsaved agent", """
goTo('agents');
act('new:');
await type('#name', 'Half written');
await type('#looksFor', 'Look for something.');
await act('draftModel:1');
show({ providers: data.providers.map((p) => p.id === 'cursor' ? { ...p, checked: true, ready: false } : p) });
await click('[data-a="pop:draft"]');
await click('[aria-label="Cursor"]', '.pop');
await click('Open providers', '.pop');
check('providers', ui.over === 'settings' && ui.settings === 'providers', [ui.over, ui.settings]);
await act('set:project');
document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
await until(() => $('#name'), 'the agent to be back');
check('what was typed', $('#name').value === 'Half written' && $('#looksFor').value === 'Look for something.' && ui.draft.choice, [$('#name').value, ui.draft]);
await act('shut');
check('closed', !ui.over && !ui.draft, ui.over);
await act('set:providers');
await act('shut');
check('stays closed', !ui.over, ui.over);
""")
    assert saved()["instructionSet"] == instructions, "nothing was saved"
    assert instructions["agents"].pop("our-tests")["removed"] is True
    assert instructions["agents"] == {
        "security": {"title": "Safety", "instructions": "Look for leaks."}, "correctness": {"enabled": False},
    }, instructions["agents"]
    assert instructions["globalInstructions"] == "This is a shop.", instructions

    # A keychain that cannot be read is not the same as not being signed in.
    environment["AI_REVIEWER_KEYCHAIN"], usual = "-unreadable", environment.get("AI_REVIEWER_KEYCHAIN")
    run("a locked keychain", """
goTo('providers');
await click('App', '.dlg nav');
check('the focus stays on what was clicked', document.activeElement.textContent === 'App', document.activeElement.textContent);
await click('Providers', '.dlg nav');
await bridge.postMessage({ do: 'checkProviders' });
await until(() => data.providers.every((p) => p.checked), 'the providers');
const row = $('.dlg [data-key="openrouter"]').innerText;
check('says so', row.includes('keychain is locked') && row.includes('Open Keychain Access') && !row.includes('Connect'), row);
await bridge.postMessage({ do: 'openKeychain' });
""")
    environment["AI_REVIEWER_KEYCHAIN"] = usual

    # Settings, providers, and moving everything to another provider when one stops working.
    before = saved()
    run("settings", """
goTo('settings');
await click('Project', '.dlg nav');
check('switches', $('[data-a="setting:allWorktrees"]') && $('[data-a="atOnce:3"]'));
await act('setting:allWorktrees');
await act('atOnce:3');
await click('App', '.dlg nav');
check('the Dock switch', $('[data-a="setting:showInDock"]'));
await act('setting:showInDock');
check('saved', data.settings.allWorktrees && data.settings.atOnce === 3 && data.settings.showInDock, data.settings);
""")
    after = saved()
    assert difference(before, after) == ["hideDockIcon", "maxParallelCommitReviews", "watchAllWorktrees"], difference(before, after)

    run("providers", """
goTo('providers');
await until(() => data.providers.every((p) => p.checked), 'the providers to be looked at');
check('codex', data.providers.find((p) => p.id === 'codex').sentence === 'Signed in with your ChatGPT plan' || !data.providers.find((p) => p.id === 'codex').installed, data.providers);
await click('[data-a="signIn:openrouter"]');
await type('#key', 'sk-or-throwaway-for-the-check');
// Saved while the providers are being looked at already, which must not be what is shown afterwards.
bridge.postMessage({ do: 'checkProviders' });
await click('Save', '.connect');
await until(() => ui.toast?.text === 'OpenRouter is connected', 'the key to be saved');
check('ready as soon as it says so', data.providers.find((p) => p.id === 'openrouter').ready);
check('the key is nowhere in the window', !document.documentElement.outerHTML.includes('throwaway') && !JSON.stringify(data).includes('throwaway'));
await until(() => !$('#key'), 'the form to close');
await click('[data-a="pop:provider-openrouter"]');
await click('Remove what is saved');
await until(() => !data.providers.find((p) => p.id === 'openrouter').ready, 'the key to be removed');
await act('shut');
await act('fix:replaceProvider:claude:codex');
await until(() => data.agents.standard.provider === 'codex', 'the other provider');
check('its own model', data.agents.standard.model === 'gpt-6.3-astra', data.agents.standard);
await act('open:' + data.reviews.find((r) => r.state === 'failed').key);
check('tried again at once', text('.one').includes('It is tried again by itself at the next check.'), text('.one'));
""")
    assert saved()["aiProvider"] == "codex" and "throwaway" not in path.read_text()

    # A provider can be left to choose the model itself. That is not a model name, and is never saved as one.
    before = saved()
    unpinned = saved()
    unpinned["aiProvider"] = "codex"
    unpinned.pop("codexModel", None)
    unpinned["instructionSet"]["engineModels"].pop("codex")
    path.write_text(json.dumps(unpinned))
    run("no model chosen", """
goTo('agents');
check('in words', !data.agents.standard.model && text('.model h2') === 'Every agent uses the usual model', text('.model h2'));
await click('[data-a="edit:security"].name');
await click('Its own', '.side');
await click('Save', '.side footer');
await until(() => !ui.over, 'it to be saved');
""")
    assert "sual model" not in path.read_text() and "Default model" not in path.read_text(), path.read_text()
    path.write_text(json.dumps(before))

    # The profile can give agents models of their own. Choosing one agent's model leaves the others as they were.
    fresh = saved()
    fresh.update(aiProvider="codex", codexModel="gpt-6.3-astra", reviewProfilePath=str(root / "scripts/fixtures/routed-review.json"), instructionSet=None)
    path.write_text(json.dumps(fresh))
    run("models from the profile", """
goTo('agents');
const models = () => Object.fromEntries(data.agents.list.map((a) => [a.id, a.model.model]));
const was = models(), [first, second] = data.agents.list.filter((a) => a.ownModel).map((a) => a.id);
const others = (...changed) => Object.keys(was).filter((id) => !changed.includes(id) && models()[id] !== was[id]);
await bridge.postMessage({ do: 'setModel', agent: first, choice: null });
await until(() => !data.agents.list.find((a) => a.id === first).ownModel, 'it to follow the others');
check('the others stay', !others(first).length, [was, models()]);
await bridge.postMessage({ do: 'setModel', agent: second, choice: { provider: 'codex', model: 'gpt-6-sol' } });
await until(() => models()[second] === 'gpt-6-sol', 'its own model');
check('and still', !others(first, second).length, [was, models()]);
""")
    run("a menu and what is under it", """
goTo('agents');
const page = $('.page'), rows = all('.page [data-a^="pop:"]');
const wait = () => new Promise((r) => setTimeout(r, 300));
// A window that is still getting its size closes menus too.
await wait();
check('there is something to scroll', page.scrollHeight > page.clientHeight + 60, [page.scrollHeight, page.clientHeight]);
rows.at(-1).scrollIntoView();
rows.at(-1).click();
await wait();
check('opening one just after scrolling to it leaves it open', page.scrollTop > 0 && $('.pop'), [page.scrollTop, ui.pop]);
const inside = all('.pop, .pop *').find((e) => e.scrollHeight > e.clientHeight + 20 && getComputedStyle(e).overflowY !== 'visible');
if (inside) { inside.scrollTop = 20; await wait(); check('scrolling in it does too', ui.pop); }
page.scrollTop = page.scrollTop > 60 ? 0 : 60;
await wait();
check('scrolling the page closes it', !ui.pop && !$('.pop'), $('.pop')?.innerText.slice(0, 80));
""", size="1000x560")
    path.write_text(json.dumps(fresh))
    run("back from another provider", """
const agent = () => data.agents.list.find((a) => a.id === 'bug');
check('from the profile', agent().ownModel, agent());
await bridge.postMessage({ do: 'setModel', agent: 'bug', choice: { provider: 'claude', model: 'claude-opus-5-6' } });
await until(() => agent().model.provider === 'claude', 'the other provider');
await bridge.postMessage({ do: 'setModel', agent: 'bug', choice: null });
await until(() => agent().model.provider === 'codex', 'it to come back');
check('the same as the others', !agent().ownModel, agent());
""")
    path.write_text(json.dumps(before))

    # Somebody who signs in again is not told for another quarter of an hour that nobody is signed in.
    stopped = saved()
    stopped["aiProvider"] = "claude"
    path.write_text(json.dumps(stopped))
    claude = home / ".local/bin/claude"
    claude.parent.mkdir(parents=True, exist_ok=True)
    claude.write_text("#!/bin/bash\necho 2.0.0\n")
    claude.chmod(0o755)
    run("signing in", """
await until(() => data.status.problem?.provider === 'claude' && data.providers.every((p) => p.checked), 'the problem');
check('nothing saved yet', !data.providers.find((p) => p.id === 'claude').hasSavedKey);
await bridge.postMessage({ do: 'saveKey', provider: 'claude', name: 'claudeAPIKey', value: '' });
check('removing a key puts nothing right', data.status.problem?.provider === 'claude', data.status.problem);
goTo('providers');
await click('[data-a="pop:provider-claude"]');
check('nothing to remove', !text('.pop').includes('Remove'), text('.pop'));
document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
await act('signIn:claude');
await type('#key', 'throwaway-token');
await act('useKey:claude:claudeAPIKey');
check('the other key starts empty', $('#key').value === '', $('#key').value.length);
await act('useKey:claude:claudeOAuthToken');
await type('#key', 'throwaway-token');
act('saveKey');
await act('saveKey');
check('asking twice does not call it done', ui.connect && ui.busy.has('key') && !ui.toast, ui.toast);
await until(() => !data.status.problem, 'the problem to go');
// A key takes the place of the token, and the other way round.
const claude = () => data.providers.find((p) => p.id === 'claude');
await until(() => claude().hasSavedKey, 'the token to be noticed');
const token = claude().sentence;
await act('useKey:claude:claudeAPIKey');
check('says so', text('.connect').includes('It replaces the Claude token'), text('.connect'));
await type('#key', 'throwaway-key');
await click('Save', '.connect');
await until(() => claude().sentence !== token, 'the key to be used');
await bridge.postMessage({ do: 'saveKey', provider: 'claude', name: 'claudeOAuthToken', value: 'throwaway-token' });
await until(() => claude().sentence === token, 'the token to be used');
await click('[data-a="pop:provider-claude"]');
await click('Remove what is saved');
await until(() => !data.providers.find((p) => p.id === 'claude').hasSavedKey, 'it to be removed');
""")

    # Cursor uses a saved key before the account, so signing in would change nothing until the key is gone.
    agent = home / ".local/bin/agent"
    agent.write_text("#!/bin/bash\necho 1.0.0\n")
    agent.chmod(0o755)
    (home / ".cursor").mkdir(exist_ok=True)
    (home / ".cursor/auth.json").write_text(json.dumps({"accessToken": "pretend"}))
    run("back to the account", """
const cursor = () => data.providers.find((p) => p.id === 'cursor');
goTo('providers');
await act('useKey:cursor:cursorAPIKey');
await type('#key', 'throwaway-key');
await click('Save', '.connect');
await until(() => cursor().sentence === 'Connected with a key', 'the key to be used');
await click('[data-a="pop:provider-cursor"]');
check('no sign-in that does nothing', !text('.pop').includes('Sign in again') && text('.pop').includes('Change the key'), text('.pop'));
await click('Use your account instead');
await until(() => cursor().sentence === 'Signed in with your Cursor account', 'the account to be used');
await until(() => ui.toast?.text.startsWith('Cursor uses your account now'), 'it to say so');
""")
    # A saved key that is refused stops the reviews, and signing in would not help. Using the account does.
    refused = json.loads(ledger_text := (home / "state.json").read_text())
    refused["failed"] = {f"main:{shas['Failed commit']}": {
        "sha": shas["Failed commit"], "shortSha": shas["Failed commit"][:9], "worktreeID": "main", "worktreeBranch": "main",
        "failedAt": stamp(timedelta(seconds=1)), "engine": "cursor", "attempts": 1, "error": "cursor exited with status 1\nInvalid API key",
    }}
    (home / "state.json").write_text(json.dumps(refused))
    path.write_text(json.dumps(dict(stopped, aiProvider="cursor")))
    run("a key to refuse", """
await bridge.postMessage({ do: 'saveKey', provider: 'cursor', name: 'cursorAPIKey', value: 'throwaway-key' });
await until(() => data.providers.find((p) => p.id === 'cursor').hasSavedKey, 'the key to be noticed');
""")
    run("a key that is refused", """
await until(() => text('.strip').includes('Cursor did not accept the saved key'), 'the problem');
check('what helps', text('.strip').includes('Use your account instead') && text('.strip').includes('Change the key') && !text('.strip').includes('Sign in'), text('.strip'));
await click('Change the key', '.strip');
check('asks for the key', $('#key') && ui.connect?.provider === 'cursor', ui.connect);
await act('shut');
await click('Use your account instead', '.strip');
await until(() => !data.status.problem, 'the problem to go');
check('the account is used', !data.providers.find((p) => p.id === 'cursor').hasSavedKey && ui.toast?.text.startsWith('Cursor uses your account now'), ui.toast);
""")
    # A key from the environment is one that only whoever starts the app can take away.
    environment["CURSOR_API_KEY"] = "throwaway-key"
    run("a key from the environment", """
await until(() => text('.strip').includes('Cursor did not accept CURSOR_API_KEY'), 'the problem');
check('what helps', text('.strip').includes('Save a key') && !text('.strip').includes('Sign in') && !text('.strip').includes('account instead'), text('.strip'));
await until(() => data.providers.find((p) => p.id === 'cursor').sentence === 'Using CURSOR_API_KEY from the environment', 'where it is from');
await bridge.postMessage({ do: 'saveKey', provider: 'cursor', name: 'cursorAPIKey', value: 'throwaway-key' });
await until(() => data.providers.find((p) => p.id === 'cursor').hasSavedKey, 'the key to be noticed');
await act('useAccount:cursor');
check('says why not', ui.toast?.text.startsWith('Cursor would use CURSOR_API_KEY'), ui.toast);
await act('checkProviders');
check('the saved key stays', data.providers.find((p) => p.id === 'cursor').hasSavedKey);
""")
    del environment["CURSOR_API_KEY"]
    (home / "state.json").write_text(ledger_text)
    agent.unlink()
    claude.unlink()
    path.write_text(json.dumps(before))

    # The profile can put an agent on a provider of its own. What is chosen here still decides.
    owned = saved()
    profile = json.loads((root / "profiles/default-review.json").read_text())
    profile["agents"][1].update(provider="cursor")
    (home / "owned.json").write_text(json.dumps(profile))
    owned.update(aiProvider="claude", reviewProfilePath=str(home / "owned.json"))
    for name, action in (("the same as the others", "await bridge.postMessage({ do: 'setModel', agent: 'security', choice: null });"),
                         ("away from its provider", "await act('fix:replaceProvider:cursor:claude');")):
        path.write_text(json.dumps(owned))
        run(name, f"""
const agent = () => data.agents.list.find((a) => a.id === 'security');
check('from the profile', agent().model.provider === 'cursor' && agent().ownModel, agent());
{action}
await until(() => agent().model.provider === 'claude', 'it to move');
check('like the others', !agent().ownModel && agent().model.model === data.agents.standard.model, [agent().model, data.agents.standard]);
await bridge.postMessage({{ do: 'setModel', agent: null, choice: {{ provider: 'codex', model: 'gpt-6.3-astra' }} }});
await until(() => agent().model.provider === 'codex', 'it to follow them');
await bridge.postMessage({{ do: 'setModel', agent: 'security', choice: {{ provider: 'cursor' }} }});
await until(() => agent().model.provider === 'cursor', 'it to go back');
""")
    path.write_text(json.dumps(before))

    # Of three providers, the one that was asked for is the one that takes over.
    three = saved()
    three["aiProvider"] = "claude"
    three["instructionSet"]["agents"] = {"security": {"provider": "openrouter"}}
    path.write_text(json.dumps(three))
    run("a third provider", """
await act('fix:replaceProvider:openrouter:codex');
await until(() => data.agents.list.find((a) => a.id === 'security').model.provider === 'codex', 'the one that was chosen');
check('its usual model', data.agents.list.find((a) => a.id === 'security').model.model === 'gpt-6.3-astra', data.agents.list);
check('the others', data.agents.standard.provider === 'claude', data.agents.standard);
""")
    assert saved()["aiProvider"] == "claude" and saved()["instructionSet"]["agents"]["security"]["provider"] == "codex"

    # Worktrees that share a name, or a branch called like the first one, are still all there and every commit once.
    more = saved()
    more["watchAllWorktrees"] = True
    path.write_text(json.dumps(more))
    git("checkout", "-q", "-b", "feature")
    git("worktree", "add", "-q", str(home / "linked"), "main")
    for number in (1, 2):
        git("worktree", "add", "-q", "--detach", str(home / f"w{number}/same"))
    run("worktrees with the same name", """
check('every commit once', new Set(data.reviews.map((r) => r.short)).size === data.reviews.length && data.reviews.length === 6, data.reviews.map((r) => [r.key, r.subject]));
goTo('status');
await until(() => all('.wt').length === 4, 'the worktrees');
data.checked = 1; draw(); draw();
check('still four', all('.wt').length === 4, all('.wt').map((w) => w.innerText));
""")
    # The project can be a linked worktree. The main checkout is one of them all the same.
    path.write_text(json.dumps(dict(more, repoPath=str(home / "linked"))))
    run("from a linked worktree", "check('all four', data.status.worktrees.length === 4 && data.status.worktrees.some((w) => w.name === 'feature'), data.status.worktrees);")
    # One that Git cannot read is named, and the rest is still there. Also after a new commit.
    path.write_text(json.dumps(more))
    head = repo / ".git/worktrees/linked/HEAD"
    fine = head.read_text()
    head.write_text("1" * 40 + "\n")
    run("a damaged worktree", """
check('the others', data.reviews.length === 6, data.reviews.length);
check('says so', data.status.worktrees.filter((w) => w.broken).length === 1, data.status.worktrees);
show({ status: { ...data.status, watching: true, unfinished: 0, problem: { title: 'Git cannot read one worktree', short: 'Not everything is reviewed', detail: '', stops: false, actions: [] } } });
check('not all well', text('.watch').startsWith('Not everything is reviewed') && !text('.watch').includes('stopped'), text('.watch'));
goTo('status');
check('in the list', text('.side').includes('Cannot be read') && text('.side').startsWith('Not everything is reviewed'), text('.side').slice(0, 200));
""")
    head.write_text("")
    run("an empty HEAD", "check('is not forgotten', data.status.worktrees.length === 4 && data.status.worktrees.filter((w) => w.broken).length === 1, data.status.worktrees);")
    head.write_text(fine)
    # Without the ledger nothing can be reviewed, whatever else is well.
    records = ledger.read_text()
    ledger.write_text("{")
    run("an unreadable ledger", """
check('stopped', data.status.problem?.stops && text('.watch').includes('Reviews have stopped'), data.status.problem);
check('says why', text('.strip').includes('could not be read') && text('.strip').includes('Open the log'), text('.strip'));
""")
    # Failures that hold nothing up are a warning, however many there are.
    failing = json.loads(records)
    failing["reviewed"], template = {}, next(iter(failing["failed"].values()))
    failing["failed"] = {f"main:{sha}": dict(template, sha=sha, shortSha=sha[:9], failedAt=stamp(timedelta(seconds=n)), error="claude exited with status 1")
                         for n, sha in enumerate(list(shas.values())[:3])}
    ledger.write_text(json.dumps(failing))
    run("three failures", """
check('a warning', data.status.problem?.title.includes('last 3 reviews') && !data.status.problem.stops && !text('.watch').includes('stopped'), data.status.problem);
""")
    # A review with something open stays in the list when it is no longer among the newest, until that is done.
    aged = json.loads(records)
    aged["reviewed"][f"main:{shas['Old commit']}"]["reviewedAt"] = stamp(timedelta(seconds=100))
    ledger.write_text(json.dumps(aged))
    path.write_text(json.dumps(dict(more, watchAllWorktrees=False, sweepDepth=1)))
    git("commit", "-q", "--allow-empty", "-m", "Newer than every review")
    old = f"data.reviews.find((r) => r.subject === 'Old commit')"
    run("something open a long time", f"""
check('there', {old} && {old}.must + {old}.look === 1, data.reviews.map((r) => r.subject));
await act('open:' + {old}.key);
await until(() => all('.f').length === 1, 'its finding');
await bridge.postMessage({{ do: 'done', ids: details.get(ui.open).findings.map((f) => f.id), done: true }});
""")
    run("nothing open any more", f"check('gone', !{old} && data.reviews.length > 0, data.reviews.map((r) => r.subject));")
    git("reset", "-q", "--hard", "HEAD~1")
    ledger.write_text(records)
    path.write_text(json.dumps(more))
    # What was marked as done is not forgotten because the file is damaged.
    marks = done.read_text()
    # With a review that is only in the list because something in it is open.
    ledger.write_text(json.dumps(dict(aged, failed={})))
    path.write_text(json.dumps(dict(more, watchAllWorktrees=False, sweepDepth=1)))
    git("commit", "-q", "--allow-empty", "-m", "Newer than every review")
    for damaged in (marks[:-5], "{"):
        done.write_text(damaged)
        run("open findings without done marks", f"check('still there', {old} && {old}.must + {old}.look === 1, data.reviews.map((r) => r.subject));")
    git("reset", "-q", "--hard", "HEAD~1")
    path.write_text(json.dumps(more))
    done.write_text(marks[:-5])
    ledger.write_text(json.dumps(dict(json.loads(records), failed={})))
    run("unreadable done marks", """
check('says so', data.status.problem?.title.includes('marked as done') && !data.status.problem.stops && text('.strip').includes('Start again from now'), data.status.problem);
check('all open', data.reviews.some((r) => r.must + r.look > 0), data.reviews.map((r) => r.must + r.look));
let refused = false;
try { await bridge.postMessage({ do: 'done', ids: ['x'], done: true }) } catch { refused = true }
check('nothing written', refused);
""")
    assert done.read_text() == marks[:-5], "the damaged file was written over"
    # Somebody repairs it while the window is open.
    (home / "marks").write_text(marks)
    repair = subprocess.Popen(["sh", "-c", f"sleep 2; cat '{home}/marks' > '{done}'"])
    run("repaired done marks", """
check('damaged at first', data.status.problem?.title.includes('marked as done'), data.status.problem);
for (let n = 0; n < 40 && data.status.problem; n++) { await new Promise((later) => setTimeout(later, 150)); await bridge.postMessage({ do: 'checkProviders' }) }
await until(() => !data.status.problem?.title.includes('marked as done'), 'the warning to go');
""")
    repair.wait()
    done.write_text(marks[:-5])
    # When the new file cannot be written, nothing changes.
    support.chmod(0o500)
    run("no room for a new file", """
let refused = false;
try { await bridge.postMessage({ do: 'newDone' }) } catch { refused = true }
await bridge.postMessage({ do: 'checkProviders' });
check('still says so', refused && data.status.problem?.title.includes('marked as done'), [refused, data.status.problem]);
""")
    support.chmod(0o700)
    assert done.read_text() == marks[:-5]
    run("a new file for done marks", """
await act('fix:newDone:');
await until(() => !data.status.problem?.title.includes('marked as done'), 'the warning to go');
""")
    aside, = support.glob("done-findings.json.unreadable-*")
    assert aside.read_text() == marks[:-5] and json.loads(done.read_text())["done"] == []
    aside.unlink()
    done.write_text(marks)
    ledger.write_text(records)
    # Reports name a category. A new agent must not take one that another agent already has.
    settings = path.read_text()
    profile = json.loads((root / "profiles/default-review.json").read_text())
    taken = next(a for a in profile["agents"] if a["category"] != a["id"])["category"]
    run("an agent named like a category", f"""
await bridge.postMessage({{ do: 'saveAgent', id: '', title: '{taken}', instructions: 'Look closely.' }});
check('a name of its own', data.agents.list.some((a) => a.id === '{taken}-2') && !data.agents.list.some((a) => a.id === '{taken}'), data.agents.list.map((a) => a.id));
""")
    path.write_text(settings)
    run("an agent named like the category of a removed one", f"""
const owner = data.agents.owners['{taken}'];
await bridge.postMessage({{ do: 'removeAgent', id: owner }});
await bridge.postMessage({{ do: 'saveAgent', id: '', title: '{taken}', instructions: 'Look closely.' }});
await bridge.postMessage({{ do: 'restoreAgent', id: owner }});
check('a name of its own', data.agents.list.some((a) => a.id === '{taken}-2') && !data.agents.list.some((a) => a.id === '{taken}'), data.agents.list.map((a) => a.id));
data.agents.list.forEach((a) => {{ data.agents.titles[a.id] = 'Same' }});
check('whose it is', raisedBy({{ agents: ['{taken}'] }}).join() === owner, raisedBy({{ agents: ['{taken}'] }}));
""")
    path.write_text(settings)
    # The arrows carry on from a review that has just left the list.
    run("the arrows", """
const real = data.reviews[0], make = (n) => ({ ...real, key: 'main:' + n, subject: 'Number ' + n, state: 'done', must: 0, look: 1, settled: false });
const show3 = (dealt) => { data.reviews = [1, 2, 3].map((n) => n === dealt ? { ...make(n), look: 0, settled: true } : make(n)); draw() };
show({ status: { ...data.status, problem: null } });
ui.tab = 'check';
for (const [at, up, down] of [[1, null, 2], [2, 1, 3], [3, 2, null]]) {
  show3(); ui.open = 'main:' + at; show3(at);
  const [newer, older] = all('.one [data-a^="step:"]');
  check('out of the list', all('.row').length === 2, all('.row').length);
  check('buttons at ' + at, newer.disabled === !up && older.disabled === !down, [at, newer.disabled, older.disabled]);
  if (down) { ACTIONS.step(older.dataset.a.slice(5)); check('down from ' + at, ui.open === 'main:' + down, ui.open) }
  if (up) { ui.open = 'main:' + at; show3(at); ACTIONS.step(all('.one [data-a^="step:"]')[0].dataset.a.slice(5)); check('up from ' + at, ui.open === 'main:' + up, ui.open) }
}
""")
    # One story everywhere when something stops reviews, and an earlier search does not hide what failed.
    run("could not start", """
show({ status: { ...data.status, watching: false, problem: { title: 'Reviews could not start.', short: 'Reviews could not start', detail: 'Another copy', stops: true, actions: [] } } });
ui.tab = 'now';
ui.search = '';
data.reviews = data.reviews.filter((r) => !['running', 'waiting'].includes(r.state));
draw();
check('empty list', text('.blank').includes('Reviews could not start.'), text('.blank'));
goTo('status');
check('not paused', !text('.side').includes('Paused') && !text('.watch').includes('Paused') && text('.side').includes('Not yet'), text('.side').slice(0, 300));
await act('shut');
await type('#search', 'nothing like this');
check('typed', all('.row').length === 0);
await act('fix:showFailed:');
check('shown', ui.tab === 'missed' && !ui.search && all('.row').length > 0, [ui.tab, ui.search, all('.row').length]);
check('the field is empty too', $('#search').value === '', $('#search').value);
""")
    # A key is not a plan, whatever the words end in.
    run("what an agent is paid with", """
const paid = (sentence) => { show({ providers: data.providers.map((p) => p.id === 'claude' ? { ...p, sentence } : p) }); return onPlan('claude') };
const said = ['Signed in with your Claude plan', 'Using an Anthropic key, which is billed separately from your plan', 'Not signed in with a ChatGPT plan'].map(paid);
check('plan and key', said.join() === 'your Claude plan,Claude,Claude', said);
""")
    # The end of a long file name gives way, and the names of those who found it, but never the line.
    run("a long file name", """
await act('open:' + data.reviews.find((r) => r.subject === 'Newest commit').key);
await until(() => all('.f').length === 2, 'the findings');
Object.assign(details.get(ui.open).findings[0], { path: 'a/' + 'very_long_name_'.repeat(9) + '.sql', line: 1234, agents: data.agents.list.map((a) => a.id) });
draw();
const [name, line] = document.querySelector('.meta .file').children, by = document.querySelector('.meta .by').getBoundingClientRect();
check('the line shows', line.textContent === ', line 1234' && line.scrollWidth <= line.clientWidth + 1 && line.getBoundingClientRect().right <= by.left, [line.textContent, line.getBoundingClientRect().right, by.left]);
check('most of the name', name.getBoundingClientRect().width > 200 && by.width > 40, [name.getBoundingClientRect().width, by.width]);
""")
    run("many removed agents", """
goTo('agents');
data.agents.removed = Array.from({ length: 25 }, (_, n) => ({ id: `gone-${n}`, title: `Gone ${n}` }));
document.querySelector('[data-a="pop:add"]').click();
const menu = document.querySelector('.menu'), frame = menu.getBoundingClientRect();
check('fits', frame.top >= 0 && frame.bottom <= innerHeight, [frame.top, frame.bottom, innerHeight]);
menu.scrollTop = 1e6;
check('last one', all('.menu .mi').at(-1).getBoundingClientRect().bottom <= innerHeight, all('.menu .mi').at(-1).getBoundingClientRect().bottom);
""", size="860x600")
    for name in ("linked", "w1/same", "w2/same"):
        git("worktree", "remove", "--force", str(home / name))
    git("checkout", "-q", "main")
    git("branch", "-D", "feature")
    path.write_text(before if isinstance(before, str) else json.dumps(before))

    # Another project starts with a ledger of its own, and the first one is as it was on the way back.
    path.write_text(before if isinstance(before, str) else json.dumps(before))
    other = home / "other"
    subprocess.run(["git", "clone", "-q", str(repo), str(other)], check=True, env=environment)
    settings = saved()
    settings["statePath"] = None
    path.write_text(json.dumps(settings))
    usual = support / "state.json"
    usual.write_text((home / "state.json").read_text())
    run("another project", f"""
const last = data.status.lastReview, all5 = data.reviews.filter((r) => r.state === 'done').length;
check('reviews', last && all5 === 4, [last, all5]);
await bridge.postMessage({{ do: 'chooseProject', folder: '{other}' }});
await until(() => data.settings.folder.endsWith('other') && !data.status.lastReview, 'the other one');
check('nothing of the first', data.reviews.length === 6 && data.reviews.every((r) => !['done', 'failed', 'skipped'].includes(r.state)), data.reviews.map((r) => r.state));
await bridge.postMessage({{ do: 'chooseProject', folder: '{repo}' }});
await until(() => data.status.lastReview === last && data.reviews.filter((r) => r.state === 'done').length === all5, 'the first one again');
""")
    assert not saved().get("statePath") and json.loads(next(support.glob("ledger-*.json")).read_text())["ignoreCommitsBefore"]

    # A settings file that cannot be read is never written over.
    path.write_text('{"repoPath": 12}')
    broken = path.read_text()
    run("unreadable settings", """
check('says so', text('.strip').startsWith('The settings file could not be read'), text('.strip'));
let refused = false;
try { await bridge.postMessage({ do: 'setting', name: 'atOnce', value: 2 }) } catch { refused = true }
check('refuses changes', refused);
""")
    assert path.read_text() == broken
    run("starting again", "await click('Start again with new settings');\nawait until(() => text('.blank').includes('Choose the project'), 'a fresh start');")
    assert any("unreadable" in p.name and p.read_text() == broken for p in support.iterdir())

if failed:
    sys.exit("Failed: " + ", ".join(failed))
print("Window checks passed (reviews, findings, missing reports, failed saves, done and undo, search, untrusted text, no way out, models, agents, settings, keys, provider switch, unreadable file).")
