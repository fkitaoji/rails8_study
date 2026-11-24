# Rails 8 の認証ジェネレーター

Rails 8 から `bin/rails generate authentication` という認証ジェネレーターが標準で入りました。
Devise のような gem を入れなくても、**メールアドレス + パスワードでのログイン**に必要なモデル・コントローラー・ビューを一式生成してくれます。

生成されるのは「ライブラリ」ではなく**普通のアプリケーションコード**です。中身を読んで自由に書き換えられるのが Devise との一番の違いです。

- [1. 何が生成されて、何が生成されないか](#1-何が生成されて何が生成されないか)
- [2. セットアップ手順](#2-セットアップ手順)
- [3. 生成されるテーブル](#3-生成されるテーブル)
- [4. 認証方式（仕組み）](#4-認証方式仕組み)
- [5. エンドポイント一覧](#5-エンドポイント一覧)
- [6. サインイン / サインアウト](#6-サインイン--サインアウト)
- [7. サインアップ（自前で追加）](#7-サインアップ自前で追加)
- [8. パスワードリセット](#8-パスワードリセット)
- [9. コントローラーでの使い方](#9-コントローラーでの使い方)
- [10. テスト](#10-テスト)

---

## 1. 何が生成されて、何が生成されないか

| 機能 | ジェネレーター | このアプリ |
|---|---|---|
| サインイン / サインアウト | ✅ 生成される | そのまま利用 |
| パスワードリセット（メール送信） | ✅ 生成される | そのまま利用 |
| ログイン必須化（全コントローラー） | ✅ 生成される | そのまま利用 |
| ログイン試行のレート制限 | ✅ 生成される | そのまま利用 |
| **サインアップ（新規登録）** | ❌ 生成されない | 自前で追加 |
| **メールアドレス確認** | ❌ 生成されない | 自前で追加 |
| Remember me / 2要素認証 / OAuth など | ❌ 生成されない | なし |

> サインアップが含まれないのは意図的な設計です。登録フローはアプリごとに要件（招待制、確認メール、利用規約の同意など）が大きく異なるため、自分で書く前提になっています。

---

## 2. セットアップ手順

このプロジェクトでは全コマンドを docker compose 経由で実行します。

```sh
# 1. ジェネレーターを実行
docker compose run --rm web bin/rails generate authentication

# 2. マイグレーションを実行（users / sessions テーブルが作られる）
docker compose run --rm web bin/rails db:migrate
```

ジェネレーターは内部で次のことを行います。

- `Gemfile` の `bcrypt` のコメントアウトを外して `bundle install`（`has_secure_password` に必要）
- マイグレーション 2 本を生成（`create_users`, `create_sessions`）
- 下記ファイルを生成し、`ApplicationController` に `include Authentication` を追加
- `config/routes.rb` に `resource :session` と `resources :passwords, param: :token` を追加

### 生成されるファイル

| ファイル | 役割 |
|---|---|
| `app/models/user.rb` | ユーザー。`has_secure_password` でパスワードを管理 |
| `app/models/session.rb` | ログインセッション（1ログイン = 1レコード） |
| `app/models/current.rb` | リクエスト中の「現在のセッション / ユーザー」を保持 |
| `app/controllers/concerns/authentication.rb` | **認証の中核**。ログイン必須化・Cookie 管理 |
| `app/controllers/sessions_controller.rb` | サインイン / サインアウト |
| `app/controllers/passwords_controller.rb` | パスワードリセット |
| `app/mailers/passwords_mailer.rb` + ビュー | パスワードリセットメール |
| `app/views/sessions/new.html.erb` | ログイン画面 |
| `app/views/passwords/{new,edit}.html.erb` | リセット申請 / 新パスワード入力画面 |
| `app/channels/application_cable/connection.rb` | Action Cable（WebSocket）でも同じ Cookie で認証 |
| `test/test_helpers/session_test_helper.rb` | テスト用の `sign_in_as` / `sign_out` |
| `test/controllers/{sessions,passwords}_controller_test.rb` | 生成コードのテスト |

---

## 3. 生成されるテーブル

```mermaid
erDiagram
    users ||--o{ sessions : "has_many"
    users {
        bigint id PK
        string email_address "NOT NULL, UNIQUE"
        string password_digest "NOT NULL (bcrypt ハッシュ)"
        datetime confirmed_at "このアプリで追加"
        datetime created_at
        datetime updated_at
    }
    sessions {
        bigint id PK
        bigint user_id FK "NOT NULL"
        string ip_address
        string user_agent
        datetime created_at
        datetime updated_at
    }
```

### `users`

| カラム | 型 | 説明 |
|---|---|---|
| `email_address` | string, NOT NULL, unique index | ログイン ID。モデルで `strip.downcase` に正規化される |
| `password_digest` | string, NOT NULL | bcrypt でハッシュ化したパスワード。平文は保存しない |
| `confirmed_at` | datetime | **このアプリで追加**。メール確認した日時（未確認なら NULL） |

> カラム名が `email` ではなく `email_address` なのは Rails 8 ジェネレーターの流儀です。

### `sessions`

| カラム | 型 | 説明 |
|---|---|---|
| `user_id` | bigint, NOT NULL, FK | 誰のセッションか |
| `ip_address` | string | ログイン時の IP |
| `user_agent` | string | ログイン時のブラウザ |

**ログインするたびに 1 行増え、ログアウトすると 1 行消えます。** 複数のブラウザ・端末でログインしていればその数だけ行があります。
「ログイン中の端末一覧」や「他の端末をすべてログアウト」も、このテーブルを操作するだけで実装できます。

---

## 4. 認証方式（仕組み）

**DB に保存したセッション + 署名付き Cookie** による方式です。JWT のようなトークン方式ではありません。

```mermaid
sequenceDiagram
    participant B as ブラウザ
    participant R as Rails
    participant DB as DB

    Note over B,DB: サインイン
    B->>R: POST /session (email, password)
    R->>DB: users を検索し bcrypt でパスワード照合
    R->>DB: sessions に INSERT (id=42)
    R-->>B: Set-Cookie: session_id=署名付き(42)

    Note over B,DB: 以降のリクエスト
    B->>R: GET / (Cookie: session_id)
    R->>R: 署名を検証して 42 を取り出す
    R->>DB: Session.find_by(id: 42)
    R-->>B: 見つかればページを表示 / なければログイン画面へ
```

ポイントは 3 つです。

1. **パスワードは `has_secure_password` + bcrypt**
   `User.authenticate_by(email_address:, password:)` で照合します。`authenticate_by` はユーザーが存在しない場合も同じだけ時間をかけるので、レスポンス時間から「そのメールアドレスが登録済みか」を推測されにくくなっています。

2. **Cookie には sessions テーブルの id だけを入れる**
   `cookies.signed.permanent[:session_id]` で保存します。
   - `signed`：改ざん防止の署名付き（`secret_key_base` で署名）。id を書き換えると検証に失敗する
   - `permanent`：有効期限 20 年（ブラウザを閉じても消えない）
   - `httponly: true`：JavaScript から読めない（XSS 対策）
   - `same_site: :lax`：他サイトからの POST には付かない（CSRF 対策）

3. **ログアウト = DB の行を消す**
   Cookie が残っていても、対応する `sessions` の行がなければログイン扱いになりません。サーバー側で確実にセッションを無効化できます（パスワード変更時に `user.sessions.destroy_all` しているのもこのため）。

### `Current` で「今のユーザー」を参照する

```ruby
# app/models/current.rb
class Current < ActiveSupport::CurrentAttributes
  attribute :session
  delegate :user, to: :session, allow_nil: true
end
```

`Current` はリクエストごとにリセットされるグローバル変数のようなものです。コントローラー・ビュー・モデルのどこからでも `Current.user` でログイン中のユーザーを取れます（Devise の `current_user` に相当）。

### Cookie `session_id` の中身

実際にブラウザに保存されていた Cookie を分解すると、次のようになっています。

```
session_id = eyJfcmFpbHMiOnsibWVzc2FnZSI6Ik1nPT0i...fQ%3D%3D--a9ba6a9d6b0920cefd78c5de36d9c83c41e7cc43
             └───────────── データ（Base64）─────────────┘  └──────── 署名（HMAC）────────┘

データを Base64 デコードすると:
{"_rails": {"message": "Mg==",                   ← さらに Base64 デコードすると "2"（= sessions.id）
            "exp": "2046-11-24T01:26:43.815Z",   ← 有効期限（permanent = 20 年後）
            "pur": "cookie.session_id"}}         ← 用途（他の Cookie への流用を防ぐ）
```

**署名付き（signed）は暗号化ではありません。** 値を持っている人なら誰でも中身を読めます。

```sh
# macOS 標準コマンドだけで読める
V='eyJfcmFpbHMi...fQ%3D%3D--a9ba...'
echo "${V%%--*}" | sed 's/%3D/=/g' | base64 -D   # → {"_rails":{"message":"Mg==",...}}
echo 'Mg==' | base64 -D                          # → 2
```

ブラウザでは開発者ツールの Application → Cookies で値を確認できます（`httponly` なので、ページ上の JavaScript の `document.cookie` からは見えません）。

読めても問題ないのは、**中身を書き換えると署名が合わなくなる**からです。`Mg==`（2）を `MQ==`（1）に書き換えて送っても、サーバーの署名検証で弾かれます。

### リクエストごとの照合の流れ

全コントローラーで `before_action :require_authentication` が動き、次の順に確認します。

```ruby
# app/controllers/concerns/authentication.rb
def require_authentication
  resume_session || request_authentication          # 見つからなければログイン画面へ
end

def resume_session
  Current.session ||= find_session_by_cookie
end

def find_session_by_cookie
  Session.find_by(id: cookies.signed[:session_id]) if cookies.signed[:session_id]
end
```

開発ログで見ると、ログイン済みでホームを開いたときに発行される SQL は次の 2 本だけです。

```
Processing by HomeController#index as HTML
  Session Load  SELECT "sessions".* FROM "sessions" WHERE "sessions"."id" = 2 LIMIT 1   ← ログイン中か
  User Load     SELECT "users".* FROM "users" WHERE "users"."id" = 2 LIMIT 1         ← 誰か（Current.user を使ったときだけ）
Completed 200 OK in 7ms (ActiveRecord: 0.6ms (2 queries))
```

| 状況 | `cookies.signed[:session_id]` | `Session.find_by` | 結果 |
|---|---|---|---|
| Cookie が無い | `nil` | （実行しない） | ログイン画面へ |
| 署名が不正（改ざん） | `nil` | （実行しない） | ログイン画面へ |
| 署名は正しいが行が無い（ログアウト済み・パスワード変更で全削除など） | `2` | `nil` | ログイン画面へ |
| 署名が正しく行もある | `2` | Session | **ログイン済み** |

### なぜ「session_id が 2 で、行がある」だけで認証済みと言えるのか

id=2 という値そのものが証明なのではありません。次の 3 つが組み合わさって成り立っています。

| 段階 | 仕組み | 保証していること |
|---|---|---|
| ① ログイン時 | bcrypt でのパスワード照合（`authenticate_by`） | 本人しかログインできない |
| ② 毎リクエスト | `session_id` の署名検証 | ①を通ったあとにサーバーが発行した Cookie である（偽造ではない） |
| ③ 毎リクエスト | `sessions` に行があるか | 発行後に取り消されていない |

- `sessions` の行を作る `start_new_session_for` は、**本人確認を通ったあとにしか呼ばれません**（このアプリではパスワード照合後と、メール確認トークン検証後の 2 か所だけ）。
- その行の id に署名した Cookie を作れるのは、**署名鍵を持つサーバーだけ**です。

ホテルのカードキーに例えると分かりやすいです。チェックイン時に身分証で本人確認（①）をしたら、部屋番号を書き込んだカードキーを渡します。以後はカードをかざすだけで入れますが、ホテルの機械で作られたカードか（②）、チェックアウトなどで無効化されていないか（③）は毎回確認されます。部屋番号（id）を知っているだけでは入れません。

> **残るリスクは Cookie の盗難です。** 正しい Cookie をそのまま盗まれるとなりすましができます。これは Devise・PHP のセッション・JWT など、ログイン状態を持ち回る方式すべてに共通です。そのため `httponly`（JavaScript から読めない）・`Secure`（本番は `force_ssl` により HTTPS でのみ送信）・`same_site: :lax` で盗まれにくくし、怪しいときは行を消して即無効化できるようにしています。

### 本当の急所：署名鍵 `secret_key_base`

署名の強さは、鍵が秘密であることにすべてかかっています。Rails は `ENV["SECRET_KEY_BASE"]` → credentials の順に鍵を探し、このプロジェクトでは credentials に入っています。

```
config/credentials.yml.enc  … secret_key_base などを暗号化して保存（Git にコミットする）
config/master.key           … ↑を復号する鍵（.gitignore 済み。絶対にコミットしない）
```

`master.key` が漏れる → `secret_key_base` が分かる → **任意の id の Cookie を作れる = 全ユーザーになりすませる**、ということです。

### 連番 id の弱点と、より堅くする方法

`sessions.id` はただの連番なので、次の弱点があります。

- 署名鍵が漏れたとき、id=1, 2, 3… と順に偽造すれば全セッションを乗っ取れる
- 自分の Cookie の id から、サービス全体のログイン回数のおおよそが分かる

通常の運用（鍵を守れている）では問題になりませんが、より堅くするなら `sessions` にランダムなトークン列を足し、Cookie にはそちらを入れます。署名とランダム値の二重の防御になり、鍵が漏れても実在するトークンを知らなければなりすませません。

```ruby
class Session < ApplicationRecord
  belongs_to :user
  has_secure_token                     # 作成時にランダムな 24 文字を生成（token 列 + unique index が必要）
end

# Authentication concern
cookies.signed.permanent[:session_id] = { value: session.token, httponly: true, same_site: :lax }
Session.find_by(token: cookies.signed[:session_id])
```

### もう 1 つの Cookie：`_rails8_study_session`

ブラウザにはもう 1 つ、Rails 標準の `session` の Cookie があります。**ログイン状態はここには入っていません。**

| | `session_id` | `_rails8_study_session` |
|---|---|---|
| 作る人 | 認証ジェネレーター | Rails 本体 |
| 中身 | `sessions.id`（ログイン状態） | CSRF トークン / flash メッセージ / ログイン後の戻り先 URL |
| 方式 | 署名のみ（中身は読める） | 暗号化 AES-256-GCM（中身も読めない） |
| 有効期限 | 20 年（`permanent`） | ブラウザを閉じるまで |
| 取り消し | `sessions` の行を消せば即無効 | サーバー側に記録が無いのでできない |

アプリのコードで `session[...]` を直接使っているのは、ログイン後に元のページへ戻すための 1 か所だけです。

```ruby
# app/controllers/concerns/authentication.rb
def request_authentication
  session[:return_to_after_authenticating] = request.url    # 開こうとした URL を覚えておく
  redirect_to new_session_path
end
```

昔からある `session[:user_id] = user.id` という作り方をしないのは、Rails 標準の session は中身がすべて Cookie 側にあり、**特定の端末だけログアウト・全端末ログアウト・ログイン中の端末一覧ができない**からです。ログイン状態だけを `sessions` テーブルに切り出しているのが、Rails 8 の認証ジェネレーターの設計のポイントです。

---

## 5. エンドポイント一覧

ルーティング定義（`config/routes.rb`）:

```ruby
resource :session                                   # ジェネレーター
resources :passwords, param: :token                 # ジェネレーター
resource :registration, only: %i[ new create ]      # 自前
resource :email_confirmation, only: :show           # 自前
root "home#index"                                   # 自前
```

実際にアクションが定義されているもの：

| メソッド | パス | アクション | 内容 | ログイン不要 |
|---|---|---|---|---|
| GET | `/session/new` | `sessions#new` | ログイン画面 | ✅ |
| POST | `/session` | `sessions#create` | サインイン | ✅ |
| DELETE | `/session` | `sessions#destroy` | サインアウト | |
| GET | `/passwords/new` | `passwords#new` | パスワードリセット申請画面 | ✅ |
| POST | `/passwords` | `passwords#create` | リセットメール送信 | ✅ |
| GET | `/passwords/:token/edit` | `passwords#edit` | 新パスワード入力画面 | ✅ |
| PATCH/PUT | `/passwords/:token` | `passwords#update` | パスワード更新 | ✅ |
| GET | `/registration/new` | `registrations#new` | **新規登録画面（自前）** | ✅ |
| POST | `/registration` | `registrations#create` | **新規登録（自前）** | ✅ |
| GET | `/email_confirmation?token=...` | `email_confirmations#show` | **メール確認（自前）** | ✅ |
| GET | `/` | `home#index` | ホーム | |

> `resource :session` は `show` / `edit` / `update` のルートも作りますが、アクションが無いのでアクセスするとエラーになります。気になる場合は `only: %i[ new create destroy ]` に絞ってください。

---

## 6. サインイン / サインアウト

### サインイン：`POST /session`

`app/controllers/sessions_controller.rb`

```ruby
allow_unauthenticated_access only: %i[ new create ]
rate_limit to: 10, within: 3.minutes, only: :create, with: -> { redirect_to new_session_path, alert: "Try again later." }

def create
  if user = User.authenticate_by(params.permit(:email_address, :password))
    if user.confirmed?                      # ← このアプリで追加
      start_new_session_for user
      redirect_to after_authentication_url
    else
      redirect_to new_session_path, alert: "メールアドレスの確認が完了していません。..."
    end
  else
    redirect_to new_session_path, alert: "Try another email address or password."
  end
end
```

| 結果 | 動き |
|---|---|
| 成功 | `sessions` に行を作り Cookie をセット → ログイン前に開こうとしていたページ（なければ `/`）へ |
| パスワード違い / 未登録 | ログイン画面へ戻す（どちらか区別できないメッセージ） |
| 未確認ユーザー | ログイン画面へ戻す（このアプリで追加した分岐） |
| 3 分間に 10 回超 | `rate_limit` によりログイン画面へ戻す（Rails 7.2+ の機能。カウントは `Rails.cache` に保存） |

### サインアウト：`DELETE /session`

```ruby
def destroy
  terminate_session        # Current.session.destroy + cookies.delete(:session_id)
  redirect_to new_session_path, status: :see_other
end
```

ビューからは `button_to "ログアウト", session_path, method: :delete` で呼び出します（`app/views/layouts/application.html.erb`）。

---

## 7. サインアップ（自前で追加）

ジェネレーターに無いので、次のファイルを自分で書いています。

| ファイル | 内容 |
|---|---|
| `app/controllers/registrations_controller.rb` | 登録画面と登録処理 |
| `app/controllers/email_confirmations_controller.rb` | 確認リンクの処理 |
| `app/mailers/user_mailer.rb` + `app/views/user_mailer/*` | 確認メール |
| `app/models/user.rb` | バリデーション、確認用トークン、`confirmed?` / `confirm!` |
| `db/migrate/*_add_confirmed_at_to_users.rb` | `users.confirmed_at` の追加 |

### 全体の流れ

```mermaid
sequenceDiagram
    participant B as ブラウザ
    participant W as web (Rails)
    participant Q as Solid Queue (DB)
    participant J as jobs (bin/jobs)

    B->>W: POST /registration
    W->>W: User を保存（confirmed_at は NULL）
    W->>Q: 確認メール送信ジョブを積む (deliver_later)
    W-->>B: ログイン画面へ「確認メールを送信しました」
    J->>Q: ジョブを取り出す
    J->>J: 確認メールを送信
    B->>W: GET /email_confirmation?token=...
    W->>W: トークン検証 → confirmed_at を記録 → ログイン
    W-->>B: ホームへ
```

### 登録：`POST /registration`

```ruby
class RegistrationsController < ApplicationController
  allow_unauthenticated_access
  rate_limit to: 10, within: 3.minutes, only: :create, with: -> { ... }

  def create
    @user = User.new(user_params)
    if @user.save
      UserMailer.email_confirmation(@user).deliver_later
      redirect_to new_session_path, notice: "確認メールを送信しました。..."
    else
      render :new, status: :unprocessable_entity   # Turbo のため 422 を返す
    end
  end

  private
    def user_params
      params.expect(user: [ :email_address, :password, :password_confirmation ])
    end
end
```

- `params.expect` は Rails 8 で追加された Strong Parameters の新しい書き方です（`require(:user).permit(...)` の代わり）。形が違うパラメーターが来たときに 500 ではなく 400 を返します。
- `password_confirmation` は `has_secure_password` が自動で一致チェックします。
- 登録しただけではログインさせません（確認前なので）。

### 確認用トークン：`generates_token_for`（Rails 7.1+）

```ruby
# app/models/user.rb
generates_token_for :email_confirmation, expires_in: 24.hours do
  confirmed_at
end
```

- `user.generate_token_for(:email_confirmation)` でトークンを作り、メールのリンクに埋め込みます。
- `User.find_by_token_for(:email_confirmation, token)` でユーザーを取り出します。期限切れや改ざんされたトークンなら `nil` を返します。
- **トークンを DB に保存しない**のが特徴です。署名付きのデータに有効期限とブロックの戻り値を含めておき、検証時に照合します。
- ブロックの戻り値（`confirmed_at`）が変わるとトークンは無効になります。確認すると `confirmed_at` が NULL から日時に変わるので、**同じリンクは 2 回使えません（ワンタイム）**。

### 確認：`GET /email_confirmation?token=...`

```ruby
def show
  if user = User.find_by_token_for(:email_confirmation, params[:token])
    user.confirm!
    start_new_session_for user        # ジェネレーターの concern をそのまま再利用
    redirect_to root_path, notice: "メールアドレスを確認しました。ようこそ！"
  else
    redirect_to new_session_path, alert: "確認リンクが無効か、有効期限が切れています。"
  end
end
```

確認メールの非同期送信（Solid Queue）については別資料で扱います。

---

## 8. パスワードリセット

ジェネレーターが生成したものをそのまま使っています。

1. `POST /passwords`：メールアドレスを受け取り、該当ユーザーがいればリセットメールを `deliver_later` で送ります。いてもいなくても同じメッセージを返すので、登録済みかどうかは分かりません。
2. メール内のリンク `GET /passwords/:token/edit` から新パスワードを入力します。
3. `PATCH /passwords/:token`：パスワードを更新し、**そのユーザーの全セッションを削除**します（全端末からログアウト）。

トークンには Rails 8 の `has_secure_password` が自動で用意する `password_reset_token` を使います。中身は `generates_token_for` で、有効期限は 15 分です。パスワードが変わると無効になるので、こちらもワンタイムです。

---

## 9. コントローラーでの使い方

`ApplicationController` に `include Authentication` が入っているので、**デフォルトで全アクションがログイン必須**です。

```ruby
class HomeController < ApplicationController
  # 何も書かなければログイン必須。未ログインなら /session/new へリダイレクトされる
  def index
  end
end

class RegistrationsController < ApplicationController
  allow_unauthenticated_access                  # 全アクションでログイン不要
end

class SessionsController < ApplicationController
  allow_unauthenticated_access only: %i[ new create ]   # 一部だけログイン不要
end
```

concern が提供するメソッド：

| メソッド | 用途 |
|---|---|
| `allow_unauthenticated_access` | ログイン不要にする（クラスメソッド） |
| `authenticated?` | ログイン中か（ビューでも使える helper） |
| `Current.user` / `Current.session` | ログイン中のユーザー / セッション |
| `start_new_session_for(user)` | ログインさせる（sessions に INSERT + Cookie） |
| `terminate_session` | ログアウトさせる |
| `after_authentication_url` | ログイン前に開こうとしていた URL（なければ root） |

---

## 10. テスト

ジェネレーターが `test/test_helpers/session_test_helper.rb` を作るので、統合テストで `sign_in_as` が使えます。

```ruby
test "ログイン済みなら表示できる" do
  sign_in_as users(:one)
  get root_path
  assert_response :success
end
```

このアプリで追加したテスト：

| ファイル | 確認していること |
|---|---|
| `test/controllers/registrations_controller_test.rb` | 登録でユーザーが増え、確認メールがキューに積まれる / 不正な入力では作られない |
| `test/controllers/email_confirmations_controller_test.rb` | 有効なトークンで確認できる / 2 回目・不正・期限切れは拒否 |
| `test/controllers/sessions_controller_test.rb` | 未確認ユーザーはログインできない（追加分） |
| `test/controllers/home_controller_test.rb` | 未ログインはリダイレクト / ログイン済みは表示 |
| `test/mailers/user_mailer_test.rb` | 確認メールの宛先と URL |

```sh
docker compose run --rm web bin/rails test
```
