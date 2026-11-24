# Rails 8 の Solid Queue

Solid Queue は、**データベースをジョブキューとして使う** Active Job のバックエンドです。Rails 8 から `rails new` で標準採用されました。
Sidekiq や Resque と違って **Redis が要りません**。PostgreSQL / MySQL / SQLite のいずれでも動きます。

このアプリでは、サインアップ時の確認メール送信（`deliver_later`）を Solid Queue で非同期に処理しています。

- [1. Solid Queue とは](#1-solid-queue-とは)
- [2. このアプリでの構成](#2-このアプリでの構成)
- [3. セットアップ手順](#3-セットアップ手順)
- [4. 設定ファイル](#4-設定ファイル)
- [5. プロセス構成](#5-プロセス構成)
- [6. テーブル](#6-テーブル)
- [7. ジョブのライフサイクル](#7-ジョブのライフサイクル)
- [8. このアプリでの使い方](#8-このアプリでの使い方)
- [9. よく使う機能](#9-よく使う機能)
- [10. 運用上のポイント](#10-運用上のポイント)
- [11. 手を動かして確かめる](#11-手を動かして確かめる)
- [12. Sidekiq との比較](#12-sidekiq-との比較)

---

## 1. Solid Queue とは

Rails 8 は「**Redis なしで本番運用できる**」ことを方針に掲げ、これまで Redis が担っていた役割を DB に置き換える 3 つの gem を標準にしました。

| gem | 置き換える役割 | 以前の定番 |
|---|---|---|
| **Solid Queue** | バックグラウンドジョブ | Sidekiq + Redis |
| Solid Cache | `Rails.cache` | Redis / Memcached |
| Solid Cable | Action Cable の pub/sub | Redis |

Solid Queue の要点：

- ジョブは DB のテーブルに INSERT され、ワーカープロセスがポーリングで取り出して実行する
- 複数のワーカーが同じジョブを取らないよう、`SELECT ... FOR UPDATE SKIP LOCKED` で行ロックする
- Active Job のアダプターなので、**ジョブのコードは `ApplicationJob` を継承した普通の Active Job** のまま（Solid Queue 固有の書き方はほぼ不要）
- 予約実行・優先度・同時実行制限・定期実行（cron 相当）・失敗ジョブの保持まで標準で備える

このアプリで使っているバージョンは `solid_queue 1.7.2` です。

---

## 2. このアプリでの構成

```mermaid
flowchart LR
    B[ブラウザ] -->|POST /registration| W

    subgraph web コンテナ
        W[Rails / Puma]
    end

    subgraph db コンテナ - PostgreSQL
        P[(rails8_study_development<br/>users / sessions)]
        Q[(rails8_study_development_queue<br/>solid_queue_*)]
    end

    subgraph jobs コンテナ - bin/jobs
        S[Supervisor] --> D[Dispatcher]
        S --> K[Worker]
    end

    W -->|User を保存| P
    W -->|ジョブを INSERT| Q
    K -->|ジョブを取り出して実行| Q
    K -->|メール送信| L[letter_opener<br/>tmp/letter_opener]
```

- **web** と **jobs** は同じアプリのコードを使う別プロセス（別コンテナ）です。web はジョブを積むだけで、実行は jobs が行います。
- キュー用のテーブルは、アプリ本体とは**別のデータベース**（`rails8_study_development_queue`）に置いています。本番の設定に揃えたものです。

---

## 3. セットアップ手順

### `rails new` で済んでいること

Rails 8 の `rails new` は、次のことを自動で行います（`rails solid_queue:install` 相当）。

| 生成物 | 内容 |
|---|---|
| `Gemfile` の `gem "solid_queue"` | gem の追加 |
| `config/queue.yml` | ワーカー / ディスパッチャーの設定 |
| `config/recurring.yml` | 定期実行ジョブの設定 |
| `db/queue_schema.rb` | キュー用テーブルの定義 |
| `bin/jobs` | Solid Queue を起動するコマンド |
| `config/environments/production.rb` | `queue_adapter = :solid_queue` と接続先 DB の設定 |
| `config/database.yml` の `production.queue` | キュー用 DB の定義 |
| `config/puma.rb` の `plugin :solid_queue` | Puma 内で動かすためのプラグイン（後述） |

**ただし、初期状態で Solid Queue を使うのは production だけです。** development のアダプターは `:async`（Puma プロセス内のスレッドで実行。サーバーを止めるとジョブも消える）です。

### development でも Solid Queue を使う（このアプリで追加した設定）

1. `config/database.yml` の development を、production と同じく `primary` + `queue` の 2 DB 構成にする

   ```yaml
   development:
     primary:
       <<: *default
       database: rails8_study_development
     queue:
       <<: *default
       database: rails8_study_development_queue
       migrations_paths: db/queue_migrate
   ```

2. `config/environments/development.rb` でアダプターと接続先を指定する

   ```ruby
   config.active_job.queue_adapter = :solid_queue
   config.solid_queue.connects_to = { database: { writing: :queue } }
   ```

3. DB を作成する。`db:prepare` が `db/queue_schema.rb` を読んで `solid_queue_*` テーブルを作る

   ```sh
   docker compose run --rm web bin/rails db:prepare
   ```

4. ワーカーを起動する。このアプリでは `compose.yaml` の `jobs` サービスが `bin/jobs` を実行する

   ```yaml
   jobs:
     <<: *app
     command: bin/jobs
   ```

### 別の起動方法：Puma の中で動かす

`config/puma.rb` には次の行があります。

```ruby
plugin :solid_queue if ENV["SOLID_QUEUE_IN_PUMA"]
```

環境変数 `SOLID_QUEUE_IN_PUMA=1` を付けて Rails サーバーを起動すると、Puma が Solid Queue も一緒に起動します。サーバー 1 台の小さな構成なら、ジョブ用のプロセスを別に管理しなくて済みます。
このアプリでは、**web とジョブが別プロセスであることを見えるようにする**ため、あえて jobs コンテナに分けています。

---

## 4. 設定ファイル

### `config/queue.yml`

```yaml
default: &default
  dispatchers:
    - polling_interval: 1        # 1 秒ごとに予約ジョブをチェック
      batch_size: 500            # 1 回に処理する予約ジョブの最大件数
  workers:
    - queues: "*"                # すべてのキューを処理
      threads: 3                 # 1 プロセスあたり 3 スレッドで並列実行
      processes: <%= ENV.fetch("JOB_CONCURRENCY", 1) %>   # ワーカープロセス数
      polling_interval: 1        # 1 秒ごとに新しいジョブをチェック
```

キューごとにワーカーを分けることもできます。

```yaml
  workers:
    - queues: [ mailers, default ]   # 書いた順に優先して取り出す
      threads: 3
    - queues: low_priority
      threads: 1
```

### `config/recurring.yml`

定期実行（cron 相当）の設定です。初期状態では production にだけ 1 件定義されています。

```yaml
production:
  clear_solid_queue_finished_jobs:
    command: "SolidQueue::Job.clear_finished_in_batches(sleep_between_batches: 0.3)"
    schedule: every hour at minute 12
```

毎時 12 分に、完了済みジョブのレコードを削除する設定です（[10. 運用上のポイント](#10-運用上のポイント) を参照）。
`schedule` には `every hour` / `at 5am every day` のような自然な英語や、cron 形式が書けます。

---

## 5. プロセス構成

`bin/jobs` を起動すると、1 つの **Supervisor** が子プロセスを fork して管理します。jobs コンテナの中を見ると次のようになっています。

```
$ docker compose exec jobs ps -eo pid,ppid,args
  PID  PPID COMMAND
    1     0 solid-queue-fork-supervisor(1.7.2): supervising 11, 15
   11     1 solid-queue-dispatcher(1.7.2): dispatching every 1 seconds
   15     1 solid-queue-worker(1.7.2): waiting for jobs in *
```

| プロセス | 役割 |
|---|---|
| **Supervisor** | 子プロセスの起動・監視。子が落ちたら起動し直す |
| **Dispatcher** | 実行時刻が来た予約ジョブを「実行待ち」に移す。同時実行制限で待たされているジョブの解放も行う |
| **Worker** | 実行待ちのジョブを取り出して実行する（`threads` の数だけ並列） |
| Scheduler | `recurring.yml` の定期ジョブを、時刻になったら積む。**定期ジョブが無い環境では起動しない**（このアプリの development がそう） |

各プロセスは `solid_queue_processes` テーブルに自分を登録し、定期的にハートビート（`last_heartbeat_at`）を更新します。

```
 id |       kind       | pid | supervisor_id |     last_heartbeat_at
----+------------------+-----+---------------+----------------------------
  4 | Supervisor(fork) |   1 |               | 2026-11-24 02:15:25
  5 | Dispatcher       |  11 |             4 | 2026-11-24 02:15:15
  6 | Worker           |  15 |             4 | 2026-11-24 02:15:15
```

---

## 6. テーブル

`db/queue_schema.rb` で作られるテーブルは次のとおりです。中心は `solid_queue_jobs` で、**ジョブの状態ごとに `*_executions` テーブルが分かれている**のが特徴です。

### ジョブ本体

| テーブル | 役割 |
|---|---|
| `solid_queue_jobs` | すべてのジョブ。クラス名・引数・キュー名・優先度・`finished_at` など |

### 状態ごとのテーブル（`job_id` で `solid_queue_jobs` を参照）

| テーブル | 状態 | 誰が入れる / 出す |
|---|---|---|
| `solid_queue_scheduled_executions` | 予約中（`wait:` / `wait_until:` 付き） | 積んだとき入る → Dispatcher が時刻になったら ready へ移す |
| `solid_queue_ready_executions` | **実行待ち** | 積んだとき入る → Worker が取り出す |
| `solid_queue_claimed_executions` | 実行中 | Worker が取り出したとき入る → 実行が終わったら消える |
| `solid_queue_failed_executions` | 失敗 | 例外で終わったとき入る（エラー内容とバックトレース付き） |
| `solid_queue_blocked_executions` | 同時実行制限で待機中 | `limits_concurrency` の上限に達したとき入る |

### その他

| テーブル | 役割 |
|---|---|
| `solid_queue_processes` | 動いている Supervisor / Dispatcher / Worker とハートビート |
| `solid_queue_pauses` | 一時停止中のキュー |
| `solid_queue_semaphores` | 同時実行制限のカウンター |
| `solid_queue_recurring_tasks` | `recurring.yml` から読み込んだ定期タスクの定義 |
| `solid_queue_recurring_executions` | 定期タスクの実行記録（同じ時刻に二重に積まないため） |
| `solid_queue_batches` / `solid_queue_batch_executions` | 複数ジョブをまとめて扱うバッチ機能用 |

状態ごとにテーブルを分けているのは、Worker が「実行待ちのジョブを探す」クエリを、**小さな `ready_executions` テーブルだけ**で済ませるためです。完了済みのジョブが何百万件溜まっても、取り出しの速度に影響しません。

---

## 7. ジョブのライフサイクル

### 通常のジョブ（すぐ実行）

```mermaid
sequenceDiagram
    participant W as web (Rails)
    participant Q as queue DB
    participant K as Worker

    W->>Q: INSERT solid_queue_jobs
    W->>Q: INSERT solid_queue_ready_executions
    loop 1 秒ごと (polling_interval)
        K->>Q: SELECT ... FROM ready_executions<br/>ORDER BY priority, job_id<br/>FOR UPDATE SKIP LOCKED
    end
    K->>Q: DELETE ready_executions / INSERT claimed_executions
    K->>K: ジョブを実行 (perform)
    alt 成功
        K->>Q: DELETE claimed_executions<br/>UPDATE jobs SET finished_at
    else 例外
        K->>Q: DELETE claimed_executions<br/>INSERT failed_executions
    end
```

実際にサインアップしたときの web 側のログです。ユーザーの保存とは**別のトランザクション**で、2 つのテーブルに INSERT しています（キューが別 DB なので）。

```
User Create  INSERT INTO "users" ...
TRANSACTION  COMMIT
[ActiveJob]  TRANSACTION  BEGIN
[ActiveJob]  SolidQueue::Job Create             INSERT INTO "solid_queue_jobs" ...
[ActiveJob]  SolidQueue::ReadyExecution Create  INSERT INTO "solid_queue_ready_executions" ...
[ActiveJob]  TRANSACTION  COMMIT
[ActiveJob] Enqueued ActionMailer::MailDeliveryJob (Job ID: 4ba1e75f-...) to SolidQueue(default)
```

`solid_queue_jobs.arguments` には、Active Job がシリアライズした JSON が入ります。

```json
{
  "job_class": "ActionMailer::MailDeliveryJob",
  "queue_name": "default",
  "arguments": [
    "UserMailer", "email_confirmation", "deliver_now",
    { "args": [ { "_aj_globalid": "gid://rails8-study/User/2" } ] }
  ],
  "executions": 0,
  "enqueued_at": "2026-11-24T01:25:59.672341887Z"
}
```

`User` オブジェクトそのものではなく **GlobalID（`gid://rails8-study/User/2`）** が保存されている点に注目してください。ジョブの実行時に `User.find(2)` で読み直すので、積んだ後にユーザー情報が変わっても最新の状態で処理されます。逆に、実行前にレコードが削除されると `ActiveJob::DeserializationError` になります。

### 予約ジョブ（`wait:` 付き）

```ruby
UserMailer.email_confirmation(user).deliver_later(wait: 10.minutes)
```

`ready_executions` ではなく `scheduled_executions` に入り、10 分後に Dispatcher が `ready_executions` へ移します。そこから先は通常のジョブと同じです。

### 失敗したジョブ

`perform` で例外が起きると、`failed_executions` にエラー内容付きで残ります（`retry_on` を設定していれば、まず再試行されます）。

```ruby
# Rails コンソールから再実行 / 破棄
SolidQueue::FailedExecution.last.retry        # ready_executions に戻して再実行
SolidQueue::FailedExecution.last.job.discard  # ジョブごと破棄
```

---

## 8. このアプリでの使い方

### メールの非同期送信

```ruby
# app/controllers/registrations_controller.rb
UserMailer.email_confirmation(@user).deliver_later
```

`deliver_later` は、Action Mailer 組み込みのジョブ `ActionMailer::MailDeliveryJob` を `default` キューに積みます。**ジョブクラスを自分で書かなくても**、メーラーを呼ぶだけで Solid Queue に乗ります。認証ジェネレーターが作ったパスワードリセットメール（`PasswordsMailer.reset(user).deliver_later`）も同じ仕組みです。

### 自分でジョブを書く場合

```sh
docker compose run --rm web bin/rails generate job cleanup_sessions
```

```ruby
# app/jobs/cleanup_sessions_job.rb
class CleanupSessionsJob < ApplicationJob
  queue_as :default

  def perform(older_than: 30.days)
    Session.where(updated_at: ...older_than.ago).delete_all
  end
end
```

```ruby
CleanupSessionsJob.perform_later                       # すぐ実行
CleanupSessionsJob.set(wait: 1.hour).perform_later     # 1 時間後
CleanupSessionsJob.perform_now                         # キューを通さず同期実行
```

---

## 9. よく使う機能

### キューと優先度

```ruby
class ReportJob < ApplicationJob
  queue_as :low_priority
  queue_with_priority 10      # 数字が小さいほど優先（0 が最優先）
end
```

### 再試行と破棄（Active Job の機能）

```ruby
class ExternalApiJob < ApplicationJob
  retry_on Net::OpenTimeout, wait: :polynomially_longer, attempts: 5   # 待ち時間を延ばしながら最大 5 回
  discard_on ActiveJob::DeserializationError                            # 対象レコードが消えていたら捨てる
end
```

再試行は「`wait` 付きで積み直す」ことで実現されるので、Solid Queue では `scheduled_executions` を経由します。

### 同時実行制限（Solid Queue の機能）

```ruby
class SyncAccountJob < ApplicationJob
  limits_concurrency to: 1, key: ->(account) { account }, duration: 5.minutes

  def perform(account)
    # 同じ account に対しては同時に 1 つしか実行されない
  end
end
```

上限を超えたジョブは `blocked_executions` で待機し、前のジョブが終わると解放されます（`semaphores` テーブルで管理）。

### 定期実行

```yaml
# config/recurring.yml
development:
  cleanup_sessions:
    class: CleanupSessionsJob
    schedule: every day at 4am
```

定義を追加すると、`bin/jobs` が Scheduler プロセスも起動するようになります。

---

## 10. 運用上のポイント

### 完了済みジョブは自動では消えない

`preserve_finished_jobs` のデフォルトは `true` で、完了したジョブも `finished_at` を入れて `solid_queue_jobs` に残ります（実績の確認やデバッグに使える）。
削除するのは `SolidQueue::Job.clear_finished_in_batches` で、`clear_finished_jobs_after`（デフォルト 1 日）より古いものが対象です。

- production：`recurring.yml` の `clear_solid_queue_finished_jobs` が毎時実行するので溜まらない
- **development：定期実行の設定が無いので、溜まり続ける**（学習用なら問題なし）

### プロセスが落ちても、ジョブは失われない

ジョブはすべて DB にあるので、jobs コンテナを止めたり再起動したりしても、積まれたジョブは残ります。
実行中のジョブがどうなるかは、止まり方で変わります。

| 止まり方 | 実行中（`claimed_executions`）のジョブ |
|---|---|
| 正常終了（`docker compose stop jobs` など） | `shutdown_timeout`（デフォルト 5 秒）待っても終わらなければ、`ready_executions` に戻される（他のワーカーが再実行する） |
| 異常終了（強制 kill、サーバーダウンなど） | ハートビートが `process_alive_threshold`（デフォルト 5 分）途絶えると死んだとみなされ、`failed_executions` に移される（`ProcessPrunedError`） |

### キューを別 DB にする理由とトレードオフ

| | 別 DB（このアプリ / Rails 8 の標準） | アプリと同じ DB |
|---|---|---|
| 負荷の分離 | ポーリングやジョブの INSERT がアプリ本体の DB に影響しない | 同じ DB に負荷が乗る |
| 将来の分離 | キュー用 DB だけ別サーバーに移せる | 移すには分割が必要 |
| トランザクション | アプリのデータとジョブの INSERT は**別のトランザクション** | 同じトランザクションに入れられる |
| 構成 | DB が 1 つ増える | シンプル |

### 管理画面

`mission_control-jobs` gem を入れると、`/jobs` などにキュー・失敗ジョブ・ワーカーをブラウザで確認できる管理画面を追加できます（失敗ジョブの再実行もできる）。このアプリには未導入です。

---

## 11. 手を動かして確かめる

pgAdmin（`127.0.0.1:5432`、DB は `rails8_study_development_queue`）か、次のコマンドで SQL を実行します。

```sh
docker compose exec db psql -U postgres -d rails8_study_development_queue
```

### ① ワーカーを止めて、ジョブが溜まるのを見る

```sh
docker compose stop jobs
```

http://localhost:3000/registration/new でサインアップしてから：

```sql
SELECT j.id, j.class_name, j.finished_at, r.id AS ready_id
FROM solid_queue_jobs j LEFT JOIN solid_queue_ready_executions r ON r.job_id = j.id
ORDER BY j.id DESC LIMIT 5;
-- ready_id が入っていて finished_at が NULL → 実行待ちで止まっている
```

`/letter_opener` を見ても、まだメールは届いていません。

### ② ワーカーを起動して、処理されるのを見る

```sh
docker compose start jobs
```

数秒後に同じ SQL を実行すると、`ready_id` が NULL になり `finished_at` に時刻が入ります。`/letter_opener` にメールが届きます。

### ③ プロセスとハートビートを見る

```sql
SELECT kind, pid, last_heartbeat_at FROM solid_queue_processes ORDER BY id;
```

`docker compose stop jobs` すると行が消え、`start` すると新しい行が登録されます。

### ④ 予約ジョブを見る

```sh
docker compose run --rm web bin/rails runner \
  'UserMailer.email_confirmation(User.first).deliver_later(wait: 2.minutes)'
```

```sql
SELECT job_id, scheduled_at FROM solid_queue_scheduled_executions;
-- 2 分後に消えて、メールが届く
```

---

## 12. Sidekiq との比較

| | Solid Queue | Sidekiq |
|---|---|---|
| ストレージ | アプリと同じ種類の DB | Redis |
| 追加インフラ | 不要 | Redis サーバー |
| 取り出し方式 | ポーリング（`FOR UPDATE SKIP LOCKED`） | Redis のブロッキング操作（ほぼ即時） |
| スループット | 多くのアプリで十分。極端に大量なジョブでは DB 負荷に注意 | 非常に高い |
| ジョブの中身を見る | SQL でそのまま見られる | Redis のコマンドか Web UI |
| 予約 / 定期 / 同時実行制限 | 標準で使える | 一部は有料版（Pro / Enterprise）や別 gem |
| ジョブの書き方 | Active Job | Active Job、または Sidekiq 独自の API |
| Rails 8 の標準 | ✅ | — |

ジョブを Active Job で書いていれば、**アダプターの設定を変えるだけで Sidekiq との切り替えが可能**です。まず Solid Queue で始めて、規模が大きくなってから必要に応じて検討する、という進め方ができます。
