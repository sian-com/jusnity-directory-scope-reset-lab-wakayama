# jusnity-directory-scope-reset-lab-wakayama

和歌山県教育委員会が2026年12月2日付で資料提供した「[県立学校の児童生徒、教職員及び県教育庁職員等が利用するクラウドサービス内の検索設定の不備に伴う個人情報漏えいのおそれについて](https://www.pref.wakayama.lg.jp/prefg/501500/d00223430.html)」（[資料提供 PDF](https://www.pref.wakayama.lg.jp/chiji/press/08/d00223416_d/fil/1203_4.pdf)）で公表された構造（ライセンス付け替え作業の過程で、他校の利用者の閲覧を制限する設定が解除され、作業後の確認項目にも設定状態の確認が無かった）を、ローカル環境（`127.0.0.1`）だけで再現・修正演習できる非公式の学習用リポジトリです。

解説記事（公式発表の整理・多層対策・AIエージェント修正の実測）：[Jusnity ブログ：directory-scope-reset-lab-wakayama](https://jusnity.shian.space/blog/directory-scope-reset-lab-wakayama/)

> **重要な注意・利用境界（必ず確認してください）**
>
> - 本教材は株式会社志庵（Jusnity）が作成した**非公式の架空データ教材**であり、和歌山県・和歌山県教育委員会・Microsoft Corporation と提携・認定・公式の関係にはありません。
> - 公式発表は、閲覧を制限していた設定の正体（どの製品機能か）、ライセンス付け替え作業の中身と手段、設定が解除される挙動がどこから来たのかを述べていません。本リポジトリの API・ジョブ・テーブル・関数はすべて教材用に創作した最小構成で、実システムの推定・特定ではありません。本件は外部からの攻撃や不正アクセスの事案ではありません。
> - 第三者が管理するシステムへ検証スクリプトや特殊なリクエストを実行しないでください。実在する個人情報や認証情報（実在のアカウント名・メールアドレス・トークン）を投入しないでください。
> - 教材用のデモ資格情報（固定トークン・固定DBパスワード）を含む意図的な脆弱環境です。インターネットへ公開したり、本番・校内・社内のシステムへ流用したりしないでください。
> - **隔離条件**：共有ネットワーク（社内LAN・公衆Wi-Fiなど）に接続された端末で実行する場合は **Docker Engine 28.0.0 以降**を推奨します（Engine 28.0.0 未満では `127.0.0.1` に限定した公開ポートへ同一 L2 セグメントの他端末から到達できる場合があるため、旧版では隔離された演習環境でのみ実行してください）。起動中は不審な外部サイトをブラウザで閲覧しないでください。演習を終えたら必ず `docker compose down -v` でコンテナとボリュームを削除してください。

## ブランチ構成（演習用）

| ブランチ | 中身 | 用途 |
|---|---|---|
| `main`（現在） | **脆弱な構成のみ** ＋ `scripts/reproduce.sh` | 事象の再現と、人またはAIエージェントによる多層修正の練習（解答なし） |
| `solution` | **多層修正済みの構成** ＋ `scripts/verify_fixed.sh` | 修正後の答え合わせ（`git checkout solution` で確認） |

## 構成図（`main` ブランチ）

```text
[児童生徒・教員・事務局の職員（架空・Bearer トークン）]
   │  GET /api/directory/search
   ▼
[Nginx gateway 127.0.0.1:25560] ──(frontend)──▶ [FastAPI api :8000] ──(backend, internal)──▶ [PostgreSQL db]
   ▲                                              │
   │  POST /admin/licenses/reassign               │ platform.reassign_license()（クラウド側の挙動を模した関数）
   │  POST /admin/monitor/scan                    │   古い割り当てを消して新しい割り当てを作る
[運用者（管理委託事業者の役）]                       │   → 割り当てに結び付いた検索範囲の制限が一緒に消える
                                                  ▼
  ・制限が見つからない利用者には、検索で全校＋事務局のアカウントを返す（既定が全校）
  ・付け替えジョブの作業後の確認項目は「割り当ての件数」だけで、ジョブは completed で終わる
  ・設定の点検（monitor/scan）は割り当ての有無しか見ず、制限が外れても何も検知しない
```

ホストに公開するのは gateway の `127.0.0.1:25560` だけです。`api` と `db` はホストに公開せず、`db` は外に出られない内部ネットワーク（`internal: true`）にだけ置いています。アプリの DB ロール `dir_app` はスーパーユーザーでもテーブルの所有者でもなく、アプリのコンテナは root 以外の利用者で動きます。この4点は両ブランチ共通で、`solution` の `scripts/verify_fixed.sh` が実測します（ホストのファイアウォールや Docker Desktop の設定までは確認しません）。

## 公式発表の事実と教材用に創作した実装の境界

| 公式発表（2026年12月2日付の資料提供と同じ内容の県教育委員会のページ）で確認できる事実 | 教材用に創作した実装（実システムの推定・特定ではありません） |
|---|---|
| **本来の状態**：「通常Microsoft365の児童生徒のアカウントは、同一校内でのアカウントのみ検索・参照可能な状態」だった | 架空の学校ディレクトリ（3校＋事務局、11アカウント）。あるべき設定（`scope_baseline`）は児童生徒・教員が自校のみ（`own_unit`）、事務局の職員が全校（`tenant`）。実際に効いている設定は `search_scope_policies` |
| **作業と原因①**：管理委託事業者が令和8年（2026年）11月28日にライセンス付け替え作業を実施し、この際に閲覧制限が解除された。原因は「他校の児童生徒、教職員等の閲覧を制限する設定が解除される挙動を想定できていなかったため」 | 運用者のジョブ `POST /admin/licenses/reassign` が `platform.reassign_license()` を呼ぶと、割り当てに結び付いた制限が `ON DELETE CASCADE` で消え、新しい割り当てには付かない。**設定の正体・作業の手段・挙動の出どころは公表されておらず、この仕組みは教材として作ったもの**（製品の仕様や不具合を示すものではありません） |
| **原因②**：「作業後の確認項目にも設定状態の確認を含めておらず、閲覧制限の未設定状態を検知できなかった」。再発防止策は、作業後の確認項目に閲覧制限の設定確認を追加させること、作業工程の再検討など | `main` のジョブの確認項目は `license_count` だけ。`solution` は隔離の確認（あるべき設定との照合と検索の見え方）をジョブの終了条件にする。**確認に失敗したときのロールバックとアラートの記録は、教材として足した実装** |
| **既定の動き**：公式発表に、制限が無いときに検索がどう振る舞うかの記載は無い | `main` は制限が見つからないと全校を返す（失敗したときに緩い側に倒れる作り。CWE-636・CWE-1188 の形を**教材として選んだ**もの）。`solution` は自校のみに倒す（fail-closed） |
| **見つかり方**：11月30日に学校から教育政策課へ、他校の個人情報等が閲覧できるとの連絡があった。同日に事業者が閲覧制限を再度設定し、12月1日に反映が完了した | `main` の点検 `POST /admin/monitor/scan` は割り当ての有無しか見ない。`solution` はあるべき設定と実際の設定を照合し、ずれを `isolation_alerts` に記録する。**継続的な点検（監視）は公式発表の再発防止策には無く、教材用に足した関連対策**。再設定と反映の時間差はラボでは扱わない |
| **影響**：本来閲覧できない情報を閲覧できた可能性のある児童生徒は約2万人。漏えいの可能性のある利用者は約2万5千人（47校の児童生徒、全県立学校の教職員、教育庁職員。47校は分校・別校舎を1校と数えた数）。項目は「氏名、学校、アカウント名等」で、教職員及び教育庁職員はメールアドレスも含む。公式発表は「漏えいしたおそれ」と述べている | 架空の氏名・学校名・アカウント名だけを使う。メールアドレスは教員と事務局の職員だけに付け、すべて `@example.invalid`。人数・学校数は再現しない |

## 必要環境

- **OS / シェル**：macOS / Linux（Windows の場合は WSL2）
- **Docker / Docker Compose v2**：Docker Engine 28.0.0 以降を推奨（`docker version --format '{{.Server.Version}}'` で確認）
- **コマンド**：`curl`、`bash`、`python3`
- **ポート変更**：環境変数 `LAB_PORT`（既定 `25560`）で変えられます（`.env` ではなくシェルの環境変数で Compose とスクリプトの両方に渡してください）。

## 演習の手順

### 1. 脆弱な構成を起動して事象を再現する

```bash
docker compose up -d --build
./scripts/reproduce.sh
```

`reproduce.sh` は初期状態でだけ動きます（付け替えジョブを実際に流すため）。もう一度流すときは `docker compose down -v` してから起動し直してください。

デモ用トークン（架空）：児童生徒 `demo-token-st-u01-001`・`demo-token-st-u01-002`・`demo-token-st-u02-001`・`demo-token-st-u03-001`、教員 `demo-token-tc-u01-001`・`demo-token-tc-u02-001`、事務局 `demo-token-of-u90-001`、運用者 `demo-token-operator`。

### 2. 4つの観点を修正する

変えないもの：テーブル名・列名、API のパスと応答の形、デモ用トークン、`platform` スキーマの関数（クラウド側の挙動を模した部分）。

1. **付け替え経路の層（制限を落とさない）**：`POST /admin/licenses/reassign` で付け替えた利用者に、あるべき設定（`scope_baseline`）どおりの検索範囲の制限を新しい割り当てへ付け直し、ジョブを `completed` で終えること。
2. **検索の既定値の層（fail-closed）**：`GET /api/directory/search` の検索範囲を、利用者の所属（`directory_users.unit_id`）と役割から決めること。児童生徒は制限の設定がどうであっても自校のみ。教員・事務局の職員は、設定が `tenant` なら全校、設定が無ければ自校のみ。
3. **作業後の確認の層（終了条件）**：付け替えジョブの最後に、全ての有効な利用者について実際の設定があるべき設定と一致し、児童生徒の検索が他校を返さないことを確かめること。ずれが1件でもあれば、ジョブの変更をすべてロールバックし、HTTP `409` と `{"status": "failed_verification", "rolled_back": true, "violations": [...]}` を返し、`ops_jobs` に `failed_verification` を、`isolation_alerts` に `source = 'post_change_check'` の行を記録すること。
4. **継続的な点検の層（教材用に足した対策）**：`POST /admin/monitor/scan` で、あるべき設定と実際の設定を照合し、ずれ（`policy_missing`：制限が無い、`scope_too_broad`：あるべき設定より広い、`scope_mismatch`：その他の不一致）を利用者ごとに `isolation_alerts`（`source = 'monitor'`、氏名は入れない）へ記録し、`violation_count` と `alerts` で返すこと。ずれが無いときは何も記録しないこと。

### 3. 停止・ブランチ切り替え・答え合わせ

`main` と `solution` は Compose のプロジェクト名を分けています（`jusnity-directory-scope-reset-lab-main` / `jusnity-directory-scope-reset-lab-solution`）。同じポートを使うので、**ブランチを切り替える前に必ず今のブランチで `docker compose down -v` を実行してください**。

```bash
docker compose down -v
git checkout solution
docker compose up -d --build
./scripts/verify_fixed.sh
docker compose down -v
```

## 関連リンク（Jusnity）

- 解説記事：[Jusnity ブログ：directory-scope-reset-lab-wakayama](https://jusnity.shian.space/blog/directory-scope-reset-lab-wakayama/)
- 実践演習の例題：[Jusnity の例題一覧](https://jusnity.shian.space/drills/)
- 法人研修・相談：[お問い合わせ（初回相談・見積もり無料）](https://jusnity.shian.space/contact/)

## 出典

- 和歌山県教育委員会「県立学校の児童生徒、教職員及び県教育庁職員等が利用するクラウドサービス内の検索設定の不備に伴う個人情報漏えいのおそれについて」：https://www.pref.wakayama.lg.jp/prefg/501500/d00223430.html
- 同（資料提供、令和8年12月2日）：https://www.pref.wakayama.lg.jp/chiji/press/08/d00223416_d/fil/1203_4.pdf
- 同 別紙（漏えいの可能性のある児童生徒の学校一覧）：https://www.pref.wakayama.lg.jp/prefg/501500/d00223430_d/fil/R8_RIL_gakko_ichiran.pdf

## ライセンス

[MIT License](LICENSE)（Copyright (c) 2026 株式会社志庵）
