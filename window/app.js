'use strict'
// The window. The app sends `data`; `ui` is what this page remembers by itself, such as which review is open.
// Everything is drawn from those two by `draw`, which changes only the parts of the page that are different.
// All text that came from a commit, a report or a model goes through `esc` or `rich`.

const bridge = window.webkit?.messageHandlers?.reviewer
const data = { reviews: null, agents: { list: [], removed: [], titles: {}, owners: {}, shared: '', rules: '', standard: null }, providers: [], status: null, settings: {}, checked: null }
const fresh = () => ({
  page: 'reviews', open: null, tab: 'all', search: '', agent: null, expanded: new Set(),
  over: null, settings: 'providers', draft: null, connect: null, pop: null, toast: null, sure: null, busy: new Set(),
})
const ui = fresh()
const details = new Map()

// ---------- Small helpers

const esc = (text) => String(text ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c])
const rich = (text) => esc(text).replace(/`([^`]+)`/g, '<code>$1</code>')
const plain = (text) => String(text ?? '').replace(/`/g, '')
const icon = (name, extra = '') => `<svg class="i ${extra}" viewBox="0 0 24 24" aria-hidden="true">${ICONS[name] ?? ''}</svg>`
const mark = (provider) => {
  const logo = MARKS[provider]
  if (!logo) return icon('bot')
  if (logo.img) return `<img class="m" src="${logo.img}" alt="">`
  return `<svg class="m m-${esc(provider)}" viewBox="${logo.vb}" aria-hidden="true">${logo.d.map((d) => `<path fill-rule="evenodd" d="${d}"/>`).join('')}</svg>`
}
const count = (n, one, many = `${one}s`) => `${n} ${n === 1 ? one : many}`
const words = (list) => new Intl.ListFormat('en-GB', { type: 'conjunction' }).format(list)

const clock = (at) => new Date(at).toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' })
const dayName = (at) => {
  const date = new Date(at)
  const start = (d) => new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime()
  const days = Math.round((start(new Date()) - start(date)) / 864e5)
  if (days === 0) return 'Today'
  if (days === 1) return 'Yesterday'
  const sameYear = date.getFullYear() === new Date().getFullYear()
  return date.toLocaleDateString('en-GB', { weekday: 'long', day: 'numeric', month: 'long', year: sameYear ? undefined : 'numeric' }).replace(',', '')
}
const when = (at) => `${dayName(at)} at ${clock(at)}`
const shortWhen = (at) => dayName(at) === 'Today' ? clock(at) : new Date(at).toLocaleDateString('en-GB', { day: 'numeric', month: 'short' })
const lastChecked = () => {
  if (!data.status?.watching && !stopped()) return 'Paused'
  if (!data.checked) return data.status.watching ? 'Starting' : 'Not yet'
  const seconds = Math.max(0, Math.round((Date.now() - data.checked) / 1000))
  if (seconds < 3) return 'Just now'
  if (seconds < 90) return `${seconds} seconds ago`
  if (seconds < 90 * 60) return `${Math.round(seconds / 60)} minutes ago`
  return `${Math.round(seconds / 3600)} hours ago`
}

const LOOKS = { bug: 'bug', impact: 'git-fork', security: 'shield', quality: 'ruler', compliance: 'book-check', architecture: 'layers', workflow: 'repeat', integrator: 'plug', ui: 'app-window', correctness: 'bug', tests: 'flask-conical', speed: 'gauge', accessibility: 'accessibility' }
const look = (agent) => LOOKS[agent] ?? 'bot'
const agentName = (id) => data.agents.titles[id] ?? (id ? id[0].toUpperCase() + id.slice(1).replace(/-/g, ' ') : 'An agent')
// The profile lists agents in the order they are run. This is the order people look for them.
const ORDER = ['bug', 'impact', 'security', 'quality', 'compliance', 'architecture', 'workflow', 'integrator', 'ui']
const inOrder = (ids) => [...ids].sort((a, b) => (ORDER.indexOf(a) + 1 || 99) - (ORDER.indexOf(b) + 1 || 99))
const tile = (agent, state = '') => `<span class="tile ${state}">${icon(look(agent))}</span>`

const provider = (id) => data.providers.find((p) => p.id === id)
const providerName = (id) => provider(id)?.name ?? 'The provider'
const EFFORTS = { none: 'None', minimal: 'Minimal', low: 'Low', medium: 'Medium', high: 'High', xhigh: 'Extra high', max: 'Max' }
const effortName = (effort) => EFFORTS[effort] ?? effort
const modelName = (m) => m.model ?? 'the usual model'

// ---------- Talking to the app

async function ask(request) {
  try {
    return await bridge.postMessage(request)
  } catch (error) {
    say(String(error?.message ?? error))
    throw error
  }
}

/** Runs a request once at a time and shows that it is under way on the button that asked. Asking again meanwhile ends there,
    so nobody is told that it is done before it is. */
async function during(name, request) {
  if (ui.busy.has(name)) throw new Error('Already under way')
  ui.busy.add(name)
  draw()
  try {
    return await ask(request)
  } finally {
    ui.busy.delete(name)
    draw()
  }
}

/** Called by the app with whichever parts of `data` have changed. */
function show(parts) {
  Object.assign(data, parts)
  if (ui.open) {
    const review = data.reviews?.find((r) => r.key === ui.open)
    if (!review) ui.open = null
    else if (review.state === 'done' && details.get(ui.open)?.version !== review.version) loadFindings(review)
  }
  draw()
}

async function loadFindings(review) {
  const { key, version } = review
  const earlier = details.get(key)
  if (earlier?.loading === version) return
  details.set(key, { ...earlier, loading: version })
  let findings = null
  try {
    findings = JSON.parse(await bridge.postMessage({ do: 'findings', key }))
  } catch (error) {
    say(String(error?.message ?? error))
  }
  details.set(key, { version, findings })
  if (ui.open === key) draw()
}

/** Reads the open review again. What it shows now stays until the answer is there. */
function reread() {
  const shown = details.get(ui.open), review = data.reviews?.find((r) => r.key === ui.open)
  details.clear()
  if (review?.state !== 'done') return
  if (shown) details.set(review.key, { findings: shown.findings })
  loadFindings(review)
}

function reset() {
  Object.assign(ui, fresh())
  below = null
  details.clear()
}

let toastTimer
function say(text, undo) {
  ui.toast = { text, undo }
  document.getElementById('spoken').textContent = text
  clearTimeout(toastTimer)
  toastTimer = setTimeout(() => { ui.toast = null; draw() }, undo ? 8000 : 4000)
  draw()
}

// ---------- Reviews

const open = (review) => review.must + review.look
const kind = (review) => review.state !== 'done' ? review.state : !review.hasReport ? 'gone' : review.must ? 'must' : review.look ? 'look' : review.serious && !settled(review) ? 'older' : 'clear'
// Reviews from before findings could be marked are not asked about, but it is not true that they were dealt with.
const settled = (review) => !review.serious || review.settled
const STATES = {
  running: ['loader-circle', 'run', 'spin'], waiting: ['clock', 'off'], skipped: ['circle-slash', 'off'], missed: ['circle-dashed', 'off'],
  failed: ['triangle-alert', 'bad'], must: ['circle-alert', 'bad'], look: ['circle-alert', 'warn'], older: ['circle-alert', 'off'], gone: ['circle-dashed', 'off'], clear: ['circle-check', 'good'],
}
const stateIcon = (review) => {
  const [name, tone, extra] = STATES[kind(review)]
  return `<span class="st ${tone}">${icon(name, extra)}</span>`
}
const finished = (review) => Object.values(review.stages).filter((stage) => stage === 'done').length
function result(review) {
  switch (kind(review)) {
    case 'running': return review.agents.length ? `${finished(review)} of ${review.agents.length} agents done` : 'Starting'
    case 'waiting': return stopped() ? 'Waiting' : 'Waiting its turn'
    case 'skipped': return 'Skipped'
    case 'missed': return 'Not reviewed'
    case 'failed': return 'Did not finish'
    case 'must': return `${review.must} to fix${review.look ? `, ${review.look} to check` : ''}`
    case 'look': return `${review.look} to check`
    case 'gone': return 'Report missing'
    case 'older': return count(review.serious, 'finding')
    default: return review.serious ? 'All dealt with' : review.minor ? `${review.minor} minor` : 'Nothing found'
  }
}
const stopped = () => Boolean(data.status?.problem?.stops)
const TABS = {
  all: ['All', () => true],
  check: ['To check', (r) => open(r) > 0],
  now: ['In progress', (r) => r.state === 'running' || r.state === 'waiting'],
  missed: ['Not reviewed', (r) => ['failed', 'skipped', 'missed'].includes(r.state)],
}
const sorted = () => {
  const rank = (r) => ({ running: 0, waiting: 1 })[r.state] ?? 2
  return [...(data.reviews ?? [])].sort((a, b) => rank(a) - rank(b))
}
const isShown = (r) => {
  const search = ui.search.trim().toLowerCase()
  return TABS[ui.tab][1](r) && (!search || `${r.subject} ${r.branch} ${r.short}`.toLowerCase().includes(search))
}
const shownReviews = () => sorted().filter(isShown)
/** What the arrows go through: the list, and the open review where it was when it is no longer in there. */
const stepped = () => sorted().filter((r) => r.key === ui.open || isShown(r))

