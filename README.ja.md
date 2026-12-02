<p align="center">
  <img src="docs/assets/icon-256.png" width="128" height="128" alt="Doorman のアイコン">
</p>

<h1 align="center">Doorman</h1>

<p align="center">席を離れると、Mac が自動でロックされます。</p>

<p align="center">
  <a href="README.md">English</a> · <a href="README.zh-CN.md">简体中文</a> · <b>日本語</b> · <a href="https://hodgekou.github.io/doorman/">Web サイト</a>
</p>

<p align="center">
  <a href="https://github.com/hodgekou/doorman/releases/latest"><img alt="Release" src="https://img.shields.io/github/v/release/hodgekou/doorman"></a>
  <a href="https://github.com/hodgekou/doorman/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/hodgekou/doorman/actions/workflows/ci.yml/badge.svg"></a>
  <a href="LICENSE"><img alt="License: GPL-3.0" src="https://img.shields.io/github/license/hodgekou/doorman"></a>
</p>

---

Doorman は macOS のメニューバーに常駐する小さなアプリです。身につけている Apple Watch や iPhone で、あなたが Mac のそばにいるかを判断します。席を離れれば Mac をロックし、タイピングやマウス操作をしている間は決してロックしません。戻ったら、いつもどおり Apple Watch、Touch ID、またはパスワードでロックを解除してください。

<p align="center">
  <img src="docs/assets/ja/settings-overview-light.png" width="720" alt="Doorman の概要画面">
</p>

## 機能

- **離れたらロック** — 時計やスマートフォンへのインストールは不要です。
- **作業中はロックしない** — キーボード・マウス・トラックパッドを操作している間はロックされません。
- **ロック前にカウントダウン** — ロックの 5 秒前にお知らせ。マウスを動かせばキャンセルできます。
- **パスワードには触れない** — Doorman はロックするだけで、パスワードを保存したり入力したりしません。
- **信号が見える** — デバイスの信号をリアルタイムで表示。感度は「敏感 / 標準 / ゆるめ」から選べます。
- **3 か国語に対応** — 日本語・English・简体中文をいつでも切り替えられます。

| メニューバー | ロック前のカウントダウン |
|---|---|
| <img src="docs/assets/ja/menu-light.png" width="320" alt="メニューバー"> | <img src="docs/assets/ja/warning-light.png" width="420" alt="ロック前のカウントダウン"> |

## 動作環境

- macOS 13 以降を搭載した Apple シリコンの Mac。Intel Mac で使える最後のバージョンは Doorman 0.3.3 です。Intel Mac で下のインストールコマンドを実行すると、このバージョンがインストールされます。
- Apple Watch または iPhone（Mac と同じ Apple ID でサインインしているのが理想）

## インストール

**方法 1：コマンド 1 つでインストール（おすすめ）**

「ターミナル」を開き、次の 1 行を貼り付けて Return キーを押します：

```sh
curl -fsSL https://raw.githubusercontent.com/hodgekou/doorman/main/install.sh | bash
```

最新版をダウンロードし、ファイルの整合性と署名を確認してから「アプリケーション」にインストールし、自動で起動します。アプリ内更新に対応したバージョンは毎日更新を確認します。メニューの「アップデートを確認…」から手動でも確認でき、一般設定で自動確認をオフにできます。以前のバージョンからはインストールコマンドをもう一度実行してください。

**方法 2：ディスクイメージをダウンロード**

1. [Doorman.dmg](https://github.com/hodgekou/doorman/releases/latest/download/Doorman.dmg) をダウンロードします（[すべてのバージョン](https://github.com/hodgekou/doorman/releases)）。
2. 開いて、Doorman を「アプリケーション」フォルダにドラッグします。
3. 初めて開くと「開発元を確認できません」と表示されます。「システム設定 › プライバシーとセキュリティ」を開き、下のほうにある「このまま開く」をクリックしてから、もう一度 Doorman を開いてください。

> Doorman はまだ Apple の公証を受けていないため、ディスクイメージから初めて開くときは手順 3 が必要です。コマンドでインストールした場合はこの表示は出ません。

ソースからビルドする場合は [DEVELOPMENT.md](DEVELOPMENT.md) を参照してください。

## 使い方

1. **初回ガイドに沿って進める** — Bluetooth と通知を許可し、時計またはスマートフォンを選びます。テストロックも試せます。
2. **あとは任せるだけ** — Doorman は画面右上のメニューバーにいます。アイコンをクリックすると状態や信号を確認でき、「今すぐロック」や「一時停止」もできます。
3. **戻ったらロック解除** — 「システム設定 › Touch ID とパスワード」で「Apple Watch でロック解除」をオンにしておけば、戻って画面をスリープ解除するだけです。
4. **調整する** — メニューバーのアイコン › 設定…
   - 「離席検知」：ロックが早すぎる・遅すぎるときは感度を変えます。
   - 「デバイス」：デバイスを変更したり、わかりやすい名前を付けたりできます。
   - 「一般」：言語の切り替えや、ログイン時の起動を設定できます。

<img src="docs/assets/ja/settings-detection-light.png" width="720" alt="離席検知の設定">

## よくある質問

**何も触らずに画面を読んでいるとロックされますか？**
デバイスの信号も弱くなった場合に限ります。まず 5 秒のカウントダウンが表示され、マウスを動かせばキャンセルできます。

**戻ったときに Doorman がロック解除しないのはなぜですか？**
Bluetooth の信号は偽装できるため、ロック解除に使うのは安全ではありません。macOS 標準の「Apple Watch でロック解除」のほうがはるかに安全なので、解除はシステムに任せています。

**時計とスマートフォン、どちらがよいですか？**
常に手首にある Apple Watch がおすすめです。スマートフォンも使えますが、机に置いたまま離れると信号が強いままなので、ロックされません。

**Bluetooth の許可をまた求められました。**
再インストールのたびに確認されることがあります。許可してください。

**データは送信されますか？**
いいえ。Doorman が通信するのは更新の確認とダウンロード時だけです。ロック履歴は Mac 内に保存し、起動時と記録の追加時に 30 日を過ぎた履歴を削除します。キー入力の内容も記録しません。

## アンインストール

ターミナルで次を実行します：

```sh
curl -fsSL https://raw.githubusercontent.com/hodgekou/doorman/main/install.sh | bash -s -- --uninstall
```

`--purge` を付けると、設定とロック履歴も削除します。メニューバーから Doorman を終了し、「アプリケーション」の Doorman をゴミ箱に入れても削除できます。

## hodgekou のほかのプロジェクト

- [Keyfari](https://github.com/hodgekou/keyfari) — キーボードで操作するナビゲーション。ラベルを入力するだけで、どこでもクリック。
- [GitDiff](https://github.com/hodgekou/gitdiff) — macOS と Windows に対応した軽量なデスクトップ Git クライアント。
- [weread2notion-AI](https://github.com/hodgekou/weread2notion-AI) — WeRead（微信読書）の本棚・ハイライト・メモを Notion に同期。

[hodgekou のすべてのプロジェクト](https://github.com/hodgekou)

## フィードバック

問題や提案があれば、[Issue](https://github.com/hodgekou/doorman/issues) からお知らせください。

開発に参加したい方は [CONTRIBUTING.md](CONTRIBUTING.md) をご覧ください。セキュリティ上の問題は [SECURITY.md](SECURITY.md) の手順で非公開でご報告ください。

[BLEUnlock](https://github.com/ts1/BLEUnlock) から着想を得ています。

[GPL-3.0 ライセンス](LICENSE) · © 2026 hodgekou
