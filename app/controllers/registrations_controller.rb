class RegistrationsController < ApplicationController
  allow_unauthenticated_access
  rate_limit to: 10, within: 3.minutes, only: :create, with: -> { redirect_to new_registration_path, alert: "しばらく時間をおいてから再度お試しください。" }

  def new
    @user = User.new
  end

  def create
    @user = User.new(user_params)

    if @user.save
      # deliver_later → ActionMailer::MailDeliveryJob が Solid Queue に積まれる。
      # 実際の送信は bin/jobs（jobs コンテナ）が行う。
      UserMailer.email_confirmation(@user).deliver_later
      redirect_to new_session_path, notice: "確認メールを送信しました。メール内のリンクから登録を完了してください。"
    else
      render :new, status: :unprocessable_entity
    end
  end

  private
    def user_params
      params.expect(user: [ :email_address, :password, :password_confirmation ])
    end
end