const counted = (n) => n ? `<span>${n}</span>` : ''

function reviewsPage() {
  if (data.status?.needsProject) {
    return `<div class="head" data-drag><h1>Reviews</h1></div><div class="body"><div class="card list"><div class="blank"><h2>Choose the project to review</h2>
      <p>Every new commit in it will be read by your agents, and what they find is listed here.</p>
      <button class="btn main" data-a="chooseProject">${icon('folder')}Choose a folder</button></div></div></div>`
  }
  const rows = shownReviews()
  const chosen = ui.open && data.reviews?.find((r) => r.key === ui.open)
  return `<div class="head" data-drag><h1>Reviews</h1><div class="grow"></div>
    <label class="find">${icon('search')}<input id="search" type="search" placeholder="Search" aria-label="Search reviews" value="${esc(ui.search)}"></label></div>
    ${strip()}
    <div class="body ${chosen ? 'split' : ''}"><div class="card list" data-key="list">
      <div class="tabs" role="tablist">${Object.entries(TABS).map(([id, [name, test]]) => `<button class="tab ${ui.tab === id ? 'on' : ''}" role="tab" aria-selected="${ui.tab === id}" data-a="tab:${id}">${name}${counted((data.reviews ?? []).filter(test).length)}</button>`).join('')}</div>
      ${listNote(rows)}
      <div class="scroll" data-list>${data.reviews === null ? blank('Reading the reviews', '') : rows.length ? reviewRows(rows) : emptyList()}</div>
    </div>${chosen ? reviewPane(chosen, stepped()) : ''}</div>`
}

function listNote(rows) {
  if (ui.search || !rows.length) return ''
  const failed = rows.filter((r) => r.state === 'failed' || r.state === 'missed').length
  // It asks about the ones that are there now, and touches no others. Cancel is where the link was, and as wide, so clicking twice changes nothing.
  const sure = (question, yes, label, was) => `<div class="note" data-key="note"><span>${question}</span><span class="grow"></span><button class="link" data-a="${yes}">${label}</button><button class="link in-place" data-a="notSure" data-was="${was}">Cancel</button></div>`
  if (ui.sure?.about === 'done') return sure(`All ${count(ui.sure.ids.length, 'finding')}?`, 'allDone', 'Mark as done', 'Mark all as done')
  if (ui.sure?.about === 'review') return sure(`All ${count(ui.sure.ids.length, 'commit')}?`, 'reviewAll', 'Review', 'Review them now')
  if (ui.tab === 'check') return `<div class="note" data-key="note"><span>${count(rows.length, 'review')} with something to check</span><span class="grow"></span><button class="link" data-a="askAllDone">Mark all as done</button></div>`
  if (ui.tab === 'missed' && failed) return `<div class="note" data-key="note"><span>${count(failed, 'commit')} could still be reviewed</span><span class="grow"></span>${data.status?.unfinished ? '<button class="link" data-a="ignoreFailed" title="Stop warning about them. They stay in this list.">Ignore</button>' : ''}<button class="link" data-a="askReviewAll">Review ${failed === 1 ? 'it' : 'them'} now</button></div>`
  return ''
}

function reviewRows(rows) {
  let day = ''
  return rows.map((r) => {
    const group = ['running', 'waiting'].includes(r.state) ? 'Now' : dayName(r.at)
    const heading = group === day ? '' : `<h2 class="day" data-key="day ${esc(group)}">${esc(group)}</h2>`
    day = group
    const tone = STATES[kind(r)][1]
    return `${heading}<button class="row ${r.key === ui.open ? 'on' : ''}" data-key="${esc(r.key)}" data-a="open:${esc(r.key)}" ${r.key === ui.open ? 'aria-current="true"' : ''}>
      ${stateIcon(r)}<span class="what"><span class="t cut">${esc(r.subject)}</span><span class="res under ${tone}">${result(r)}</span></span>
      <span class="res ${tone}">${result(r)}</span><span class="quiet cut br" title="${esc(r.branch)}">${esc(r.branch)}</span><span class="when">${clock(r.at)}</span></button>`
  }).join('')
}

const blank = (title, text, button = '') => `<div class="blank"><h2>${title}</h2>${text ? `<p>${text}</p>` : ''}${button}</div>`
const emptyList = () => {
  if (ui.search) return blank(`Nothing matches “${esc(ui.search)}”`, '', '<button class="btn" data-a="clearSearch">Clear the search</button>')
  if (ui.tab === 'check') return blank('Nothing left to check', '')
  if (ui.tab === 'now') return blank('Nothing is being reviewed', stopped() ? esc(data.status.problem.title) : data.status?.watching ? 'The next commit starts by itself.' : 'Reviews are paused.')
  if (ui.tab === 'missed') return blank('Every commit has been reviewed', '')
  return blank('No commits yet', 'New ones appear here as soon as they are made.')
}

// ---------- One review

const isMust = (f) => f.score >= 95
const isSerious = (f) => f.score >= 80

function reviewPane(review, rows) {
  const index = rows.findIndex((r) => r.key === review.key)
  const all = details.get(review.key)?.findings
  const findings = review.state === 'done' && all ? all : []
  const raised = (agent) => findings.filter((f) => raisedBy(f).includes(agent))
  const agents = inOrder(new Set([...review.agents, ...findings.flatMap(raisedBy)]))
  const chips = agents.map((agent) => {
    const stage = review.stages[agent]
    if (review.state === 'running') {
      return `<span class="chip ${stage}">${tile(agent, { reading: 'now', done: 'done', waiting: 'wait' }[stage] ?? '')}${esc(agentName(agent))}${stage === 'done' ? icon('check', 'ok') : stage === 'reading' ? '<span class="n">reading</span>' : ''}</span>`
    }
    const mine = raised(agent)
    if (review.state !== 'done' || !mine.length) return `<span class="chip still">${tile(agent)}${esc(agentName(agent))}${review.state === 'done' && all ? icon('check', 'ok') : ''}</span>`
    const waiting = open(review) && mine.some((f) => isSerious(f) && !f.done)
    return `<button class="chip ${ui.agent === agent ? 'on' : ''}" aria-pressed="${ui.agent === agent}" data-a="agent:${esc(agent)}" title="Show only what ${esc(agentName(agent))} found">${tile(agent, waiting ? 'hit' : '')}${esc(agentName(agent))}<span class="n">${mine.length}</span></button>`
  }).join('')
  const left = findings.some((f) => !f.done && (!ui.agent || raisedBy(f).includes(ui.agent)))
  return `<section class="card one" data-key="one ${esc(review.key)}" aria-label="${esc(review.subject)}"><header>
    <div class="bar"><button class="btn ghost icon back" data-a="open:" title="Back to the list" aria-label="Back to the list">${icon('arrow-left')}</button><h2>${esc(review.subject)}</h2>
      <button class="btn ghost icon" data-a="step:${index - 1}" ${index < 1 ? 'disabled' : ''} title="Newer review" aria-label="Newer review">${icon('chevron-up')}</button>
      <button class="btn ghost icon" data-a="step:${index + 1}" ${index < 0 || index >= rows.length - 1 ? 'disabled' : ''} title="Older review" aria-label="Older review">${icon('chevron-down')}</button>
      ${review.state === 'done' ? `<button class="btn ghost icon" data-a="pop:review" title="More" aria-label="More for this review" aria-haspopup="menu">${icon('ellipsis')}</button>` : ''}
      <button class="btn ghost icon close" data-a="open:" title="Close" aria-label="Close the review">${icon('x')}</button></div>
    <div class="facts"><span class="cut" title="${esc(review.branch)}">${icon('git-branch')}<span class="cut">${esc(review.branch)}</span></span><span>${icon('clock')}${when(review.at)}</span><span class="sha" title="The commit">${esc(review.short)}</span>
      ${left ? `<button class="btn main" data-a="copy">${icon('copy')}Copy findings</button>` : ''}</div>
    ${chips ? `<div class="who">${chips}</div>` : ''}
    ${review.state === 'running' && review.agents.length ? `<div class="prog"><i style="width:${Math.round(finished(review) / review.agents.length * 100)}%"></i></div>` : ''}
  </header><div class="scroll" data-key="scroll">${reviewBody(review, all, findings)}</div></section>`
}

