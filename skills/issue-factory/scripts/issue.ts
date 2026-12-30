// 使い方: node issue.ts <操作> <issue の URL> [JSON]
//   read <url>
//   addChild <親の url> '{"title":"...","body":"...","blockedBy":[{"url":"..."}]}'
//   record <url> '{"summary":"...","artifactUrl":"..."}'
//   waitForHuman <url> / resume <url>
//   close <url> '{"reason":"..."}'
//   attachToPr <PR の url> '{"htmlPath":"..."}'
import type { IssueTracker } from './IssueTracker.ts'
import { attachToPullRequest, github } from './github.ts'

function trackerFor(url: string): IssueTracker {
  const host = new URL(url).hostname
  if (host === 'github.com') return github
  throw new Error(`${host} のスクリプトはまだありません。references/trackers/ を読み、MCP などで同じ操作をしてください。`)
}

const [op, url, json] = process.argv.slice(2)
if (!op || !url) {
  console.error('使い方: node issue.ts <read|addChild|record|waitForHuman|resume|close|attachToPr> <url> [JSON]')
  process.exit(2)
}

const tracker = trackerFor(url)
const ref = { url }
const arg = json ? JSON.parse(json) : {}

const run: Record<string, () => Promise<unknown>> = {
  read: () => tracker.read(ref),
  addChild: () => tracker.addChild(ref, arg),
  record: () => tracker.record(ref, arg),
  waitForHuman: () => tracker.waitForHuman(ref),
  resume: () => tracker.resume(ref),
  close: () => {
    if (!arg.reason) throw new Error('close には \'{"reason":"..."}\' が要ります')
    return tracker.close(ref, arg.reason)
  },
  attachToPr: async () => {
    if (!arg.htmlPath) throw new Error('attachToPr には \'{"htmlPath":"..."}\' が要ります')
    return attachToPullRequest(url, arg.htmlPath)
  },
}

const fn = run[op]
if (!fn) {
  console.error(`対応していない操作です: ${op}`)
  process.exit(2)
}
const result = await fn()
if (result !== undefined) console.log(JSON.stringify(result, null, 2))
