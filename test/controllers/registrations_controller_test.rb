require "test_helper"

class RegistrationsControllerTest < ActionDispatch::IntegrationTest
  test "new" do
    get new_registration_path
    assert_response :success
  end

  test "登録すると未確認ユーザーが作られ、確認メールがキューに積まれる" do
    assert_difference "User.count", 1 do
      post registration_path, params: { user: { email_address: "new@example.com", password: "password", password_confirmation: "password" } }
    end

    user = User.find_by!(email_address: "new@example.com")
    assert_not user.confirmed?
    assert_enqueued_email_with UserMailer, :email_confirmation, args: [ user ]
    assert_redirected_to new_session_path
  end

  test "不正な入力ではユーザーを作らずメールも送らない" do
    assert_no_difference "User.count" do
      post registration_path, params: { user: { email_address: users(:one).email_address, password: "password", password_confirmation: "mismatch" } }
    end

    assert_no_enqueued_emails
    assert_response :unprocessable_entity
  end
end
