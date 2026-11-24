# rails8_study

Rails 8 の学習用アプリ：認証ジェネレーター ＋ Solid Queue によるサインアップ確認メール。
すべて docker compose で動かします（ホストには何もインストールしません）。

## 解説資料

- [認証ジェネレーター](doc/authentication.md)
- [Solid Queue](doc/solid_queue.md)

## 起動

```sh
docker compose build
docker compose run --rm web bundle install
docker compose run --rm web bin/rails db:prepare
docker compose up        # db / web (Puma) / jobs (Solid Queue ワーカー)
```

- サインアップ: http://localhost:3000/registration/new
- 送信メール: http://localhost:3000/letter_opener
- メールプレビュー: http://localhost:3000/rails/mailers/user_mailer/email_confirmation

Rails コマンドは `docker compose run --rm web bin/rails ...`（例: `bin/rails test`）。

## 試してみること

- `docker compose stop jobs` してからサインアップ → ジョブが queue DB の `solid_queue_ready_executions` に溜まり、メールは届かない
- `docker compose start jobs` → 溜まったジョブが実行され、メールが届く
- 同じ確認リンクを2回クリック → 2回目は拒否される（`generates_token_for` のブロックの効果）
