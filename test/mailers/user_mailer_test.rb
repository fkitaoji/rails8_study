require "test_helper"

class UserMailerTest < ActionMailer::TestCase
  test "email_confirmation" do
    user = users(:unconfirmed)
    mail = UserMailer.email_confirmation(user)

    assert_equal [ user.email_address ], mail.to
    assert_match "/email_confirmation?token=", mail.text_part.decoded
  end
end