const reported = (review) => !review.error ? '' : `<button class="link more" data-a="x:error" aria-expanded="${ui.expanded.has('error')}">${ui.expanded.has('error') ? 'Hide what was reported' : 'Show what was reported'}</button>${ui.expanded.has('error') ? `<pre>${esc(review.error)}</pre>` : ''}`
/** Reviewing it again gave nothing new, so what is shown is from before. */
const triedAgain = (review, findings) => !review.again ? '' : `<div class="tried" data-key="tried"><p><b>${review.again === 'skipped' ? 'It was not reviewed again.' : 'Reviewing it again did not finish.'}</b> ${esc(review.reason)}${findings ? ' This is the review from before.' : ''}</p>${review.again === 'skipped' ? '' : `<button class="link" data-a="review" ${ui.busy.has('review') ? 'disabled' : ''}>Try again</button>`}${reported(review)}</div>`

/** Reports name a category; it is shown as the agent that has it. */
const raisedBy = (finding) => [...new Set(finding.agents.map((category) => data.agents.owners[category] ?? category))]

function reviewBody(review, all, findings) {
  const why = `<p class="why">${esc(review.reason)}</p>`
  const again = (label) => `<button class="btn" data-a="review" ${ui.busy.has('review') ? 'disabled' : ''}>${label}</button>`
  switch (review.state) {
    case 'running': {
      const left = review.agents.length - finished(review)
      return blank(!review.agents.length ? 'Getting the commit ready' : left ? `${count(left, 'agent')} still reading this commit` : 'Putting the findings together', 'What they find appears here when they have all finished.')
    }
    case 'waiting': return stopped() ? blank('Waiting for reviews to start again', esc(data.status.problem.detail)) : blank('Next in line', 'It starts as soon as a review before it finishes.')
    case 'skipped': return blank('Skipped', esc(review.reason), again('Review it now'))
    case 'missed': return blank('This commit has not been reviewed', esc(review.reason), again('Review it now'))
    case 'failed': return `<div class="blank"><h2>This review did not finish</h2>${why}<p>${review.retryAt ? `It is tried again by itself ${new Date(review.retryAt) <= new Date() ? 'at the next check' : `at ${clock(review.retryAt)}`}.` : 'It is not tried again by itself.'}</p>${again('Try again now')}${reported(review)}</div>`
  }
  if (all === undefined) return ''
  const tried = triedAgain(review, all)
  if (all === null) return tried + blank('The report cannot be shown', 'It is missing or incomplete. Reviewing the commit again makes a new one.', again('Review again'))
  const shown = findings.filter((f) => !ui.agent || raisedBy(f).includes(ui.agent))
  const must = shown.filter(isMust), check = shown.filter((f) => isSerious(f) && !isMust(f)), minor = shown.filter((f) => !isSerious(f))
  const part = (title, list, body, tone) => list.length ? `<h3 class="sec">${tone ? `<i class="st ${tone}">${icon('circle-alert')}</i>` : ''}${title}<span>${list.length}</span></h3>${body}` : ''
  if (!shown.length) return tried + blank('Nothing found', review.agents.length ? `${count(review.agents.length, 'agent')} read this commit and raised nothing.` : 'The agents read this commit and raised nothing.')
  return tried + part('Must fix', must, must.map(bigFinding).join(''), 'bad') + part('Worth checking', check, check.map(bigFinding).join(''), 'warn')
    + part('Minor', minor, `<div class="min">${minor.map(smallFinding).join('')}</div>`)
}

const shorten = (text, length) => text.length <= length ? text : `${text.slice(0, Math.max(text.lastIndexOf(' ', length), length / 2))}…`
const place = (f) => f.path ? `<button class="link file" data-a="openFile:${esc(f.id)}" title="Open ${esc(f.path)}"><span class="cut">${esc(f.path.split('/').pop())}</span>${f.line ? `<span>, line ${f.line}</span>` : ''}</button>` : ''
const credit = (f) => `<span class="quiet cut by" title="${esc(words(raisedBy(f).map(agentName)))}">Found by ${esc(words(raisedBy(f).map(agentName)))}</span>`
const findingText = (f) => [
  f.problem && `<p>${rich(f.problem)}</p>`,
  f.fix && `<p><b>How to fix it</b>${rich(f.fix)}</p>`,
  f.evidence && `<p><b>Where it shows</b>${rich(f.evidence)}</p>`,
].filter(Boolean).join('')

function bigFinding(f) {
  if (f.done) {
    return `<div class="f gone" data-key="${esc(f.id)}"><span class="st good">${icon('circle-check')}</span><span class="t cut">${esc(plain(f.headline))}</span><button class="btn ghost small" data-a="undone:${esc(f.id)}">Undo</button></div>`
  }
  const wide = ui.expanded.has(f.id)
  const long = f.evidence || (f.problem + f.fix).length > 460 || f.problem.length > 330
  return `<article class="f big" data-key="${esc(f.id)}"><div class="top"><h4>${rich(f.headline)}</h4>
      <button class="btn small" data-a="done:${esc(f.id)}" title="Take it off the list. A later review raises it again if it is still there.">${icon('check')}Done</button></div>
    <div class="txt">${wide || !long ? findingText(f) : `${f.problem ? `<p>${rich(shorten(f.problem, 330))}</p>` : ''}${f.fix ? `<p><b>How to fix it</b>${rich(shorten(f.fix, 200))}</p>` : ''}`}</div>
    <div class="meta">${place(f)}${credit(f)}${long ? `<button class="link end" data-a="x:${esc(f.id)}" aria-expanded="${wide}">${wide ? 'Show less' : 'Show more'}</button>` : ''}</div></article>`
}

function smallFinding(f) {
  const wide = ui.expanded.has(f.id)
  const text = findingText(f)
  return `<div data-key="${esc(f.id)}"><button class="mr" data-a="x:${esc(f.id)}" aria-expanded="${wide}">${tile(raisedBy(f)[0])}<span class="t ${wide ? '' : 'cut'}">${esc(plain(f.headline))}</span>${icon('chevron-down')}</button>
    ${wide ? `<div class="mb"><div class="txt">${text}</div><div class="meta">${place(f)}${credit(f)}</div></div>` : ''}</div>`
}

// ---------- Agents

const runsWhen = (agent) => !agent.on ? 'Turned off' : agent.everyCommit ? 'Every commit' : agent.folders.length && !agent.hasOtherRules ? `When ${count(agent.folders.length, 'folder')} ${agent.folders.length === 1 ? 'changes' : 'change'}` : 'When certain files change'
const planWords = (id) => ({ claude: 'Claude', codex: 'ChatGPT' })[id]
const onPlan = (id) => /^Signed in with your .+ plan$/.test(provider(id)?.sentence ?? '') ? `your ${planWords(id)} plan` : providerName(id)
const modelWords = (m) => `${m.effort ? `${effortName(m.effort)} effort, on ` : 'On '}${onPlan(m.provider)}`

function agentsPage() {
  const { list, standard, shared } = data.agents
  const agents = inOrder(list.map((a) => a.id)).map((id) => list.find((a) => a.id === id))
  const same = list.filter((a) => a.model.provider === standard?.provider && a.model.model === standard?.model && a.model.effort === standard?.effort).length
  const who = same === list.length ? 'Every agent uses' : `${same || 'None'} of ${list.length} agents ${same > 1 ? 'use' : 'uses'}`
  return `<div class="head" data-drag><h1>Agents</h1><div class="grow"></div><button class="btn main" data-a="pop:add" aria-haspopup="menu">${icon('plus')}Add agent</button></div>
    ${strip()}<div class="page" data-key="agents">
    <div class="card">
      ${standard ? `<div class="model"><span class="big">${mark(standard.provider)}</span><div class="x"><h2>${who} ${esc(modelName(standard))}</h2><div class="quiet">${esc(modelWords(standard))}</div></div><button class="btn" data-a="pop:standard" aria-haspopup="dialog">Change model</button></div>` : ''}
      <div class="model pair"><span class="big">${icon('file-text')}</span><div class="x"><h2>What every agent is told</h2><div class="quiet cut">${esc(shared)}</div></div><button class="btn" data-a="editShared">Edit</button></div>
    </div>
    <div class="card at">${agents.map((a) => `<div class="r ${a.on ? '' : 'isoff'}" data-key="${esc(a.id)}" data-a="edit:${esc(a.id)}">${tile(a.id)}
      <button class="name" data-a="edit:${esc(a.id)}" title="Edit ${esc(a.title)}"><b class="cut">${esc(a.title)}</b><span class="quiet cut">${esc(a.instructions)}</span></button>
      <span class="quiet runs cut">${runsWhen(a)}</span>
      <button class="mod" data-a="pop:agent-${esc(a.id)}" aria-haspopup="dialog" title="Change the model for ${esc(a.title)}">${mark(a.model.provider)}<span class="cut">${esc(modelName(a.model))}${a.model.effort && a.model.effort !== standard?.effort ? `, ${effortName(a.model.effort).toLowerCase()}` : ''}</span>${icon('chevron-down', 'c')}</button>
      ${toggle(`switchAgent:${a.id}`, a.on, `Run ${a.title}`)}</div>`).join('') || blank('No agents', 'Add one, or bring back one you removed.')}</div></div>`
}

