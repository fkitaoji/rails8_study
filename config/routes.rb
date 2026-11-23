Rails.application.routes.draw do
  # 認証ジェネレーターが追加したルート
  resource :session
  resources :passwords, param: :token

  # サインアップと確認メール（自前で追加）
  resource :registration, only: %i[ new create ]
  resource :email_confirmation, only: :show

  # 開発環境で送信メールをブラウザで確認する
  mount LetterOpenerWeb::Engine, at: "/letter_opener" if Rails.env.development?

  get "up" => "rails/health#show", as: :rails_health_check

  root "home#index"
end
