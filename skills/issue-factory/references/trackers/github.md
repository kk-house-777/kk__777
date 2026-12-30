# GitHub

`scripts/github.ts` が実装している。`gh` CLI の REST API（`gh api`）だけを使う。

| 操作 | GitHub でのやり方 |
|---|---|
| read | issue、親（`/parent`）、子（`/sub_issues`）を読む |
| addChild | 同じ repo に issue を作り、sub-issue として親に付ける。親の milestone を引き継ぎ、`blockedBy` は issue の依存関係（blocked by）として付ける |
| record | コメント。artifact の URL は issue の Artifacts 欄にも link として付ける（同じ URL は付け直さない）。先頭の 🤖 と末尾の footer はスクリプトが付けるので、summary には書かない |
| waitForHuman / resume | ラベル `waiting:human` を付け外しする。ラベルが無ければ作る |
| close | 理由をコメントしてから閉じる（🤖 と footer は record と同じ） |

子の付け替えは、新しい親に sub-issue として付けるときに `replace_parent: true` を渡す（[REST API: Add sub-issue](https://docs.github.com/en/rest/issues/sub-issues)）。

GitHub は issue のコメントの Mermaid を描画する（[Creating diagrams](https://docs.github.com/en/get-started/writing-on-github/working-with-advanced-formatting/creating-diagrams)）。`references/diagrams.md` のいちばん大事な 1 枚は、`record` のコメントにも Mermaid で載せる。artifact を開かなくても issue で全体がつかめる。

大きな構想で子がストーリーになるときは、GitHub Project を作る案も artifact A で出す。作るかは人が決める。

issue の Artifacts は public preview の機能（https://docs.github.com/en/issues/tracking-your-work-with-issues/using-issues/using-artifacts-with-issues ）。link のほかに、自己完結した HTML をそのまま付けることもできる（`gh issue artifact create <issue> <file>.html`、gh 2.103.0 以降）。GitHub の中だけで見られるようにしたいときに使う。

PR の Artifacts も public preview の機能（[Pull request artifacts](https://docs.github.com/en/pull-requests/reference/pull-request-artifacts)）。issue と違って link は無く、HTML か Markdown の中身を付ける。artifact C は、公開したものと同じ HTML ファイルを渡す。

```bash
node <SKILL.md のディレクトリ>/scripts/issue.ts attachToPr <PR の URL> '{"htmlPath":"<artifact C の HTML>"}'
```

script、外部のスタイルシートとフォントは、付けるときにスクリプトが外す。同じ PR でもう一度実行すると、同じ artifact の新しい版になる。画面に Artifacts 欄が出ないときは、GitHub の Feature preview で「Pull Request Artifacts」を有効にしてもらう。