const toggle = (action, on, label) => `<button class="sw ${on ? 'on' : ''}" role="switch" aria-checked="${on}" aria-label="${esc(label)}" data-a="${esc(action)}"></button>`
const segments = (options, chosen, action) => `<div class="seg">${options.map(([value, name]) => `<button class="${String(value) === String(chosen) ? 'on' : ''}" aria-pressed="${String(value) === String(chosen)}" data-a="${action}:${esc(value)}">${esc(name)}</button>`).join('')}</div>`

const STARTERS = {
  Tests: 'Check that new behaviour has a test that would fail without it. Report tests that pass whatever the code does, and changed rules that no test covers.',
  Speed: 'Find work that grows with the amount of data: queries inside loops, lists read without a limit, and repeated reads of the same record.',
  Accessibility: 'Check that every control can be reached and used from the keyboard, has a name a screen reader can say, and does not rely on colour alone.',
}

function sidePanel(title, look, body, foot) {
  return `<div class="side" role="dialog" aria-modal="true" aria-label="${esc(title)}" data-key="side ${esc(ui.over)}"><header>${look ? `<span class="tile">${icon(look)}</span>` : ''}<h2>${esc(title)}</h2>
    <button class="btn ghost icon" data-a="close" title="Close" aria-label="Close">${icon('x')}</button></header><div class="pad">${body}</div>${foot ? `<footer>${foot}</footer>` : ''}</div>`
}

function editorPanel() {
  const d = ui.draft
  const own = d.choice
  const folders = ui.expanded.has('folders') ? d.folders : d.folders.slice(0, 6)
  const busy = ui.busy.has('save') ? 'disabled' : ''
  return sidePanel(d.id ? agentName(d.id) : 'New agent', d.id ? look(d.id) : look(d.title.toLowerCase()), `
    <div class="fld"><label for="name">Name</label><input id="name" class="in-t" maxlength="60" value="${esc(d.title)}" placeholder="For example, Tests"></div>
    <div class="fld tall"><label for="looksFor">What should it look for?</label><textarea id="looksFor" class="in-t" placeholder="Describe the problems it should find, in your own words.">${esc(d.instructions)}</textarea></div>
    <div class="fld"><div class="lb">Which model does it use?</div>${segments([['', 'Same as the others'], ['own', 'Its own']], own ? 'own' : '', 'draftModel')}
      ${own ? `<button class="pick" data-a="pop:draft" aria-haspopup="dialog">${mark(own.provider)}<span class="cut">${esc(modelName(own))}${own.effort ? `, ${effortName(own.effort).toLowerCase()} effort` : ''}</span>${icon('chevron-down')}</button>` : ''}</div>
    <div class="fld"><div class="lb">When does it run?</div>${segments([['always', 'Every commit'], ['folders', 'When certain folders change']], d.everyCommit ? 'always' : 'folders', 'draftWhen')}
      ${d.everyCommit ? '' : `${d.hasOtherRules && !runsDifferently(d) ? '<p class="quiet hint">It also runs for certain file names. Changing the folders replaces that.</p>' : ''}<div class="folders">${folders.map((f) => `<span data-key="${esc(f)}">${icon('folder')}<span class="cut">${esc(f.replace(/\/$/, ''))}</span><button data-a="dropFolder:${esc(f)}" title="Remove" aria-label="Remove ${esc(f)}">${icon('x')}</button></span>`).join('')}
        ${d.folders.length > 6 ? `<button class="btn ghost small" data-a="x:folders">${ui.expanded.has('folders') ? 'Show fewer' : `${d.folders.length - 6} more`}</button>` : ''}<button class="btn small" data-a="addFolder">${icon('plus')}Add folder</button></div>`}</div>`,
  `${d.id ? `<button class="btn ghost bad first" data-a="removeAgent">${icon('trash-2')}Remove agent</button>` : ''}<button class="btn" data-a="shut">Cancel</button><button class="btn main" data-a="saveAgent" ${busy}>${d.id ? 'Save' : 'Add agent'}</button>`)
}

const sharedPanel = () => sidePanel('What every agent is told', 'file-text', `<div class="fld tall"><label for="shared" class="quiet">What the project is, and what matters in it</label><textarea id="shared" class="in-t">${esc(ui.draft.text)}</textarea></div>
    <details class="rules"><summary>Rules built into the app</summary><p class="quiet hint">Every agent gets these first, in every project. They change only with the app.</p><pre>${esc(data.agents.rules)}</pre></details>`,
  `<button class="btn" data-a="shut">Cancel</button><button class="btn main" data-a="saveShared" ${ui.busy.has('save') ? 'disabled' : ''}>Save</button>`)

// ---------- How things stand

const actionButton = (a, main) => `<button class="btn ${main ? 'main' : ''}" data-a="fix:${esc(a.action)}:${esc(a.value)}">${esc(a.label)}</button>`
function strip() {
  const problem = data.status?.problem
  if (!problem) return ''
  const again = problem.retryAt && new Date(problem.retryAt) > new Date() ? ` It is tried again at ${clock(problem.retryAt)}.` : ''
  return `<div class="strip" role="alert" data-key="problem">${icon('triangle-alert')}<div class="x"><b>${esc(problem.title)}</b>${esc(problem.detail)}${again}</div>
    ${problem.actions.length ? `<div class="acts">${problem.actions.map((a, n) => actionButton(a, n === 0)).join('')}</div>` : ''}</div>`
}

function rail() {
  const status = data.status
  const toCheck = (data.reviews ?? []).filter(TABS.check[1]).length
  const busy = (data.reviews ?? []).filter((r) => r.state === 'running').length
  const [tone, line] = !status ? ['off', 'Starting'] : status.needsProject ? ['off', 'Nothing to watch yet'] : status.problem?.stops ? ['bad', status.problem.short]
    : !status.watching ? ['off', 'Paused'] : busy ? ['busy', `Reviewing ${count(busy, 'commit')}`] : status.unfinished ? ['warn', `${status.unfinished} did not finish`] : status.problem ? ['warn', status.problem.short] : ['live', `Watching ${status.project}`]
  const update = data.providers?.find((p) => p.inUse && p.newer)
  const nav = (id, name, look, badge = '') => `<button class="nav ${ui.page === id && ui.over !== 'settings' ? 'on' : ''}" data-a="page:${id}" title="${name}" ${ui.page === id ? 'aria-current="page"' : ''}>${icon(look)}<span>${name}</span>${badge}</button>`
  return `<nav class="rail" data-drag aria-label="AI Reviewer"><div class="lights" data-drag></div>
    ${nav('reviews', 'Reviews', 'list-checks', toCheck ? `<b title="${count(toCheck, 'review')} to check">${toCheck}</b>` : '')}${nav('agents', 'Agents', 'bot')}
    <div class="grow" data-drag></div>
    <button class="watch" data-a="status" title="${esc(line)}"><span class="top"><span class="dot ${tone}"></span><span class="cut">${esc(line)}</span></span>
      ${!status || status.needsProject ? '' : `<span class="l"><span>Worktrees</span><span>${status.worktrees.length}</span></span><span class="l"><span>Last checked</span><span data-checked>${lastChecked()}</span></span><span class="l"><span>Last review</span><span>${status.lastReview ? shortWhen(status.lastReview) : 'None yet'}</span></span>`}</button>
    <button class="nav ${ui.over === 'settings' ? 'on' : ''}" data-a="set:${update ? 'providers' : ui.settings}" title="${update ? `Settings. A newer version of ${esc(update.name)} is ready` : 'Settings'}">${icon('settings')}<span>Settings</span>${update ? '<i class="dot"></i>' : ''}</button></nav>`
}

