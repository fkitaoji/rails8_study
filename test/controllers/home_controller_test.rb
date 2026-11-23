require "test_helper"

class HomeControllerTest < ActionDispatch::IntegrationTest
  test "未ログインならログイン画面へリダイレクト" do
    get root_path
    assert_redirected_to new_session_path
  end

  test "ログイン済みなら表示できる" do
    sign_in_as users(:one)
    get root_path
    assert_response :success
  end
end
