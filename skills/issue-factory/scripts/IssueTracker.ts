// issue を扱うツール（GitHub、Asana など）が満たす interface。
// 各メソッドのコメントは「呼んだあとに成り立っていること」。スクリプトでも MCP でも、これを満たせばよい。

export type IssueRef = { url: string }

export type Issue = {
  ref: IssueRef
  title: string
  body: string
  state: 'open' | 'closed'
  labels: string[]
  parent?: IssueRef
  children: IssueRef[]
}

// blockedBy: この子より先に閉じるべき issue。ツールに依存関係の機能があればそこにも残す
export type IssueDraft = { title: string; body: string; blockedBy?: IssueRef[] }

export type Decision = { summary: string; artifactUrl?: string }

export interface IssueTracker {
  // 目的と終了条件（本文）、親と子が読めている
  read(ref: IssueRef): Promise<Issue>
  // 子 issue ができていて、親から辿れる。親の区切り（GitHub の milestone など）を引き継ぎ、blockedBy の依存が辿れる
  addChild(parent: IssueRef, draft: IssueDraft): Promise<IssueRef>
  // 決めたことと artifact の URL が issue に残っている
  record(ref: IssueRef, decision: Decision): Promise<void>
  // 人待ちの印（GitHub ならラベル）が付いていて、人がそれを見てキックできる
  waitForHuman(ref: IssueRef): Promise<void>
  // 人待ちの印が外れている
  resume(ref: IssueRef): Promise<void>
  // 閉じた理由が issue に残り、閉じている
  close(ref: IssueRef, reason: string): Promise<void>
}