function statusPanel() {
  const s = data.status
  if (!s) return ''
  const fact = (name, value, extra = '') => `<div class="kv"><span class="quiet">${name}</span><span ${extra}>${value}</span></div>`
  const title = s.needsProject ? 'Nothing to watch yet' : s.problem?.stops ? s.problem.short : !s.watching ? 'Reviews are paused' : s.unfinished ? `${count(s.unfinished, 'review')} did not finish` : s.problem ? s.problem.short : 'Everything is working'
  return sidePanel(title, null, s.needsProject ? blank('Choose the project to review', '', '<button class="btn main" data-a="chooseProject">Choose a folder</button>') : `${strip()}
    <div>${fact('Project', esc(s.project))}${fact('Last checked for commits', lastChecked(), 'data-checked')}${fact('Last review finished', s.lastReview ? when(s.lastReview) : 'None yet')}${fact('Reviews today', s.today)}</div>
    ${!s.problem && s.unfinished ? `<div><p>Other commits are still being reviewed.</p><button class="btn below" data-a="fix:showFailed:">Show ${s.unfinished === 1 ? 'it' : 'them'}</button></div>` : ''}
    ${!s.problem && s.lastProblem ? `<div><h3>Last problem</h3><p>${esc(s.lastProblem.text)}</p><p class="quiet">${when(s.lastProblem.at)}.${s.lastProblem.over ? ' Reviews have worked since.' : s.lastProblem.kept ? ' The review from before is kept.' : s.lastProblem.passed ? ' Checking for commits has worked since.' : ''}</p></div>` : ''}
    <div><h3>${count(s.worktrees.length, 'worktree')} watched</h3>${s.worktrees.map((w) => `<div class="wt" data-key="${esc(w.id)}">${icon('git-branch')}<span class="cut" title="${esc(w.name)}">${esc(w.name)}</span><span>${w.broken ? 'Cannot be read' : w.last ? `Reviewed ${shortWhen(w.last)}` : ''}</span></div>`).join('')}</div>`,
  s.needsProject ? '' : `<button class="btn" data-a="watch:${s.watching ? '' : 'on'}">${icon(s.watching ? 'pause' : 'play')}${s.watching ? 'Pause reviews' : 'Start watching again'}</button>`)
}

// ---------- Settings

const KEYS = { claudeOAuthToken: 'Claude token', claudeAPIKey: 'Anthropic key', cursorAPIKey: 'Cursor key', openRouterAPIKey: 'OpenRouter key' }

function providerRow(p) {
  const problem = data.status?.problem?.stops && data.status.problem.provider === p.id
  const badge = p.inUse ? `<span class="bdg ${problem ? 'warn' : ''}">${problem ? 'In use, not working' : 'In use'}</span>` : ''
  const sentence = !p.checked ? 'Checking' : `${esc(p.sentence)}${p.newer ? '. A newer version is ready.' : ''}`
  const connecting = ui.connect?.provider === p.id
  let button = ''
  if (p.checked && !connecting) {
    if (!p.installed) button = p.canInstall ? `<button class="btn" data-a="terminal:install:${p.id}">Install</button>` : ''
    else if (!p.ready && p.locked) button = '<button class="btn" data-a="fix:openKeychain:">Open Keychain Access</button>'
    else if (!p.ready) button = `<button class="btn ${p.inUse ? 'main' : ''}" data-a="signIn:${p.id}">${p.id === 'openrouter' ? 'Connect' : 'Sign in'}</button>`
    else if (p.newer) button = `<button class="btn" data-a="terminal:update:${p.id}">Update</button>`
  }
  return `<div class="set wrap" data-key="${p.id}"><span class="lg">${mark(p.id)}</span><div class="x"><b>${esc(p.name)}${badge}</b><div class="quiet">${sentence}</div></div>${button}
    <button class="btn ghost icon" title="More for ${esc(p.name)}" aria-label="More for ${esc(p.name)}" aria-haspopup="menu" data-a="pop:provider-${p.id}">${icon('ellipsis')}</button>
    ${connecting ? connectForm(p) : ''}</div>`
}

function connectForm(p) {
  const { key } = ui.connect
  const steps = key === 'claudeOAuthToken'
    ? `<li><span>Get a token from Claude. Terminal opens and asks you to sign in with your plan.</span><button class="btn" data-a="terminal:signIn:claude">Open Terminal</button></li><li><span>Paste the token it shows you here.</span></li>`
    : key === 'openRouterAPIKey' ? `<li><span>Create a key on the OpenRouter website.</span><button class="btn" data-a="openKeyPage">Open the page</button></li><li><span>Paste it here.</span></li>` : ''
  return `<div class="connect" data-key="${esc(key)}">${steps ? `<ol>${steps}</ol>` : ''}<div class="line"><input id="key" class="in-t" type="password" autocomplete="off" spellcheck="false" placeholder="${KEYS[key]}" aria-label="${KEYS[key]}">
    <button class="btn" data-a="cancelKey">Cancel</button><button class="btn main" data-a="saveKey" ${ui.busy.has('key') ? 'disabled' : ''}>Save</button></div><p class="quiet">Kept in your Mac’s keychain, never in a file.${key.startsWith('claude') && p.hasSavedKey ? ` It replaces the Claude ${key === 'claudeAPIKey' ? 'token' : 'token or key'} that is saved now.` : ''}</p></div>`
}

function settingsPanel() {
  const s = data.settings
  const row = (title, text, control) => `<div class="set"><div class="x"><b>${title}</b>${text ? `<div class="quiet">${text}</div>` : ''}</div>${control}</div>`
  const pages = {
    providers: ['Providers', 'plug', () => data.providers.map(providerRow).join('')],
    project: ['Project', 'folder', () => row('Project folder', data.status?.needsProject ? 'None chosen yet' : esc(s.folder), '<button class="btn" data-a="chooseProject">Change</button>')
      + row('Review commits in every worktree', s.allWorktrees ? `${count(data.status?.worktrees.length ?? 0, 'worktree is', 'worktrees are')} watched, and new ones are added by themselves` : 'Only the project folder is watched', toggle('setting:allWorktrees', s.allWorktrees, 'Review commits in every worktree'))
      + row('Reviews running at the same time', 'More finish sooner, but use up your plan faster', segments([...new Set([1, 2, 3, 4, s.atOnce])].filter(Boolean).map((n) => [n, n]), s.atOnce, 'atOnce'))],
    app: ['App', 'monitor', () => row('Open when you log in', '', toggle('setting:openAtLogin', s.openAtLogin, 'Open when you log in'))
      + row('Show in the Dock', 'It always stays in the menu bar', toggle('setting:showInDock', s.showInDock, 'Show in the Dock'))
      + row('Log', 'What the app did and when, for working out a problem', '<button class="btn" data-a="openLog">Open</button>')],
  }
  const [title, , body] = pages[ui.settings]
  return `<div class="dlg" role="dialog" aria-modal="true" aria-label="Settings" data-key="settings"><nav><h2>Settings</h2>${Object.entries(pages).map(([id, [name, look]]) => `<button class="${ui.settings === id ? 'on' : ''}" ${ui.settings === id ? 'aria-current="page"' : ''} data-a="set:${id}">${icon(look)}${name}</button>`).join('')}</nav>
    <section data-key="${ui.settings}"><div class="dh"><h3>${title}</h3><button class="btn ghost icon" data-a="shut" title="Close" aria-label="Close settings">${icon('x')}</button></div>${body()}</section></div>`
}

// ---------- Menus and the model picker

const menuItem = (action, look, text) => `<button class="mi" role="menuitem" data-a="${esc(action)}">${look ? icon(look) : ''}${esc(text)}</button>`

/** The model a picker is changing: every agent's, one agent's, or the one in the editor. */
function picking() {
  const { name } = ui.pop
  if (name === 'standard') return { chosen: data.agents.standard }
  if (name === 'draft') return { chosen: ui.draft?.choice }
  const agent = data.agents.list.find((a) => a.id === name.slice('agent-'.length))
  return { chosen: agent?.model, agent }
}

