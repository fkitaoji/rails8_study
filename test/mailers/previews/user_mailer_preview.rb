# http://localhost:3000/rails/mailers/user_mailer/email_confirmation
class UserMailerPreview < ActionMailer::Preview
  def email_confirmation
    UserMailer.email_confirmation(User.first || User.new(email_address: "preview@example.com"))
  end
end
