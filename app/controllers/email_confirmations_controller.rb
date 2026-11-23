class EmailConfirmationsController < ApplicationController
  allow_unauthenticated_access

  def show
    if user = User.find_by_token_for(:email_confirmation, params[:token])
      user.confirm!
      start_new_session_for user # 認証ジェネレーターの Authentication concern を再利用
      redirect_to root_path, notice: "メールアドレスを確認しました。ようこそ！"
    else
      redirect_to new_session_path, alert: "確認リンクが無効か、有効期限が切れています。"
    end
  end
end
