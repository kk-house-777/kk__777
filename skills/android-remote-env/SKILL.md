---
name: android-remote-env
description: Claude Code のクラウド環境で Android をビルドできるようにする設定（セットアップスクリプト、許可ドメイン、環境変数）を管理する。クラウド環境に Android の設定を入れる・直すとき、クラウドのセッションで Android SDK が無い、Gradle の依存や JDK が取れないときに使う。
---

# クラウド環境の Android 設定

設定の正はこの skill に置き、環境の設定画面には呼び出しだけを置く。本体は [scripts/setup-android.sh](scripts/setup-android.sh)。

## 環境の設定画面に入れるもの

セットアップスクリプト。環境を使うプロジェクト（またはセッション）のリポジトリに `kk-house-777/kk__777` を含めておく。無いセッションでは何もせずに終わる。セットアップスクリプトは、全リポジトリの親ディレクトリで実行される。

```bash
F=kk__777/skills/android-remote-env/scripts/setup-android.sh
if [ -f "$F" ]; then bash "$F" || true; fi
```

環境変数。`ANDROID_HOME` はここに要る。スクリプトも `~/.bashrc` に書くが、Claude が実行するコマンドには読まれない。

```text
ANDROID_HOME=/root/android-sdk
LANG=C.UTF-8
LC_ALL=C.UTF-8
```

許可ドメイン。「パッケージマネージャーを許可」は有効のままにする（`maven.google.com` や `services.gradle.org` はそちらに含まれる）。

| ドメイン | 用途 | 無いとき |
|---|---|---|
| `dl.google.com` | Android SDK、Android CLI、`google()` の実体 | ビルドできない |
| `api.foojay.io` `cdn.azul.com` | Gradle が JDK を取りにいく先 | JDK 21 で足りるプロジェクトだけビルドできる |

```text
dl.google.com
api.foojay.io
cdn.azul.com
```

特定のアプリだけが使う SDK のリポジトリは、必要になった環境にだけ足し、ここには書かない。

## 変更するとき

1. `scripts/setup-android.sh` を直し、クラウドのセッションで、全リポジトリの親ディレクトリから上の呼び出しを実行して確かめる。対象を絞るなら `PROJECT_DIR=<gradlew のあるディレクトリ>` を付ける。
2. main にマージする。環境はセットアップの結果をキャッシュし、作り直すのは設定を変えたときか約 2 日後なので、すぐ反映したいときは設定画面のスクリプトを編集して保存する（コメントを 1 文字変えるだけでよい）。

スクリプトを直すときの制約（[公式ドキュメント](https://code.claude.com/docs/en/cloud-environments#script-requirements)）。

- 0 以外で終わると、セッションが起動しないことがある。
- 約 5 分を超えるとキャッシュされず、毎回実行される。依存の事前解決は 4 分で打ち切り、残りはビルド時に任せている。
- 環境変数欄の値は、スクリプトの実行中にはまだ入っていない。