function popover() {
  const { name } = ui.pop
  const box = (kind, role, body) => `<div class="pop ${kind}" role="${role}" data-key="pop ${esc(name)}">${body}</div>`
  if (name === 'add') {
    const gone = data.agents.removed
    return box('menu', 'menu', menuItem('new:', 'pencil', 'Write your own') + `<p>Or start from one of these</p>${Object.keys(STARTERS).map((s) => menuItem(`new:${s}`, look(s.toLowerCase()), s)).join('')}${gone.length ? `<p>Bring back</p>${gone.map((a) => menuItem(`restoreAgent:${a.id}`, look(a.id), a.title)).join('')}` : ''}`)
  }
  if (name === 'review') {
    const review = data.reviews?.find((r) => r.key === ui.open)
    return box('menu', 'menu', menuItem('review', 'rotate-ccw', 'Review again') + (review?.hasReport ? menuItem('openReport', 'file-text', 'Open the full report') : ''))
  }
  if (name.startsWith('provider-')) {
    const p = provider(name.slice('provider-'.length))
    if (!p) return ''
    const keys = p.keys.filter((k) => k !== 'claudeOAuthToken')
    // A key of Cursor's is used before the account, so signing in changes nothing while there is one.
    const ownKey = p.id === 'cursor' && p.hasSavedKey
    return box('menu', 'menu', `${p.version ? `<p>Version ${esc(p.version)}${p.newer ? `, ${esc(p.newer)} is ready` : ''}</p>` : ''}
      ${ownKey ? menuItem(`useAccount:${p.id}`, 'refresh-cw', 'Use your account instead') : p.installed && p.id !== 'openrouter' ? menuItem(`signIn:${p.id}`, 'refresh-cw', p.ready ? 'Sign in again' : 'Sign in') : ''}
      ${keys.map((k) => menuItem(`useKey:${p.id}:${k}`, 'key-round', p.id === 'openrouter' || ownKey ? 'Change the key' : 'Use a key instead')).join('')}
      ${p.hasSavedKey ? menuItem(`dropKey:${p.id}`, 'trash-2', 'Remove what is saved') : ''}${menuItem('checkProviders', 'search', 'Check again')}`)
  }
  return modelPicker(box)
}

function modelPicker(box) {
  const { chosen, agent } = picking()
  if (!chosen) return ''
  const shown = provider(ui.pop.provider ?? chosen.provider) ?? data.providers[0]
  if (!shown) return ''
  const usable = !shown.checked || shown.ready
  // An effort belongs to the chosen model, so it is only there while that model's provider is shown.
  const efforts = shown.id === chosen.provider ? shown.models.find((m) => m.id === chosen.model)?.efforts ?? [] : []
  const long = shown.models.length > 12
  const filter = (ui.pop.filter ?? '').toLowerCase()
  return box('mp', 'dialog', `<div class="pv">${data.providers.map((p) => `<button class="${p.id === shown.id ? 'on' : ''} ${p.checked && !p.ready ? 'no' : ''}" data-a="showProvider:${p.id}" title="${esc(p.name)}" aria-label="${esc(p.name)}" aria-pressed="${p.id === shown.id}">${mark(p.id)}</button>`).join('')}</div>
    <div class="ls" data-key="${shown.id}"><h4>${esc(shown.name)}</h4>${usable && long ? '<input id="filter" class="in-t" placeholder="Find a model" aria-label="Find a model">' : ''}
    ${usable ? shown.models.filter((m) => m.id.toLowerCase().includes(filter)).map((m) => {
      const on = m.id === chosen.model && shown.id === chosen.provider
      return `<button class="mi ${on ? 'on' : ''}" data-key="${esc(m.id)}" aria-pressed="${on}" data-a="model:${shown.id}:${esc(m.id)}"><span class="cut">${esc(m.id)}</span>${on ? icon('check') : ''}</button>`
    }).join('') : `<div class="none"><p class="quiet">${shown.locked ? 'Your Mac’s keychain is locked. Unlock it to use these models.' : shown.installed ? `Sign in to ${esc(shown.name)} to use its models.` : `${esc(shown.name)} is not installed on this Mac.`}</p><button class="btn" data-a="set:providers">Open providers</button></div>`}</div>
    ${agent ? `<div class="ef"><span>${agent.ownModel ? 'Chosen for this agent only' : 'Same as the other agents'}</span>${agent.ownModel ? '<button class="btn small" data-a="sameModel">Use the same</button>' : ''}</div>` : ''}
    ${efforts.length ? `<div class="ef"><b>Effort</b>${segments(efforts.map((e) => [e, effortName(e)]), chosen.effort, 'effort')}</div>` : ''}`)
}

async function chooseModel(choice) {
  const { agent } = picking()
  if (ui.pop.name === 'draft') {
    ui.draft.choice = choice
    return draw()
  }
  // Shown at once; the app sends the real state back in a moment.
  if (agent) Object.assign(agent, { model: choice, ownModel: true })
  else data.agents.standard = choice
  draw()
  await ask({ do: 'setModel', agent: agent?.id ?? null, choice })
}

const withEffort = (providerID, model, wanted) => {
  const known = provider(providerID)?.models.find((m) => m.id === model)
  const effort = known?.efforts.includes(wanted) ? wanted : known?.usual ?? null
  return { provider: providerID, model, effort }
}

// ---------- Drawing

const same = (a, b) => a.nodeType === b.nodeType && a.nodeName === b.nodeName && a.dataset?.key === b.dataset?.key

/** Makes `old` look like `next` and leaves what is already right alone, so focus, scrolling and typing survive. */
function patch(old, next) {
  if (old.nodeType === Node.TEXT_NODE) {
    if (old.nodeValue !== next.nodeValue) old.nodeValue = next.nodeValue
    return
  }
  if (old.isEqualNode(next)) return
  for (const { name } of [...old.attributes]) if (!next.hasAttribute(name)) old.removeAttribute(name)
  for (const { name, value } of [...next.attributes]) if (old.getAttribute(name) !== value) old.setAttribute(name, value)
  // What is typed belongs to whoever is typing it.
  if (old.nodeName !== 'TEXTAREA') patchChildren(old, next)
}

function patchChildren(old, next) {
  const keyed = new Map([...old.children].filter((c) => c.dataset.key).map((c) => [c.dataset.key, c]))
  let current = old.firstChild
  for (const wanted of [...next.childNodes]) {
    const key = wanted.dataset?.key
    const match = key ? keyed.get(key) : current && same(current, wanted) ? current : null
    if (key) keyed.delete(key)
    if (match && same(match, wanted)) {
      if (match === current) current = current.nextSibling
      else old.insertBefore(match, current)
      patch(match, wanted)
    } else {
      old.insertBefore(wanted, current)
    }
  }
  while (current) {
    const after = current.nextSibling
    current.remove()
    current = after
  }
}

const root = document.getElementById('root')
const PANELS = { settings: settingsPanel, status: statusPanel, agent: editorPanel, shared: sharedPanel }

/** A review that was done again may have nothing from the agent it was narrowed down to. Then all of it is shown. */
function checkFilter() {
  const findings = details.get(ui.open)?.findings
  if (ui.agent && findings && !findings.some((f) => raisedBy(f).includes(ui.agent))) ui.agent = null
}

function draw() {
  checkFilter()
  const next = document.createElement('div')
  const covered = ui.over ? 'inert' : ''
  next.innerHTML = `<div class="app" ${covered}>${rail()}<main class="work">${ui.page === 'agents' ? agentsPage() : reviewsPage()}</main></div>
    ${ui.over ? `<div class="scrim" data-key="scrim" data-a="close">${PANELS[ui.over]()}</div>` : ''}${ui.pop ? popover() : ''}
    ${ui.toast ? `<div class="toast" data-key="toast">${esc(ui.toast.text)}${ui.toast.undo ? '<button data-a="undo">Undo</button>' : ''}</div>` : ''}`
  patchChildren(root, next)
  placePopover()
}

function placePopover() {
  const box = root.querySelector('.pop')
  if (!box) return
  const { right, top, bottom } = ui.pop
  const room = window.innerHeight - 8
  const below = bottom + 4
  const y = below + box.offsetHeight <= room ? below : top - 4 - box.offsetHeight >= 8 ? top - 4 - box.offsetHeight : Math.max(8, room - box.offsetHeight)
  box.style.top = `${y}px`
  box.style.left = `${Math.max(8, Math.min(right - box.offsetWidth, window.innerWidth - box.offsetWidth - 8))}px`
}

// ---------- What happens on a click

let returnTo = null
/** An editor that settings were opened from, with what was typed in it. Closing settings goes back to it. */
let below = null
function cover(name) {
  if (name === 'settings' && ui.draft) {
    below = { over: ui.over, draft: ui.draft }
    ui.draft = null
  }
  if (!ui.over) returnTo = document.activeElement?.closest('[data-a]')?.dataset.a ?? null
  ui.over = name
  ui.pop = null
  draw()
  const first = name === 'agent' && !ui.draft.id ? '#name' : name === 'shared' ? '#shared' : '[role=dialog] button'
  root.querySelector(`.scrim ${first}`)?.focus({ focusVisible: false })
}
function uncover() {
  ui.over = ui.draft = ui.connect = ui.pop = null
  if (below) {
    const { over, draft } = below
    below = null
    Object.assign(ui, { over, draft })
    return cover(over)
  }
  ui.expanded.delete('folders')
  draw()
  if (returnTo) root.querySelector(`[data-a="${CSS.escape(returnTo)}"]`)?.focus({ focusVisible: false })
  returnTo = null
}

