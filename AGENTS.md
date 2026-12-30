# AGENTS.md — Canopy-Mobile プロジェクト知識

## これは何

Mac の [Canopy](https://github.com/Saqoosha/Canopy) で動いているセッションを iPhone から見る／答えるための、iOS アプリと Cloudflare Worker のリレー。

データは 2 経路ある。**どちらも他方の代わりにはならない。**

- **APNs push** — アプリが閉じていても届く。耐久性がある。`asking` は答えられる。`completed` / `asking` / `sent` に加えて、セッションに属さない `battery`（蓋を閉じた MacBook をバッテリーで起こしている間の残量通知。`sessionId` なし、`mutable-content` なしなので History には入らない。`apns-collapse-id` で前の通知を置き換える）
- **WebSocket のセッションイベント** — 前面のアプリにだけ届く。会話をそのまま流す。relay のリングバッファが持っている間だけ生きる

会話画面は両方を `eventId` で突き合わせてマージする。**レンチアイコンの細い行（tool）はストリーム経由でしか出ない** ので、ストリームが生きているかの目視判定に使える。

## スタック / 構成

| | |
|---|---|
| `worker/` | Cloudflare Worker。`MachineDO` は Mac 1 台につき 1 つの Durable Object で、roster スナップショットとセッションイベントのリングバッファ（SQLite）を持つ |
| `Sources/` | SwiftUI の iOS アプリ。`project.yml` から xcodegen で生成、**`.xcodeproj` は gitignore** |
| `Tests/` | swift-testing |
| `scripts/relay-event-probe.mjs` | **デプロイ済みの** relay に対する end-to-end チェック |
| `docs/secrets.md` | 1Password Environment とシークレットの流し込み |
| `docs/testflight.md` | TestFlight 配信。`asc` CLI、ASC の台帳、署名と orientation の罠 |

## コマンド

```bash
# worker
# 設定は 2 つ: cloudflare.config.ts（deploy）と wrangler.toml（vitest と、secret・KV を扱う wrangler コマンド）。binding や日付を変えたら両方そろえる。
# wrangler のコマンドは relay のアカウント（0f56ad…）でログインしていないと通らない。
cd worker && npm test                 # vitest
cd worker && npx tsc --noEmit         # 型検査。テストが緑でもここで落ちることがある
cd worker && npm run deploy           # cf deploy（ロックした cf で）。cloudflare.config.ts を使う。cf の saqoosha プロファイル（a@saqoo.sh）で

# Swift（シミュレータ。udid は xcrun simctl list devices available から）
xcodebuild test -project CanopyMobile.xcodeproj -scheme CanopyMobile \
  -destination "platform=iOS Simulator,id=<udid>" \
  CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO

# 実機ビルドと転送
xcodebuild -project CanopyMobile.xcodeproj -scheme CanopyMobile -configuration Debug \
  -destination 'platform=iOS,id=<device-udid>' -derivedDataPath build-device \
  -allowProvisioningUpdates build
xcrun devicectl device install app --device <device-udid> \
  build-device/Build/Products/Debug-iphoneos/CanopyMobile.app
xcrun devicectl list devices            # udid はここ。`available (paired)` は Developer Mode を含まない —
                                        # 無効ならビルドが "Developer Mode disabled" で落ちる（設定 → プライバシーとセキュリティ、要再起動）

# デプロイ済み relay の検証（後始末が要る。下記）
node scripts/relay-event-probe.mjs

# TestFlight（手順と罠の全文は docs/testflight.md）
asc builds info --app 6810164313 --latest        # 届いたか。exit code は証拠にならない
asc builds add-groups --app 6810164313 --latest \
  --group dfd19ebb-1ca7-43c9-8d59-6ff83e98bd28   # 新しいビルドごとに要る
```

`npm test` が緑でも `npx tsc --noEmit` は別に落ちうる。CI は両方回すので、テストだけ通して push すると CI で気付くことになる。

**エージェントが実機で動かして画面を確かめるとき**は、Apple の `xcode` プラグイン（`xcode@claude-plugins-official`）と mobile-mcp（user スコープに登録済み）を組み合わせる。手順は `XcodeOpenWorkspace` → `RunProject` → `GetConsoleOutput`。`XcodeOpenWorkspace` は初回、このフォルダへのアクセス承認のダイアログを Saqoosha の画面に出す。run destination が実機の `S` なら、`RunProject` がビルド、インストール、起動までやる（約 20 秒）。`GetConsoleOutput` でログが読める。要素一覧は mobile-mcp の `mobile_list_elements_on_screen`、タップは `mobile_click_on_screen_at_coordinates`、スクショは `mobile_take_screenshot` を使う。Xcode 側の Device Interaction は、公開版の Xcode 27.2 ではシミュレータ専用で、実機を受け付けない。**ライブ画面は本物の Claude セッションに繋がっているので、確認は読むだけにする。** 文字入力はしない。送信、承認、拒否、停止のボタンも押さない。`RunProject` は普段使いのアプリを Debug 版で上書きするが、push は relay が sandbox に切り替えるので届き続ける（`docs/testflight.md`）。

## インフラ台帳

| | |
|---|---|
| Worker | `canopy-mobile-relay` / <https://canopy-mobile-relay.saqoosha.workers.dev> |
| Cloudflare account | `0f56ad2619afc619cc2975dd0728f8a9`（`cloudflare.config.ts` と `wrangler.toml` に固定。デプロイ時に選択を訊かれない） |
| KV namespace `MACHINES` | `34a34a05b2194af6b9f2c89847a57ea1`。電話が列挙できる唯一の機械一覧 |
| Bundle ID | `sh.saqoo.canopy-app`（+ `.NotificationService` / `.tests`） |
| Development team | `VCFY2GFR89` |
| 実機 | iPhone Air "S" — `00008150-001C65CC1E40401C`。xcodebuild の `-destination` も devicectl の `--device` もこれで通る。Wi-Fi 経由で可（電話がスリープ中は `unavailable` と出る —— 起こしてから見直す）。以前ここにあった `88CF0177-…` は xcodebuild で `Unable to find a destination` になる |
| Mac の machine id | `IOPlatformUUID`。オーバーライドは無いので、**同じ Mac で 2 つの Canopy を起動すると同じ machine として publish し合い、roster が取り合いになる** |
| App Store Connect | アプリ名 **Canopy for Saqoosha** / App ID `6810164313`。`Canopy Mobile` は他アカウントが使用中で 409。詳細は `docs/testflight.md` |
| ASC API キー | `76DV838N2N`（team、ADMIN）。issuer ID は `69a6de6e-6653-47e3-e053-5b8c7c11a4d1`。`asc` が keychain に保持 |
| シークレット | `docs/secrets.md` |
| Workers プラン | **Paid**（2026-09-08 に無料枠を焼き切って切り替え）。無料枠の 1 日 500 万 rows_read / 10 万 rows_written はもう壁ではないが、その比（write は read の 50 倍高い）は課金でも同じなので設計判断には使う |

**probe は後始末が要る。** `/publish` は `machine:<id>` を KV に書くので、実行のたびに電話の機械一覧に `PROBE-…` が増える。

```bash
cd worker && npx wrangler kv key list --binding MACHINES --remote     # 確認
cd worker && npx wrangler kv key delete --binding MACHINES --remote "machine:PROBE-<id>"
```

## データの意味論

### `seq` は Mac 単位のグローバル連番 — ここを間違えると全部間違う

`event` テーブルの `seq` は Durable Object（= Mac 1 台）につき 1 本の autoincrement。バックフィルはセッションで絞る（`WHERE session_id = ? AND seq > ?`）。

つまり **1 つのセッションの seq は連続しない。** 他のセッションが 1〜9 を使えば、このセッションの最初は 10 になる。

だから「まだ持っている一番古い seq」から欠落を推測してはいけない。**Mac で最初のセッション以外は全部、失っていないのに失ったように見える。** リレー側が `evictedThrough`（そのセッションについて実際に削除した最大 seq）を記録して申告する。判定は `evictedThrough > since` — そのイベントはこのセッションのもので、要求範囲の中にいて、消えている。推測が入らない。

`oldestSeq` はワイヤーに残っているが**使っていない**（古い電話ビルドがデコードに必要とするだけ）。

### 応答は要求 seq を返す

`EventsResponse.since` は要求した seq のエコー。電話側でマークを保持すると、**送られなかった要求のマークが別の応答と突き合わされて、既知の欠落が消える。** 応答と一緒に運べばペアがずれない。

### 未知の `kind` は電話側で寛容に受ける。リレーは素通し

バックフィル応答は**配列**でデコードされる。厳密な enum だと未知の 1 件が **ページ丸ごと（最大 200 件）** を落とす。`SessionEventRecord.Kind` は `.other(String)` に落ちる。

リレーで弾かないのは**向きの問題**。Mac が先に出るので、リレーで検証するとリレーのデプロイが Canopy の新機能の前提条件になってしまう。

### 上限

| | |
|---|---|
| `maxEventsPerSession` | 200（リレー・電話とも） |
| `maxSessions` | 20 |
| `maxEvictionMarks` | 200。マークを失うと「欠落なし」に退化する（安全側） |

### 画像はイベント行に乗らない —— R2 に居る

`Read` した画像の行は `kind: "tool"` のまま、`image` フィールド（`width` /
`height` / `bytes`）だけが増える。**バイトは R2** で、`GET /image?machine=&session=&event=&variant=full|thumb`。

**`kind` を増やさなかったのは互換のため。** 新しい `kind` なら古い電話が
`.other("image")` に落として「image: Read: shot.png」という行を描く。未知の
フィールドは Codable が黙って無視するので、古い電話はいつものレンチ行になる。

**relay は `image` の中身を見ない。** オブジェクトならそのまま `image` カラム
（TEXT、JSON 文字列）に入れてそのまま返す。`kind` を enum で弾かないのと同じ
向きの判断 —— Mac が先に出るので、ここで検証すると relay のデプロイが Canopy の
新機能の前提条件になる。

`image` カラムは後付けなので `ensureSchema` が `ALTER TABLE` する。存在判定は
`SELECT image FROM event LIMIT 0` の成否 —— `PRAGMA table_info` と
`sqlite_master` が DO の SQL で使えるかを測っていないため。定常状態は 0 行なので
wake のコストに乗らない。

**行は `tool_use` ではなく `tool_result` の時点で出る。** 画像は次のフレームに
来るので、1 行に絵を付けるには結果を待つしかない。代償は行が Read の完了時に
出ること。結果が来ないまま死んだ Read は、上限に達するまではその行が出ない。
上限で追い出された分には素のレンチ行が出る（ファイル名は出さず、件数だけログに
残る）。

**結果が来た Read は必ず 1 行になる。** `imageResults(inFrame:)` が 1 フレームの
`tool_result` を全部拾って、見つかった画像とペアで返す —— 失敗した Read
（`content` が配列でなく文字列で来る）も、1 フレームに複数の画像 Read の結果が
乗る場合も、これで解決される側に入る。前者は行そのものが出ない、後者は 1 件を
除いて画像なしの行になる、という 2 つの穴が `firstImageResult` にはあったが、
どちらも塞いだ。経緯は `docs/session-images.md` の「相関」節。

アップロードは **2 枚とも成功してから行を出す**。行が出た = バイトは在る、と
いう関係が、壊れたサムネイルの出ない唯一の根拠。失敗したら画像なしの素の行。

**`image` の JSON にも `text` と同じ形のバイト上限がある**
（`MachineDO.maxImageJsonBytes`、4KiB）。`text` と違って `.slice` できる値では
ないので、超えたら丸ごと drop してログに残す —— サイズの上限であって形の
判断ではないので、relay が `image` の中身を検証しない方針とは矛盾しない。

設計と実測は `docs/session-images.md`。

## ハマりどころ（実体験）

### 送信側のバイナリに機能が無い

**電話側は正しいのに、Mac で走っている Canopy がその機能を持たない。** 症状は機能ごとに違う形で出る。

- **イベントストリーム**: push は届くが、ストリームのイベントが 1 件も来ない。push は `/notify` の HTTP POST で WebSocket を使わないので、**push だけ生きているのがこの形の指紋**
- **画像**: レンチ行は出るのに、画像 Read の行にサムネイルが付かない。R2 にも何も上がっていない。**ストリームは生きていて、画像の半分だけ無い** —— 2.30.0 はストリームを持つが画像を持たない
- **ライブ画面のステータスバー**（🌿 branch / 86K/967K 8%）: ページは出るのに、入力欄の下に何も無い。これは Mac が `status` 行を送っていない —— 2.38.0 までは送らない。電話は attach で `"status": true` と頼み、知らない Mac はその項目を無視する。バーは常に出る（高さ 22pt）。ホームインジケータの領域に寄せてあり、棒の下は 34pt ではなく 22pt（12pt は実機で詰まりすぎ）（キーボードが出ている間はキーボードの上）。入力欄の外枠は電話幅で `bottom:16px` → `10px` に CSS で詰めてある（`[class*=messageGradient_]+[class*=inputContainer_]`、`inputContainer_` は 3 種あり外枠だけがこの並び）。行がまだ来ていない間は、同じアドレス・同じセッションで最後に中身のあった値を出し、それも無ければ「—」。一度中身が来たリンクで空の行が来たら、それは Mac の値なので「—」にして、記憶も消す。失敗画面の下も「—」。行の中身は Mac の `StatusBarData` が計算した表示用の値（`contextWindow` / `contextPct` / `contextLevel`）で、閾値の計算は電話に持ち込まない。model と messageCount は乗せない（入力欄がモデルを出す）。**Mac 側の検証はループバックで足りる**: Debug ビルドを `open -n --env CANOPY_MIRROR_LISTEN=127.0.0.1` で立てると、リリース版の Tailscale アドレスとぶつからずに同じポートで待ち受ける。シミュレータは Mac の 127.0.0.1 に届くので、`SIMCTL_CHILD_CANOPY_MIRROR_ATTACH=127.0.0.1:8770/<sessionId>` と `SIMCTL_CHILD_CANOPY_MIRROR_TOKEN=<Mac の mirror password>` を付けて `simctl launch` すれば実機なしに確かめられる（token が無いと何も開かない）。**リリース版の Tailscale アドレス（`<IP>:8770`）にシミュレータから直接 attach する近道は無い** —— 同じ Mac から自分の Tailscale アドレスには届かず（`nc -z` も失敗）、「no answer in 10 s」で落ちる
- **ミラー回線の圧縮**（Canopy PR #238、2026-09-19 に main へマージ、2.40.0 の次のリリースから）: 電話は attach で `"compress": "br"` と頼み、Mac は 4 KB 以上で Brotli が縮める行だけを `Z <n> <m>\n` + n バイト（展開後 m バイト、末尾改行なし）で送る。attach_ok 自身もその対象。電話は `attach_ok` の echo を見ず**先頭バイトで判定する**ので、知らない Mac は素の行を送り続けて同じ経路を通る。Mac 側の `MirrorWire` を `Sources/Mirror/MirrorLink.swift` に写してある —— ヘッダの上限（24 バイト）、行の上限（16 MiB）、`m + 1` バイト確保して「ちょうど m」でなければ拒否、まで同じ。壊れたフレームは 1 件でも接続を閉じる（スキップしない）。閉じた理由は `framer refused the stream: …` / `a Z payload did not decode …` のログに出る。**16 MiB の行上限はこの PR で電話に入った新しい失敗**: Mac は Mac クライアント向け replay だけ `mirrorReplayMaxBytes`（12 MiB）に収め、電話向けは「最後の 10 ターン」で切るだけなので、その 10 ターンが 16 MiB を超えるセッションは電話で開けない（以前は無制限に受けていた）。直し場所は Mac 側（電話向けもバイト fit する）。**圧縮されたかは `MirrorLink` の `received a N-byte line (M on the wire)` で見る** —— 1 MiB 以上の行だけ出るので、対象は実質 replay。N == M なら Mac が圧縮していない。**ループバック rig はやっていない**（2026-09-19、単体テストが Mac 生成の fixture で通ったので見送り）。やるなら Canopy 側セッションが踏んだ点: attach は**生きた shim を持つセッション**にしか通らないので、起動前に `defaults write sh.saqoo.Canopy.debug canopy.sessionRestore.v1 -data <hex>` で launch-restore snapshot（実在の local resumeId、`resumeIdIsExistingTranscript: true`）を植え、`-ApplePersistenceIgnoreState YES` を付けて起動する。token は keychain の generic password、service `sh.saqoo.Canopy.mirror`（`security find-generic-password -s ... -w` をファイルに落とす、echo しない）。`~/Library/Application Support/Canopy/settings.json` はリリース版と**共有**なので、Debug 版を立てる前に `canopy.rosterEnabled` を false にしないと同じ machine id で roster を取り合う —— バックアップして戻す。終わったら `defaults delete sh.saqoo.Canopy.debug canopy.sessionRestore.v1`（SIGTERM で書き戻される）。Mac 側の実測: attach_ok 245 KB → 70 KB、replay 2,367,315 → 739,948（3.20×）

**確認**: まず走っているのがどのバイナリか。`/Applications/Canopy.app` ならリリース版で、ブランチの機能は入っていない。次に Mac 側で `[event]` のログ行を見る。roster の接続行があるのに `[event]` が 0 なら送信側。

```bash
ps -eo pid,command | grep "Canopy.app/Contents/MacOS/Canopy" | grep -v grep
```

**境目は 2.28.0。** イベントストリーム（`04ab152`）は 2.27.0 の**次**のコミットなので、2.27.0 にも 2.26.1 にも入っていない。全 Mac が 2.28.0 以上なら、この指紋が出たときの原因はバージョンではない。

**Mac 側の新機能を実機で確かめるには、Mac がそのブランチのビルドで動いている必要がある。** 見落としやすいのは、**検証を回しているセッション自体がリリース版の中に居ると、そこからは駆動できない**こと —— そのセッションで画像を Read しても、送るのはリリース版。

**回避**: worktree の Debug ビルド（`sh.saqoo.Canopy.debug`、別 bundle id）を `open -n` で隣に立て、**その中で新しいセッションを開いて**操作する。リリース版は止めない。machine id は共通なので roster を取り合う —— 終わったら閉じる。同じプロセス名が 2 つ動くので、ログは `Canopy[<pid>` で絞る。

**電話の画面は iPhone Mirroring から撮れる。** 全画面より窓に絞るほうが読める。Mirroring が閉じていると `osascript` がプロセスを見つけられず、`screencapture` は `-R requires a valid rect` で落ちる —— 黙って全画面を撮ることはない。

```bash
R=$(osascript -e 'tell application "System Events" to tell process "iPhone Mirroring" to get {position, size} of window 1' | tr -d ' ')
/usr/sbin/screencapture -x -R"$R" phone.png
```

### ライブ画面で質問が 2 つ出て、答えても 1 つ残る問題

**症状**: `AskUserQuestion` がライブ画面に 2 つ並ぶ。片方に答えても、もう片方が残り続ける。

**原因**: Mac は request を 1 回しか送っていない。2 つ目は extension の webview 自身が描く。transcript 応答の `liveInOtherSurface` が `false` で、transcript の末尾に結果の無い `AskUserQuestion` があると、webview は `maybeReplayUnansweredQuestion` でローカルの複製を出す。この複製は `requestId` を持たないので、`cancel_request` でもツール結果でも消えない。答えると response ではなく「Answering your earlier question …」というユーザーターンが送られる。Canopy は extension の webview を 1 つにまとめて全サーフェスを載せているので、extension から見て他のサーフェスが無く、毎回 `false` になる。一方 Mac はページの `launch_claude` で未回答の request を全部送り直す（Canopy `ShimProcess` の `outstandingDialogRequests`）。だから新しくページを開くたびに 2 つ出る。webview は request を `requestId` で重複排除しない。

**修正**: `MirrorDialogGate`（`MirrorLink.hand` の中、ページに入るフレームが全部通る 1 か所）で、`liveInOtherSurface: false` を `true` に書き換える。ついでに、同じ (`requestId`, `channelId`) への 2 回目の `tool_permission_request` / `user_dialog_request` を落とす（`channelId` が無いものは落とさない）。チャンネル id は `launchClaude` のたびに乱数で採番されるので、再起動したページへの送り直しは通る。代償として、CLI が動いていないセッションでは Mac が `launch_claude` を転送するだけで送り直す request が無いので、transcript に残った未回答の質問は電話に出なくなる。attach_ok はどちらの場合かを言わないので電話では見分けられない。正しい直し場所は Mac 側で、`liveChannelOpen` のときだけ `liveInOtherSurface` を `true` にし、**同時に電話側の書き換えを外せば**この代償は消える（電話が `false` を書き換え続けると、Mac 側の区別が届かない）。

**通知の履歴（`HistoryStore`）側ではない。** そちらは `requestId` で upsert 済み。

### `log show` は `.debug` レベルを出さない

**症状**: `log show --debug` で `[event]` が 0 件。実際には出ている。

**原因**: macOS は既定で debug メッセージを保存しない。`--debug` は「保存されたものを見せる」フラグであって、保存を有効にはしない。

**修正**: `log stream --level debug` を使う。生で拾う。実測（同じ 30 分窓）: `log stream` が 688 行、`log show --info --debug` が 0 行。

```bash
/usr/bin/log stream --predicate 'process == "Canopy" AND subsystem == "sh.saqoo.Canopy"' \
  --level debug --style compact > /tmp/ev.log
```

`log` はシェル組み込みに食われるので**絶対パスで呼ぶ**。同じプロセス名のビルドが 2 つ動いているときは `Canopy[<pid>` で絞る。

### 移動中のスリープ明けにライブ画面が白いまま 10 秒で落ちる問題

**症状**: 通知をタップするとライブ画面が開くが、スピナーのまま何も出ない。約 10 秒でオフライン表示に落ち、バナーは「The Mac did not answer the attach.」。Live を押し直しても同じ。1〜2 分後には普通に開く。移動中（回線の切り替わり）に起きやすい。

**原因**: Mac ではなく、電話と Mac の間の Tailscale の経路。2026-10-13 の実例では、TCP 接続と attach の 1 行は Mac に届き、Mac は `attached` をログして replay まで用意していた。けど、その応答が電話に届かなかった。3 回の attach が全部同じ形で落ち、Tailscale が電話との経路を張り直した（Mac の `IPNExtension` ログで `magicsock: new contact: … via=derp` → `via=direct`）6 秒後の attach は即座に成功した。「小さいパケットは通る、大きい応答は落ちる」という点は推定で、測っていない。

**見分け方**: Mac 側で `[mirror-server] attached <id>` のあと、そのミラーからの `[mirror→shim]` が `get_session_request`（Mac 自身の prefetch）以外 1 本も無く、約 10 秒後に `Connection reset by peer` で切れていれば、この形。成功した attach では直後に `init answered from cache` と、ページのリクエスト群が続く。relay 経由のもの（オフライン表示からの返信、push）は Tailscale を通らないので、同じ時刻でも普通に通る。

**対策**: `MirrorLink.stalledBeforeAttach`（TCP は Mac に繋がった、そのあとネットワーク由来で失敗した、attach への応答は来ていない）のときだけ、`LiveFirstConversation` が自動で再 attach する。再試行が始まったあとは、TCP が繋がらなかった回も続行する（Tailscale が経路を張り直している最中にあたる）。`MirrorStall.budget`（90 秒）は最初の失敗から数えるので、タップから諦めるまでは最大で約 2 分（1 回の試行は接続待ち 10 秒 + 応答待ち 10 秒で最長 20 秒、それが最初と最後に付く）。再試行の判断は `[stall]` の NSLog に出る。TCP が繋がらない失敗（Mac がスリープ中、tailnet にいない）は対象外で、今までどおり約 10 秒でオフライン表示に落ちる —— 1 分で治る種類の障害ではないため。バックグラウンド中に落ちたものも対象外で、既存の `BackgroundReturn` が前面復帰時に繋ぎ直す。Mac が拒否したもの（`attach_error`）と、attach 後の切断も対象外。後者には既存の `BackgroundReturn` がある。**Open on Mac の `MirrorLiveView` は対象外**: 最初の attach は `open: .new` で、今回の形では Mac がセッションを開始済みなので、繰り返すと Mac にセッションが二重にできうる。

### 遅い回線でライブ画面の読んでいた位置が飛ぶ問題

**症状**: 回線が遅いと、ログを読んでいる途中で画面の位置が変わる。飛び方は 3 つある。

1. **ページの作り直しで末尾に戻る。** Mac が resume を断ると（または電話が `since` を送れないと）、ページはゼロから作り直され、新しいページは末尾で開く。古いページは、新しいページに行が描けるまで「Updating…」付きで上に載っている。**直し方**: 外す直前に `MirrorReadingPosition` が古いページの行の ID（`data-row-id` / `data-bookmark-uuid`）と位置を読み、新しいページで同じ行を同じ位置に置く。基準は画面の中で始まる最初の行。上端で切れている行は、新しいページで後から伸びると、そのぶん（実測 21 px）下の文章がずれる。その行が無ければ下の行、上の行の順に探す。電話に届くのは最後の 10 ターンだけなので、それより古い所を読んでいたときは新しいページの先頭になる
   - 置いたあとも、行が伸びるたびに同じ位置へ置き直す（触れるまで、最長 30 秒）。作り直した直後の行は背が低く、本来は画面の外にある行が基準の行より上に入り込んで、画面の中で伸びる。WebKit の補正は上端が基準なので、これには効かない（230 px ずれた）
   - **固定秒数で外さない。** 毎秒 60 KB では最初の行まで 12 秒かかり、5 秒で外すと空白が見えた。ページの状態で決める（`loadingState_` か空の `#root` なら待つ。行でも読み込み中でもないものが 5 秒続いたら外す。空の会話やサインイン。読み込みが終わらないページは 60 秒で外す）
   - **覆っている古いページは、外すまで捨てない。** その間に切断や画面を離れることがあると、次に開いたときにまた使う（`MirrorSessionCache.retire`）
   - **ライブで届いた文章の行は `data-row-id` が `msg_…:0`、再読み込みでは uuid になる。** `data-bookmark-uuid` は両方で transcript の uuid と同じ（27 行で確認）。だから両方で探す
   - **ロックして戻る経路では、新しい画面の `.task` が古い画面の `onDisappear` より約 20 ms 先に走る**（iOS 27.0）。古い画面が保存する前に取りに行くので、古いページも resume の起点も見つからず、毎回まるごと読み直していた。`MirrorSessionCache.replaceOnScreen` が、置き換えられる側を先に retire する
   - 対象は `LiveFirstConversation` だけ。Open on Mac の `MirrorLiveView` は古いページを持たないので末尾に戻る
2. **慣性スクロール中に文章が飛ぶ。** mod が描きうる行は、描かれたあとに `engine_ui_render` を 1 行ずつ Mac に頼み、返事が来ると高さが変わる（31 → 178 px など。遅い回線では何秒も続く）。サムネイルも同じ。WebKit は上の行が伸びると `scrollTop` を補正する（`overflow-anchor`。iOS 27.0 で有効を確認）ので、止まっていれば文章は動かない。**慣性中は次のフレームで慣性側が位置を上書きして、補正が消える。** **直し方**: `MirrorScrollHold` が、スクロール中（`canopyScroll` で JS が知らせる）はこの返事と `img/` のアセットだけを待たせ、止まってから流す。上限は 10 秒。返事を待たせたまま離れたページは resume しない（流した返事へのページの次の依頼が、もう届かないため）
3. **「Waiting for your plugins…」の仮置きが本物に変わるたびに、止まっていても文章が動く。** ページは、mod が触る種類の行を 1 行ずつ `engine_ui_render` で Mac に聞く（同時に数行。測ったときは 4 行）。その間は 25 pt ほどの仮置きを出し、答えが来ると 200 pt 前後の本物に変わる。**画面の中の**行が変わるので、画面の上端が基準の WebKit の補正は効かない。Mac の答えは 1〜2 ms なので、待ちは全部回線の往復。往復 300 ms・121 行で 21 秒、高さの変化 98 回だった。しかも Claude Code の内蔵の仕掛けが全部のツール行に掛かっているだけで、答えは「何も変えない」（296 行中 296 行）。**直し方**: `MirrorRowHooks` が、Mac から来る種類の一覧（`engine_ui_state_response` / `engine_surface_state` / `engine_hooks_kept`）を止め、一覧が来るたびに種類ごとに 1 回だけ自分で聞き、誰も掛けていない種類と、内蔵だけが掛けて何も変えない種類を一覧から消してページに渡す。答えが 5 秒来なければそのまま渡す。止めている間に離れたページは resume しない
   - `hookedByBuiltIns` は行ではなく**種類全体**についての印。`Edit` の行だけに割り込む mod を入れた CLI では、`Bash` の行の答えからも消えた（2.1.358 で確認）。本物の mod が描く種類は一覧に残し、今までどおり待つ。文字を隠すための mod かもしれないため
   - 答えは**フォルダごと**に覚え、次に開くとき、ページの `init` の応答と一緒に渡す（内蔵だけなら仮置きは最初から 0 個）。プラグインの設定か extension の版が変わったら使わない。extension が `engine_hooks_kept` を覚える方法と同じ考え方。残る穴も同じで、設定に出ない変化（プラグインの中身の更新、開発中の mod）のあとの 1 回目だけ、答えが来るまでの約 1 秒は素の行が出る
   - `engine_hooks_kept` の `channelId` は**空文字**で来る。そのまま宛先に使うと `Channel not found` になる
   - 見ている途中で mod を足しても、種類の一覧が同じなら知らせは来ない。電話に出るのは、次にページを作り直したとき

注入 JS がページをスクロールするときは、**毎回、先に `wheel` イベントを出す**（Mac のスクリプトが入力とみなすのは 500 ms だけ）。**WebKit では、JS で作った `wheel` も本当に `deltaY` ぶんスクロールする**ので、`cancelable` にして取り消す（`__canopyMarkUserScroll`）。出さないと、Mac の `ScrollPreserveScript` が末尾から上への移動を「レイアウトのせい」とみなして末尾に戻す。extension は、高さが変わった回のスクロールを無視して末尾を追い続ける。

**ページ側で `requestAnimationFrame` を待つ JS には、必ず `setTimeout` の逃げ道を付ける。** 画面に出ていない webview では呼ばれず、`callAsyncJavaScript` が返らない（テストが 45 分固まって見つかった）。

**再現の仕方**: 自分の Mac の daemon は Unix ソケット（`~/Library/Application Support/Canopy/daemon-sh.saqoo.Canopy.sock`）でも同じミラーのプロトコルを受け、同じユーザーなら password を見ない。127.0.0.1 の TCP からここへ中継して帯域と遅延を絞る proxy を書き、`SIMCTL_CHILD_CANOPY_MIRROR_ATTACH=127.0.0.1:<port>/<resumeId>` と `SIMCTL_CHILD_CANOPY_MIRROR_TOKEN=<使い捨ての値>` で起動したシミュレータをつなぐ。

- **proxy は、1 行目がその token を持つ `attach` でない接続を全部切る。** ソケットは `hello` や `list_recents` も password なしで受けるので、素通しにすると同じ Mac の誰でも使える
- attach から `compress` を外す。外さないと `attach_ok` が `Z` フレームで来て書き換えられない。外せば `userScripts` に計測用の JS を足せて、アプリを変えずに測れる
- この起動方法は `MirrorLiveView` なので、症状 1 は通らない。症状 1 は `.live` の行き先を一時的に `LiveFirstConversation` に変えて測った
- 初回は通知の許可ダイアログがタッチを全部奪う。アプリを消すとアセットのキャッシュも消えるので、遅い回線の前に速い回線で 1 回つなぐ

### ライブ画面に注入する JS が当てにしているページの形

`MirrorWebView` の user script は extension のページの中身に依存する。クラス名はハッシュ付きなので前方一致（`[class*=header_]`）で引く。

- **入力欄は `contenteditable="plaintext-only"`**。`[contenteditable=true]` では見つからない。`[contenteditable]` で引く。提案の Tab ピルは `[data-suggestion] kbd` で、タップで入力欄に Tab の keydown を送る（iOS のキーボードに Tab が無いため）
- **ページの添付は MIME で選別し、扱えないものを黙って捨てる。** 受けるのは `image/jpeg|png|gif|webp`、PDF、テキストだけ。写真ライブラリの写真は HEIC で届き、何も起きないように見えた。capture フェーズの `change` で HEIC を JPEG（長辺 2048）に置き換えてから、ページに `change` を流し直す
- **カメラは `NSCameraUsageDescription` が無いと、Take Photo or Video を押した瞬間にアプリが落ちる。** ビデオに切り替えるとマイクも要るので `NSMicrophoneUsageDescription` も `project.yml` に入れてある。録画した動画は、ページが受けないので黙って落ちる（直していない）
- **ページの `console` は電話のログに届かない。** 届くのは注入スクリプトが `webkit.messageHandlers.consoleLog` に post したものだけで、`[canopy] ` で始まる本文は `.public`、それ以外は `.private`（実機のログでは `<private>`）で os_log に出る。注入スクリプトから知らせたいことはこの接頭辞で post する。ファイル名は入れない
- **ヘッダーを隠すのは `LiveFirstConversation` だけ**（`hidesHeader`）。電話のナビバーが roster のタイトルを出しているため。Open on Mac の `MirrorLiveView` ではヘッダーがセッション名を出す唯一の場所なので隠さない

### Worker のデプロイが全 WebSocket を切る

DO が再起動するので publisher も watcher も落ちる。Canopy 側は ping 駆動で復帰する（数十秒）。**デプロイ直後にストリームが死んで見えても、それは復帰待ち。**

### バックフィルの実機テストは push タップで無効になる

前面復帰を**通知タップ**でやると、アプリが会話画面を積み直して `onAppear` が発火する。修正前のコードでもバックフィルを要求してしまう。**App スイッチャーかホーム画面のアイコンから戻す。**

### `path` の要素を置き換えても、SwiftUI は destination の view を作り直さない

**症状**: 会話 A を開いたまま B の通知をタップすると、ヘッダは B になるのに、ライブページは A のまま。

**原因**: `path = [.conversation(B)]` で `[.conversation(A)]` を置き換えると、同じ深さの view が使い回され、新しい route だけが渡される。引数で描く部分は追従するが、`.task` で 1 回だけ attach する `MirrorLiveContent` と `LiveFirstConversation` の `@State` は A のまま残る。「`Route` は Hashable なので値が変われば作り直される」は以前のコメントにあった**誤り**（2026-10-05 実機で確認）。

**修正**: 会話に `.id(ConversationIdentity(machine:, sessionId:))` を付ける。`onAppear` / `onDisappear` より**外側**に置く —— 内側だと中だけが作り直されて `viewedSession` が A のまま残る。`.id(target)` は不可（title / subtitle がハッシュに入るので、見た目の違いで作り直しになる）。`resumeId ?? sessionId` でキーするのも試して戻した —— Mac 再起動で sessionId が変わったときに view が使い回され、`viewedSession` が古い id のまま残ってバックフィルが落ちる。

**セッション画面はカバーにしない。** 全画面カバーやシートが開いていると、その下で `path` が変わってもタップが何もしなかったように見える。ライブ画面は全部スタックに積む（Open on Mac は `Route.live`）。通知タップは Settings / Open on Mac / Slack スレッドのシートを閉じてから遷移する（Slack のシートは会話画面の中にあるので、`notificationTaps` を上げて閉じさせる）。残っている全画面表示は画像ビューア（`SessionConversationView`）と、Mac から届いたファイルの QuickLook プレビュー（`MirrorLiveContent`）。

### コールドスタートの通知タップは `NotificationCenter` に間に合わない

**症状**: 通知をタップするとセッション一覧が開く。あるいは直前に見ていた別の会話がそのまま残る。会話に飛ばない。

**原因**: `didFinishLaunchingWithOptions` でデリゲートを立てた瞬間に iOS が待機中のレスポンスを配る。SwiftUI が `WindowGroup` の body を評価して `.onReceive` を張るのはそのあと。**`NotificationCenter` は観測者のいない post をキューしない** ので、タップは消える。

**修正**: `PushRegistrar.pendingTap` に保持し、post も従来どおり行う。シーンは `.task` と `scenePhase == .active` の両方で回収する。先に着いたほうが処理して nil にする。順序を当てにしない形にした。

**もう一つの顔**: 遷移側が `guard ... else { return }` で黙って帰ると `path` が変わらず、直前の会話が残る。**タップは必ず遷移する**（名前が取れなければ仮タイトル）。

### `print` は実機で読めない — 通知タップ起動なら特に

**症状**: 「surfaced, never swallowed」で足したログが、実機で 1 行も出ない。

**原因**: `print` は stdout。`devicectl process launch --console` で **devicectl 自身が起動した** プロセスでしか拾えない。通知タップで起動したアプリも、ロック画面から Allow を押したときのプロセスも、起動したのは OS なので stdout はどこにも繋がっていない。あとから復元する手段も無い。

**修正**: `NSLog`。os_log の default レベルに乗るのでディスクに残り、`log stream` でも sysdiagnose でも読める。`Sources/` のアプリ側は全部 `NSLog` に統一済み。

補間ではなく `%@` + 引数で書く。`NSLog` の第一引数は printf format string なので、値に `%` が入ると仕様子として読まれる。

**Developer Mode が切れていても（devicectl で `connected (no DDI)`）syslog は読める。** `pymobiledevice3 syslog live --udid 00008150-001C65CC1E40401C > <file>` が Wi-Fi 経由で全プロセスのログを流す（10 分で約 42 万行。`CanopyMobile{WebKit}` などで絞る）。`idevicesyslog -n` は何も出さなかった。

### Darwin 通知は自プロセスにも返る。でも依存してはいけない

`CFNotificationCenterGetDarwinNotifyCenter` に post したものは、**同じプロセスの observer にも配送される**。これが常態であって例外ではない。

だが `HistoryUpdateBridge.postDarwinUpdate` はローカルにも `didUpdate` を直接 post する。**decision を書くのはアプリ本体**（`sendDecision` とロック画面ハンドラ）で、読むのも同じプロセス。libnotify の実装詳細に画面更新を賭けると、失敗が「答えたのに質問が消えない」という形でだけ現れる。

代償は `didUpdate` が 1 write につき 2 回鳴ること。`load()` は純粋な再読み込みなので害は無いが、`loadAll()`（最大 100 ファイルの同期 decode）が 2 周する。

`startBridge()` は **Darwin observer を登録して `didUpdate` を post する** 側。`didUpdate` を observe しているのは 2 つの SwiftUI `.onReceive` だけ。だから extension でローカル post が無意味なのは「view が無いから」であって「`startBridge()` を呼んでいないから」ではない。呼んでも何も変わらない。

### `updateDecision` は requestId が一致する全ファイルを更新する

`filename(for:)` は `<millis>-<id>.json` で、`asking` push では `id == requestId`。**`append` は今は upsert する**（既存ファイルがあればそれを残す）ので、同じ requestId から新しく 2 ファイルできることはもう無い。**それでもループは要る** — upsert 前に書かれた履歴がディスクに残っていて、そこには重複がある。片方だけ更新すると、もう片方が `decision == nil` のまま残って未回答の ask として描かれ続ける — しかも 1 件は見つかるので `entryNotFound` も throw されない。

**部分失敗も throw する。** 書けたものと書けなかったものが混ざったら `StoreError.partialUpdate(written:failed:)`。以前は正常終了していて、書けなかったコピーが `decision == nil` のまま未回答の ask として描かれ続けた — この関数自身の症状が、エラー無しで到達していた。ブロードキャストは throw の前に出すので、throw を無視する呼び出し側が以前より悪くなることは無い。

**UI に戻る型がある。** `onDecision` / `onAnswer` は `async throws`。`AskFormView` は失敗で `sent` を戻す（選択は残る、ボタンは「Send answer」に戻る）。成功では戻さない — フォームを消すのは記録された `decision` のほうで、先にボタンを解放すると答え済みのものをもう一度押せてしまう。**relay への POST 失敗は throw しない** — decision は `delivered: false` で記録され、それは履歴行が描ける状態であって、エラーにすると「ユーザーが何を選んだか」の記録ごと捨てることになる。

**upsert は「最初の到着が勝つ」で、上書きではない。** 上書きにすると、記録済みの `decision` が再配送で消えて、答えた ask が未回答に戻る — 重複ファイルが起こしていたのと同じ症状が、その修正自身の経路で復活する。再配送は同じ push なので更新するものが無い。例外は既存ファイルが decode できないときだけで、そのときは配送で書き直す。

ループは **per-file の `do/catch`**。1 件の decode 失敗で全体を落とすと、先に書いたものだけ更新されて broadcast がスキップされ、同じ症状が別経路で出る。`loadAll` も読めないエントリをログして続ける。

**重複配送の原因は特定できていない。** relay のスロットルリトライではない — `worker/src/apns.ts` が「429 は拒否であって、配送してから文句を言うわけではない」と明記している。ループの根拠は「`append` が重複排除しない」だけで足りる。

### `.xcodeproj` が古いと、ビルドは通るのに中身が違う

`.xcodeproj` は gitignore された生成物。**worktree を切っても、ブランチを移動しても、`project.yml` が変わっても、自動では追従しない。**

無い場合は素直に落ちる（`xcodebuild: error: 'CanopyMobile.xcodeproj' does not exist.`）。**古い場合が厄介で、exit 0 で成功する。** 2 通りの形で踏んだ。

- `Tests/` に置いた新しい `.swift` がターゲットに入らず、**緑のまま、テスト数も変わらない**。足したテストが 1 件も走っていないのに成功して見える
- アイコンを含む main に移った直後のビルドで、アプリ本体に**通知拡張の `Info.plist` が刺さった**。`GENERATE_INFOPLIST_FILE` が生むキーが丸ごと消え、アイコンも表示名も落ちる。`CompileAssetCatalog` は走るのに `Assets.car` が無い

後者の機構: xcodegen はターゲットの source path 配下を走査して `Info.plist` を見つけると `INFOPLIST_FILE` に自動設定する。`excludes:` はこの走査を止めない。`project.yml` の `INFOPLIST_FILE: ""` がその対策で、pbxproj が古いとそれが反映されていない。

**ブランチを切り替えたら `xcodegen generate`。** 生成できたかは pbxproj で見る。

```bash
grep -c "Assets.xcassets" CanopyMobile.xcodeproj/project.pbxproj   # 4。0 なら失敗
grep -n 'INFOPLIST_FILE = ""' CanopyMobile.xcodeproj/project.pbxproj
```

**ビルド結果はファイルの有無で判定しない。** 増分ビルドは古い成果物を消さないので、`AppIcon60x60@2x.png` があってもそれは前のビルドの残骸でありうる（実際にそれで「アイコンは入っている」と誤判定した）。`Info.plist` のキーを見る。

```bash
plutil -p <app>/Info.plist | grep -E "CFBundleIconName|CFBundleDisplayName|NSExtension"
# CFBundleIconName => AppIcon / CFBundleDisplayName => Canopy / NSExtension は出ない
```

疑わしいときは `-derivedDataPath` を新しいディレクトリにする。アイコン周りの罠は `docs/app-icon.md` にもある（`Contents.json` の `size` を落とすと actool が黙って何も出さない、など）。

**CI は捕まえない** — ワークフローが自分で `xcodegen generate` を走らせるので、CI では常に正しく見える。ローカルでだけ起きて、ローカルでだけ気づける。

**生成 `Info.plist` は足りないキーを黙って落とす。** `GENERATE_INFOPLIST_FILE: YES` は `INFOPLIST_KEY_*` で明示したものしか書かない。`UISupportedInterfaceOrientations` を宣言し忘れると、ローカルの archive は warning だけ出して成功し、**App Store のアップロードが最後まで進んでから** 90474 で弾かれる。輸出コンプライアンスの `ITSAppUsesNonExemptEncryption` も同じ形の穴。どちらも `project.yml` で入れてある — 詳細と実測は `docs/testflight.md`。

### 配送済みの通知は、配送時点のアイコンと名前のまま

**症状**: アプリのアイコンを直したのに、ロック画面の通知だけデフォルトアイコンのまま。ホーム画面は正しい。

**原因**: iOS は配送済みの通知を遡って描き直さない。修正前に届いた通知は、消すまで永久に古いアイコンで表示される。**キャッシュですらない。**

**切り分け**: Mac の通知ミラーリングで正しいアイコンが出るなら、データは iPhone のバンドルに正しく入っている。`xcrun devicectl device info apps` の表示名が正しければ LaunchServices も更新済み。その 2 つが揃っていて iOS のロック画面だけ古いなら、見ているのは古い通知そのもの。

**確認手順はこの順で。**

1. **ロック画面と通知センターの通知を全部消して、新しいのを 1 通出す。** 無料・非破壊で、これが一番あり得る
2. 端末の再起動（非破壊）
3. 削除 + 再インストール。**最後の手段** — `HistoryStore` は App Group を直に引くので、**通知履歴が全部消える**

1 を飛ばして 3 を 2 回やって履歴を飛ばした。

### アイコンを実機で検証するときの落とし穴

**ファイルの有無で判定しない**（上の `.xcodeproj` の節）。

`Contents.json` は **1024 の `universal` 1 枚が正**（`docs/app-icon.md`）。20/29/40/60pt を宣言して同じ 1024 PNG を指すと、actool は寸法不一致で**全レンディションを拒否し、アイコンが 1 枚も出なくなる**。警告は出るがビルドは成功する。iOS には Android の small icon に相当する通知専用アセットが無く、通知はホーム画面と同じアイコンを引くので、**カタログに足すものは無い**。

`strings` は Swift の文字列リテラルを拾わないことがある。シンボルを見るなら `nm`、デマングルは `swift demangle`。Xcode 16+ の Debug ビルドは実コードを `<App>.debug.dylib` に置き、メイン実行ファイルは 90KB 程度の launcher なので、**バイナリを検証するならそちらを見る**。

### 1 本の fallback が 5 本の代役をしていた

**症状**: `shortenWithLLM` の 5 つの失敗経路（非 200 / error envelope / 読めない content / strip して空 / catch とタイムアウト）が全部 `fallbackBanner` を返すのに、テストが 1 件も無かった。`/notify` 経由では書けもしない。

**原因**: そのルートの fetch スパイは**空の 200** を返す。`shortenWithLLM` はそれを JSON パース失敗として受け、catch に落ちて fallback を返す。だから **1 本の経路が 5 本分の代役をしていて、ステータス判定が壊れていても動いているのと同じ絵になる**。

**修正**: `llm.test.ts` で fetch をケースごとに差し替える。合成の env と stub された fetch — `apns.test.ts` と同じ理由で、`.dev.vars`（テストプールに読み込まれ、本物の鍵を持つ）に触らず Anthropic にも到達しない。

**テストの形が要点**: 非 200 と error envelope のケースは**読める content ブロックを載せる**。空ボディだと「content が読めない」分岐に落ちて同じ fallback に着くので、**判定を消してもテストが通る** — 別の行を pin していることになる。mutation で確かめる。

### `@MainActor` の型に純関数を足すと、テストから呼べない

`PushRegistrar` は delegate コールバックのために `@MainActor`。そこへ `static func` を足すと swift-testing から呼べず `call to main actor-isolated static method ... in a synchronous nonisolated context` で落ちる。`nonisolated` を付ける。純関数ならそれが正しい記述でもある。

`UNNotificationResponse` はシステム外で構築できないので、`didReceive` の分岐そのものはテストできない。**判定だけ純関数に出す** のが手（`missingTapKeys(in:)`、`NotificationHistoryItem.answerableForm` と同じ）。

### DO の全表スキャンが append パスに乗ると、1 日で無料枠が飛ぶ

**症状**: Cloudflare から「Durable Objects の 1 日 5,000,000 rows_read 無料枠を超えた」。DO を触るルートが全部 500 を返す（KV だけのルートは 200 のまま — これが切り分けになる）。

**原因**: `appendEvent` がイベント 1 件ごとに `trim()` を呼び、そこに `session_id NOT IN (SELECT ... FROM event GROUP BY session_id ...)` が記録用の SELECT と削除用の DELETE で 2 本あった。`EXPLAIN QUERY PLAN` で外が `SCAN event`、内が `SCAN event USING COVERING INDEX` — **1 文につき全表 2 周、2 本で 4 周**。上限以下で消すものがゼロでも毎回走る。セッション単位の trim にも同じ形が 2 本（800 行ほど）。

**実測の取り方**: `sql.exec()` が返すカーソルの `rowsRead` / `rowsWritten` が課金カウンタそのもの。`runInDurableObject(stub, (instance, state) => ...)` の `state.storage.sql.exec` を包めば本物の workerd で 1 操作あたりが取れる。**カーソルは汲み終わってからでないと数を報告しない**ので、包む側で `toArray()` して配列で返す。

**修正**: `session (session_id PRIMARY KEY, last_seq)` を足して、セッション上限の判定を 4,000 行の `event` ではなく 20 行の `session` の並べ替えでやる。per-session 側は `ORDER BY seq DESC LIMIT 1 OFFSET 200` で切る seq を直接引き、返らなければ抜ける。消した集合が `seq <= cutoff` ちょうどなので、eviction マークはその cutoff そのもの。

イベント 1 件 append あたりの rows_read（定常状態）:

| | 修正前 | 修正後 |
|---|---:|---:|
| 1 セッション / 200 行 | ≈1,614 | 210 |
| 5 セッション / 1,000 行 | ≈4,824 | 218 |
| 20 セッション / 4,000 行 | **≈16,853** | **248** |

内訳は `201 + 2×(session の行数) + 約 7`。**要点は 248 という数字ではなく、どの項も上限で抑えられていて `event` や `eviction` の大きさが 1 つも入っていないこと。** 修正前の数字は DO の履歴でぶれる（マーク表が空か上限かだけで 77 行）。2 つの列は fixture が違う（修正前は 2 cap、修正後は 3 cap）ので厳密な同条件比較ではない。

**インデックスは足さない（実測で判断）。** `eviction(through)` と `session(last_seq)` に張ると読み込みは 405→204、40→20 に減る。**が、DO は書き込み行が読み込み行より桁違いに高い**（無料枠で 1 日 10 万 write 対 500 万 read）。どちらも **append のたびに index 行の書き込みが 1 行増える**ので差し引きマイナス。read だけ見て索引を足すと悪化する。

### コストのテストは、fixture が埋めた上限のぶんしか主張しない

**この修正自身が同じ穴に 3 回落ちた。** どれも「測っていないものを測ったと書く」形。

1. **3 つめの上限を埋めていなかった。** fixture が `event` の 2 つ（20 セッション × 200 件）だけを埋め、`maxEvictionMarks` = 200 のマーク表が空。その状態で 249 行、実際に埋めると **651 行**。差の 402 行は `trimEvictionMarks` の 1 文 — 消すものがゼロなのに `eviction` を 2 周する、この PR が消したのと同じ形。天井は 500 だったので、**本番の定常状態はテストが落ちる値なのに緑だった**
2. **セッションを上限ちょうどで止めていた。** 上限 200 で止めるとそのセッションはまだ evict していないのでマークを持たず、次の 1 件が「唯一のマーク trim」を払う。定常状態を測るなら **上限 +1 件まで**入れる
3. **「1/5/20 セッションでフラット」は fixture の性質だった。** churn フェーズが `session` を上限まで埋めるので、そのあと何セッション動かしても 20 行のまま

**wake パスにも同じ天井が要る。** この修正は wake に仕事を載せた（ドリフト判定・修復スキャン・マーク上限の受け皿・修復後のセッション上限）のに、計器は append パスにしか無かった。ドリフト判定を `if (true)` にして 4,000 行のスキャンを毎 wake 走らせても全テスト緑。**hibernation した DO はイベント到着ごとに構築し直される**ので、低トラフィックでは wake と append がほぼ 1:1 で並んで課金される。天井は append と同じ桁に置く。実測 wake 221 行。

**backfill テストは 1 セッション 1 イベントだと `MAX` と `MIN` を区別できない。** 全部の集約が同じ値になるので `MIN(seq)` に変えても緑。どれか 1 セッションに 2 件目を足すと分かれる。

**`noteEviction` の `MAX(through, excluded.through)` はどのテストでも plain assignment と区別できない** — 呼び出し元が単調な値しか渡さないので raw SQL 無しでは到達不能。テストできないことは書いて残す。

### 索引のドリフトは「空か」ではなく「最新か」で判定する

`session` は後付けなので、動いている DO はイベントを持っていて索引を持っていない。**索引が空かどうかで判定すると、一度も索引を持ったことのない DO しか拾えない。** ロールバックや混在バージョンで旧バイナリが `event` だけ書くと、ずれが **3 つの形** で出る。どれもエラーは出ない。

1. 索引が知らないセッション → `trimSessions` から見えず `maxSessions` が効かない
2. `last_seq` が止まった既知セッション → 最古扱いされて先に落とされる
3. **イベントが全部消えているのに残っている索引行** → 幽霊が枠を 1 つ占めて、代わりに生きているセッションが落とされる

**判定は 2 クエリ。** `appendEvent` はイベント行と索引行を必ず一緒に書くので、平常時は `event` の `MAX(seq)` と `session` の `MAX(last_seq)` が一致する（最新セッションの最新イベントを消す経路は無く、索引行は全イベントと一緒にしか消えない）。索引を飛ばして書いた瞬間に壊れる。成立の前提は **「索引無しの書き込みの後に、構築を挟まずに索引付きの書き込みは来ない」** — `ensureSchema()` は constructor で走り、リクエストはその後だから。`appendEvent` 以外の書き込み経路を足すとこれは崩れる。

**`!==` ではなく「`event` が先行しているとき」。** 修復は `last_seq` を上げる方向にしか動かないので、索引が先に行っている状態を `!==` で拾うと直せないまま毎 wake スキャンを走らせ続ける吸収状態になる。今は到達経路が無いが、無いからこそ誰も気づかない。

**修復の代入は `excluded.last_seq`**（`MAX(...)` ではない）。他所でマークを前にしか動かさないのはコードが手持ちより良い情報を持っていないから。ここは持っている — 副問い合わせが `event` 側の `MAX(seq)` そのもので、それが `last_seq` の定義。3 つめの形は同じ枝で `DELETE FROM session WHERE session_id NOT IN (SELECT session_id FROM event)`。

**ゲートには wake 時の受け皿が要る。** 「新規 session_id の INSERT のときだけ trim」にすると、それ以外の理由で上限を超えた表が二度と縮まない（`maxEvictionMarks` をデプロイで下げたとき）。`ensureSchema()` から呼ぶ。`COUNT(*)` で数えてから（200 行）trim する（405 行）ので、普段は走らない。

**旧ガード `if (seeded === 0)` はコストではなくクラッシュのガードだった。** 中身が裸の `INSERT ... SELECT` なので、索引がある DO で走らせると `UNIQUE constraint failed` を投げる。場所が `blockConcurrencyWhile` の中なので **構築が失敗してその Mac の全ルートが毎 wake 落ちる**。コメントは「空なら scan はタダ」としか書いていなかった。**false 分岐にテストが 1 本も無かった** — backfill に到達するテストが全部 `rebuildSessionIndex()` 経由で、あれは先に `DELETE FROM session` するので true 分岐しか通らない。索引を消さずに `ensureSchema()` を呼び直すシーム（`rerunWakePath()`）が要る。

### `trimEvictionMarks` は `through` 順なので、生きているセッションのマークが先に消える（既存）

`through` は seq。**上限に張り付いた長寿セッションの `through` は自分の 200 件ぶん後ろを指す**ので、その間に evict された短いセッション 200 本に順位で負ける。負けると書いた直後のマークが同じ呼び出しの中で消え、`evictedThrough` が 0 に戻る — 実際に落ちたイベントについて「欠落なし」と申告する。

実測（S を上限に張り付かせ、S の 1 append につき新規セッション 5 本）: `marks=200 / S のマーク=無し / evictedThrough=0`。**`main` でも同じ値**なのでこの PR が入れたものではなく、`ORDER BY through DESC` そのものの性質。直すなら「`session` にまだ居るセッションを優先する」順序が要る。
### `cd X && ...` が失敗すると、後続の編集が丸ごと落ちる（しかもコミットは通る）

`cd worker && python3 - <<PY` の `cd` が失敗すると（cwd がすでに `worker/`）、`&&` の後ろの python が 1 行も走らない。別行の `npx vitest` は緑を返すので、「直した」というコミットだけが積まれる。ファイルを触るスクリプトは絶対パスで書き、置換には `assert old in s` を入れる。

### レビューのサブエージェントが共有ワーキングツリーを汚す

レビュー用のサブエージェントがリポジトリの中で実験して、後始末をしない。踏んだ形は 2 つある。ミューテーションの残骸が `machine.ts` に残る。未追跡の `zz-review-probe.test.ts` が vitest の glob に拾われる。さらに、リポジトリ直下に空の `.git` だけ入った `outer/` が残った（`/code-review` が「git リポジトリの中の workspace」を試した時刻と一致）。brief には「リポジトリ配下を変更するな、scratch で試して消せ」と書く。それでも commit の前と後始末の前に `git status` を見る。

### vitest が 1Password のロックで空振りする

`worker/.dev.vars` は 1Password の mount（FIFO）へのシンボリックリンク。1Password がロックされていると open でブロックし、vitest-pool-workers がタイムアウトして **exit 0 で "no tests"** を出す。緑に見える。テスト数の床（下記）がこれを捕まえる。

**新しい worktree には `.dev.vars` が無い。** gitignore されたシンボリックリンクなので、worktree を切っても付いてこない。本体と同じリンク先を張り直す（無いときの vitest の挙動は未確認）。

```bash
ln -s ~/.claude/1p-mounts/canopy-mobile.env worker/.dev.vars
```

### Mac で打ったプロンプトも `user` イベントになる（検証済み）

`publishSessionEvents` は `handleShimMessage(type: "webview_message")` = **CLI → webview 方向でしか呼ばれない**。webview で打った入力は逆方向なので、コードを読むだけだと「Mac 入力はイベントにならない」と読める。

**ならない、が正解ではない。** CLI は webview 発の user フレームを**エコーして返す**ので、その復路で `publishSessionEvents` が拾う。2026-09-07 に MBP を 2.28.0 に上げて実測：1 ターンで `{"user":1,"assistant":2,"tool":2}`、`user` の text は Mac のチャット欄に打った文字列そのもの。

webview→CLI 側に publish を張る必要は**無い**。`stampUser`（phone reply の id を echo に付け直す機構）が成立しているのも同じエコーが前提。

**ただし「打った文字列そのもの」は slash command では成り立たない。** CLI はモデルに渡す前に `/remember-session push` を展開するので、エコーで返るのは展開形のほう。

```
<command-message>remember-session</command-message>
<command-name>/remember-session</command-name>
<command-args>push</command-args>
```

電話はこれをそのまま描いて、"You" の下に XML が 4 行出た（実機で報告）。`SlashCommandText` が `/remember-session push` に戻し、`SlashCommandBlock` が等幅の箱で描く。同じコマンドを実機で打ち直して確認済み。`<command-args>` は任意（ローカルの transcript 5258 件中 3259 件）、`<command-name>` はスラッシュ付きが普通だが無い綴りもある。

**判定は全文一致で、`contains` は禁止。** Canopy が `ShimProcess.isRecapEcho` で先に踏んでいて、理由もそこに書いてある — 部分一致だとラッパーを**引用しただけ**のメッセージ（transcript の貼り付け、この機能のバグ報告、パーサ自身のレビュー）を壊す。

## 並行 PR と worktree

**stack した PR の base ブランチを消すと、上の PR は死ぬ。** `gh pr merge <n> --squash --delete-branch` は base を消し、GitHub はそれを向いていた PR を**自動で close する**。閉じた PR は base を変えられず（`Cannot change the base branch of a closed pull request`）、base が無いので開き直せもしない（`Could not open the pull request`）。**復旧は PR の作り直しだけ**で、番号が変わる。**stack がある間は `--delete-branch` を付けない。**

順番は「下をマージ → 上を `gh pr edit <n> --base main` → rebase → force-push」。

**スタック全体の rebase は `--update-refs`。** 中間ブランチの ref も一緒に動く。squash 済みのコミットは patch-id が一致するので `skipped previously applied commit` として勝手に落ちる。

```bash
git rebase origin/main --update-refs
```

**`## 検証で使える基準値` のテーブルは、並行 PR が必ずコンフリクトする。** Swift 行と worker 行が隣接しているので、テスト数を動かす PR が 2 本あれば必ずぶつかる。`ci.yml` の `EXPECTED_*` も同じ。**解決は足し算** — 両方入るなら 109 と 97 ではなく 111。1 本ずつマージして残りを rebase するのが結局いちばん速い。

**worktree 隔離セッションは `main` を動かせない。** `git fetch origin main:main` は `refusing to fetch into branch 'refs/heads/main' checked out at <本体>` で落ちる。checkout 中のブランチはその worktree からしか動かせないので、**本体の更新は `ExitWorktree` で抜けてから `git pull`**。隔離が解けるまで本体には触れない。**`gh pr merge` はリポジトリの外から `--repo Saqoosha/Canopy-Mobile` で呼ぶ** —— そうすると gh はリモートのマージとブランチ削除だけをして、ローカルの `main` をチェックアウトしようとしない。worktree の中から呼ぶと `fatal: 'main' is already used by worktree` を出す（マージ自体は成功しているが、その行だけ見ると失敗に見える）。成否は exit code ではなく `gh pr view --json state,mergedAt` で見る。本体のツリーに未コミットの変更があるときも同じで、リモートのマージは通るのに、ローカルの切り替えが `Please commit your changes or stash them before you switch branches.` で止まる。

**`--force-with-lease` は URL 直指定の push では効かない。** リモート追跡 ref を名前で解決できず `stale info` で拒否される。`--force-with-lease=<branch>:<sha>` と明示する。sha は記憶で書かない（`cannot parse expected object name` で落ちる）— `git rev-parse origin/<branch>` で取る。

## 検証で使える基準値

| | |
|---|---|
| Swift テスト | 392（CI の床に合わせた値） |
| worker テスト | 137（2026-09-11 実測） |
| `relay-event-probe.mjs` | 12 チェック全 PASS |
| DO の append 1 件 | 248 rows_read（3 つの上限すべて満杯、2026-09-11 実測）/ 210（生きているセッション 1 本） |
| DO の wake 1 回 | 221 rows_read（ドリフト無し、2026-09-11 実測）|

append と wake の数字は `machine.test.ts` の 2 本のコスト上限テストが 300 で pin している。手で測り直すときは **3 つの上限を全部埋める** — でないと 248 ではなく 249 が出て、しかもそれは嘘（上記「コストのテストは…」）。

床は `.github/workflows/ci.yml` の `EXPECTED_TESTS` / `EXPECTED_SWIFT_TESTS`。**exit code だけでは足りない** — 0 件走っても exit 0 になる経路が両方にある。

## 残タスク

- **カメラで撮った写真が、許可を出した直後の 1 回だけ添付されなかった**（3.7.4、2026-12-06）。2 回目は届き、その回の syslog には WebContent の終了もページの再読み込みも無かった。原因は未確認で、初回の許可ダイアログが関係しているという推測しかない。失敗したのは最初の 1 枚なので、あとからログを回しても拾えない。確かめるなら、設定でアプリのカメラ許可を外し、先に `pymobiledevice3 syslog live` を回してから最初の 1 枚を撮る
- **`trimEvictionMarks` の `through` 順（上記の節）。** 生きているセッションのマークが短命セッション 200 本に負けて消え、`evictedThrough` が 0 に戻る。`main` から続く既存の穴で、rows_read の修正では触っていない。直すなら `session` にまだ居るセッションを優先する順序
- **索引ドリフトの取りこぼし 1 件。** `MAX` 比較は「索引無しの書き込みが次の wake の時点でまだ最新」に依存する。`appendEvent` 以外の書き込み経路（bulk import、管理用の修復）を足すと成立しなくなり、安く厳密に検出する手は無い（`event` に居て `session` に居ないセッションを探すのはスキャン）
- **No folder のパスの複製は、古い Mac 向けにだけ残っている**（`docs/open-on-mac-create-folder.md`）。`noFolder` を返す Canopy が全 Mac に行き渡ったら、`RemoteFolder.noFolderPath(home:)` とホームを一覧する往復を消せる
- **ドリフト検出も修復もログを出さない。** 発火したかどうかを本番から知る手段が無い。`console.error` 1 行で足りるが、この PR の範囲外として見送った
