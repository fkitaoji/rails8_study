require "test_helper"

class EmailConfirmationsControllerTest < ActionDispatch::IntegrationTest
  setup { @user = users(:unconfirmed) }

  test "有効なトークンで確認済みになりログインする" do
    token = @user.generate_token_for(:email_confirmation)

    get email_confirmation_path(token: token)

    assert @user.reload.confirmed?
    assert_redirected_to root_path
    assert cookies[:session_id]
  end

  test "同じトークンは2回使えない" do
    token = @user.generate_token_for(:email_confirmation)
    get email_confirmation_path(token: token)
    cookies.delete("session_id")

    get email_confirmation_path(token: token)

    assert_redirected_to new_session_path
    assert_empty cookies[:session_id].to_s
  end

  test "不正なトークンは拒否される" do
    get email_confirmation_path(token: "invalid")

    assert_not @user.reload.confirmed?
    assert_redirected_to new_session_path
  end

  test "有効期限切れのトークンは拒否される" do
    token = @user.generate_token_for(:email_confirmation)

    travel 25.hours do
      get email_confirmation_path(token: token)
    end

    assert_not @user.reload.confirmed?
    assert_redirected_to new_session_path
  end
end