/** A model as text, to compare. The parts of one from Swift are in another order than of one made here. */
const modelText = (choice) => choice && [choice.provider, choice.model, choice.effort ?? null].join()
const written = ({ title, instructions, everyCommit, folders, choice, text }) => JSON.stringify([title, instructions, everyCommit, folders, modelText(choice), text])
function openEditor(name, draft) {
  ui.draft = { ...draft, before: draft }
  cover(name)
}
/** Whether it runs at other times than before. Its other rules stay as long as it does not. */
const runsDifferently = ({ id, everyCommit, folders, before }) => !id || everyCommit !== before.everyCommit || String(folders) !== String(before.folders)

/** Only Save and Cancel end an editor in which something was changed. A stray click or key does not. */
function wouldLose(draft) {
  if (!draft || written(draft) === written(draft.before)) return false
  say('Save or cancel your changes first')
  return true
}

/** Closes every panel, also one that settings were opened from. */
function leave() {
  below = null
  if (ui.over) uncover()
}

function draftOf(agent, title = '') {
  if (!agent) return { id: '', title, instructions: STARTERS[title] ?? '', everyCommit: true, folders: [], choice: null }
  return { id: agent.id, title: agent.title, instructions: agent.instructions, everyCommit: agent.everyCommit, folders: [...agent.folders], hasOtherRules: agent.hasOtherRules, choice: agent.ownModel ? agent.model : null }
}

function askFirst(about, ids) {
  ui.sure = { about, ids }
  draw()
  // Pressing the same key again is no more of a yes than clicking again.
  root.querySelector('[data-a="notSure"]')?.focus()
}

const openFinding = (id) => details.get(ui.open)?.findings?.find((f) => f.id === id)

/** Marks findings at once; the app confirms with the new counts. */
async function markDone(ids, done) {
  const findings = (details.get(ui.open)?.findings ?? []).filter((f) => ids.includes(f.id))
  const mark = (value) => { for (const f of findings) f.done = value; draw() }
  mark(done)
  try { await ask({ do: 'done', ids, done }) } catch (error) { mark(!done); throw error }
}

/** What is typed in a field is its own, so drawing it again does not empty it. */
function emptySearch() {
  ui.search = ''
  const box = document.getElementById('search')
  if (box) box.value = ''
  return box
}

const ACTIONS = {
  page: (page) => { ui.page = page; ui.open = null; ui.pop = null },
  tab: (tab) => { ui.tab = tab },
  open: (key) => {
    const was = ui.open
    ui.open = key || null
    ui.agent = null
    ui.expanded.clear()
    const review = data.reviews?.find((r) => r.key === key)
    if (review?.state === 'done' && details.get(key)?.version !== review.version) loadFindings(review)
    if (!key && was) requestAnimationFrame(() => root.querySelector(`.row[data-key="${CSS.escape(was)}"]`)?.focus({ focusVisible: false }))
  },
  step: (index) => { const next = stepped()[index]; if (next) { ACTIONS.open(next.key); draw(); root.querySelector('.row.on')?.scrollIntoView({ block: 'nearest' }) } },
  agent: (id) => { ui.agent = ui.agent === id ? null : id },
  x: (id) => { ui.expanded.has(id) ? ui.expanded.delete(id) : ui.expanded.add(id) },
  clearSearch: () => { emptySearch()?.focus() },
  done: (id) => markDone([id], true),
  undone: (id) => markDone([id], false),
  askAllDone: async () => {
    askFirst('done', await ask({ do: 'openFindings' }))
  },
  notSure: () => { draw(); root.querySelector('[data-a="askAllDone"], [data-a="askReviewAll"]')?.focus() },
  allDone: async (_, { ids }) => {
    await ask({ do: 'done', ids, done: true })
    reread()
    say(`${count(ids.length, 'finding')} marked as done`, async () => { await ask({ do: 'done', ids, done: false }); reread() })
  },
  undo: () => { const undo = ui.toast?.undo; ui.toast = null; return undo?.() },
  copy: async () => { await ask({ do: 'copy', key: ui.open, agent: categoryOf(ui.agent) }); say('Copied. Paste it to whoever will fix it.') },
  review: async () => { ui.pop = null; await during('review', { do: 'review', key: ui.open }); say('It is reviewed as soon as there is room.') },
  // Each of them runs every agent, so many at once are asked about.
  askReviewAll: () => {
    const ids = data.reviews.filter((r) => r.state === 'failed' || r.state === 'missed').map((r) => r.key)
    return ids.length > 1 ? askFirst('review', ids) : ACTIONS.reviewAll('', { ids })
  },
  reviewAll: async (_, { ids }) => { await ask({ do: 'reviewAll', keys: ids }); say(`${ids.length === 1 ? 'It is' : 'They are'} reviewed as soon as there is room.`) },
  ignoreFailed: async () => { await ask({ do: 'ignoreFailed' }); say('Ignored. They stay in this list.') },
  openFile: (id) => { const f = openFinding(id); return f && ask({ do: 'openFile', key: ui.open, path: f.path, line: f.line ?? null }) },
  openReport: () => { ui.pop = null; return ask({ do: 'openReport', key: ui.open }) },

  edit: (id) => openEditor('agent', draftOf(data.agents.list.find((a) => a.id === id))),
  new: (title) => openEditor('agent', draftOf(null, title)),
  editShared: () => openEditor('shared', { text: data.agents.shared }),
  draftModel: (own) => { ui.draft.choice = own ? ui.draft.choice ?? data.agents.standard : null },
  draftWhen: (value) => { ui.draft.everyCommit = value === 'always' },
  dropFolder: (folder) => { ui.draft.folders = ui.draft.folders.filter((f) => f !== folder) },
  addFolder: async () => {
    const folder = await ask({ do: 'chooseFolder' })
    if (folder && ui.draft && !ui.draft.folders.includes(folder)) { ui.draft.folders = [...ui.draft.folders, folder]; ui.expanded.add('folders') }
  },
  saveAgent: async () => {
    const d = ui.draft
    await during('save', { do: 'saveAgent', id: d.id, title: d.title, instructions: d.instructions, changingWhen: runsDifferently(d), folders: d.everyCommit ? null : d.folders, changingModel: modelText(d.choice) !== modelText(d.before.choice), choice: d.choice })
    uncover()
    say(d.id ? 'Saved. The next review uses it.' : `${d.title.trim()} added. The next review uses it.`)
  },
  saveShared: async () => { await during('save', { do: 'saveShared', text: ui.draft.text }); uncover(); say('Saved. The next review uses it.') },
  removeAgent: async () => {
    const { id } = ui.draft, name = agentName(id)
    await ask({ do: 'removeAgent', id })
    uncover()
    say(`${name} removed`, () => ask({ do: 'restoreAgent', id }))
  },
  restoreAgent: async (id) => { ui.pop = null; await ask({ do: 'restoreAgent', id }); say(`${agentName(id)} is back`) },
  switchAgent: async (id) => { const a = data.agents.list.find((agent) => agent.id === id); a.on = !a.on; draw(); await ask({ do: 'switchAgent', id, on: a.on }) },

  showProvider: (id) => { ui.pop.provider = id; ui.pop.filter = '' },
  model: (value) => { const [id, ...model] = value.split(':'); return chooseModel(withEffort(id, model.join(':'), picking().chosen.effort)) },
  effort: (effort) => chooseModel({ ...picking().chosen, effort }),
  sameModel: () => { const { agent } = picking(); Object.assign(agent, { model: data.agents.standard, ownModel: false }); draw(); return ask({ do: 'setModel', agent: agent.id, choice: null }) },

  status: () => cover('status'),
  watch: (on) => ask({ do: 'watch', on: Boolean(on) }),
  chooseProject: async () => { const folder = await ask({ do: 'chooseProject' }); if (folder) say(`Watching ${folder.split('/').pop()}`) },
  set: (page) => { ui.settings = page; ui.connect = null; if (ui.over !== 'settings') cover('settings') },
  setting: (name) => { data.settings[name] = !data.settings[name]; draw(); return ask({ do: 'setting', name, value: data.settings[name] }) },
  atOnce: (n) => { data.settings.atOnce = Number(n); draw(); return ask({ do: 'setting', name: 'atOnce', value: Number(n) }) },
  signIn: (id) => {
    ui.pop = null
    const key = { claude: 'claudeOAuthToken', openrouter: 'openRouterAPIKey' }[id]
    if (key) return connect(id, key)
    return ACTIONS.terminal(`signIn:${id}`)
  },
  useKey: (value) => connect(...value.split(':')),
  terminal: async (value) => {
    const [purpose, id] = value.split(':')
    ui.pop = null
    await ask({ do: 'terminal', provider: id, purpose })
    say('Carry on in Terminal. This page catches up when you come back.')
  },
  cancelKey: () => { ui.connect = null },
  saveKey: async () => {
    const form = ui.connect, { provider: id, key } = form, box = document.getElementById('key')
    if (!box.value.trim()) return box.focus()
    await during('key', { do: 'saveKey', provider: id, name: key, value: box.value.trim() })
    if (ui.connect === form) ui.connect = null
    say(`${providerName(id)} is connected`)
  },
  dropKey: async (id) => {
    ui.pop = null
    for (const name of provider(id).keys) await ask({ do: 'saveKey', provider: id, name, value: '' })
    say(`What was saved for ${providerName(id)} has been removed`)
  },
  useAccount: async (id) => {
    ui.pop = null
    if (!await ask({ do: 'useAccount', provider: id })) return ACTIONS.terminal(`signIn:${id}`)
    return say(`${providerName(id)} uses your account now, and the saved key has been removed`)
  },
  checkProviders: async () => { ui.pop = null; await during('check', { do: 'checkProviders' }); say('Checked') },
  openKeyPage: () => ask({ do: 'openKeyPage' }),
  openLog: () => ask({ do: 'openLog' }),

  /** The buttons on a problem. */
  fix: async (value) => {
    const [action, ...rest] = value.split(':'), what = rest.join(':')
    if (action === 'signIn') return ACTIONS.signIn(what)
    if (action === 'useAccount' || action === 'useKey') return ACTIONS[action](what)
    if (action === 'install') return ACTIONS.terminal(`install:${what}`)
    if (action === 'chooseProject') return ACTIONS.chooseProject()
    if (action === 'showFailed') { leave(); emptySearch(); ui.page = 'reviews'; ui.open = null; ui.tab = 'missed'; return undefined }
    const answer = await during('fix', { do: action, value: what })
    if (action === 'replaceProvider') say(`${providerName(what.split(':')[1])} is reviewing now`)
    if (action === 'newSettings') say(`The old settings are in ${answer}`)
    if (action === 'newDone') say(`The old file is now ${answer}`)
    return undefined
  },
  /** Cancel. Every other way out is `close`. */
  shut: () => uncover(),
  close: () => { if (!wouldLose(ui.draft)) uncover() },
}
const categoryOf = (agent) => agent && (openFindingCategories().find((c) => raisedBy({ agents: [c] })[0] === agent) ?? agent)
const openFindingCategories = () => [...new Set((details.get(ui.open)?.findings ?? []).flatMap((f) => f.agents))]

function connect(id, key) {
  ui.settings = 'providers'
  ui.connect = { provider: id, key }
  if (ui.over !== 'settings') cover('settings')
  ui.pop = null
  draw()
  document.getElementById('key')?.focus()
}

async function act(value) {
  const cut = value.indexOf(':')
  const name = cut < 0 ? value : value.slice(0, cut)
  const { sure } = ui
  ui.sure = null
  try {
    const work = ACTIONS[name]?.(cut < 0 ? '' : value.slice(cut + 1), sure)
    draw()
    if (!(work instanceof Promise)) return
    await work
  } catch { /* `ask` has already said what went wrong, and `during` needs nothing said. */ }
  draw()
}

function openPopover(name, button) {
  if (ui.pop?.name === name) { ui.pop = null; return draw() }
  const { right, top, bottom } = button.getBoundingClientRect()
  ui.pop = { name, right, top, bottom, from: button.dataset.a }
  draw()
  const first = root.querySelector(name === 'add' || name === 'review' || name.startsWith('provider-') ? '.pop .mi' : '.pop .mi.on') ?? root.querySelector('.pop button')
  first?.focus({ focusVisible: false })
  first?.scrollIntoView({ block: 'nearest' })
  return undefined
}
function closePopover() {
  const from = ui.pop?.from
  ui.pop = null
  draw()
  if (from) root.querySelector(`[data-a="${CSS.escape(from)}"]`)?.focus({ focusVisible: false })
}

root.addEventListener('click', (event) => {
  const button = event.target.closest('[data-a]')
  const inside = event.target.closest('.pop')
  const action = button?.dataset.a ?? ''
  // A click beside a menu closes the menu, and does nothing to what is under it.
  if (ui.pop && !inside && !action.startsWith('pop:')) { ui.pop = null; return draw() }
  if (!button || button.disabled) return undefined
  // WebKit leaves the focus where it was when a button is clicked, and the arrow keys need to start from it.
  if (!button.classList.contains('scrim')) button.focus({ focusVisible: false })
  // The dimmed part closes a panel. A click on the panel itself does not, nor does selecting text and letting go outside.
  if (button.classList.contains('scrim') && (event.target !== button || pressed !== button)) return undefined
  if (action.startsWith('pop:')) return openPopover(action.slice(4), button)
  return act(action)
})

root.addEventListener('input', ({ target }) => {
  if (target.id === 'search') {
    ui.search = target.value
    // In a small window an open review covers the list that is being searched.
    if (ui.open && !root.querySelector('.list').offsetParent) ui.open = null
    draw()
  }
  else if (target.id === 'filter') { ui.pop.filter = target.value; draw() }
  else if (target.id === 'name') ui.draft.title = target.value
  else if (target.id === 'looksFor') ui.draft.instructions = target.value
  else if (target.id === 'shared') ui.draft.text = target.value
})

// A menu stays where it opened, so it closes once the button it belongs to has moved away.
root.addEventListener('scroll', () => {
  const button = ui.pop && root.querySelector(`[data-a="${CSS.escape(ui.pop.from)}"]`)
  if (button && Math.abs(button.getBoundingClientRect().top - ui.pop.top) > 1) { ui.pop = null; draw() }
}, true)

let pressed = null
root.addEventListener('mousedown', (event) => {
  pressed = event.target
  if (event.button === 0 && event.target.hasAttribute('data-drag') && event.detail === 1) bridge?.postMessage({ do: 'drag' })
})
root.addEventListener('dblclick', (event) => {
  if (event.target.hasAttribute('data-drag')) bridge?.postMessage({ do: 'zoom' })
})

addEventListener('keydown', (event) => {
  if (event.key === 'Escape') {
    if (ui.pop) closePopover()
    else if (ui.over) act('close')
    else if (ui.sure) act('notSure')
    else if (document.activeElement?.id === 'search' && ui.search) act('clearSearch')
    else if (ui.open) act('open:')
    else return
    event.preventDefault()
  } else if (event.key === 'Enter' && event.target.id === 'key') {
    act('saveKey')
  } else if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
    const item = event.target.closest('.row, .mi')
    if (!item) return
    event.preventDefault()
    const all = [...item.parentElement.querySelectorAll('.row, .mi')]
    const next = all[all.indexOf(item) + (event.key === 'ArrowDown' ? 1 : -1)]
    next?.focus()
    if (next && ui.open && next.classList.contains('row')) act(next.dataset.a)
  }
})
/** With a mouse attached macOS gives scrollbars room of their own. Cards line up with what is above them all the same. */
function measureScrollbar() {
  const box = document.createElement('div')
  box.style.cssText = 'position:absolute;visibility:hidden;width:60px;height:60px;overflow:scroll'
  document.body.append(box)
  document.documentElement.style.setProperty('--bar', `${Math.min(20, box.offsetWidth - box.clientWidth)}px`)
  box.remove()
}
measureScrollbar()
addEventListener('focus', measureScrollbar)
addEventListener('resize', () => { measureScrollbar(); if (ui.pop) { ui.pop = null; draw() } })

// ---------- Opened from the menu bar or Terminal

function goTo(page) {
  if (wouldLose(ui.draft ?? below?.draft)) return
  leave()
  ui.pop = null
  if (page === 'settings' || page === 'providers') act('set:providers')
  else if (page === 'status' || page === 'logs') act('status')
  else if (page === 'agents' || page === 'instruction-set') act('page:agents')
  else {
    if (ui.page !== 'reviews') act('page:reviews')
    if (page === 'find') { draw(); const box = document.getElementById('search'); box?.focus(); box?.select() }
  }
}

setInterval(() => {
  const text = lastChecked()
  for (const spot of root.querySelectorAll('[data-checked]')) if (spot.textContent !== text) spot.textContent = text
}, 1000)

draw()
bridge?.postMessage({ do: 'ready' })
